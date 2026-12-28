import Darwin
import Foundation

// MARK: - しきい値

enum GuardLimits {
  /// 末尾検査で一度に読む量（64KB）．
  static let tailInspectBytes = 65536
  /// 警告を出すセッションの大きさ（30MB）．
  static let maxSessionBytes: UInt64 = 30 * 1024 * 1024
  static let bytesPerMegabyte: UInt64 = 1024 * 1024
  /// 破損に見えた行が書き込み途中でないかを確かめる待ち時間（マイクロ秒）．
  static let settleMicroseconds: useconds_t = 200_000
  static let privateDirectoryMode: mode_t = 0o700
  static let privateFileMode: mode_t = 0o600
}

// MARK: - JSONL 末尾の検査と修復

enum JsonlRepair {
  enum Outcome: Equatable {
    case healthy
    case repaired(backupPath: String, removedBytes: UInt64)
  }

  struct Line {
    let start: UInt64
    let data: Data
  }

  /// 最終行が壊れていれば，元ファイルを退避してからその行だけを切り詰める．
  static func repairIfNeeded(path: String, now: Date = Date()) throws -> Outcome {
    guard let handle = FileHandle(forUpdatingAtPath: path) else {
      throw DevflowError("セッション記録を開けません：\(path)")
    }
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    guard let last = try lastLine(of: handle, before: size), !isValidRecord(last.data) else {
      return .healthy
    }
    guard let previous = try lastLine(of: handle, before: last.start),
      isValidRecord(previous.data)
    else {
      throw DevflowError("末尾より前の行も壊れているため，自動修復を中止しました：\(path)")
    }
    try ensureSettled(path: path, handle: handle, size: size)
    let backupPath = try backUp(path: path, expectedSize: size, now: now)
    try handle.truncate(atOffset: last.start)
    try handle.synchronize()
    return .repaired(backupPath: backupPath, removedBytes: size - last.start)
  }

  /// end より前にある最後の空でない行を返す．64KB に収まらない行は，行頭が見つかるまで遡る．
  static func lastLine(of handle: FileHandle, before end: UInt64) throws -> Line? {
    var start = end
    var data = Data()
    while start > 0 {
      let length = min(UInt64(GuardLimits.tailInspectBytes), start)
      start -= length
      try handle.seek(toOffset: start)
      guard let chunk = try handle.read(upToCount: Int(length)), chunk.count == Int(length) else {
        throw DevflowError("セッション記録の末尾を読み取れません．")
      }
      data = chunk + data
      while data.last == FileProbe.newline { data.removeLast() }
      if let newline = data.lastIndex(of: FileProbe.newline) {
        let lineStart = data.index(after: newline)
        let offset = UInt64(data.distance(from: data.startIndex, to: lineStart))
        return Line(start: start + offset, data: Data(data[lineStart...]))
      }
    }
    return data.isEmpty ? nil : Line(start: 0, data: data)
  }

  /// 1行が完結した JSON オブジェクトかを調べる．
  static func isValidRecord(_ line: Data) -> Bool { record(from: line) != nil }

  static func record(from line: Data) -> [String: Any]? {
    if let object = JsonReader.object(from: line) { return object }
    // CLI は対になっていないサロゲートも \uD83D の形で書くことがある．
    // JSONSerialization はこれを拒むため，別の文字へ置き換えて構文だけを確かめ直す．
    guard let text = String(data: line, encoding: .utf8) else { return nil }
    let replaced = text.replacingOccurrences(
      of: #"\\u[dD][89a-fA-F][0-9a-fA-F]{2}"#, with: #"\\u0041"#, options: .regularExpression)
    return JsonReader.object(from: Data(replaced.utf8))
  }

  /// 他のプロセスが書き込んでいる最中の行を，破損と取り違えないようにする．
  private static func ensureSettled(path: String, handle: FileHandle, size: UInt64) throws {
    usleep(GuardLimits.settleMicroseconds)
    guard try handle.seekToEnd() == size else {
      throw DevflowError(
        "セッション記録が書き込み中のため中止しました：\(path)", exitCode: ExitCode.sessionBusy)
    }
  }

  private static func backUp(path: String, expectedSize: UInt64, now: Date) throws -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMddHHmmss"
    let backupPath = "\(path).bak.\(formatter.string(from: now))"
    do {
      try FileManager.default.copyItem(atPath: path, toPath: backupPath)
    } catch {
      throw DevflowError("退避に失敗したため，修復を中止しました：\(error.localizedDescription)")
    }
    guard try fileSize(backupPath) == expectedSize else {
      throw DevflowError("退避したファイルの大きさが一致しないため，修復を中止しました：\(backupPath)")
    }
    return backupPath
  }

  static func fileSize(_ path: String) throws -> UInt64 {
    var info = stat()
    guard stat(path, &info) == 0 else {
      throw DevflowError("ファイルの大きさを取得できません：\(path)")
    }
    return UInt64(info.st_size)
  }
}

// MARK: - 記録の大きさ

/// 大きなセッションを開くかどうかの判断材料．
struct SessionSize: Equatable, Sendable {
  let total: UInt64
  /// 最後に会話を圧縮した行から末尾までの量．圧縮した形跡が無ければ nil．
  let sinceCompaction: UInt64?

  static func measure(path: String, marker: CompactionMarker?, total: UInt64) -> SessionSize {
    SessionSize(
      total: total,
      sinceCompaction: marker.flatMap {
        CompactionProbe.bytesSinceLastCompaction(path: path, marker: $0)
      })
  }
}

/// 最後に会話を圧縮した行を，末尾から探す．
enum CompactionProbe {
  private static let chunkBytes: UInt64 = 1024 * 1024

  /// 判断の参考にする値なので，読み取れない場合はエラーにせず nil を返す．
  static func bytesSinceLastCompaction(path: String, marker: CompactionMarker) -> UInt64? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let size = try? handle.seekToEnd() else { return nil }
    let pattern = marker.pattern
    var end = size
    while end > 0 {
      let start = end > chunkBytes ? end - chunkBytes : 0
      // 区切りをまたぐ目印も見つかるよう，後ろへ少し重ねて読む．
      let readEnd = min(size, end + UInt64(pattern.count - 1))
      guard let chunk = read(handle, from: start, to: readEnd) else { return nil }
      for offset in FileProbe.offsets(of: pattern, in: chunk).reversed() {
        guard let line = line(containing: start + UInt64(offset), in: handle, size: size),
          JsonlRepair.record(from: line.data)?[marker.field] as? String == marker.value
        else { continue }
        return size - line.start
      }
      end = start
    }
    return nil
  }

  /// 本文や入れ子の項目に同じ文字列が現れることがあるため，行全体を取り出して確かめる．
  private static func line(
    containing offset: UInt64, in handle: FileHandle, size: UInt64
  ) -> JsonlRepair.Line? {
    var end = offset
    while end < size {
      let next = min(size, end + chunkBytes)
      guard let chunk = read(handle, from: end, to: next) else { return nil }
      if let newline = chunk.firstIndex(of: FileProbe.newline) {
        end += UInt64(chunk.distance(from: chunk.startIndex, to: newline))
        break
      }
      end = next
    }
    return try? JsonlRepair.lastLine(of: handle, before: end)
  }

  private static func read(_ handle: FileHandle, from start: UInt64, to end: UInt64) -> Data? {
    let count = Int(end - start)
    guard (try? handle.seek(toOffset: start)) != nil,
      let data = try? handle.read(upToCount: count), data.count == count
    else { return nil }
    return data
  }
}

// MARK: - 二重起動の防止

/// ロックファイルに書く，現在の持ち主の情報．
struct LockOwner: Codable, Equatable {
  let pid: pid_t
  let startedAt: TimeInterval
  let cli: String
  let path: String
  let tty: String
}

/// flock による排他ロック．記述子は exec 後の CLI へ引き継ぎ，CLI の終了まで保持する．
final class SessionLock {
  private static let coordinationName = ".acquire.lock"

  private var descriptor: Int32

  private init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { release() }

  func release() {
    guard descriptor >= 0 else { return }
    close(descriptor)
    descriptor = -1
  }

  static func acquire(
    sessionId: String, owner: LockOwner, locksDir: String, probe: ProcessProbe
  ) throws -> SessionLock {
    guard SafeIdentifier.isValid(sessionId) else {
      throw DevflowError("セッション ID の形式が正しくありません．", exitCode: ExitCode.usage)
    }
    try createDirectory(locksDir)
    // 取得の手順全体を直列化し，古いロックの差し替えが競合しないようにする．
    let coordination = try openFile("\(locksDir)/\(coordinationName)", flags: O_CLOEXEC)
    defer { close(coordination) }
    try lockBlocking(coordination)

    let path = "\(locksDir)/\(sessionId).lock"
    if let lock = try tryLock(path, owner: owner) { return lock }
    guard let holder = readOwner(path), !probe.isAlive(holder.pid, holder.startedAt) else {
      throw busyError(path: path)
    }
    // 持ち主の CLI は終了したが，常駐した子プロセスが記述子を引き継いでいる場合である．
    guard unlink(path) == 0, let lock = try tryLock(path, owner: owner) else {
      throw busyError(path: path)
    }
    return lock
  }

  private static func tryLock(_ path: String, owner: LockOwner) throws -> SessionLock? {
    // O_CLOEXEC を付けないことで，exec 後も CLI 自身がロックを保持し続ける．
    let descriptor = try openFile(path, flags: 0)
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      close(descriptor)
      guard code == EWOULDBLOCK else { throw systemError("ロックを取得できません", path, code) }
      return nil
    }
    let lock = SessionLock(descriptor: descriptor)
    try lock.write(owner, path: path)
    return lock
  }

  private func write(_ owner: LockOwner, path: String) throws {
    let data = try JSONEncoder().encode(owner)
    let written = data.withUnsafeBytes { bytes in
      ftruncate(descriptor, 0) == 0 ? pwrite(descriptor, bytes.baseAddress, bytes.count, 0) : -1
    }
    guard written == data.count else {
      throw Self.systemError("ロックファイルへ書き込めません", path, errno)
    }
  }

  private static func readOwner(_ path: String) -> LockOwner? {
    FileManager.default.contents(atPath: path).flatMap {
      try? JSONDecoder().decode(LockOwner.self, from: $0)
    }
  }

  private static func busyError(path: String) -> DevflowError {
    guard let owner = readOwner(path) else {
      return DevflowError(
        "同じセッションが起動中のため中止しました（持ち主は不明，ロック：\(path)）．",
        exitCode: ExitCode.sessionBusy)
    }
    return SessionGuard.busyError(pid: owner.pid, tab: owner.tty, path: owner.path)
  }

  private static func createDirectory(_ path: String) throws {
    do {
      try FileManager.default.createDirectory(
        atPath: path, withIntermediateDirectories: true,
        attributes: [.posixPermissions: Int(GuardLimits.privateDirectoryMode)])
    } catch {
      throw DevflowError("ロック用ディレクトリを作成できません：\(error.localizedDescription)")
    }
  }

  private static func openFile(_ path: String, flags: Int32) throws -> Int32 {
    let descriptor = open(
      path, O_RDWR | O_CREAT | O_NOFOLLOW | flags, GuardLimits.privateFileMode)
    guard descriptor >= 0 else { throw systemError("ロックファイルを開けません", path, errno) }
    return descriptor
  }

  private static func lockBlocking(_ descriptor: Int32) throws {
    while flock(descriptor, LOCK_EX) != 0 {
      guard errno == EINTR else {
        throw DevflowError("ロックの調停に失敗しました：\(String(cString: strerror(errno)))")
      }
    }
  }

  private static func systemError(_ message: String, _ path: String, _ code: Int32) -> DevflowError {
    DevflowError("\(message)：\(path)（\(String(cString: strerror(code)))）")
  }
}

// MARK: - 起動前の確認

enum LargeSessionChoice: Equatable, Sendable {
  case resume
  case startNew
  case cancel
}

/// 起動してよい状態になった命令．lock は exec するまで解放しない．
struct LaunchPlan {
  let arguments: [String]
  /// 起動する CLI にだけ渡す環境変数．
  let environment: [String: String]
  let lock: SessionLock?
  let notices: [String]
}

struct SessionGuard {
  let collector: SessionCollector
  /// 別のプロセスが開いているセッションを復帰するかどうかを利用者へ尋ねる処理．
  let confirmOpenSession: (pid_t?) throws -> Bool
  /// 大きなセッションを開くかどうかを利用者へ尋ねる処理．
  let confirmLargeSession: (SessionSize) throws -> LargeSessionChoice

  /// ロック，生存確認，大きさの確認，末尾修復の順に調べる．directory は CLI を起動する場所である．
  /// 稼働中の記録を修復しないよう，ファイルの変更は必ず最後に行う．
  func prepare(
    cliName: String, sessionId: String,
    directory: String = FileManager.default.currentDirectoryPath
  ) throws -> LaunchPlan {
    guard let cli = AgentCli.named(cliName) else {
      throw DevflowError("対応していない CLI です：\(cliName)", exitCode: ExitCode.usage)
    }
    let lock = try SessionLock.acquire(
      sessionId: sessionId, owner: currentOwner(cli: cli, directory: directory),
      locksDir: collector.paths.locksDir, probe: collector.probe)
    if let live = collector.liveSession(cli: cli.name, sessionId: sessionId) {
      throw Self.busyError(pid: live.pid, tab: live.tab ?? live.title, path: live.path)
    }
    let isOpen = try confirmIfOpen(cli: cli, sessionId: sessionId)
    guard
      let logPath = collector.logPath(cli: cli.name, sessionId: sessionId, directory: directory)
    else {
      return plan(cli, options: cli.resumeOptions(sessionId), lock: lock)
    }
    switch try sizeChoice(logPath, cli: cli) {
    case .cancel:
      throw DevflowError("復帰を中止しました．", exitCode: ExitCode.cancelled)
    case .startNew:
      lock.release()
      return plan(cli, options: [], lock: nil)
    case .resume:
      let target = resumeTarget(cli: cli, sessionId: sessionId, logPath: logPath, in: directory)
      // 別のプロセスが書き込みうる記録は，修復の対象にしない．
      return plan(
        cli, options: cli.resumeOptions(target), lock: lock,
        notices: isOpen ? [] : try repairNotices(logPath))
    }
  }

  private func plan(
    _ cli: AgentCli, options: [String], lock: SessionLock?, notices: [String] = []
  ) -> LaunchPlan {
    LaunchPlan(
      arguments: [cli.name] + (collector.paths.extraArguments[cli.name] ?? []) + options,
      environment: collector.paths.cliEnvironment[cli.name] ?? [:], lock: lock, notices: notices)
  }

  /// claude は ID を渡すと，起動した場所に対応するフォルダしか探さない．
  /// プロジェクトを移動した後の記録は別のフォルダにあるため，ファイルの場所を渡す．
  private func resumeTarget(
    cli: AgentCli, sessionId: String, logPath: String, in directory: String
  ) -> String {
    let isFoundById = cli.name != AgentCli.claude.name
      || ClaudeProjectFolder.contains(logPath, for: directory)
    return isFoundById ? sessionId : logPath
  }

  /// codex の常駐プロセスは画面を閉じた後もロックを持つことがある．
  /// 使用中とは断定できないため，中止せずに尋ねる．続ける場合は true を返す．
  private func confirmIfOpen(cli: AgentCli, sessionId: String) throws -> Bool {
    let lockPath = CodexWriterLock.path(codexDir: collector.paths.codexDir, sessionId: sessionId)
    guard cli.name == AgentCli.codex.name, CodexWriterLock.isHeld(lockPath) else { return false }
    guard try confirmOpenSession(CodexWriterLock.holder(of: lockPath)) else {
      throw DevflowError("復帰を中止しました．", exitCode: ExitCode.cancelled)
    }
    return true
  }

  static func busyError(pid: pid_t?, tab: String, path: String) -> DevflowError {
    let pidText = pid.map(String.init) ?? "不明"
    let tabText = tab.isEmpty ? "不明" : tab
    return DevflowError(
      "同じセッションが起動中のため中止しました（PID：\(pidText)，タブ：\(tabText)，場所：\(path)）．"
        + "既存のタブへ移動してください．",
      exitCode: ExitCode.sessionBusy)
  }

  private func sizeChoice(_ logPath: String, cli: AgentCli) throws -> LargeSessionChoice {
    let total = try JsonlRepair.fileSize(logPath)
    guard total > GuardLimits.maxSessionBytes else { return .resume }
    return try confirmLargeSession(
      SessionSize.measure(path: logPath, marker: cli.compactionMarker, total: total))
  }

  private func repairNotices(_ logPath: String) throws -> [String] {
    switch try JsonlRepair.repairIfNeeded(path: logPath) {
    case .healthy:
      return []
    case .repaired(let backupPath, let removedBytes):
      return [
        "セッション記録の壊れた末尾 \(removedBytes) バイトを切り詰めました．元の記録：\(backupPath)"
      ]
    }
  }

  private func currentOwner(cli: AgentCli, directory: String) -> LockOwner {
    let pid = getpid()
    let startedAt = ProcessProbe.startTime(of: pid) ?? Date().timeIntervalSince1970
    return LockOwner(
      pid: pid, startedAt: startedAt, cli: cli.name,
      path: directory,
      tty: ttyname(STDIN_FILENO).map { String(cString: $0) } ?? "")
  }
}

// MARK: - 起動前の質問

enum TerminalPrompt {
  /// 警告を出し，choice が値を返すキーが押されるまで待つ．
  static func ask<Choice>(
    warning: String, options: String, choice: (Key) -> Choice?
  ) throws -> Choice {
    let terminal: RawTerminal
    do {
      terminal = try RawTerminal()
    } catch {
      throw DevflowError("\(warning)端末が無く確認できないため，中止しました．")
    }
    defer { terminal.close() }
    try terminal.write("\(warning)\r\n\(options)（Esc で中止）：")
    defer { try? terminal.write("\r\n") }
    while true {
      guard case .key(let key) = terminal.nextEvent() else { continue }
      if let answer = choice(key) { return answer }
    }
  }
}

enum OpenSessionPrompt {
  static func ask(holder: pid_t?) throws -> Bool {
    try TerminalPrompt.ask(warning: warning(holder), options: "[r]esume", choice: choice(for:))
  }

  static func choice(for key: Key) -> Bool? {
    switch key {
    case .text("r"), .text("R"): return true
    case .cancel: return false
    default: return nil
    }
  }

  static func warning(_ holder: pid_t?) -> String {
    let pid = holder.map(String.init) ?? "不明"
    return "警告：別の codex がこのセッションを開いています（PID：\(pid)）．"
  }
}

enum LargeSessionPrompt {
  static func ask(size: SessionSize) throws -> LargeSessionChoice {
    try TerminalPrompt.ask(
      warning: warning(size), options: "[r]esume / [n]ew", choice: choice(for:))
  }

  static func choice(for key: Key) -> LargeSessionChoice? {
    switch key {
    case .text("r"), .text("R"): return .resume
    case .text("n"), .text("N"): return .startNew
    case .cancel: return .cancel
    default: return nil
    }
  }

  static func warning(_ size: SessionSize) -> String {
    let limit = megabytes(GuardLimits.maxSessionBytes)
    let compaction = size.sinceCompaction.map { "最後の圧縮より後：\(megabytes($0))" }
      ?? "圧縮した形跡なし"
    return "警告：セッション記録が \(megabytes(size.total)) あり，"
      + "目安の \(limit) を超えています（\(compaction)）．"
  }

  private static func megabytes(_ bytes: UInt64) -> String {
    let count = bytes / GuardLimits.bytesPerMegabyte
    return count == 0 ? "1MB 未満" : "\(count)MB"
  }
}
