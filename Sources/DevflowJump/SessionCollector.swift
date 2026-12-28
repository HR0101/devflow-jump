import Darwin
import Foundation
import os

// MARK: - 共通エラー

/// 利用者へそのまま表示できるメッセージと終了コードを持つエラー．
struct DevflowError: Error, Equatable, CustomStringConvertible {
  let message: String
  let exitCode: Int32

  init(_ message: String, exitCode: Int32 = ExitCode.failure) {
    self.message = message
    self.exitCode = exitCode
  }

  var description: String { message }
}

enum ExitCode {
  static let success: Int32 = 0
  static let failure: Int32 = 1
  static let usage: Int32 = 2
  /// 二重起動の防止で中止したことを示す（sysexits の EX_TEMPFAIL と同値）．
  static let sessionBusy: Int32 = 75
  static let commandNotFound: Int32 = 127
  static let cancelled: Int32 = 130
}

// MARK: - 参照先のパス

/// 読み書きする場所をまとめたもの．テスト時は環境変数で差し替える．
struct DevflowPaths: Sendable {
  let home: String
  let stateDir: String
  let claudeDir: String
  let codexDir: String
  let agyDir: String
  /// j が直接調べる，プロジェクトの置き場所．
  let projectRoots: [String]
  /// 起動する CLI へ渡す環境変数．CLI 名ごとに持つ．
  let cliEnvironment: [String: [String: String]]
  /// 起動する CLI へ常に付ける引数．CLI 名ごとに持つ．
  let extraArguments: [String: [String]]

  init(environment: [String: String]) {
    let homePath = environment["HOME"] ?? NSHomeDirectory()
    home = homePath
    stateDir = environment["DEVFLOW_STATE_DIR"] ?? homePath + "/.local/state/devflow"
    claudeDir = environment["DEVFLOW_CLAUDE_DIR"] ?? environment["CLAUDE_CONFIG_DIR"]
      ?? homePath + "/.claude"
    codexDir = environment["DEVFLOW_CODEX_DIR"] ?? environment["CODEX_HOME"]
      ?? homePath + "/.codex"
    agyDir = environment["DEVFLOW_AGY_DIR"] ?? homePath + "/.gemini/antigravity-cli"
    // 既定は wt-gc の走査元と同じ場所にする．
    projectRoots = environment["DEVFLOW_ROOTS"]?.split(separator: ":").map(String.init)
      ?? [homePath + "/Projects"]
    // 参照先だけを変えると CLI 本体は別の場所を探して復帰に失敗するため，同じ場所を伝える．
    cliEnvironment = [
      AgentCli.claude.name: environment["DEVFLOW_CLAUDE_DIR"].map { ["CLAUDE_CONFIG_DIR": $0] },
      AgentCli.codex.name: environment["DEVFLOW_CODEX_DIR"].map { ["CODEX_HOME": $0] },
    ].compactMapValues { $0 }
    extraArguments = Dictionary(
      uniqueKeysWithValues: AgentCli.supported.map { cli in
        let value = environment["DEVFLOW_\(cli.name.uppercased())_ARGS"] ?? ""
        return (cli.name, value.split(whereSeparator: \.isWhitespace).map(String.init))
      })
  }

  var sessionsDir: String { stateDir + "/sessions" }
  var worktreesFile: String { stateDir + "/worktrees.json" }
  var locksDir: String { stateDir + "/locks" }
}

// MARK: - 対応 CLI

/// 会話を圧縮したことを示す，JSONL の行の目印．
struct CompactionMarker: Sendable {
  let field: String
  let value: String

  var pattern: Data { Data("\"\(field)\":\"\(value)\"".utf8) }
}

/// CLI ごとの起動方法．対応 CLI を増やすときは supported に1件足す．
struct AgentCli: Sendable {
  let name: String
  /// 圧縮の目印を残さない CLI では nil．
  let compactionMarker: CompactionMarker?
  /// CLI 名より後ろに付ける，復帰のための引数．
  let resumeOptions: @Sendable (String) -> [String]

  static let claude = AgentCli(
    name: "claude",
    compactionMarker: CompactionMarker(field: "subtype", value: "compact_boundary")
  ) { ["--resume", $0] }
  static let codex = AgentCli(
    name: "codex", compactionMarker: CompactionMarker(field: "type", value: "compacted")
  ) { ["resume", $0] }
  static let agy = AgentCli(name: "agy", compactionMarker: nil) { ["--conversation=\($0)"] }

  static let supported = [claude, codex, agy]

  static func named(_ name: String) -> AgentCli? {
    supported.first { $0.name == name }
  }
}

// MARK: - セッション

enum SessionState: String, Sendable {
  case run
  case wait
  case end

  var isLive: Bool { self != .end }
}

struct Session: Sendable, Equatable {
  var cli: String
  /// devflow の記録には CLI 側の ID が無い場合がある．
  var sessionId: String?
  var path: String
  var state: SessionState
  var updatedAt: TimeInterval
  var pid: pid_t?
  /// pane-ctl focus へ渡すキー．
  var focusKey: String?
  var tab: String?
  var title: String
  /// プロジェクトが移動していた場合の，記録に残っている元の場所．
  var formerPath: String?
  /// CLI 自身のロックから，別のプロセスが開いていると分かったことを示す．
  var isOpenElsewhere = false

  var isInUse: Bool { state.isLive || isOpenElsewhere }
}

/// ロックファイル名・コマンド引数・出力行に使う識別子の検証．
enum SafeIdentifier {
  private static let maxLength = 128
  private static let allowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")

  static func isValid(_ value: String) -> Bool {
    guard let first = value.first, value.count <= maxLength else { return false }
    guard first != "-", first != "." else { return false }
    return value.unicodeScalars.allSatisfy(allowed.contains)
  }
}

// MARK: - プロセスの生存確認

struct ProcessProbe: Sendable {
  /// 第2引数は記録された開始時刻．PID の使い回しを見分けるために使う．
  let isAlive: @Sendable (pid_t, TimeInterval?) -> Bool

  /// 記録時刻とプロセス開始時刻の許容差（秒）．
  private static let startTimeTolerance: TimeInterval = 5

  static let system = ProcessProbe { pid, recordedStart in
    guard pid > 0, kill(pid, 0) == 0 else { return false }
    guard let recordedStart, let actualStart = startTime(of: pid) else { return true }
    // 記録より後に始まったプロセスは，同じ PID を再利用した別物とみなす．
    return actualStart <= recordedStart + startTimeTolerance
  }

  static func startTime(of pid: pid_t) -> TimeInterval? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return TimeInterval(info.pbi_start_tvsec)
  }
}

// MARK: - JSON・ファイル読み取りの補助

enum JsonReader {
  /// これより大きい数値はミリ秒の UNIX 時刻とみなす．
  private static let millisecondThreshold = 1e11
  private static let millisecondsPerSecond = 1000.0

  static func object(from data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func object(atPath path: String) -> [String: Any]? {
    FileManager.default.contents(atPath: path).flatMap(object(from:))
  }

  /// 秒・ミリ秒・ISO 8601 文字列のいずれでも UNIX 秒へそろえる．
  static func timestamp(_ value: Any?) -> TimeInterval? {
    if let number = value as? NSNumber {
      let raw = number.doubleValue
      return raw > millisecondThreshold ? raw / millisecondsPerSecond : raw
    }
    guard let text = value as? String else { return nil }
    let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    let date = (try? fractional.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text))
    return date?.timeIntervalSince1970
  }

  static func processId(_ value: Any?) -> pid_t? {
    (value as? NSNumber).flatMap { pid_t(exactly: $0) }
  }
}

enum FileProbe {
  static let newline = UInt8(ascii: "\n")
  private static let readChunkBytes = 64 * 1024

  static func modifiedAt(_ path: String) -> TimeInterval? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return TimeInterval(info.st_mtimespec.tv_sec)
  }

  static func isDirectory(_ path: String) -> Bool {
    var info = stat()
    return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
  }

  /// 同じ場所を別の名前で重複させないよう，シンボリックリンクを解決する．無ければ nil を返す．
  static func canonicalPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  static func names(in directory: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
  }

  /// JSON として解析する前に，必要な項目を含む行だけを高速に選び出す．
  static func contains(_ data: Data, _ marker: Data) -> Bool {
    firstOffset(of: marker, in: data, from: 0) != nil
  }

  /// marker が現れる位置を，先頭からのバイト数ですべて返す．
  static func offsets(of marker: Data, in data: Data) -> [Int] {
    var found: [Int] = []
    while let offset = firstOffset(of: marker, in: data, from: found.last.map { $0 + 1 } ?? 0) {
      found.append(offset)
    }
    return found
  }

  private static func firstOffset(of marker: Data, in data: Data, from start: Int) -> Int? {
    data.withUnsafeBytes { bytes in
      marker.withUnsafeBytes { pattern in
        guard start < bytes.count, let base = bytes.baseAddress,
          let patternBase = pattern.baseAddress,
          let match = memmem(base + start, bytes.count - start, patternBase, pattern.count)
        else { return nil }
        return UnsafeRawPointer(match) - base
      }
    }
  }

  /// 先頭から1行ずつ調べ，transform が値を返した時点で読み取りをやめる．
  static func firstLine<T>(
    of path: String, limitBytes: Int, transform: (Data) -> T?
  ) -> T? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    var pending = Data()
    var totalBytes = 0
    while totalBytes < limitBytes,
      let chunk = try? handle.read(upToCount: readChunkBytes), !chunk.isEmpty
    {
      totalBytes += chunk.count
      pending.append(chunk)
      while let end = pending.firstIndex(of: newline) {
        if let found = transform(Data(pending[pending.startIndex..<end])) { return found }
        pending = Data(pending[pending.index(after: end)...])
      }
    }
    return pending.isEmpty ? nil : transform(pending)
  }

  /// 末尾 limitBytes 以内にある行を，新しい順に返す．
  static func tailLines(of path: String, limitBytes: UInt64) -> [Data] {
    guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? handle.close() }
    guard let size = try? handle.seekToEnd() else { return [] }
    let offset = size > limitBytes ? size - limitBytes : 0
    guard (try? handle.seek(toOffset: offset)) != nil,
      let data = try? handle.readToEnd()
    else { return [] }
    let lines = data.withUnsafeBytes { bytes in
      bytes.split(separator: newline).map { Data($0) }
    }
    // 途中から読み始めた場合，先頭の行は欠けているため捨てる．
    return (offset > 0 ? lines.dropFirst() : lines[...]).reversed()
  }
}

/// 要素ごとの読み取りを並列に行い，元の順序で結果を返す．
enum ParallelReader {
  static func compactMap<Element: Sendable, Result: Sendable>(
    _ elements: [Element], _ transform: @Sendable (Element) -> Result?
  ) -> [Result] {
    let results = OSAllocatedUnfairLock(initialState: [Result?](repeating: nil, count: elements.count))
    DispatchQueue.concurrentPerform(iterations: elements.count) { index in
      let value = transform(elements[index])
      results.withLock { $0[index] = value }
    }
    return results.withLock { $0 }.compactMap { $0 }
  }

  /// 種類の異なる2つの読み取りを同時に行う．
  static func both<First: Sendable, Second: Sendable>(
    _ first: @escaping @Sendable () -> First, _ second: @Sendable () -> Second
  ) -> (First, Second) {
    let firstResult = OSAllocatedUnfairLock<First?>(initialState: nil)
    let group = DispatchGroup()
    DispatchQueue.global(qos: .userInteractive).async(group: group) {
      let value = first()
      firstResult.withLock { $0 = value }
    }
    let secondValue = second()
    group.wait()
    // group を待った後なので，値は必ず入っている．念のため，無ければここで読む．
    return (firstResult.withLock { $0 } ?? first(), secondValue)
  }
}

// MARK: - セッションの収集

/// claude / codex / agy の記録と devflow/sessions を読み取り専用で統合する．
struct SessionCollector: Sendable {
  let paths: DevflowPaths
  let probe: ProcessProbe

  private static let maxFilesPerCli = 200
  private static let headLimitBytes = 1024 * 1024
  private static let titleTailBytes: UInt64 = 64 * 1024
  private static let historyTailBytes: UInt64 = 8 * 1024 * 1024
  /// claude -p など，人が対話していない起動の記録．復帰候補から外す．
  private static let automatedEntrypoints: Set<String> = ["sdk-cli"]
  private static let automatedCodexSources: Set<String> = ["exec"]

  init(paths: DevflowPaths, probe: ProcessProbe = .system) {
    self.paths = paths
    self.probe = probe
  }

  /// 場所が今も実在するセッションだけを返す．
  func collect(includeTitles: Bool = true) -> [Session] {
    records(includeTitles: includeTitles).filter { FileProbe.isDirectory($0.path) }
  }

  /// 場所が無くなったものも含めて返す．題名が要らない場合は，記録の末尾を読まずに済ませる．
  func records(includeTitles: Bool = true) -> [Session] {
    let sources: [@Sendable () -> [Session]] = [
      { claudeRecords(includeTitles: includeTitles) },
      { codexRecords(includeTitles: includeTitles) },
      { agyRecords() },
      { claudeRegistry() + devflowSessions() },
    ]
    let sessions = ParallelReader.compactMap(sources) { read in read() }.flatMap { $0 }
    return Self.merge(sessions)
  }

  /// 指定セッションを開いている生存プロセスがあれば返す．
  func liveSession(cli: String, sessionId: String) -> Session? {
    Self.merge(claudeRegistry() + devflowSessions()).first {
      $0.cli == cli && $0.sessionId == sessionId && $0.state.isLive
    }
  }

  /// セッション記録の JSONL を探す．JSONL を使わない CLI では nil を返す．
  /// 同じ ID の記録が複数あれば，directory から起動した CLI が開くものを選ぶ．
  func logPath(cli: String, sessionId: String, directory: String) -> String? {
    switch cli {
    case AgentCli.claude.name:
      let files = claudeFiles().filter { $0.hasSuffix("/\(sessionId).jsonl") }
      return files.first { ClaudeProjectFolder.contains($0, for: directory) } ?? files.first
    case AgentCli.codex.name:
      return codexFiles().first { $0.hasSuffix("-\(sessionId).jsonl") }
    default:
      return nil
    }
  }

  // MARK: claude

  private func claudeFiles() -> [String] {
    let root = paths.claudeDir + "/projects"
    return FileProbe.names(in: root).flatMap { project in
      FileProbe.names(in: "\(root)/\(project)")
        .filter { $0.hasSuffix(".jsonl") }
        .map { "\(root)/\(project)/\($0)" }
    }
  }

  private struct ClaudeRecord: Sendable {
    let folder: String
    var session: Session

    /// 記録のフォルダと場所が対応し，そこから復帰できることを示す．
    var isResumable: Bool { ClaudeProjectFolder.name(for: session.path) == folder }
  }

  private func claudeRecords(includeTitles: Bool) -> [Session] {
    let records = ParallelReader.compactMap(newestFiles(claudeFiles())) {
      file, modifiedAt -> ClaudeRecord? in
      let sessionId = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
      let folder = ((file as NSString).deletingLastPathComponent as NSString).lastPathComponent
      guard SafeIdentifier.isValid(sessionId),
        let path = claudeWorkingDirectory(file, folder: folder)
      else { return nil }
      return ClaudeRecord(
        folder: folder,
        session: Session(
          cli: AgentCli.claude.name, sessionId: sessionId, path: path, state: .end,
          updatedAt: modifiedAt, title: includeTitles ? claudeTitle(file) : ""))
    }
    return relocated(records).map(\.session)
  }

  /// プロジェクトの移動後など，記録された場所からは復帰できないものを，復帰できる場所へ直す．
  /// 同じフォルダの別の記録，フォルダ名からの逆引きの順に探し，見つからなければ元のまま返す．
  private func relocated(_ records: [ClaudeRecord]) -> [ClaudeRecord] {
    var pathsByFolder: [String: String] = [:]
    for record in records where record.isResumable && FileProbe.isDirectory(record.session.path) {
      pathsByFolder[record.folder] = record.session.path
    }
    let unresolved = Set(records.filter { !$0.isResumable }.map(\.folder))
      .subtracting(pathsByFolder.keys)
    for folder in unresolved {
      pathsByFolder[folder] = ClaudeProjectFolder.existingDirectory(for: folder)
    }
    return records.map { record in
      guard !record.isResumable, let path = pathsByFolder[record.folder] else { return record }
      var fixed = record
      fixed.session.path = path
      return fixed
    }
  }

  /// 開始時の cwd を返す．claude --resume は開始時のディレクトリで探すためである．
  /// 保存先のフォルダと対応しなければ，末尾の記録から対応する cwd を探す．
  private func claudeWorkingDirectory(_ file: String, folder: String) -> String? {
    let marker = Data("\"cwd\"".utf8)
    let head = FileProbe.firstLine(of: file, limitBytes: Self.headLimitBytes) {
      line -> (path: String, entrypoint: String)? in
      guard FileProbe.contains(line, marker), let object = JsonReader.object(from: line),
        let path = object["cwd"] as? String
      else { return nil }
      return (path, object["entrypoint"] as? String ?? "")
    }
    guard let head, !Self.automatedEntrypoints.contains(head.entrypoint) else { return nil }
    if ClaudeProjectFolder.name(for: head.path) == folder { return head.path }
    let tailPaths = FileProbe.tailLines(of: file, limitBytes: Self.titleTailBytes).lazy
      .filter { FileProbe.contains($0, marker) }
      .compactMap { JsonReader.object(from: $0)?["cwd"] as? String }
    return tailPaths.first { ClaudeProjectFolder.name(for: $0) == folder } ?? head.path
  }

  /// 手動の題名，自動の題名，最後の入力の順に採用する．
  private func claudeTitle(_ file: String) -> String {
    let lines = FileProbe.tailLines(of: file, limitBytes: Self.titleTailBytes)
    let sources = [
      ("custom-title", "customTitle"), ("ai-title", "aiTitle"), ("last-prompt", "lastPrompt"),
    ]
    for (type, field) in sources {
      let marker = Data("\"\(field)\"".utf8)
      for line in lines where FileProbe.contains(line, marker) {
        guard let object = JsonReader.object(from: line), object["type"] as? String == type,
          let title = object[field] as? String
        else { continue }
        return title
      }
    }
    return ""
  }

  /// 起動中の claude が自分で書き出す一覧から，生存しているものだけを返す．
  private func claudeRegistry() -> [Session] {
    let root = paths.claudeDir + "/sessions"
    return FileProbe.names(in: root).filter { $0.hasSuffix(".json") }.compactMap { name in
      guard let object = JsonReader.object(atPath: "\(root)/\(name)"),
        let pid = JsonReader.processId(object["pid"]),
        let sessionId = object["sessionId"] as? String, SafeIdentifier.isValid(sessionId),
        let path = object["cwd"] as? String,
        probe.isAlive(pid, JsonReader.timestamp(object["startedAt"]))
      else { return nil }
      return Session(
        cli: AgentCli.claude.name, sessionId: sessionId, path: path,
        state: object["status"] as? String == "busy" ? .run : .wait,
        updatedAt: JsonReader.timestamp(object["updatedAt"]) ?? 0, pid: pid,
        title: object["name"] as? String ?? "")
    }
  }

  // MARK: codex

  private func codexFiles() -> [String] {
    let root = paths.codexDir + "/sessions"
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
    return enumerator.compactMap { $0 as? String }
      .filter { $0.hasSuffix(".jsonl") }
      .map { "\(root)/\($0)" }
  }

  private func codexRecords(includeTitles: Bool) -> [Session] {
    let files = newestFiles(codexFiles())
    guard !files.isEmpty else { return [] }
    let titles = includeTitles ? codexTitles() : [:]
    let openIds = CodexWriterLock.heldSessionIds(codexDir: paths.codexDir)
    return ParallelReader.compactMap(files) { file, modifiedAt in
      guard let meta = codexMeta(file) else { return nil }
      return Session(
        cli: AgentCli.codex.name, sessionId: meta.id, path: meta.path, state: .end,
        updatedAt: modifiedAt, title: titles[meta.id] ?? "",
        isOpenElsewhere: openIds.contains(meta.id))
    }
  }

  /// 1行目の session_meta を読む．サブエージェントと非対話実行は対象外とする．
  private func codexMeta(_ file: String) -> (id: String, path: String)? {
    let firstLine = FileProbe.firstLine(of: file, limitBytes: Self.headLimitBytes) { $0 }
    guard let firstLine, let object = JsonReader.object(from: firstLine),
      let payload = object["payload"] as? [String: Any],
      let id = payload["id"] as? String, SafeIdentifier.isValid(id),
      let path = payload["cwd"] as? String
    else { return nil }
    if payload["source"] is [String: Any] { return nil }
    if let source = payload["source"] as? String, Self.automatedCodexSources.contains(source) {
      return nil
    }
    return (id, path)
  }

  private func codexTitles() -> [String: String] {
    let index = paths.codexDir + "/session_index.jsonl"
    var titles: [String: String] = [:]
    for line in FileProbe.tailLines(of: index, limitBytes: Self.historyTailBytes) {
      guard let object = JsonReader.object(from: line), let id = object["id"] as? String,
        titles[id] == nil
      else { continue }
      titles[id] = object["thread_name"] as? String
    }
    return titles
  }

  // MARK: agy

  /// 会話本体は SQLite のため開かず，入力履歴の JSONL から一覧を作る．
  private func agyRecords() -> [Session] {
    let history = paths.agyDir + "/history.jsonl"
    let lines = FileProbe.tailLines(of: history, limitBytes: Self.historyTailBytes)
    var sessions: [String: Session] = [:]
    // 新しい順に届くため，会話ごとに最初の1件を採用し，題名だけを古い行から補う．
    for entry in ParallelReader.compactMap(lines, agyHistoryEntry) {
      guard let id = entry.sessionId else { continue }
      if sessions[id] == nil {
        sessions[id] = entry
      } else if sessions[id]?.title.isEmpty == true {
        sessions[id]?.title = entry.title
      }
    }
    return sessions.values.filter { hasAgyConversation($0.sessionId ?? "") }
  }

  private func agyHistoryEntry(_ line: Data) -> Session? {
    guard let object = JsonReader.object(from: line),
      let updatedAt = JsonReader.timestamp(object["timestamp"]),
      let id = object["conversationId"] as? String, SafeIdentifier.isValid(id),
      let path = object["workspace"] as? String
    else { return nil }
    let display = object["display"] as? String ?? ""
    return Session(
      cli: AgentCli.agy.name, sessionId: id, path: path, state: .end, updatedAt: updatedAt,
      title: display.hasPrefix("/") ? "" : display)
  }

  private func hasAgyConversation(_ sessionId: String) -> Bool {
    let base = "\(paths.agyDir)/conversations/\(sessionId)"
    return ["db", "pb"].contains { FileManager.default.fileExists(atPath: "\(base).\($0)") }
  }

  // MARK: devflow/sessions

  /// 共通契約の一覧を読む．書き手が複数あるため，項目名の揺れを許容する．
  private func devflowSessions() -> [Session] {
    FileProbe.names(in: paths.sessionsDir).filter { $0.hasSuffix(".json") }.compactMap { name in
      let file = "\(paths.sessionsDir)/\(name)"
      let key = (name as NSString).deletingPathExtension
      guard SafeIdentifier.isValid(key), let object = JsonReader.object(atPath: file),
        let path = (object["cwd"] ?? object["path"]) as? String
      else { return nil }
      let pid = JsonReader.processId(object["pid"])
      let sessionId = object["sessionId"] as? String
      return Session(
        cli: (object["cli"] ?? object["agent"]) as? String ?? "",
        sessionId: sessionId.flatMap { SafeIdentifier.isValid($0) ? $0 : nil },
        path: path,
        state: devflowState(object, pid: pid),
        updatedAt: JsonReader.timestamp(object["updatedAt"]) ?? FileProbe.modifiedAt(file) ?? 0,
        pid: pid, focusKey: key, tab: (object["tab"] ?? object["tty"]) as? String,
        title: object["title"] as? String ?? "")
    }
  }

  /// run / wait と書かれていても，プロセスが生きていなければ終了扱いにする．
  private func devflowState(_ object: [String: Any], pid: pid_t?) -> SessionState {
    guard let text = object["state"] as? String, let state = SessionState(rawValue: text),
      let pid, probe.isAlive(pid, JsonReader.timestamp(object["startedAt"]))
    else { return .end }
    return state
  }

  // MARK: 統合

  private func newestFiles(_ files: [String]) -> [(path: String, modifiedAt: TimeInterval)] {
    let dated = files.compactMap { file in
      FileProbe.modifiedAt(file).map { (path: file, modifiedAt: $0) }
    }
    return Array(
      dated.sorted { ($0.modifiedAt, $1.path) > ($1.modifiedAt, $0.path) }
        .prefix(Self.maxFilesPerCli))
  }

  /// 同じ CLI・同じ ID の記録を1件へまとめる．ID が無い記録はそのまま残す．
  static func merge(_ sessions: [Session]) -> [Session] {
    var result: [Session] = []
    var indexes: [String: Int] = [:]
    for session in sessions {
      guard let sessionId = session.sessionId else {
        result.append(session)
        continue
      }
      let identity = "\(session.cli)/\(sessionId)"
      if let index = indexes[identity] {
        result[index] = combine(result[index], session)
      } else {
        indexes[identity] = result.count
        result.append(session)
      }
    }
    return result
  }

  /// 稼働状態は生きている側を，表示項目は埋まっている側を優先する．
  private static func combine(_ base: Session, _ other: Session) -> Session {
    var merged = base
    if other.state.isLive && !base.state.isLive {
      merged.state = other.state
      merged.pid = other.pid
      // 移動した後に復帰したセッションでは，記録に残る開始場所がもう存在しない．
      if !FileProbe.isDirectory(base.path) { merged.path = other.path }
    }
    merged.updatedAt = max(base.updatedAt, other.updatedAt)
    merged.focusKey = base.focusKey ?? other.focusKey
    merged.tab = base.tab ?? other.tab
    merged.title = base.title.isEmpty ? other.title : base.title
    merged.isOpenElsewhere = base.isOpenElsewhere || other.isOpenElsewhere
    return merged
  }
}

// MARK: - codex 自身のロック

/// codex は，開いているセッションのロックを <codexDir>/thread-writer-locks に持ち続ける．
/// これを調べると，rs を通さずに起動されたものも分かる．
enum CodexWriterLock {
  private static let suffix = ".lock"

  static func path(codexDir: String, sessionId: String) -> String {
    "\(codexDir)/thread-writer-locks/\(sessionId)\(suffix)"
  }

  static func heldSessionIds(codexDir: String) -> Set<String> {
    let ids = FileProbe.names(in: "\(codexDir)/thread-writer-locks")
      .filter { $0.hasSuffix(suffix) }
      .map { String($0.dropLast(suffix.count)) }
      .filter(SafeIdentifier.isValid)
    return Set(ids.filter { isHeld(path(codexDir: codexDir, sessionId: $0)) })
  }

  /// 終了後に残ったファイルと区別するため，実際にロックされているかを確かめる．
  /// 共有ロックを試すだけで，取得できた場合はすぐに手放す．
  static func isHeld(_ path: String) -> Bool {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
  }

  /// ロックファイルを開いているプロセス．全プロセスを調べて遅いため，一覧の表示では使わない．
  static func holder(of path: String) -> pid_t? {
    let capacity = 16
    var pids = [pid_t](repeating: 0, count: capacity)
    let bytes = proc_listpidspath(
      UInt32(PROC_ALL_PIDS), 0, path, 0, &pids, Int32(capacity * MemoryLayout<pid_t>.size))
    return bytes > 0 ? pids.first { $0 > 0 } : nil
  }
}
