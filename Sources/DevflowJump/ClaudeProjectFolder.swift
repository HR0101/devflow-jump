import Foundation

/// claude が記録を保存するフォルダ名と，元のパスとの対応．
/// フォルダ名はパスの英数字以外を「-」に置き換えたもので，claude --resume は
/// 現在のディレクトリから同じ規則で作った名前のフォルダだけを探す．
enum ClaudeProjectFolder {
  /// これより長い名前は途中で切られてハッシュが付くため，元のパスへは戻せない．
  private static let maxNameLength = 200
  /// 走査が広がりすぎた場合に打ち切る，調べるディレクトリの上限．
  private static let maxVisitedDirectories = 500
  private static let separator = UInt8(ascii: "-")

  /// claude と同じく UTF-16 の単位で置き換える．結合文字は1文字にまとめない．
  static func name(for path: String) -> String {
    String(decoding: encode(path), as: UTF8.self)
  }

  /// directory で claude --resume <ID> を実行したときに，この記録が見つかるかを調べる．
  static func contains(_ file: String, for directory: String) -> Bool {
    let folder = ((file as NSString).deletingLastPathComponent as NSString).lastPathComponent
    return folder == name(for: directory)
  }

  /// フォルダ名に対応する，実在するディレクトリを探す．
  /// 置き換えで区別が失われ，2つ以上見つかった場合は，誤った場所を選ばないよう nil を返す．
  static func existingDirectory(for folder: String) -> String? {
    let encoded = Array(folder.utf8)
    guard encoded.count <= maxNameLength, encoded.first == separator else { return nil }
    var search = Search()
    search.visit("", remaining: encoded.dropFirst())
    return search.isExhausted || search.matches.count != 1 ? nil : search.matches[0]
  }

  private static func encode(_ text: String) -> [UInt8] {
    text.utf16.map { unit in
      guard let byte = UInt8(exactly: unit), isAlphanumeric(byte) else { return separator }
      return byte
    }
  }

  private static func isAlphanumeric(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
      UInt8(ascii: "a")...UInt8(ascii: "z"):
      return true
    default:
      return false
    }
  }

  /// 残りの文字列と一致する名前のディレクトリだけをたどる深さ優先探索．
  private struct Search {
    var matches: [String] = []
    var visitedCount = 0

    var isExhausted: Bool { visitedCount > maxVisitedDirectories }

    mutating func visit(_ parent: String, remaining: ArraySlice<UInt8>) {
      visitedCount += 1
      guard !isExhausted else { return }
      let listing = DirectoryListing(path: parent.isEmpty ? "/" : parent, includesHidden: true)
      for name in listing.directoryNames {
        let encodedName = ClaudeProjectFolder.encode(name)
        guard remaining.starts(with: encodedName) else { continue }
        let rest = remaining.dropFirst(encodedName.count)
        if rest.isEmpty {
          matches.append("\(parent)/\(name)")
        } else if rest.first == separator {
          visit("\(parent)/\(name)", remaining: rest.dropFirst())
        }
      }
    }
  }
}
