import Foundation

/// 場所を移したプロジェクトの今の場所を，名前を手がかりに探す．
/// 名前だけによる推定なので，一覧では元の場所も示し，選ぶ前に確かめられるようにする．
struct MovedProjects: Sendable {
  struct Result: Sendable {
    let sessions: [Session]
    /// 今の場所が分からず，一覧に出せないセッションの数．
    let lostCount: Int
  }

  private let home: String
  private let pathsByName: [String: Set<String>]

  init(projects: [ProjectRecord], home: String) {
    self.home = home
    // 同じ名前の worktree がいくつあっても本体を選べるよう，worktree は本体が無い名前でだけ使う．
    let main = Self.pathsByName(projects.filter { !$0.isLinkedWorktree })
    let linked = Self.pathsByName(projects.filter(\.isLinkedWorktree))
    pathsByName = linked.merging(main) { _, mainPaths in mainPaths }
  }

  /// 場所が無くなったセッションを今の場所へ直す．見つからないものは除いて数だけを返す．
  func relocate(_ sessions: [Session]) -> Result {
    var lostCount = 0
    let relocated = sessions.compactMap { session -> Session? in
      if FileProbe.isDirectory(session.path) { return session }
      guard let path = currentPath(of: session.path) else {
        lostCount += 1
        return nil
      }
      var moved = session
      moved.formerPath = session.path
      moved.path = path
      return moved
    }
    return Result(sessions: relocated, lostCount: lostCount)
  }

  /// パスの末尾から順に，同じ名前のプロジェクトを探す．同名が複数あれば，推測せず nil を返す．
  func currentPath(of lostPath: String) -> String? {
    guard lostPath.hasPrefix(home + "/") else { return nil }
    let names = lostPath.dropFirst(home.count).split(separator: "/").map(String.init)
    guard var index = names.lastIndex(where: { pathsByName[$0] != nil }),
      let paths = pathsByName[names[index]], paths.count == 1, let project = paths.first
    else { return nil }
    // Xcode の App/App のように同じ名前が続く場合は，どちらも最も外側にそろえて比べる．
    while index > 0, names[index - 1] == names[index] { index -= 1 }
    let current = ([Self.outermost(project)] + names[(index + 1)...]).joined(separator: "/")
    // 途中までしか一致しない場合は，別のプロジェクトを含むだけの場所かもしれないため採用しない．
    return FileProbe.isDirectory(current) ? current : nil
  }

  private static func outermost(_ path: String) -> String {
    let parent = (path as NSString).deletingLastPathComponent
    let name = (path as NSString).lastPathComponent
    return (parent as NSString).lastPathComponent == name ? outermost(parent) : path
  }

  private static func pathsByName(_ projects: [ProjectRecord]) -> [String: Set<String>] {
    projects.reduce(into: [:]) { result, project in
      result[(project.path as NSString).lastPathComponent, default: []].insert(project.path)
    }
  }
}
