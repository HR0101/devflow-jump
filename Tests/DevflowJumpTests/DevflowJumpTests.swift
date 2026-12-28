import Darwin
import Foundation
import Testing

@testable import DevflowJump

// MARK: - テスト用の一時環境

private final class BundleMarker {}

/// 実環境の記録に触れないよう，参照先をすべて一時ディレクトリへ向ける．
private final class Fixture {
  let root: String
  let environment: [String: String]
  let paths: DevflowPaths

  init() throws {
    // CLI が見る現在のディレクトリと一致するよう，リンクを解決した場所を使う．
    let base = try #require(canonicalPath(FileManager.default.temporaryDirectory.path))
    root = "\(base)/devflow-jump-\(UUID().uuidString)"
    environment = [
      "HOME": "\(root)/home",
      "DEVFLOW_STATE_DIR": "\(root)/state",
      "DEVFLOW_CLAUDE_DIR": "\(root)/claude",
      "DEVFLOW_CODEX_DIR": "\(root)/codex",
      "DEVFLOW_AGY_DIR": "\(root)/agy",
      "PATH": "\(root)/bin:\(Fixture.productsDir):/usr/bin:/bin",
    ]
    paths = DevflowPaths(environment: environment)
    for name in ["home", "state/sessions", "claude/projects/p", "claude/sessions", "bin"] {
      try makeDirectory(name)
    }
  }

  deinit { try? FileManager.default.removeItem(atPath: root) }

  static var productsDir: String {
    Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().path
  }

  static var shellFile: String {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("shell/devflow-jump.zsh").path
  }

  @discardableResult
  func makeDirectory(_ name: String) throws -> String {
    let path = "\(root)/\(name)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  @discardableResult
  func write(_ name: String, _ text: String) throws -> String {
    let path = "\(root)/\(name)"
    try makeDirectory((name as NSString).deletingLastPathComponent)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    return path
  }

  func writeJson(_ name: String, _ object: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    try write(name, String(decoding: data, as: UTF8.self))
  }

  /// claude と同じ規則のフォルダに記録を作り，JSONL のパスを返す．
  @discardableResult
  func writeClaudeSession(id: String, cwd: String, tail: String = "") throws -> String {
    let folder = ClaudeProjectFolder.name(for: cwd)
    let head = #"{"type":"user","cwd":"\#(cwd)","entrypoint":"cli","sessionId":"\#(id)"}"# + "\n"
    return try write("claude/projects/\(folder)/\(id).jsonl", head + tail)
  }

  func writeAgySession(id: String, cwd: String) throws {
    try write("agy/conversations/\(id).db", "")
    try write(
      "agy/history.jsonl",
      #"{"display":"質問","timestamp":1798000000000,"workspace":"\#(cwd)","conversationId":"\#(id)"}"#)
  }

  /// codex の記録を作り，JSONL のパスを返す．
  @discardableResult
  func writeCodexSession(id: String, cwd: String, tail: String = "") throws -> String {
    let meta = #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)","source":"cli"}}"#
    return try write("codex/sessions/2026/12/28/rollout-\(id).jsonl", meta + "\n" + tail)
  }

  /// 起動を記録して待ち続ける，claude の代役を置く．
  func installStubClaude(sleepSeconds: Int) throws {
    let script = """
      #!/bin/sh
      echo "$$ $PWD $*" >> "\(root)/launched.txt"
      exec sleep \(sleepSeconds)
      """
    let path = try write("bin/claude", script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  var launched: [String] {
    let text = (try? String(contentsOfFile: "\(root)/launched.txt", encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }

  func start(_ executable: String, _ arguments: [String]) throws -> RunningProcess {
    try RunningProcess(executable: executable, arguments: arguments, environment: environment)
  }

  func startTool(_ arguments: [String]) throws -> RunningProcess {
    try start("\(Self.productsDir)/devflow-jump", arguments)
  }

  func makeCollector(probe: ProcessProbe = .system) -> SessionCollector {
    SessionCollector(paths: paths, probe: probe)
  }
}

private final class RunningProcess {
  private let process = Process()
  private let output = Pipe()
  private let errors = Pipe()

  init(executable: String, arguments: [String], environment: [String: String]) throws {
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors
    try process.run()
  }

  var pid: pid_t { process.processIdentifier }
  var isRunning: Bool { process.isRunning }

  func finish() -> (status: Int32, output: String, errors: String) {
    let outputData = output.fileHandleForReading.readDataToEndOfFile()
    let errorData = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (
      process.terminationStatus, String(decoding: outputData, as: UTF8.self),
      String(decoding: errorData, as: UTF8.self)
    )
  }

  func stop() {
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
  }
}

/// 条件が成り立つまで短い間隔で確かめる．
private func waitUntil(_ condition: () -> Bool) -> Bool {
  let maxAttempts = 200
  let intervalMicroseconds: useconds_t = 50_000
  for _ in 0..<maxAttempts {
    if condition() { return true }
    usleep(intervalMicroseconds)
  }
  return condition()
}

/// 一時ディレクトリの /var は /private/var へのリンクなので，走査の結果と比べる前に解決する．
private func canonicalPath(_ path: String) -> String? {
  guard let resolved = realpath(path, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}

private let nowForTest: TimeInterval = 1_800_000_000
private let oneHour: TimeInterval = 3600

private func makeSession(
  _ path: String, state: SessionState = .end, age: TimeInterval = 0, id: String = "s",
  cli: String = "claude"
) -> Session {
  Session(
    cli: cli, sessionId: id, path: path, state: state, updatedAt: nowForTest - age,
    focusKey: state.isLive ? "key-\(id)" : nil, title: "")
}

private func makeCandidates(_ count: Int) -> [Candidate] {
  (1...count).map {
    Candidate(
      command: .changeDirectory(path: "/w/item\($0)"), badge: "-", displayPath: "/w/item\($0)",
      detail: "", searchText: "/w/item\($0)")
  }
}

// MARK: - 検証1：優先順位と絞り込み

@Suite("検証1：優先順位と絞り込み")
struct RankingTests {
  private let ranker = Ranker(home: "/home/me", now: nowForTest)

  @Test("4階層が決められた順に並び，同じパスは上位の階層だけが残る")
  func tiersAreStrictlyOrdered() {
    let sessions = [
      makeSession("/w/old", age: 30 * oneHour, id: "a"),
      makeSession("/w/recent2", age: 5 * oneHour, id: "b"),
      makeSession("/w/recent1", age: 1 * oneHour, id: "c"),
      makeSession("/w/live", state: .wait, age: 40 * oneHour, id: "d"),
    ]
    let worktrees = [
      WorktreeRecord(path: "/w/clean9", branch: "", isDirty: false, idleDays: 9),
      WorktreeRecord(path: "/w/clean1", branch: "", isDirty: false, idleDays: 1),
      WorktreeRecord(path: "/w/dirty", branch: "", isDirty: true, idleDays: 20),
      WorktreeRecord(path: "/w/live", branch: "", isDirty: true, idleDays: 0),
    ]
    let expected = [
      "FOCUS key-d /w/live", "CD /w/recent1", "CD /w/recent2", "CD /w/dirty", "CD /w/clean1",
      "CD /w/clean9",
    ]
    let forward = ranker.jumpCandidates(sessions: sessions, worktrees: worktrees)
    let reversed = ranker.jumpCandidates(
      sessions: sessions.reversed(), worktrees: worktrees.reversed())
    #expect(forward.map(\.command.line) == expected)
    #expect(reversed.map(\.command.line) == expected)
  }

  @Test("設計書の4階層に無いプロジェクトは最後に，新しい順で並ぶ")
  func projectsFollowWorktrees() {
    let projects = [
      ProjectRecord(path: "/w/old", branch: "", modifiedAt: nowForTest - 9 * oneHour),
      ProjectRecord(path: "/w/new", branch: "main", modifiedAt: nowForTest),
      ProjectRecord(path: "/w/clean", branch: "main", modifiedAt: nowForTest),
    ]
    let worktrees = [WorktreeRecord(path: "/w/clean", branch: "", isDirty: false, idleDays: 90)]
    let candidates = ranker.jumpCandidates(
      sessions: [], worktrees: worktrees, projects: projects)
    #expect(candidates.map(\.command.line) == ["CD /w/clean", "CD /w/new", "CD /w/old"])
  }

  @Test("名前が検索語と同じものを，検索語を含むだけのものより先に並べる")
  func exactNameComesFirst() {
    let worktrees = ["/w/Eki-web", "/w/eki/sub", "/w/x/EKI", "/w/がく-2", "/w/か\u{3099}く"].map {
      WorktreeRecord(path: $0, branch: "", isDirty: false, idleDays: 0)
    }
    let candidates = ranker.jumpCandidates(sessions: [], worktrees: worktrees)
    #expect(
      Ranker.filter(candidates, query: "eki").map(\.displayPath)
        == ["/w/x/EKI", "/w/Eki-web", "/w/eki/sub"])
    #expect(Ranker.filter(candidates, query: "がく").first?.displayPath == "/w/がく")
  }

  @Test("絞り込みは部分一致で，パス末尾の一致を優先する")
  func tailMatchesComeFirst() {
    let worktrees = [
      WorktreeRecord(path: "/w/app/server", branch: "", isDirty: true, idleDays: 0),
      WorktreeRecord(path: "/w/my-App", branch: "", isDirty: false, idleDays: 3),
      WorktreeRecord(path: "/w/other", branch: "", isDirty: false, idleDays: 3),
    ]
    let candidates = ranker.jumpCandidates(sessions: [], worktrees: worktrees)
    #expect(
      Ranker.filter(candidates, query: "app").map(\.command.line)
        == ["CD /w/my-App", "CD /w/app/server"])
    #expect(Ranker.filter(candidates, query: "app server").count == 1)
  }

  @Test("1行の命令で表せないパスは候補にしない")
  func unsafePathsAreExcluded() {
    let sessions = [makeSession("/w/a\nCD /evil", id: "a"), makeSession("relative", id: "b")]
    #expect(ranker.jumpCandidates(sessions: sessions, worktrees: []).isEmpty)
    #expect(ranker.resumeCandidates(sessions: sessions).isEmpty)
  }

  @Test("rs は復帰できるものを先に，稼働中のものを後に並べる")
  func resumeOrder() {
    let sessions = [
      makeSession("/w/live", state: .run, id: "a"),
      makeSession("/w/old", age: 90 * oneHour, id: "b", cli: "codex"),
      makeSession("/w/new", age: oneHour, id: "c", cli: "agy"),
      makeSession("/w/unknown", id: "d", cli: "gemini"),
    ]
    #expect(
      ranker.resumeCandidates(sessions: sessions).map(\.command.line) == [
        "EXEC agy c /w/new", "EXEC codex b /w/old", "FOCUS key-a /w/live",
      ])
  }

  @Test("同じ場所では，移動先のタブが分かるものを，使用中と分かるだけのものより優先する")
  func liveSessionPrecedesOpenOnly() {
    var open = makeSession("/w/app", id: "x", cli: "codex")
    open.isOpenElsewhere = true
    let live = makeSession("/w/app", state: .wait, age: 9 * oneHour, id: "c")
    let candidates = ranker.jumpCandidates(sessions: [open, live], worktrees: [])
    #expect(candidates.map(\.command.line) == ["FOCUS key-c /w/app"])
    let recent = makeSession("/w/recent", id: "r")
    let mixed = ranker.jumpCandidates(sessions: [recent, open], worktrees: [])
    #expect(mixed.map(\.badge) == ["codex:open", "claude"])
  }

  @Test("今いる場所への移動は最後へ回し，そこで動く AI への移動は残す")
  func currentDirectoryComesLast() {
    var ranker = ranker
    ranker.currentDirectory = "/w/here"
    let worktrees = [WorktreeRecord(path: "/w/other", branch: "", isDirty: false, idleDays: 9)]
    let ended = ranker.jumpCandidates(sessions: [makeSession("/w/here")], worktrees: worktrees)
    #expect(ended.map(\.command.line) == ["CD /w/other", "CD /w/here"])
    let live = ranker.jumpCandidates(
      sessions: [makeSession("/w/here", state: .wait)], worktrees: worktrees)
    #expect(live.map(\.command.line) == ["FOCUS key-s /w/here", "CD /w/other"])
  }

  @Test("一意に決まる検索語では，端末を開かずに CD と FOCUS を返す")
  func uniqueQueryPrintsCommandImmediately() throws {
    let fixture = try Fixture()
    let live = try makeWorkspaces(in: fixture)
    let focus = try fixture.startTool(["j", "alpha"]).finish()
    #expect(focus.output == "FOCUS pane-1 \(live)\n")
    #expect(focus.status == ExitCode.success)
    let change = try fixture.startTool(["j", "beta"]).finish()
    #expect(change.output == "CD \(fixture.root)/work/beta 日本語\n")
    let missing = try fixture.startTool(["j", "nothing"]).finish()
    #expect(missing.output.isEmpty)
    #expect(missing.status == ExitCode.failure)
  }

  @Test("シェル関数が，空白を含むパスへ移動し，pane-ctl が無ければ FOCUS でも移動する")
  func shellFunctionChangesDirectory() throws {
    let fixture = try Fixture()
    let live = try makeWorkspaces(in: fixture)
    let script = #"source "$1"; j beta && print -r -- "$PWD"; j alpha && print -r -- "$PWD""#
    let result = try fixture.start("/bin/zsh", ["-f", "-c", script, "zsh", Fixture.shellFile])
      .finish()
    #expect(result.output == "\(fixture.root)/work/beta 日本語\n\(live)\n")
  }

  /// 稼働中の alpha と，worktree の alpha・beta を用意する．
  private func makeWorkspaces(in fixture: Fixture) throws -> String {
    let live = try fixture.makeDirectory("work/alpha")
    let clean = try fixture.makeDirectory("work/beta 日本語")
    try fixture.writeJson(
      "state/sessions/pane-1.json",
      ["cli": "claude", "cwd": live, "state": "run", "pid": getpid(), "updatedAt": 1])
    try fixture.writeJson(
      "state/worktrees.json",
      [
        "schemaVersion": 1,
        "worktrees": [
          ["path": live, "branch": "main", "dirty": true, "idleDays": 0],
          ["path": clean, "branch": "main", "dirty": false, "idleDays": 2],
        ],
      ])
    return live
  }
}

// MARK: - プロジェクトの走査

@Suite("プロジェクトの走査")
struct ProjectScannerTests {
  @Test("直下は Git 管理外でも拾い，深い場所では作業ツリーだけを拾う")
  func findsProjects() throws {
    let fixture = try Fixture()
    for name in [
      "home/Projects/plain", "home/Projects/repo/.git", "home/Projects/repo/inner/.git",
      "home/Projects/group/nested/.git", "home/Projects/group/notes",
      "home/Projects/group/node_modules/package/.git", "home/Projects/.hidden/.git",
    ] { try fixture.makeDirectory(name) }
    try fixture.write("home/Projects/repo/.git/HEAD", "ref: refs/heads/feat/a\n")
    try fixture.write("meta/HEAD", "ref: refs/heads/linked\n")
    try fixture.write("home/Projects/linked/.git", "gitdir: ../../../meta\n")
    try FileManager.default.createSymbolicLink(
      atPath: "\(fixture.root)/home/Projects/alias", withDestinationPath: fixture.root)

    let found = ProjectScanner(roots: fixture.paths.projectRoots).scan()
    let root = try #require(canonicalPath("\(fixture.root)/home/Projects"))
    let summary = Set(found.map { "\($0.path.dropFirst(root.count)) \($0.branch)" })
    #expect(summary == ["/plain ", "/repo feat/a", "/group ", "/group/nested ", "/linked linked"])
    #expect(found.count == summary.count)
    #expect(ProjectScanner(roots: ["\(fixture.root)/none"]).scan().isEmpty)
  }

  @Test("置き場所の外にある worktree も，本体の記録から見つける")
  func findsLinkedWorktreesOutsideRoots() throws {
    let fixture = try Fixture()
    let entries = "home/Projects/repo/.git/worktrees"
    let inside = try fixture.makeDirectory("home/Projects/repo-fix")
    let outside = try fixture.makeDirectory("elsewhere/repo")
    let relative = try fixture.makeDirectory("elsewhere/relative")
    for (name, path) in [("fix", inside), ("out", outside), ("rel", relative)] {
      try fixture.write("\(entries)/\(name)/HEAD", "ref: refs/heads/\(name)\n")
      try fixture.write("\(entries)/\(name)/gitdir", "\(path)/.git\n")
      try "gitdir: \(fixture.root)/\(entries)/\(name)\n"
        .write(toFile: "\(path)/.git", atomically: true, encoding: .utf8)
    }
    try fixture.write("\(entries)/rel/gitdir", "../../../../../../elsewhere/relative/.git\n")
    try fixture.write("\(entries)/gone/gitdir", "\(fixture.root)/none/.git\n")

    let found = ProjectScanner(roots: fixture.paths.projectRoots).scan()
    let linked = found.filter(\.isLinkedWorktree).map { "\($0.path) \($0.branch)" }
    #expect(linked.sorted() == ["\(outside) out", "\(inside) fix", "\(relative) rel"].sorted())
    #expect(found.filter { !$0.isLinkedWorktree }.map(\.path) == ["\(fixture.root)/home/Projects/repo"])
  }

  @Test("移動したプロジェクトは，名前が1つに決まり，下の階層まで実在するときだけ対応付ける")
  func relocatesByUniqueName() throws {
    let fixture = try Fixture()
    let home = "\(fixture.root)/home"
    for name in ["app/docs", "x/twin", "y/twin", "Xcode/Xcode/Xcode", "group/other"] {
      try fixture.makeDirectory("home/Projects/\(name)")
    }
    let worktree = try fixture.makeDirectory("home/Projects/copies/app")
    let projects = ["app", "x/twin", "y/twin", "Xcode/Xcode", "group"].map {
      ProjectRecord(path: "\(home)/Projects/\($0)", branch: "", modifiedAt: 0)
    } + [ProjectRecord(path: worktree, branch: "", modifiedAt: 0, isLinkedWorktree: true)]
    let moved = MovedProjects(projects: projects, home: home)
    let expected: [String: String?] = [
      "old/app": "app", "old/app/docs": "app/docs", "app/removed": nil, "twin": nil,
      "old/Xcode": "Xcode", "old/Xcode/Xcode": "Xcode/Xcode",
      "old/Xcode/Xcode/Xcode": "Xcode/Xcode/Xcode", "group/renamed": nil, "unknown": nil,
    ]
    for (lost, current) in expected {
      #expect(
        moved.currentPath(of: "\(home)/\(lost)") == current.map { "\(home)/Projects/\($0)" },
        "\(lost)")
    }
    #expect(moved.currentPath(of: "/other/app") == nil)

    let result = moved.relocate(
      ["old/app", "twin", "Projects/app"].map { makeSession("\(home)/\($0)", id: "s") })
    #expect(result.sessions.map(\.path) == Array(repeating: "\(home)/Projects/app", count: 2))
    #expect(result.sessions.map(\.formerPath) == ["\(home)/old/app", nil])
    #expect(result.lostCount == 1)
  }

  @Test("worktrees.json が無くても，プロジェクト名だけで移動先が決まる")
  func jumpsWithoutWorktreesFile() throws {
    let fixture = try Fixture()
    let path = try fixture.makeDirectory("home/Projects/solo")
    try fixture.makeDirectory("home/Projects/other")
    let result = try fixture.startTool(["j", "solo"]).finish()
    #expect(result.output == "CD \(try #require(canonicalPath(path)))\n")
    #expect(result.errors.isEmpty)
  }
}

// MARK: - 検証2：JSONL 末尾の修復

@Suite("検証2：JSONL 末尾の修復")
struct RepairTests {
  private static let brokenTail = #"{"type":"assistant","message":{"content":"途中"#

  private func makeGuard(
    _ fixture: Fixture, choice: LargeSessionChoice? = nil
  ) -> SessionGuard {
    let unexpected = DevflowError("確認は呼ばれないはずです．")
    return SessionGuard(
      collector: fixture.makeCollector(), confirmOpenSession: { _ in throw unexpected },
      confirmLargeSession: { _ in
        guard let choice else { throw unexpected }
        return choice
      })
  }

  private func backups(of path: String) -> [String] {
    let directory = (path as NSString).deletingLastPathComponent
    return FileProbe.names(in: directory).filter { $0.contains(".jsonl.bak.") }
      .map { "\(directory)/\($0)" }
  }

  @Test("壊れた末尾を退避してから切り詰め，復帰コマンドを返す")
  func brokenTailIsRepaired() throws {
    let fixture = try Fixture()
    let good = #"{"type":"assistant","n":1}"# + "\n"
    let path = try fixture.writeClaudeSession(
      id: "s1", cwd: fixture.root, tail: good + Self.brokenTail)
    let original = try Data(contentsOf: URL(fileURLWithPath: path))

    let plan = try makeGuard(fixture).prepare(
      cliName: "claude", sessionId: "s1", directory: fixture.root)

    #expect(plan.arguments == ["claude", "--resume", "s1"])
    #expect(plan.notices.count == 1)
    let repaired = try Data(contentsOf: URL(fileURLWithPath: path))
    #expect(repaired == original.dropLast(Self.brokenTail.utf8.count))
    let backup = try #require(backups(of: path).first)
    #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == original)
    #expect(backup.range(of: #"\.jsonl\.bak\.\d{14}$"#, options: .regularExpression) != nil)
  }

  /// 改行なし，空行つき，対にならないサロゲート，64KB 超の行はいずれも正常である．
  private static let healthyTails: [String] = [
    "{\"a\":1}\n",
    "{\"a\":1}",
    "{\"a\":1}\n\n",
    "{\"text\":\"\\ud83d\"}\n",
    "{\"text\":\"\(String(repeating: "x", count: 200_000))\"}\n",
  ]

  @Test("正常な末尾は変更しない", arguments: healthyTails)
  func healthyTailIsUntouched(tail: String) throws {
    let fixture = try Fixture()
    let path = try fixture.writeClaudeSession(id: "s1", cwd: fixture.root, tail: tail)
    let original = try Data(contentsOf: URL(fileURLWithPath: path))
    #expect(try JsonlRepair.repairIfNeeded(path: path) == .healthy)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    #expect(backups(of: path).isEmpty)
  }

  @Test("64KB を超える壊れた行も，行頭から正しく切り詰める")
  func longBrokenLineIsRepaired() throws {
    let fixture = try Fixture()
    let tail = #"{"text":""# + String(repeating: "x", count: 200_000)
    let path = try fixture.writeClaudeSession(id: "s1", cwd: fixture.root, tail: tail)
    guard case .repaired(_, let removed) = try JsonlRepair.repairIfNeeded(path: path) else {
      Issue.record("修復されませんでした．")
      return
    }
    #expect(removed == UInt64(tail.utf8.count))
    #expect(try JsonlRepair.repairIfNeeded(path: path) == .healthy)
  }

  @Test(
    "正常な行を残せない場合は，何も変更せずに中止する",
    arguments: ["{\"a\":", "{\"a\":1}\n{\"b\":\n{\"c\":"])
  func hopelessFileIsRefused(content: String) throws {
    let fixture = try Fixture()
    let path = try fixture.write("claude/projects/p/s1.jsonl", content)
    #expect(throws: DevflowError.self) { try JsonlRepair.repairIfNeeded(path: path) }
    #expect(try String(contentsOfFile: path, encoding: .utf8) == content)
    #expect(backups(of: path).isEmpty)
  }

  @Test("30MB を超える記録では確認を挟み，選択に従う")
  func largeSessionAsksFirst() throws {
    let fixture = try Fixture()
    let path = try fixture.writeClaudeSession(id: "s1", cwd: fixture.root)
    let line = Data((#"{"text":""# + String(repeating: "x", count: 1_048_576) + "\"}\n").utf8)
    let handle = try #require(FileHandle(forWritingAtPath: path))
    try handle.seekToEnd()
    for _ in 0..<31 { try handle.write(contentsOf: line) }
    try handle.close()

    #expect(throws: DevflowError.self) {
      try makeGuard(fixture).prepare(cliName: "claude", sessionId: "s1")
    }
    #expect(throws: DevflowError("復帰を中止しました．", exitCode: ExitCode.cancelled)) {
      try makeGuard(fixture, choice: .cancel).prepare(cliName: "claude", sessionId: "s1")
    }
    let new = try makeGuard(fixture, choice: .startNew).prepare(cliName: "claude", sessionId: "s1")
    #expect(new.arguments == ["claude"])
    let resumed = try makeGuard(fixture, choice: .resume)
      .prepare(cliName: "claude", sessionId: "s1", directory: fixture.root)
    #expect(resumed.arguments == ["claude", "--resume", "s1"])
  }

  @Test("最後の圧縮より後の量を測り，本文に現れただけの目印は数えない")
  func measuresSizeSinceCompaction() throws {
    let fixture = try Fixture()
    let marker = try #require(AgentCli.claude.compactionMarker)
    let boundary = #"{"type":"system","subtype":"compact_boundary"}"# + "\n"
    let decoy = #"{"type":"user","result":{"subtype":"compact_boundary"}}"# + "\n"
    // 1MB ごとの読み取りの区切りが目印の途中に来る場合も含めて確かめる．
    for padding in [0, 1_048_576 - 90, 1_048_576 - 60, 3_000_000] {
      let tail = decoy + #"{"text":""# + String(repeating: "x", count: padding) + "\"}\n"
      let path = try fixture.write("log-\(padding).jsonl", boundary + boundary + tail)
      #expect(
        CompactionProbe.bytesSinceLastCompaction(path: path, marker: marker)
          == UInt64((boundary + tail).utf8.count))
    }
    let plain = try fixture.write("plain.jsonl", decoy)
    #expect(CompactionProbe.bytesSinceLastCompaction(path: plain, marker: marker) == nil)
  }

  @Test("同じ ID の記録が2か所にあるときは，起動する場所の記録だけを修復する")
  func repairsOnlyTheRecordToBeOpened() throws {
    let fixture = try Fixture()
    let places = try ["one", "two"].map { try fixture.makeDirectory($0) }
    let files = try places.map {
      try fixture.writeClaudeSession(id: "same", cwd: $0, tail: Self.brokenTail)
    }
    for (index, place) in places.enumerated() {
      let plan = try makeGuard(fixture).prepare(
        cliName: "claude", sessionId: "same", directory: place)
      #expect(plan.arguments == ["claude", "--resume", "same"])
      #expect(files.map { backups(of: $0).count } == (index == 0 ? [1, 0] : [1, 1]))
    }
  }

  @Test("参照先を変えた場合は CLI にも同じ場所を伝え，追加の引数は復帰の引数より前に置く")
  func passesLaunchSettings() throws {
    let fixture = try Fixture()
    var environment = fixture.environment
    environment["DEVFLOW_CODEX_ARGS"] = " --sandbox  workspace-write "
    let collector = SessionCollector(paths: DevflowPaths(environment: environment))
    let sessionGuard = SessionGuard(
      collector: collector, confirmOpenSession: { _ in false }, confirmLargeSession: { _ in .cancel })
    let codex = try sessionGuard.prepare(cliName: "codex", sessionId: "x1")
    #expect(codex.arguments == ["codex", "--sandbox", "workspace-write", "resume", "x1"])
    #expect(codex.environment == ["CODEX_HOME": fixture.paths.codexDir])
    #expect(try sessionGuard.prepare(cliName: "agy", sessionId: "a1").environment.isEmpty)
    #expect(DevflowPaths(environment: ["HOME": "/h"]).cliEnvironment.isEmpty)
  }

  @Test("大きなセッションの警告に，圧縮後の量を添える")
  func warningMentionsCompaction() {
    let megabyte = GuardLimits.bytesPerMegabyte
    let compacted = LargeSessionPrompt.warning(
      SessionSize(total: 190 * megabyte, sinceCompaction: 100))
    #expect(compacted.contains("190MB"))
    #expect(compacted.contains("（最後の圧縮より後：1MB 未満）"))
    let never = LargeSessionPrompt.warning(SessionSize(total: 31 * megabyte, sinceCompaction: nil))
    #expect(never.contains("（圧縮した形跡なし）"))
  }
}

// MARK: - 検証3：二重起動の防止

@Suite("検証3：二重起動の防止")
struct DoubleLaunchTests {
  private static let stubSeconds = 30

  @Test("rs を2つ同時に実行すると，片方だけが起動し，もう片方は flock で中止される")
  func simultaneousResumeLaunchesOnce() throws {
    let fixture = try Fixture()
    let work = try fixture.makeDirectory("work/my project")
    try fixture.writeClaudeSession(id: "same", cwd: work)
    try fixture.installStubClaude(sleepSeconds: Self.stubSeconds)
    let script = #"source "$1"; rs project"#
    let arguments = ["-f", "-c", script, "zsh", Fixture.shellFile]
    let processes = [
      try fixture.start("/bin/zsh", arguments), try fixture.start("/bin/zsh", arguments),
    ]
    #expect(waitUntil { !fixture.launched.isEmpty && processes.filter(\.isRunning).count == 1 })
    let loser = try #require(processes.first { !$0.isRunning })
    let result = loser.finish()
    #expect(result.status == ExitCode.sessionBusy)
    #expect(result.errors.contains("起動中"))
    #expect(fixture.launched.count == 1)
    #expect(fixture.launched[0].hasSuffix("\(work) --resume same"))
    stopStub(fixture)
    processes.forEach { $0.stop() }
  }

  @Test("CLI へ置き換わった後もロックが残り，終了すると解放される")
  func lockSurvivesExec() throws {
    let fixture = try Fixture()
    try fixture.writeClaudeSession(id: "same", cwd: fixture.root)
    try fixture.installStubClaude(sleepSeconds: Self.stubSeconds)
    let first = try fixture.startTool(["launch", "claude", "same"])
    #expect(waitUntil { fixture.launched.count == 1 })

    let blocked = try fixture.startTool(["launch", "claude", "same"]).finish()
    #expect(blocked.status == ExitCode.sessionBusy)
    #expect(blocked.errors.contains("PID：\(first.pid)"))
    #expect(fixture.launched.count == 1)

    first.stop()
    let second = try fixture.startTool(["launch", "claude", "same"])
    #expect(waitUntil { fixture.launched.count == 2 })
    second.stop()
  }

  @Test("持ち主が終了し，子プロセスだけがロックを握っている場合は取り直す")
  func staleLockIsTakenOver() throws {
    let fixture = try Fixture()
    let owner = LockOwner(pid: 1, startedAt: 0, cli: "claude", path: "/", tty: "")
    let locksDir = fixture.paths.locksDir
    let acquire = { (isOwnerAlive: Bool) in
      try SessionLock.acquire(
        sessionId: "s", owner: owner, locksDir: locksDir,
        probe: ProcessProbe { _, _ in isOwnerAlive })
    }
    let first = try acquire(true)
    #expect(throws: DevflowError.self) { try acquire(true) }
    let second = try acquire(false)
    // 差し替えた後のロックは，再び排他として働く．
    #expect(throws: DevflowError.self) { try acquire(true) }
    first.release()
    #expect(throws: DevflowError.self) { try acquire(true) }
    second.release()
    try acquire(true).release()
  }

  @Test("rs を通さずに起動されたセッションも，稼働中なら中止し，記録を変更しない")
  func externallyLaunchedSessionIsProtected() throws {
    let fixture = try Fixture()
    let path = try fixture.writeClaudeSession(id: "same", cwd: fixture.root, tail: "{\"a\":")
    let original = try Data(contentsOf: URL(fileURLWithPath: path))
    try fixture.writeJson(
      "claude/sessions/1.json",
      ["pid": getpid(), "sessionId": "same", "cwd": fixture.root, "status": "idle"])
    let result = try fixture.startTool(["launch", "claude", "same"]).finish()
    #expect(result.status == ExitCode.sessionBusy)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
  }

  @Test("codex が開いているセッションは，ロックの有無で見分け，復帰の前に尋ねる")
  func openCodexSessionIsConfirmed() throws {
    let fixture = try Fixture()
    let broken = "{\"a\":"
    let file = try fixture.writeCodexSession(id: "x1", cwd: fixture.root, tail: broken)
    let lockPath = try fixture.write("codex/thread-writer-locks/x1.lock", "")
    let isOpen = { fixture.makeCollector().collect().map(\.isOpenElsewhere) }
    // 終了後に残ったファイルは，使用中とみなさない．
    #expect(isOpen() == [false])

    let descriptor = open(lockPath, O_RDWR)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    #expect(isOpen() == [true])
    let candidates = Ranker(home: "", now: nowForTest).resumeCandidates(
      sessions: fixture.makeCollector().collect() + [makeSession("/w/old", age: 90 * oneHour)])
    #expect(candidates.map(\.badge) == ["claude", "codex:open"])

    var holders: [pid_t?] = []
    let prepare = { (answer: Bool) in
      try SessionGuard(
        collector: fixture.makeCollector(),
        confirmOpenSession: { holder in
          holders.append(holder)
          return answer
        }, confirmLargeSession: { _ in .cancel }
      ).prepare(cliName: "codex", sessionId: "x1")
    }
    #expect(throws: DevflowError("復帰を中止しました．", exitCode: ExitCode.cancelled)) {
      try prepare(false)
    }
    // 開いているプロセスが書き込みうるため，壊れて見えても記録には触れない．
    let plan = try prepare(true)
    #expect(plan.arguments == ["codex", "resume", "x1"])
    #expect(plan.notices.isEmpty)
    #expect(try String(contentsOfFile: file, encoding: .utf8).hasSuffix(broken))
    #expect(holders == [getpid(), getpid()])
  }

  @Test("パスを含む不正な ID ではロックファイルを作らない", arguments: ["../x", "a/b", "-x", ""])
  func invalidIdentifierIsRejected(id: String) throws {
    let fixture = try Fixture()
    let result = try fixture.startTool(["launch", "claude", id]).finish()
    #expect(result.status == ExitCode.usage)
    #expect(!FileManager.default.fileExists(atPath: fixture.paths.locksDir))
  }

  /// exec 済みの代役を PID で終了させる．
  private func stopStub(_ fixture: Fixture) {
    let pids = fixture.launched.compactMap { $0.split(separator: " ").first.flatMap { pid_t($0) } }
    pids.forEach { kill($0, SIGTERM) }
  }
}

// MARK: - セッションの収集と recent

@Suite("セッションの収集")
struct CollectorTests {
  @Test("3つの CLI を統合し，自動実行とサブエージェントを除く")
  func collectsSupportedClis() throws {
    let fixture = try Fixture()
    let cwd = fixture.root
    try fixture.writeClaudeSession(
      id: "c1", cwd: cwd, tail: #"{"type":"ai-title","aiTitle":"題名"}"# + "\n")
    try fixture.write(
      "claude/projects/p/c2.jsonl", #"{"cwd":"\#(cwd)","entrypoint":"sdk-cli"}"# + "\n")
    for (id, source) in [("x1", #""cli""#), ("x2", #"{"subagent":{}}"#), ("x3", #""exec""#)] {
      try fixture.write(
        "codex/sessions/2026/12/28/rollout-\(id).jsonl",
        #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)","source":\#(source)}}"#)
    }
    try fixture.write("codex/session_index.jsonl", #"{"id":"x1","thread_name":"設計"}"# + "\n")
    try fixture.write("agy/conversations/a1.db", "")
    try fixture.write(
      "agy/history.jsonl",
      ["a1", "a2"].map {
        #"{"display":"質問","timestamp":1798000000000,"workspace":"\#(cwd)","conversationId":"\#($0)"}"#
      }.joined(separator: "\n"))

    let sessions = fixture.makeCollector().collect()
    let summary = Set(sessions.map { "\($0.cli) \($0.sessionId ?? "") \($0.title)" })
    #expect(summary == ["claude c1 題名", "codex x1 設計", "agy a1 質問"])
    #expect(sessions.first { $0.cli == "agy" }?.updatedAt == 1_798_000_000)
  }

  @Test("run と書かれていても，プロセスが無ければ終了扱いにする")
  func deadProcessIsNotLive() throws {
    let fixture = try Fixture()
    try fixture.writeJson(
      "state/sessions/k.json",
      ["cli": "claude", "sessionId": "s", "cwd": fixture.root, "state": "run", "pid": 99999])
    let dead = fixture.makeCollector(probe: ProcessProbe { _, _ in false }).collect()
    #expect(dead.map(\.state) == [.end])
    let alive = fixture.makeCollector(probe: ProcessProbe { _, _ in true }).collect()
    #expect(alive.map(\.state) == [.run])
  }

  @Test("記録より後に始まったプロセスは，PID の使い回しとみなす")
  func reusedPidIsDetected() {
    #expect(ProcessProbe.system.isAlive(getpid(), nil))
    #expect(ProcessProbe.system.isAlive(getpid(), Date().timeIntervalSince1970))
    #expect(!ProcessProbe.system.isAlive(getpid(), 1))
  }

  @Test("recent は run を除く新しい5件を JSON で出力する")
  func recentReportsNewestFive() throws {
    let fixture = try Fixture()
    for index in 1...7 {
      try fixture.writeJson(
        "state/sessions/k\(index).json",
        [
          "cli": "codex", "sessionId": "s\(index)", "cwd": fixture.root, "updatedAt": index,
          "state": index == 7 ? "run" : "end", "pid": getpid(),
        ])
    }
    let result = try fixture.startTool(["recent", "--json"]).finish()
    let object = try #require(JsonReader.object(from: Data(result.output.utf8)))
    let items = try #require(object["items"] as? [[String: Any]])
    #expect(items.map { $0["sessionId"] as? String } == ["s6", "s5", "s4", "s3", "s2"])
    #expect(
      items[0]["command"] as? String == "cd '\(fixture.root)' && devflow-jump launch codex s6")
  }

  @Test("recent は，稼働中のセッションには必ず失敗する復帰ではなく，タブの移動を案内する")
  func recentFocusesLiveSession() throws {
    let fixture = try Fixture()
    try fixture.writeJson(
      "claude/sessions/1.json",
      ["pid": getpid(), "sessionId": "live", "cwd": fixture.root, "status": "idle"])
    let result = try fixture.startTool(["recent", "--json"]).finish()
    let object = try #require(JsonReader.object(from: Data(result.output.utf8)))
    let item = try #require((object["items"] as? [[String: Any]])?.first)
    #expect(item["state"] as? String == "wait")
    #expect(item["action"] as? String == "focus")
    #expect(item["focusKey"] as? String == "live")
    #expect(item["command"] as? String == "pane-ctl focus live")
  }

  @Test("recent は，入力待ちのものより復帰できるものを先に出す")
  func recentPrefersResumable() throws {
    let fixture = try Fixture()
    for index in 1...6 {
      try fixture.writeJson(
        "state/sessions/k\(index).json",
        [
          "cli": "codex", "sessionId": "s\(index)", "cwd": fixture.root, "updatedAt": index,
          "state": index > 2 ? "wait" : "end", "pid": getpid(),
        ])
    }
    let sessions = Ranker(home: "", now: nowForTest).recentSessions(
      fixture.makeCollector().collect(), limit: CommandRouter.maxRecentCount)
    #expect(sessions.map(\.sessionId) == ["s2", "s1", "s6", "s5", "s4"])
  }

  @Test("移動や改名で開始場所が無くなった claude の記録を，今の場所から復帰できるようにする")
  func movedClaudeProjectIsRelocated() throws {
    let fixture = try Fixture()
    // 結合文字を分けて書いた名前でも，claude と同じフォルダ名になることを確かめる．
    let created = try fixture.makeDirectory("moved/か\u{3099}く_app")
    let current = try #require(canonicalPath(created))
    let folder = ClaudeProjectFolder.name(for: current)
    #expect(folder.hasSuffix("-moved-----app"))
    try fixture.write(
      "claude/projects/\(folder)/m1.jsonl", #"{"cwd":"/gone/app","entrypoint":"cli"}"# + "\n")
    let decoded = fixture.makeCollector().collect()
    #expect(decoded.map { "\($0.sessionId ?? "") \($0.path)" } == ["m1 \(current)"])

    // 区別できない名前の場所が増えると，記録に残る cwd だけを根拠にする．
    try fixture.makeDirectory("moved/か\u{3099}く-app")
    #expect(ClaudeProjectFolder.existingDirectory(for: folder) == nil)
    #expect(fixture.makeCollector().collect().isEmpty)
    try fixture.write(
      "claude/projects/\(folder)/m2.jsonl",
      #"{"cwd":"/gone/app","entrypoint":"cli"}"# + "\n" + #"{"cwd":"\#(current)"}"# + "\n")
    #expect(Set(fixture.makeCollector().collect().map(\.path)) == [current])
    #expect(fixture.makeCollector().collect().count == 2)
  }

  @Test("プロジェクトを移動した後の claude の記録は，複製せず，ファイルの場所を渡して復帰する")
  func movedSessionIsResumedByPath() throws {
    let fixture = try Fixture()
    let current = try fixture.makeDirectory("home/Projects/my app")
    let lost = "\(fixture.root)/home/my app"
    let file = try fixture.writeClaudeSession(id: "m1", cwd: lost)
    try fixture.writeAgySession(id: "a1", cwd: lost)
    try fixture.installStubClaude(sleepSeconds: 0)
    let before = try FileManager.default.subpathsOfDirectory(atPath: "\(fixture.root)/claude")

    let script = #"source "$1"; rs claude app"#
    let result = try fixture.start("/bin/zsh", ["-f", "-c", script, "zsh", Fixture.shellFile])
      .finish()
    #expect(result.status == ExitCode.success)
    #expect(fixture.launched.count == 1)
    #expect(fixture.launched.first?.hasSuffix(" \(current) --resume \(file)") == true)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: "\(fixture.root)/claude") == before)

    let agy = try fixture.startTool(["rs", "agy"]).finish()
    #expect(agy.output == "EXEC agy a1 \(current)\n")
    #expect(agy.errors.contains("~/my app が見つからないため，同じ名前の ~/Projects/my app で復帰します"))
    let report = try fixture.startTool(["recent", "--json"]).finish()
    let object = try #require(JsonReader.object(from: Data(report.output.utf8)))
    let items = try #require(object["items"] as? [[String: Any]])
    #expect(items.map { $0["formerPath"] as? String } == [lost, lost])
  }

  @Test("移動した後に復帰したセッションは，j でも今の場所にあるものとして扱う")
  func movedSessionAppearsInJump() throws {
    let fixture = try Fixture()
    let current = try fixture.makeDirectory("home/Projects/app")
    try fixture.writeClaudeSession(id: "m1", cwd: "\(fixture.root)/home/app")
    let list = { try fixture.startTool(["j", "app"]).finish().output }
    #expect(try list() == "CD \(current)\n")
    try fixture.writeJson(
      "claude/sessions/1.json",
      ["pid": getpid(), "sessionId": "m1", "cwd": current, "status": "busy"])
    #expect(try list() == "FOCUS m1 \(current)\n")
  }

  @Test("rs の「.」は，今いる場所とその下で始めたセッションだけに絞る")
  func dotLimitsToCurrentDirectory() throws {
    let fixture = try Fixture()
    let places = try ["here", "here/sub", "here-not"].map { try fixture.makeDirectory($0) }
    for (index, place) in places.enumerated() {
      try fixture.writeClaudeSession(id: "s\(index)", cwd: place)
    }
    let run = { (directory: String, words: String) in
      try fixture.start("/bin/sh", ["-c", "cd '\(directory)' && devflow-jump rs \(words)"]).finish()
    }
    #expect(try run(places[1], ".").output == "EXEC claude s1 \(places[1])\n")
    #expect(try run(places[2], ".").output == "EXEC claude s2 \(places[2])\n")
    #expect(try run(places[0], ". sub").output == "EXEC claude s1 \(places[1])\n")
    // 2件残る場合は選択画面が必要になり，端末の無いテストでは開けない．
    #expect(try run(places[0], ".").output.isEmpty)
  }

  @Test("今の場所が分からないセッションの件数を，一致する候補が無いときに伝える")
  func lostSessionsAreCounted() throws {
    let fixture = try Fixture()
    try fixture.writeClaudeSession(id: "s1", cwd: "\(fixture.root)/home/gone")
    let result = try fixture.startTool(["rs", "gone"]).finish()
    #expect(result.status == ExitCode.failure)
    #expect(result.errors.contains("分からないセッションが 1 件あります"))
  }

  @Test("記録に含まれる制御文字を，エラーの表示でも端末へ流さない")
  func errorsAreSanitized() throws {
    let fixture = try Fixture()
    try fixture.writeJson(
      "claude/sessions/1.json",
      [
        "pid": getpid(), "sessionId": "same", "cwd": fixture.root, "status": "idle",
        "name": "題名\u{1B}]0;x\u{07}",
      ])
    let result = try fixture.startTool(["launch", "claude", "same"]).finish()
    #expect(result.errors.contains("題名"))
    #expect(!result.errors.contains("\u{1B}") && !result.errors.contains("\u{07}"))
    let candidate = Candidate(
      command: .changeDirectory(path: "/w"), badge: "\u{1B}[2J", displayPath: "/w", detail: "",
      searchText: "/w")
    let state = PickerState(candidates: [candidate, candidate], query: "")
    #expect(PickerRenderer.bodyLines(state: state, width: 60)[1].contains("\u{1B}") == false)
  }

  @Test("一時的な参照や一覧の表示では，状態ディレクトリへ何も書かない")
  func readingCommandsWriteNothing() throws {
    let fixture = try Fixture()
    try fixture.writeClaudeSession(id: "s1", cwd: fixture.root)
    let before = try FileManager.default.subpathsOfDirectory(atPath: fixture.root)
    _ = try fixture.startTool(["recent", "--json"]).finish()
    _ = try fixture.startTool(["j", "nothing"]).finish()
    _ = try fixture.startTool(["rs", "nothing"]).finish()
    #expect(try FileManager.default.subpathsOfDirectory(atPath: fixture.root) == before)
  }
}

// MARK: - TUI の部品

@Suite("TUI の部品")
struct TuiTests {
  /// 異常終了のシグナルを試すと，macOS がホームへクラッシュレポートを残す．
  /// 既定では一時ディレクトリの外へ何も書かないよう，環境変数で求められたときだけ試す．
  private static let signalNames: [String] = {
    let crashNames = ["ABRT", "SEGV"]
    let isRequested = ProcessInfo.processInfo.environment["DEVFLOW_TEST_CRASH"] == "1"
    return ["TERM", "HUP", "INT", "QUIT"] + (isRequested ? crashNames : [])
  }()

  private func keys(_ bytes: [UInt8]) -> [Key] {
    var buffer = bytes
    var result: [Key] = []
    while let key = KeyParser.next(from: &buffer, isComplete: true) { result.append(key) }
    return result
  }

  @Test("矢印，Ctrl，日本語，単独の Esc を区別する")
  func parsesKeys() {
    #expect(keys([0x1B, 0x5B, 0x41, 0x1B, 0x4F, 0x42]) == [.up, .down])
    #expect(keys([0x10, 0x0E, 0x0D, 0x7F, 0x03]) == [.up, .down, .enter, .backspace, .cancel])
    #expect(keys(Array("aあ".utf8)) == [.text("a"), .text("あ")])
    #expect(keys([0x1B]) == [.cancel])
    #expect(keys(Array("\u{1B}[1;5Cx".utf8)) == [.ignored, .text("x")])
  }

  @Test("途中までのバイト列は，続きが届くまで待つ", arguments: [[0x1B], [0x1B, 0x5B], [0xE3, 0x81]])
  func waitsForRest(bytes: [UInt8]) {
    var buffer = bytes
    #expect(KeyParser.next(from: &buffer, isComplete: false) == nil)
    #expect(buffer == bytes)
  }

  @Test("数字は検索語が空のときだけ確定になる")
  func numberKeysSelect() {
    let candidates = makeCandidates(12)
    var state = PickerState(candidates: candidates, query: "")
    #expect(state.visible.count == PickerState.maxVisible)
    #expect(state.handle(.text("3")) == .selected(candidates[2]))
    #expect(state.handle(.text("m")) == nil)
    #expect(state.handle(.text("1")) == nil)
    #expect(state.query == "m1")
    #expect(state.matches.count == 4)
  }

  @Test("表示件数を超えて移動すると一覧が送られ，数字は画面上の行を指す")
  func scrollsBeyondVisibleRows() {
    let candidates = makeCandidates(25)
    var state = PickerState(candidates: candidates, query: "")
    for _ in 0..<12 { #expect(state.handle(.down) == nil) }
    #expect(state.visible.map(\.displayPath) == candidates[3...12].map(\.displayPath))
    #expect(state.handle(.text("1")) == .selected(candidates[3]))
    #expect(state.handle(.enter) == .selected(candidates[12]))
    for _ in 0..<10 { #expect(state.handle(.up) == nil) }
    #expect(state.firstVisibleIndex == 2)
    for _ in 0..<40 { #expect(state.handle(.down) == nil) }
    #expect(state.handle(.enter) == .selected(candidates[24]))
    #expect(
      PickerRenderer.bodyLines(state: state, width: 60).last == "  25 件中 16〜25 件目を表示")

    // 画面が狭くなっても，選択中の候補は表示に残す．
    state.limitVisible(to: 3)
    #expect(state.visible.map(\.displayPath) == candidates[22...24].map(\.displayPath))
    state.limitVisible(to: PickerState.maxVisible)
    #expect(state.visible.count == PickerState.maxVisible)
    #expect(state.handle(.text("i")) == nil)
    #expect(state.firstVisibleIndex == 0)
  }

  @Test("移動は端で止まり，一致が無ければ Enter で確定しない")
  func movementIsClamped() {
    let candidates = makeCandidates(2)
    var state = PickerState(candidates: candidates, query: "")
    for _ in 0..<5 { #expect(state.handle(.down) == nil) }
    #expect(state.handle(.enter) == .selected(candidates[1]))
    #expect(state.handle(.text("z")) == nil)
    #expect(state.handle(.enter) == nil)
    #expect(state.handle(.cancel) == .cancelled)
  }

  @Test(
    "選択画面を開いたままシグナルで終了しても，端末の設定を元へ戻す",
    arguments: signalNames)
  func restoresTerminalAfterSignal(name: String) throws {
    let fixture = try Fixture()
    for project in ["one", "two"] { try fixture.makeDirectory("home/Projects/\(project)") }
    // pendin は未読の入力があることをカーネルが示す印で，設定ではないため比較から除く．
    let script = """
      settings() { stty -a | sed 's/-*pendin//'; }
      before="$(settings)"
      devflow-jump j > "\(fixture.root)/stdout.txt" &
      pid=$!
      tries=0
      while [ "$(settings)" = "$before" ] && [ $tries -lt 200 ]; do
        sleep 0.05
        tries=$((tries + 1))
      done
      [ "$(settings)" = "$before" ] && echo "not-raw" > "\(fixture.root)/result.txt" && exit
      kill -\(name) $pid
      wait $pid
      [ "$(settings)" = "$before" ] && echo "restored" > "\(fixture.root)/result.txt"
      """
    // script コマンドが，テスト用の擬似端末を用意する．
    _ = try fixture.start("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c", script]).finish()
    #expect(try String(contentsOfFile: "\(fixture.root)/result.txt", encoding: .utf8) == "restored\n")
    #expect(try String(contentsOfFile: "\(fixture.root)/stdout.txt", encoding: .utf8).isEmpty)
  }

  @Test("全角を2桁と数えて切り詰め，制御文字を取り除く")
  func displayTextFitsWidth() {
    #expect(DisplayText.width(of: "aあ") == 3)
    #expect(DisplayText.width(of: DisplayText.truncate("あいうえおかき", to: 10)) <= 10)
    #expect(DisplayText.truncateHead("~/研究/project", to: 10) == "...project")
    #expect(DisplayText.sanitize("a\u{1B}[2Jb") == "a [2Jb")
    #expect(DisplayText.sanitize("か\u{3099}") == "が")
  }
}
