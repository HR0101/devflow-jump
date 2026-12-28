import Darwin
import Foundation

@main
struct DevflowJump {
  static func main() {
    let router = CommandRouter(environment: ProcessInfo.processInfo.environment)
    do {
      try router.run(Array(CommandLine.arguments.dropFirst()))
    } catch let error as DevflowError {
      Output.error(error.message)
      exit(error.exitCode)
    } catch {
      Output.error(error.localizedDescription)
      exit(ExitCode.failure)
    }
  }
}

// MARK: - 出力

enum Output {
  /// 標準出力はシェル関数が命令として読むため，確定した結果以外を書かない．
  static func result(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
  }

  /// 記録から読んだ題名やパスを含むため，端末を操作する制御文字を取り除く．
  static func error(_ text: String) {
    guard !text.isEmpty else { return }
    let line = "devflow-jump: \(DisplayText.sanitize(text))\n"
    FileHandle.standardError.write(Data(line.utf8))
  }
}

// MARK: - 引数の解釈

enum Subcommand: Equatable {
  case jump(query: String)
  case resume(query: String)
  case recent
  case launch(cli: String, sessionId: String)
  case help

  static func parse(_ arguments: [String]) throws -> Subcommand {
    guard let name = arguments.first else { return .help }
    let rest = Array(arguments.dropFirst())
    if rest.contains(where: isHelpFlag) || isHelpFlag(name) || name == "help" { return .help }
    switch name {
    case "j": return .jump(query: rest.joined(separator: " "))
    case "rs": return .resume(query: rest.joined(separator: " "))
    case "recent" where rest == ["--json"]: return .recent
    case "recent": throw usageError("recent には --json を指定してください．")
    case "launch" where rest.count == 2: return .launch(cli: rest[0], sessionId: rest[1])
    case "launch": throw usageError("launch には CLI 名とセッション ID を指定してください．")
    default: throw usageError("不明なサブコマンドです：\(name)")
    }
  }

  private static func isHelpFlag(_ argument: String) -> Bool {
    ["--help", "-h"].contains(argument)
  }

  private static func usageError(_ message: String) -> DevflowError {
    DevflowError("\(message)（使い方：devflow-jump --help）", exitCode: ExitCode.usage)
  }
}

// MARK: - サブコマンドの実行

struct CommandRouter {
  static let maxRecentCount = 5

  let paths: DevflowPaths
  let collector: SessionCollector

  init(environment: [String: String]) {
    paths = DevflowPaths(environment: environment)
    collector = SessionCollector(paths: paths)
  }

  func run(_ arguments: [String]) throws {
    switch try Subcommand.parse(arguments) {
    case .jump(let query): try jump(query: query)
    case .resume(let query): try resume(query: query)
    case .recent: try recent()
    case .launch(let cli, let sessionId): try launch(cli: cli, sessionId: sessionId)
    // シェル関数が命令と誤解しないよう，使い方は標準エラーへ出す．
    case .help: FileHandle.standardError.write(Data(Self.usage.utf8))
    }
  }

  private func makeRanker() -> Ranker {
    Ranker(
      home: paths.home, now: Date().timeIntervalSince1970,
      currentDirectory: FileManager.default.currentDirectoryPath)
  }

  // MARK: j

  private func jump(query: String) throws {
    let scanner = ProjectScanner(roots: paths.projectRoots)
    let (projects, records) = ParallelReader.both(
      { scanner.scan() }, { collector.records(includeTitles: false) })
    let sessions = MovedProjects(projects: projects, home: paths.home).relocate(records).sessions
    let candidates = makeRanker().jumpCandidates(
      sessions: sessions,
      worktrees: loadWorktrees().filter { FileProbe.isDirectory($0.path) },
      projects: projects + sessions.map(visitedProject))
    let roots = paths.projectRoots.joined(separator: "，")
    let command = try choose(
      from: candidates, query: query, label: "j",
      hint: "セッションの場所と，次の場所にあるプロジェクトを探しました：\(roots)")
    Output.result(command.line)
  }

  /// 24 時間より前のセッションの場所も，移動先としては使えるようにする．
  private func visitedProject(_ session: Session) -> ProjectRecord {
    ProjectRecord(path: session.path, branch: "", modifiedAt: session.updatedAt)
  }

  /// 壊れた worktrees.json では止まらず，警告して残りの情報だけで続ける．
  private func loadWorktrees() -> [WorktreeRecord] {
    do {
      return try WorktreeStore.load(atPath: paths.worktreesFile) ?? []
    } catch {
      Output.error("\(error)")
      return []
    }
  }

  // MARK: rs

  /// 検索語の「.」は，今いる場所とその下で始めたセッションだけに絞る指定とみなす．
  private static let hereWord = "."

  private func resume(query: String) throws {
    let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    let isHereOnly = words.contains(Self.hereWord)
    let found = resumableSessions()
    let sessions = isHereOnly ? found.sessions.filter(isUnderCurrentDirectory) : found.sessions
    let command = try choose(
      from: makeRanker().resumeCandidates(sessions: sessions),
      query: words.filter { $0 != Self.hereWord }.joined(separator: " "), label: "rs",
      hint: found.lostCount == 0
        ? "" : "場所が無くなり，今の場所も分からないセッションが \(found.lostCount) 件あります．",
      isNarrowed: isHereOnly)
    switch command {
    case .focus(let key, _): announceLiveSession(key: key, sessions: sessions)
    case .execute(let cli, let sessionId, _):
      announceRelocation(sessions.first { $0.cli == cli && $0.sessionId == sessionId })
    case .changeDirectory: break
    }
    Output.result(command.line)
  }

  /// 検索語で1件に決まると一覧を見る機会が無いため，推定した場所で復帰することを伝える．
  private func announceRelocation(_ session: Session?) {
    guard let session, let formerPath = session.formerPath else { return }
    let ranker = makeRanker()
    Output.error(
      "\(ranker.shorten(formerPath)) が見つからないため，同じ名前の "
        + "\(ranker.shorten(session.path)) で復帰します．")
  }

  /// 移動したプロジェクトの今の場所を調べながら，セッションを集める．
  private func resumableSessions() -> MovedProjects.Result {
    let scanner = ProjectScanner(roots: paths.projectRoots)
    let (projects, sessions) = ParallelReader.both({ scanner.scan() }, { collector.records() })
    return MovedProjects(projects: projects, home: paths.home).relocate(sessions)
  }

  private func isUnderCurrentDirectory(_ session: Session) -> Bool {
    let directory = FileManager.default.currentDirectoryPath
    return session.path == directory || session.path.hasPrefix(directory + "/")
  }

  /// 稼働中のセッションは復帰できないため，どこで動いているかを伝える．
  private func announceLiveSession(key: String, sessions: [Session]) {
    let live = sessions.first { $0.state.isLive && ($0.focusKey ?? $0.sessionId) == key }
    guard let live else { return }
    let pid = live.pid.map(String.init) ?? "不明"
    let tab = live.tab ?? (live.title.isEmpty ? "不明" : live.title)
    Output.error("このセッションは起動中です（PID：\(pid)，タブ：\(tab)）．復帰せず，既存のタブで続けてください．")
  }

  // MARK: 候補の確定

  private func choose(
    from candidates: [Candidate], query: String, label: String, hint: String,
    isNarrowed: Bool = false
  ) throws -> JumpCommand {
    let matches = Ranker.filter(candidates, query: query)
    guard !matches.isEmpty else { throw DevflowError("一致する候補がありません．\(hint)") }
    let hasQuery = !query.trimmingCharacters(in: .whitespaces).isEmpty
    if hasQuery || isNarrowed, matches.count == 1 { return matches[0].command }
    guard let selected = try InlineTUI(label: label).pick(from: candidates, query: query) else {
      throw DevflowError("", exitCode: ExitCode.cancelled)
    }
    return selected.command
  }

  // MARK: recent

  private func recent() throws {
    let ranker = makeRanker()
    let sessions = ranker.recentSessions(resumableSessions().sessions, limit: Self.maxRecentCount)
    let report = RecentReport(updatedAt: Int(ranker.now), items: sessions.map(RecentItem.init))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    Output.result(String(decoding: try encoder.encode(report), as: UTF8.self))
  }

  // MARK: launch

  /// 確認を終えたら，自分自身を CLI に置き換える．成功した場合は戻らない．
  private func launch(cli: String, sessionId: String) throws {
    let sessionGuard = SessionGuard(
      collector: collector, confirmOpenSession: OpenSessionPrompt.ask,
      confirmLargeSession: LargeSessionPrompt.ask)
    let plan = try sessionGuard.prepare(cliName: cli, sessionId: sessionId)
    plan.notices.forEach(Output.error)
    plan.environment.forEach { setenv($0.key, $0.value, 1) }
    try withExtendedLifetime(plan.lock) { try replaceProcess(with: plan.arguments) }
  }

  private func replaceProcess(with arguments: [String]) throws {
    var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    execvp(pointers[0], pointers)
    let reason = String(cString: strerror(errno))
    throw DevflowError(
      "\(arguments[0]) を起動できません：\(reason)", exitCode: ExitCode.commandNotFound)
  }

  private static let usage = """
    使い方：
      devflow-jump j [検索語]              移動先を選び，CD または FOCUS 命令を出力する
      devflow-jump rs [検索語]             復帰するセッションを選び，EXEC 命令を出力する
                                           （「.」を付けると，今いる場所のものに絞る）
      devflow-jump recent --json           最近のセッションを JSON で出力する
      devflow-jump launch <cli> <ID>       安全確認をしてから CLI を起動する（rs が内部で使う）

    j と rs は shell/devflow-jump.zsh を .zshrc から読み込んで使ってください．

    """
}

// MARK: - recent の出力形式

struct RecentReport: Encodable {
  private static let currentSchemaVersion = 1

  let schemaVersion = RecentReport.currentSchemaVersion
  let updatedAt: Int
  let items: [RecentItem]
}

struct RecentItem: Encodable {
  let cli: String
  let sessionId: String
  let path: String
  /// プロジェクトが移動していた場合の，元の場所．移動していなければ出力しない．
  let formerPath: String?
  let title: String
  let state: String
  let updatedAt: Int
  /// 稼働中なら focus，終了済みなら resume．
  let action: String
  let focusKey: String?
  /// 稼働中なら既存タブへの移動，終了済みなら rs と同じ安全確認を通る復帰コマンド．
  let command: String

  init(session: Session) {
    let id = session.sessionId ?? ""
    cli = session.cli
    sessionId = id
    path = session.path
    formerPath = session.formerPath
    title = DisplayText.sanitize(session.title)
    state = session.state.rawValue
    updatedAt = Int(session.updatedAt)
    if session.state.isLive {
      let key = session.focusKey ?? id
      action = "focus"
      focusKey = key
      command = "pane-ctl focus \(key)"
    } else {
      action = "resume"
      focusKey = nil
      command = "cd \(Self.shellQuote(session.path)) && devflow-jump launch \(session.cli) \(id)"
    }
  }

  private static func shellQuote(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
