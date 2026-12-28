import Foundation

// MARK: - シェルへ渡す命令

/// 標準出力へ1行で書く命令．空白を含みうるパスは必ず行末に置く．
enum JumpCommand: Equatable, Sendable {
  case changeDirectory(path: String)
  case focus(key: String, path: String)
  case execute(cli: String, sessionId: String, path: String)

  var line: String {
    switch self {
    case .changeDirectory(let path): return "CD \(path)"
    case .focus(let key, let path): return "FOCUS \(key) \(path)"
    case .execute(let cli, let sessionId, let path): return "EXEC \(cli) \(sessionId) \(path)"
    }
  }

  /// 改行などを含むパスは1行の命令として表せないため，候補にしない．
  static func isRepresentable(path: String) -> Bool {
    path.hasPrefix("/")
      && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }
}

// MARK: - 候補

enum Tier: Int, Sendable, Comparable {
  case activeAgent = 1
  case recentSession = 2
  case dirtyWorktree = 3
  case worktree = 4
  /// 設計書の4階層に載らない場所．worktrees.json が無くても移動できるよう，最後に並べる．
  case project = 5

  static func < (left: Tier, right: Tier) -> Bool { left.rawValue < right.rawValue }
}

struct Candidate: Equatable, Sendable {
  let command: JumpCommand
  /// 一覧の左端に出す短い種別．
  let badge: String
  /// ホームを ~ に縮めたパス．
  let displayPath: String
  let detail: String
  /// 絞り込みの対象にする文字列．
  let searchText: String

  var baseName: String { (displayPath as NSString).lastPathComponent }
}

// MARK: - worktrees.json

struct WorktreeRecord: Equatable, Sendable {
  let path: String
  let branch: String
  let isDirty: Bool
  let idleDays: Double
}

/// wt-gc が書き出す worktrees.json を読み取り専用で参照する．
enum WorktreeStore {
  private static let supportedSchemaVersion = 1

  /// ファイルが無い場合は nil，形式が合わない場合はエラーを返す．
  static func load(atPath path: String) throws -> [WorktreeRecord]? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    guard let object = JsonReader.object(atPath: path),
      let entries = object["worktrees"] as? [[String: Any]]
    else {
      throw DevflowError("worktrees.json を読み取れません：\(path)")
    }
    let version = (object["schemaVersion"] as? NSNumber)?.intValue
    guard version == supportedSchemaVersion else {
      throw DevflowError("worktrees.json の schemaVersion に対応していません：\(path)")
    }
    return entries.compactMap(record(from:))
  }

  private static func record(from entry: [String: Any]) -> WorktreeRecord? {
    guard let path = entry["path"] as? String else { return nil }
    return WorktreeRecord(
      path: path,
      branch: entry["branch"] as? String ?? "",
      isDirty: entry["dirty"] as? Bool ?? false,
      idleDays: (entry["idleDays"] as? NSNumber)?.doubleValue ?? .greatestFiniteMagnitude)
  }
}

// MARK: - 順位付け

struct Ranker: Sendable {
  let home: String
  let now: TimeInterval
  /// j を実行した場所．
  var currentDirectory: String?

  static let recentWindowSeconds: TimeInterval = 24 * 60 * 60
  private static let secondsPerMinute: TimeInterval = 60
  private static let secondsPerHour: TimeInterval = 60 * 60
  private static let secondsPerDay: TimeInterval = 24 * 60 * 60

  /// 順位を比べるための値．tier，移動先のタブの有無，recency の降順，path の順に比較する．
  private struct Entry {
    let tier: Tier
    let recency: Double
    let path: String
    let candidate: Candidate
    /// 使用中と分かっているだけで，移動先のタブが無いもの．
    var isOpenOnly = false
  }

  /// j の候補を4階層で並べ，その後ろに projects を置く．同じパスは最も高い階層の1件だけを残す．
  func jumpCandidates(
    sessions: [Session], worktrees: [WorktreeRecord], projects: [ProjectRecord] = []
  ) -> [Candidate] {
    let entries = sessions.compactMap(sessionEntry) + worktrees.map(worktreeEntry)
      + projects.map(projectEntry)
    let sorted = entries
      .filter { JumpCommand.isRepresentable(path: $0.path) }
      .sorted { left, right in
        if left.tier != right.tier { return left.tier < right.tier }
        if left.isOpenOnly != right.isOpenOnly { return right.isOpenOnly }
        if left.recency != right.recency { return left.recency > right.recency }
        if left.path != right.path { return left.path < right.path }
        return left.candidate.command.line < right.candidate.command.line
      }
    var seenPaths: Set<String> = []
    let candidates = sorted.filter { seenPaths.insert($0.path).inserted }.map(\.candidate)
    return demoteCurrentDirectory(candidates)
  }

  /// 今いる場所への移動は意味が無いため，最後へ回す．別のタブへ移る FOCUS はそのまま残す．
  private func demoteCurrentDirectory(_ candidates: [Candidate]) -> [Candidate] {
    guard let currentDirectory else { return candidates }
    let stay = JumpCommand.changeDirectory(path: currentDirectory)
    return candidates.filter { $0.command != stay } + candidates.filter { $0.command == stay }
  }

  /// rs の候補を並べる．復帰できるものを新しい順に，使用中のものはその後ろに置く．
  func resumeCandidates(sessions: [Session]) -> [Candidate] {
    resumableSessions(sessions)
      .sorted(by: Self.isMoreResumable)
      .compactMap { session in
        guard let command = resumeCommand(for: session) else { return nil }
        return Candidate(
          command: command, badge: badge(for: session), displayPath: shorten(session.path),
          detail: detail(for: session),
          searchText: [
            session.cli, shorten(session.path), session.formerPath.map(shorten) ?? "", session.title,
          ].joined(separator: " "))
      }
  }

  /// Subghost の Recent に出すセッションを返す．
  /// 入力待ちのものばかりで埋まらないよう，復帰できるものを先にする．
  func recentSessions(_ sessions: [Session], limit: Int) -> [Session] {
    Array(
      resumableSessions(sessions)
        .filter { $0.state != .run }
        .sorted(by: Self.isMoreResumable)
        .prefix(limit))
  }

  /// 部分一致で絞り込む．パス末尾が検索語と同じもの，末尾に検索語を含むもの，その他の順に並べ，
  /// 同順位では元の並びを保つ．
  static func filter(_ candidates: [Candidate], query: String) -> [Candidate] {
    let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return candidates }
    let matched = candidates.filter { candidate in
      words.allSatisfy { contains(candidate.searchText, $0) }
    }
    let groups = Dictionary(grouping: matched) { Closeness(of: $0.baseName, to: words) }
    return Closeness.allCases.flatMap { groups[$0] ?? [] }
  }

  /// パス末尾と検索語の近さ．並べる順に定義する．
  private enum Closeness: CaseIterable {
    case exact
    case partial
    case none

    init(of baseName: String, to words: [String]) {
      let phrase = words.joined(separator: " ")
      if baseName.caseInsensitiveCompare(phrase) == .orderedSame {
        self = .exact
      } else {
        self = words.allSatisfy { Ranker.contains(baseName, $0) } ? .partial : .none
      }
    }
  }

  private static func contains(_ text: String, _ word: String) -> Bool {
    text.range(of: word, options: .caseInsensitive) != nil
  }

  // MARK: 候補の組み立て

  private func sessionEntry(_ session: Session) -> Entry? {
    let isRecent = session.updatedAt >= now - Self.recentWindowSeconds
    guard session.isInUse || isRecent else { return nil }
    let key = session.focusKey ?? session.sessionId
    let command: JumpCommand
    if session.state.isLive, let key {
      command = .focus(key: key, path: session.path)
    } else {
      command = .changeDirectory(path: session.path)
    }
    let candidate = Candidate(
      command: command, badge: badge(for: session), displayPath: shorten(session.path),
      detail: detail(for: session), searchText: shorten(session.path))
    return Entry(
      tier: session.isInUse ? .activeAgent : .recentSession,
      recency: session.updatedAt, path: session.path, candidate: candidate,
      isOpenOnly: session.isOpenElsewhere && !session.state.isLive)
  }

  private func worktreeEntry(_ worktree: WorktreeRecord) -> Entry {
    let candidate = Candidate(
      command: .changeDirectory(path: worktree.path),
      badge: worktree.isDirty ? "dirty" : "-",
      displayPath: shorten(worktree.path), detail: worktree.branch,
      searchText: "\(shorten(worktree.path)) \(worktree.branch)")
    // 契約には更新時刻が無いため，未更新日数の少なさを新しさとして使う．
    return Entry(
      tier: worktree.isDirty ? .dirtyWorktree : .worktree,
      recency: -worktree.idleDays, path: worktree.path, candidate: candidate)
  }

  private func projectEntry(_ project: ProjectRecord) -> Entry {
    let age = ageText(since: project.modifiedAt)
    let candidate = Candidate(
      command: .changeDirectory(path: project.path), badge: "-",
      displayPath: shorten(project.path),
      detail: project.branch.isEmpty ? age : "\(age) \(project.branch)",
      searchText: "\(shorten(project.path)) \(project.branch)")
    return Entry(
      tier: .project, recency: project.modifiedAt, path: project.path, candidate: candidate)
  }

  private func resumableSessions(_ sessions: [Session]) -> [Session] {
    sessions.filter {
      $0.sessionId != nil && AgentCli.named($0.cli) != nil
        && JumpCommand.isRepresentable(path: $0.path)
    }
  }

  private func resumeCommand(for session: Session) -> JumpCommand? {
    guard let sessionId = session.sessionId else { return nil }
    return session.state.isLive
      ? .focus(key: session.focusKey ?? sessionId, path: session.path)
      : .execute(cli: session.cli, sessionId: sessionId, path: session.path)
  }

  /// 使用中のものを後ろへ回し，それぞれを新しい順に並べる．
  private static func isMoreResumable(_ left: Session, _ right: Session) -> Bool {
    if left.isInUse != right.isInUse { return !left.isInUse }
    if left.updatedAt != right.updatedAt { return left.updatedAt > right.updatedAt }
    return (left.cli, left.sessionId ?? "") < (right.cli, right.sessionId ?? "")
  }

  // MARK: 表示用の文字列

  private func badge(for session: Session) -> String {
    let name = session.cli.isEmpty ? "agent" : session.cli
    if session.state.isLive { return "\(name):\(session.state.rawValue)" }
    return session.isOpenElsewhere ? "\(name):open" : name
  }

  private func detail(for session: Session) -> String {
    let former = session.formerPath.map { "旧：\(shorten($0))" } ?? ""
    return [ageText(since: session.updatedAt), former, session.title]
      .filter { !$0.isEmpty }.joined(separator: " ")
  }

  private func ageText(since timestamp: TimeInterval) -> String {
    let elapsed = max(0, now - timestamp)
    if elapsed < Self.secondsPerHour { return "\(Int(elapsed / Self.secondsPerMinute))分前" }
    if elapsed < Self.secondsPerDay { return "\(Int(elapsed / Self.secondsPerHour))時間前" }
    return "\(Int(elapsed / Self.secondsPerDay))日前"
  }

  func shorten(_ path: String) -> String {
    if path == home { return "~" }
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
  }
}
