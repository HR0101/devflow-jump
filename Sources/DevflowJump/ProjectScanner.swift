import Darwin
import Foundation

/// ディレクトリの走査か，過去のセッションの記録から見つけたプロジェクト．
struct ProjectRecord: Equatable, Sendable {
  let path: String
  let branch: String
  let modifiedAt: TimeInterval
  /// 本体のリポジトリへ紐づく worktree であることを示す．
  var isLinkedWorktree = false
}

/// worktrees.json が無くても j で移動できるよう，プロジェクトの置き場所を直接調べる．
struct ProjectScanner: Sendable {
  /// 置き場所の直下を 1 と数えたときの，走査する深さ．
  static let maxDepth = 3
  private static let excludedNames: Set<String> = ["node_modules"]

  let roots: [String]

  func scan() -> [ProjectRecord] {
    let found = roots.compactMap(FileProbe.canonicalPath).flatMap(projects(inRoot:))
    return found + linkedWorktrees(of: found)
  }

  /// 置き場所の外に作られた worktree も，本体のリポジトリに残る記録から見つける．
  private func linkedWorktrees(of projects: [ProjectRecord]) -> [ProjectRecord] {
    var seenPaths = Set(projects.map(\.path))
    return projects.filter { !$0.isLinkedWorktree }
      .flatMap { GitCheckout.linkedWorktreePaths(of: $0.path) }
      .filter { seenPaths.insert($0).inserted }
      .map(GitCheckout.record)
  }

  /// 直下のディレクトリは Git 管理外でも候補にし，それより深い場所では作業ツリーだけを拾う．
  private func projects(inRoot root: String) -> [ProjectRecord] {
    let listing = DirectoryListing(path: root)
    if listing.hasGitEntry { return [GitCheckout.record(at: root)] }
    return ParallelReader.compactMap(listing.directoryNames) { name -> [ProjectRecord]? in
      let path = "\(root)/\(name)"
      let checkouts = checkouts(under: path, depth: 1)
      if checkouts.first?.path == path { return checkouts }
      let project = ProjectRecord(
        path: path, branch: "", modifiedAt: FileProbe.modifiedAt(path) ?? 0)
      return [project] + checkouts
    }.flatMap { $0 }
  }

  /// 作業ツリーを見つけたら，その内側は調べない．
  private func checkouts(under path: String, depth: Int) -> [ProjectRecord] {
    let listing = DirectoryListing(path: path)
    if listing.hasGitEntry { return [GitCheckout.record(at: path)] }
    guard depth < Self.maxDepth else { return [] }
    return listing.directoryNames
      .filter { !Self.excludedNames.contains($0) }
      .flatMap { checkouts(under: "\(path)/\($0)", depth: depth + 1) }
  }
}

// MARK: - ディレクトリの一覧

/// 1階層分のディレクトリの一覧．シンボリックリンクは含めない．
struct DirectoryListing {
  private static let gitEntryName = ".git"
  private static let selfAndParentNames: Set<String> = [".", ".."]

  private(set) var directoryNames: [String] = []
  private(set) var hasGitEntry = false

  /// 読み取れないディレクトリは空とみなす．
  init(path: String, includesHidden: Bool = false) {
    guard let stream = opendir(path), let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name)
    else { return }
    defer { closedir(stream) }
    while let entry = readdir(stream) {
      let namePointer = (UnsafeRawPointer(entry) + nameOffset).assumingMemoryBound(to: CChar.self)
      if namePointer.pointee == CChar(bitPattern: UInt8(ascii: ".")) {
        if strcmp(namePointer, Self.gitEntryName) == 0 { hasGitEntry = true }
        if !includesHidden { continue }
      }
      guard Int32(entry.pointee.d_type) == Int32(DT_DIR) else { continue }
      let name = String(cString: namePointer)
      if !Self.selfAndParentNames.contains(name) { directoryNames.append(name) }
    }
  }
}

// MARK: - Git の作業ツリー

/// git を起動せず，管理ファイルを直接読んで一覧に必要な情報だけを得る．
enum GitCheckout {
  private static let gitFilePrefix = "gitdir: "
  private static let branchPrefix = "ref: refs/heads/"
  private static let worktreesName = "worktrees"

  static func record(at path: String) -> ProjectRecord {
    let gitDirectory = gitDirectory(of: path)
    // 最後のコミットや切り替えの時刻と，直下のファイルを増減した時刻の新しいほうを使う．
    let times = ["\(gitDirectory)/logs/HEAD", path].compactMap(FileProbe.modifiedAt)
    return ProjectRecord(
      path: path, branch: branch(in: gitDirectory), modifiedAt: times.max() ?? 0,
      isLinkedWorktree: isWorktreeEntry(gitDirectory))
  }

  /// 本体のリポジトリに記録された worktree のうち，今も実在する場所を返す．
  static func linkedWorktreePaths(of path: String) -> [String] {
    let entries = "\(path)/.git/\(worktreesName)"
    return DirectoryListing(path: entries).directoryNames.compactMap { name in
      guard let gitFile = firstLine(of: "\(entries)/\(name)/gitdir") else { return nil }
      let absolute = gitFile.hasPrefix("/") ? gitFile : "\(entries)/\(name)/\(gitFile)"
      return FileProbe.canonicalPath((absolute as NSString).deletingLastPathComponent)
    }
  }

  /// worktree の管理場所は，本体の .git/worktrees の直下にある．
  private static func isWorktreeEntry(_ gitDirectory: String) -> Bool {
    let parent = (gitDirectory as NSString).deletingLastPathComponent
    return (parent as NSString).lastPathComponent == worktreesName
  }

  /// worktree の .git は，管理場所を書いたファイルになっている．
  private static func gitDirectory(of path: String) -> String {
    let entry = "\(path)/.git"
    guard !FileProbe.isDirectory(entry), let text = firstLine(of: entry),
      text.hasPrefix(gitFilePrefix)
    else { return entry }
    let target = String(text.dropFirst(gitFilePrefix.count))
    return target.hasPrefix("/") ? target : "\(path)/\(target)"
  }

  private static func branch(in gitDirectory: String) -> String {
    guard let head = firstLine(of: "\(gitDirectory)/HEAD"), head.hasPrefix(branchPrefix) else {
      return ""
    }
    return String(head.dropFirst(branchPrefix.count))
  }

  private static func firstLine(of path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first
      .map(String.init)
  }
}
