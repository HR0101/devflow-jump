import Darwin
import Foundation

// MARK: - キー入力の解釈

enum Key: Equatable, Sendable {
  case text(String)
  case up
  case down
  case enter
  case backspace
  case clearQuery
  case cancel
  case ignored
}

/// raw mode で届くバイト列をキーへ変換する．
enum KeyParser {
  private enum Byte {
    static let ctrlC: UInt8 = 0x03
    static let ctrlH: UInt8 = 0x08
    static let lineFeed: UInt8 = 0x0A
    static let carriageReturn: UInt8 = 0x0D
    static let ctrlN: UInt8 = 0x0E
    static let ctrlP: UInt8 = 0x10
    static let ctrlU: UInt8 = 0x15
    static let escape: UInt8 = 0x1B
    static let firstPrintable: UInt8 = 0x20
    static let delete: UInt8 = 0x7F
    static let firstMultibyte: UInt8 = 0x80
    /// CSI シーケンスを終わらせるバイトの範囲．
    static let csiFinal: ClosedRange<UInt8> = 0x40...0x7E
  }

  /// 先頭のキーを1つ取り出す．続きのバイトが必要なら nil を返し，buffer は変えない．
  /// isComplete が true のときは，これ以上届かないものとして解釈する．
  static func next(from buffer: inout [UInt8], isComplete: Bool) -> Key? {
    guard let first = buffer.first else { return nil }
    if first == Byte.escape { return escapeSequence(from: &buffer, isComplete: isComplete) }
    if first >= Byte.firstMultibyte { return multibyte(from: &buffer, isComplete: isComplete) }
    buffer.removeFirst()
    switch first {
    case Byte.ctrlC: return .cancel
    case Byte.lineFeed, Byte.carriageReturn: return .enter
    case Byte.ctrlN: return .down
    case Byte.ctrlP: return .up
    case Byte.ctrlU: return .clearQuery
    case Byte.ctrlH, Byte.delete: return .backspace
    case Byte.firstPrintable...: return .text(String(UnicodeScalar(first)))
    default: return .ignored
    }
  }

  /// 単独の Esc はキャンセル，ESC [ A などは矢印キーとして扱う．
  private static func escapeSequence(from buffer: inout [UInt8], isComplete: Bool) -> Key? {
    let prefixLength = 2
    guard buffer.count >= prefixLength else {
      guard isComplete else { return nil }
      buffer.removeFirst()
      return .cancel
    }
    guard [UInt8(ascii: "["), UInt8(ascii: "O")].contains(buffer[1]) else {
      buffer.removeFirst(prefixLength)
      return .ignored
    }
    guard let end = buffer.dropFirst(prefixLength).firstIndex(where: Byte.csiFinal.contains) else {
      guard isComplete else { return nil }
      buffer.removeAll()
      return .ignored
    }
    let final = buffer[end]
    buffer.removeFirst(end + 1)
    switch final {
    case UInt8(ascii: "A"): return .up
    case UInt8(ascii: "B"): return .down
    default: return .ignored
    }
  }

  private static func multibyte(from buffer: inout [UInt8], isComplete: Bool) -> Key? {
    let leadingOnes = (~buffer[0]).leadingZeroBitCount
    let validLengths = 2...4
    guard validLengths.contains(leadingOnes) else {
      buffer.removeFirst()
      return .ignored
    }
    guard buffer.count >= leadingOnes else {
      if isComplete { buffer.removeAll() }
      return isComplete ? .ignored : nil
    }
    let bytes = buffer.prefix(leadingOnes)
    buffer.removeFirst(leadingOnes)
    return String(bytes: bytes, encoding: .utf8).map(Key.text) ?? .ignored
  }
}

// MARK: - 表示幅

/// 全角を2桁と数え，行の折り返しを防ぐ．
enum DisplayText {
  private static let wideRanges: [ClosedRange<UInt32>] = [
    0x1100...0x115F, 0x2E80...0x303E, 0x3041...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
    0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD,
  ]
  private static let wideWidth = 2
  private static let ellipsis = "..."

  /// 制御文字を空白へ置き換え，濁点が分離した文字を合成する．
  static func sanitize(_ text: String) -> String {
    let scalars = text.precomposedStringWithCanonicalMapping.unicodeScalars.map { scalar in
      isControl(scalar) ? " " : Character(scalar).description
    }
    return scalars.joined()
  }

  static func width(of text: String) -> Int {
    text.reduce(0) { $0 + width(of: $1) }
  }

  static func truncate(_ text: String, to limit: Int) -> String {
    guard width(of: text) > limit else { return text }
    guard limit > ellipsis.count else { return String(ellipsis.prefix(max(0, limit))) }
    var result = ""
    var used = 0
    for character in text {
      let next = width(of: character)
      if used + next > limit - ellipsis.count { break }
      result.append(character)
      used += next
    }
    return result + ellipsis
  }

  /// 先頭側を省略する．パスは末尾ほど見分けに役立つためである．
  static func truncateHead(_ text: String, to limit: Int) -> String {
    guard width(of: text) > limit else { return text }
    return String(truncate(String(text.reversed()), to: limit).reversed())
  }

  private static func isControl(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator: return true
    default: return false
    }
  }

  private static func width(of character: Character) -> Int {
    let isWide = character.unicodeScalars.contains { scalar in
      wideRanges.contains { $0.contains(scalar.value) }
    }
    return isWide ? wideWidth : 1
  }
}

// MARK: - 選択状態

/// 画面や端末に依存しない選択状態．
struct PickerState: Sendable {
  enum Outcome: Equatable, Sendable {
    case selected(Candidate)
    case cancelled
  }

  static let maxVisible = 10
  private static let numberKeys = 1...9

  let candidates: [Candidate]
  private(set) var query: String
  private(set) var matches: [Candidate]
  /// 一致した候補全体の中での選択位置．
  private(set) var selectedIndex = 0
  /// 画面の先頭に出している候補の位置．
  private(set) var firstVisibleIndex = 0
  /// 画面の高さが足りないときに減らす表示件数．
  private(set) var visibleLimit = PickerState.maxVisible

  init(candidates: [Candidate], query: String) {
    self.candidates = candidates
    self.query = query
    matches = Ranker.filter(candidates, query: query)
  }

  var visible: ArraySlice<Candidate> {
    matches.dropFirst(firstVisibleIndex).prefix(visibleLimit)
  }

  mutating func limitVisible(to count: Int) {
    visibleLimit = min(max(1, count), Self.maxVisible)
    // 画面が広がったときは，末尾の下に空きを作らないよう先頭側へ戻す．
    firstVisibleIndex = min(firstVisibleIndex, max(0, matches.count - visibleLimit))
    scrollToSelection()
  }

  /// キーを1つ処理し，確定または中止したときだけ結果を返す．
  mutating func handle(_ key: Key) -> Outcome? {
    switch key {
    case .text(let text): return insert(text)
    case .up: moveSelection(by: -1)
    case .down: moveSelection(by: 1)
    case .enter: return select(row: selectedIndex - firstVisibleIndex)
    case .backspace: updateQuery(String(query.dropLast()))
    case .clearQuery: updateQuery("")
    case .cancel: return .cancelled
    case .ignored: break
    }
    return nil
  }

  /// 検索語が空のときの数字は，その番号の候補を確定する．
  private mutating func insert(_ text: String) -> Outcome? {
    if query.isEmpty, let number = Int(text), Self.numberKeys.contains(number) {
      return select(row: number - 1)
    }
    updateQuery(query + text)
    return nil
  }

  /// 画面の上から数えた行の候補を確定する．
  private func select(row: Int) -> Outcome? {
    let index = visible.startIndex + row
    return visible.indices.contains(index) ? .selected(visible[index]) : nil
  }

  private mutating func moveSelection(by offset: Int) {
    selectedIndex = min(max(0, selectedIndex + offset), max(0, matches.count - 1))
    scrollToSelection()
  }

  /// 選択中の候補が画面に入るまで，表示する範囲をずらす．
  private mutating func scrollToSelection() {
    let lowestStart = max(0, selectedIndex - visibleLimit + 1)
    firstVisibleIndex = min(max(firstVisibleIndex, lowestStart), selectedIndex)
  }

  private mutating func updateQuery(_ newQuery: String) {
    query = newQuery
    matches = Ranker.filter(candidates, query: newQuery)
    selectedIndex = 0
    firstVisibleIndex = 0
  }
}

// MARK: - 描画内容

enum PickerRenderer {
  private static let badgeWidth = 11
  /// パスに割り当てる幅の割合（分子と分母）．残りを題名やブランチ名に使う．
  private static let pathWidthRatio = (numerator: 3, denominator: 5)
  private static let reverseOn = "\u{1B}[7m"
  private static let reverseOff = "\u{1B}[0m"

  static func promptLine(label: String, state: PickerState, width: Int) -> String {
    DisplayText.truncate("\(label)> \(DisplayText.sanitize(state.query))", to: width)
  }

  static func bodyLines(state: PickerState, width: Int) -> [String] {
    guard !state.matches.isEmpty else {
      return [DisplayText.truncate("  一致する候補がありません．", to: width)]
    }
    let visible = state.visible
    let rows = zip(visible.indices, visible).map { index, candidate in
      row(
        candidate, number: index - visible.startIndex + 1,
        isSelected: index == state.selectedIndex, width: width)
    }
    let summary =
      "  \(state.matches.count) 件中 \(visible.startIndex + 1)〜\(visible.endIndex) 件目を表示"
    return rows + [DisplayText.truncate(summary, to: width)]
  }

  private static func row(
    _ candidate: Candidate, number: Int, isSelected: Bool, width: Int
  ) -> String {
    let badge = DisplayText.sanitize(candidate.badge).padding(toLength: badgeWidth, withPad: " ", startingAt: 0)
    let numberText = number < PickerState.maxVisible ? "\(number)" : " "
    let prefix = "\(isSelected ? ">" : " ") \(numberText) \(badge) "
    let available = max(0, width - prefix.count)
    let fullPath = DisplayText.sanitize(candidate.displayPath)
    let pathWidth = available * pathWidthRatio.numerator / pathWidthRatio.denominator
    let path = candidate.detail.isEmpty
      ? DisplayText.truncateHead(fullPath, to: available)
      : DisplayText.truncateHead(fullPath, to: pathWidth)
    let text = DisplayText.truncate(
      "\(prefix)\(path)  \(DisplayText.sanitize(candidate.detail))", to: width)
    return isSelected ? reverseOn + text + reverseOff : text
  }
}

// MARK: - 端末

/// 終了要求と画面サイズの変更は，ハンドラでは記録だけを行い，入力待ちの処理で対応する．
private nonisolated(unsafe) var receivedTerminationSignal: sig_atomic_t = 0
private nonisolated(unsafe) var receivedResizeSignal: sig_atomic_t = 0

/// 異常終了の際に，ハンドラから端末を戻すための控え．
private nonisolated(unsafe) var crashDescriptor: Int32 = -1
private nonisolated(unsafe) var crashSettings = termios()

/// 異常終了では defer が実行されないため，端末を戻してから既定の動作で終了し直す．
/// ここで呼ぶ関数は，いずれもシグナルハンドラからの呼び出しが認められている．
private func restoreTerminalAfterCrash(_ number: Int32) {
  if crashDescriptor >= 0 { tcsetattr(crashDescriptor, TCSANOW, &crashSettings) }
  signal(number, SIG_DFL)
  raise(number)
}

/// /dev/tty を raw mode で開く．close または解放時に必ず元の設定へ戻す．
final class RawTerminal {
  enum Event: Equatable {
    case key(Key)
    case resized
  }

  private static let escapeTimeoutMicroseconds: Int32 = 50_000
  /// 入力が無くても終了要求を確かめ直す間隔．待ち始める直前に届いたシグナルを取りこぼさない．
  private static let idleTimeoutMicroseconds: Int32 = 100_000
  private static let readBufferBytes = 256
  private static let fallbackSize = (rows: 24, columns: 80)
  private static let terminationSignals = [SIGTERM, SIGHUP, SIGINT, SIGQUIT]
  private static let crashSignals = [SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGFPE, SIGSEGV]

  private let descriptor: Int32
  private var original = termios()
  private var buffer: [UInt8] = []
  private var isOpen = true

  init() throws {
    descriptor = open("/dev/tty", O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw DevflowError("端末を開けないため，対話選択を表示できません．")
    }
    guard tcgetattr(descriptor, &original) == 0 else {
      Darwin.close(descriptor)
      isOpen = false
      throw DevflowError("端末の設定を取得できません．")
    }
    installSignalHandlers()
    var raw = original
    cfmakeraw(&raw)
    guard Self.apply(&raw, to: descriptor) else {
      close()
      throw DevflowError("端末を raw mode へ切り替えられません．")
    }
  }

  deinit { close() }

  func close() {
    guard isOpen else { return }
    isOpen = false
    _ = Self.apply(&original, to: descriptor)
    restoreSignalHandlers()
    Darwin.close(descriptor)
  }

  /// 出力を待つ間にシグナルが届くと設定が反映されないため，その場合はやり直す．
  private static func apply(_ settings: inout termios, to descriptor: Int32) -> Bool {
    while tcsetattr(descriptor, TCSADRAIN, &settings) != 0 {
      guard errno == EINTR else { return false }
    }
    return true
  }

  var size: (rows: Int, columns: Int) {
    var window = winsize()
    guard ioctl(descriptor, TIOCGWINSZ, &window) == 0, window.ws_row > 0, window.ws_col > 0
    else { return Self.fallbackSize }
    return (Int(window.ws_row), Int(window.ws_col))
  }

  func write(_ text: String) throws {
    var remaining = Array(text.utf8)[...]
    while !remaining.isEmpty {
      let written = remaining.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
      if written < 0, errno == EINTR, receivedTerminationSignal == 0 { continue }
      guard written > 0 else { throw DevflowError("端末へ書き込めません．") }
      remaining = remaining.dropFirst(written)
    }
  }

  /// 次のキーまたは画面サイズの変更を待つ．終了シグナルと切断は中止として返す．
  func nextEvent() -> Event {
    while true {
      if let key = KeyParser.next(from: &buffer, isComplete: false) { return .key(key) }
      // 途中まで届いたシーケンスは，短い待ち時間を過ぎたら単独のキーとみなす．
      let isReady = waitForInput(
        microseconds: buffer.isEmpty
          ? Self.idleTimeoutMicroseconds : Self.escapeTimeoutMicroseconds)
      if receivedTerminationSignal != 0 { return .key(.cancel) }
      if receivedResizeSignal != 0 {
        receivedResizeSignal = 0
        return .resized
      }
      if isReady {
        guard readAvailable() else { return .key(.cancel) }
      } else if let key = KeyParser.next(from: &buffer, isComplete: true) {
        return .key(key)
      }
    }
  }

  /// macOS の poll は /dev/tty に対応しないため，select を使う．
  private func waitForInput(microseconds: Int32) -> Bool {
    var readSet = fd_set()
    let bitsPerWord = Int32(Int32.bitWidth)
    withUnsafeMutableBytes(of: &readSet) { bytes in
      let words = bytes.bindMemory(to: Int32.self)
      words[Int(descriptor / bitsPerWord)] |= Int32(bitPattern: 1 << UInt32(descriptor % bitsPerWord))
    }
    var timeout = timeval(tv_sec: 0, tv_usec: microseconds)
    return select(descriptor + 1, &readSet, nil, nil, &timeout) > 0
  }

  private func readAvailable() -> Bool {
    var chunk = [UInt8](repeating: 0, count: Self.readBufferBytes)
    let count = read(descriptor, &chunk, chunk.count)
    if count < 0 { return errno == EINTR }
    buffer.append(contentsOf: chunk.prefix(count))
    return count > 0
  }

  private func installSignalHandlers() {
    receivedTerminationSignal = 0
    receivedResizeSignal = 0
    for number in Self.terminationSignals { signal(number) { receivedTerminationSignal = $0 } }
    signal(SIGWINCH) { receivedResizeSignal = $0 }
    crashSettings = original
    crashDescriptor = descriptor
    for number in Self.crashSignals { signal(number, restoreTerminalAfterCrash) }
  }

  private func restoreSignalHandlers() {
    for number in Self.terminationSignals + Self.crashSignals + [SIGWINCH] {
      signal(number, SIG_DFL)
    }
    crashDescriptor = -1
  }
}

// MARK: - 対話選択

/// 代替画面を使わず，現在行の下へ候補を描く．終了時は描いた行を消す．
struct InlineTUI {
  let label: String

  /// 入力行と件数行の分．
  private static let reservedRows = 3
  private static let clearBelow = "\r\u{1B}[J"

  /// 選ばれた候補を返す．中止した場合は nil を返す．
  func pick(from candidates: [Candidate], query: String) throws -> Candidate? {
    let terminal = try RawTerminal()
    defer { terminal.close() }
    var state = PickerState(candidates: candidates, query: query)
    while true {
      try draw(state: &state, on: terminal)
      guard case .key(let key) = terminal.nextEvent() else { continue }
      guard let outcome = state.handle(key) else { continue }
      try terminal.write(Self.clearBelow)
      if case .selected(let candidate) = outcome { return candidate }
      return nil
    }
  }

  /// 描き終えたらカーソルを入力行へ戻すため，次回は現在行から下を消すだけで済む．
  private func draw(state: inout PickerState, on terminal: RawTerminal) throws {
    let size = terminal.size
    let width = size.columns - 1
    state.limitVisible(to: size.rows - Self.reservedRows)
    let prompt = PickerRenderer.promptLine(label: label, state: state, width: width)
    let body = PickerRenderer.bodyLines(state: state, width: width)
    let moveUp = "\u{1B}[\(body.count)A"
    try terminal.write(
      Self.clearBelow + ([prompt] + body).joined(separator: "\r\n") + moveUp + "\r" + prompt)
  }
}
