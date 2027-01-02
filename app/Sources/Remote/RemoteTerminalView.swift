#if os(iOS)
import SwiftTerm
import UIKit

final class RemoteTerminalView: TerminalView {
    var typingChanged: (Bool) -> Void = { _ in }
    // Never seen: it gives a swipe in a full-screen program the system's own scrolling momentum.
    private let wheel = UIScrollView()
    private let click = UITapGestureRecognizer()
    // iOS repeats a held delete key only while it finds text to delete, and SwiftTerm shows it just what was typed since the last return.
    private let filler = String(repeating: "a\n", count: 500)
    private var wheelTurned: CGFloat = 0
    private var wheelPlace = Position(col: 0, row: 0)
    private var isReading = false
    private enum Parsing { case text, escape, intermediate, csi, privateCSI, command, string }
    private var parsing = Parsing.text

    private var cell: CGSize {
        let size = getOptimalFrameSize().size
        return CGSize(width: size.width / CGFloat(getTerminal().cols), height: size.height / CGFloat(getTerminal().rows))
    }

    private var bottom: CGFloat { max(0, contentSize.height - getOptimalFrameSize().height) }

    private var isInProgram: Bool { getTerminal().mouseMode != .off || getTerminal().isCurrentBufferAlternate }

    init(font: UIFont) {
        super.init(frame: .zero, font: font)
        fillInput(with: filler)

        for gesture in gestureRecognizers ?? [] {
            if type(of: gesture) == UILongPressGestureRecognizer.self { gesture.addTarget(self, action: #selector(held)) }
            if (gesture as? UITapGestureRecognizer)?.numberOfTapsRequired == 1 { gesture.addTarget(self, action: #selector(tapped)) }
        }

        click.addTarget(self, action: #selector(clicked))
        addGestureRecognizer(click)

        wheel.isHidden = true
        wheel.contentSize = CGSize(width: 1, height: 1e7)
        wheel.contentOffset.y = 5e6
        wheel.delegate = self
        addSubview(wheel)
        addGestureRecognizer(wheel.panGestureRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    // MARK: Output

    func receive(_ bytes: [UInt8]) {
        let terminal = getTerminal()
        let columns = terminal.cols
        let height = contentSize.height

        keepPlace {
            feed(byteArray: withoutTraps(bytes)[...])
            // The `reset` command asks for 80 columns, and SwiftTerm obeys.
            terminal.resize(cols: columns, rows: terminal.rows)
            bufferActivated(source: terminal)
        }
        if contentSize.height < height { selectNone() }
    }

    // SwiftTerm takes CSI > 7 u, which asks for the kitty keyboard, for "restore cursor" and prints over older text. It ignores CSI k.
    // It crashes on some escape sequences with anything but ASCII in them, and may end others early.
    private func withoutTraps(_ bytes: [UInt8]) -> [UInt8] {
        var bytes = bytes
        for index in bytes.indices {
            if parsing != .text, bytes[index] > 0x7F { bytes[index] = UInt8(ascii: "?") }

            switch (parsing, bytes[index]) {
            case (_, 0x1B): parsing = .escape
            case (.text, _): break
            case (.string, 0x18), (.string, 0x1A): bytes[index] = 0
            case (_, 0x18), (_, 0x1A):
                bytes[index] = 0x18
                parsing = .text
            case (.command, 0x07): parsing = .text
            case (.command, _), (.string, _), (_, ..<0x20), (_, 0x7F), (.privateCSI, UInt8(ascii: "0")...UInt8(ascii: ";")): break
            case (.escape, UInt8(ascii: "[")): parsing = .csi
            case (.escape, UInt8(ascii: "]")), (.escape, UInt8(ascii: "_")): parsing = .command
            case (.escape, UInt8(ascii: "P")), (.escape, UInt8(ascii: "X")), (.escape, UInt8(ascii: "^")): parsing = .string
            case (.escape, ..<0x30), (.intermediate, ..<0x30): parsing = .intermediate
            case (.csi, UInt8(ascii: "<")...UInt8(ascii: "?")): parsing = .privateCSI
            case (.privateCSI, UInt8(ascii: "u")):
                bytes[index] = UInt8(ascii: "k")
                parsing = .text
            case (.csi, ..<0x40), (.privateCSI, ..<0x40): parsing = .csi
            default: parsing = .text
            }
        }
        return bytes
    }

    override func scrolled(source: Terminal, yDisp: Int) {
        let history = source.options.scrollback
        // With a full history SwiftTerm forgets which rows are one long line, and copying a command breaks it.
        if yDisp == history {
            source.changeHistorySize(history - 100)
            source.changeHistorySize(history)
            selectNone()
            if isReading { super.contentOffset.y = max(0, contentOffset.y - 100 * cell.height) }
        }
        super.scrolled(source: source, yDisp: source.buffer.yDisp)
    }

    // MARK: Scrolling

    // SwiftTerm goes to the bottom on each update.
    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set { if !isReading { super.contentOffset = newValue } }
    }

    private func keepPlace(during change: () -> Void) {
        isReading = (isTracking && isDragging) || contentOffset.y < bottom - cell.height
        change()
        guard isReading else { return }
        isReading = false
        if contentOffset.y > bottom { contentOffset.y = bottom }
    }

    override func layoutSubviews() {
        keepPlace { super.layoutSubviews() }
    }

    // SwiftTerm would turn a swipe into a drag with the mouse button held.
    override func mouseModeChanged(source: Terminal) {}

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer, isInProgram { return false }
        if gesture === wheel.panGestureRecognizer, !isInProgram || selectionActive { return false }
        // SwiftTerm reports a tap as the middle button.
        let takesClicks = ![.off, .x10].contains(getTerminal().mouseMode) && !selectionActive
        if gesture is UITapGestureRecognizer, (gesture === click) != takesClicks { return false }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        let place = wheel.panGestureRecognizer.location(in: self)
        wheelPlace = Position(col: Int(place.x / cell.width), row: Int((place.y - contentOffset.y) / cell.height))
        wheelTurned = wheel.contentOffset.y
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isInProgram, wheel.isDragging || wheel.isDecelerating else { return }
        let terminal = getTerminal()
        let rows = Int((wheel.contentOffset.y - wheelTurned) / cell.height)
        wheelTurned += CGFloat(rows) * cell.height

        for _ in 0..<abs(rows) {
            if terminal.mouseMode == .off {
                send(txt: (terminal.applicationCursor ? "\u{1B}O" : "\u{1B}[") + (rows < 0 ? "A" : "B"))
            } else {
                let button = terminal.encodeButton(button: rows < 0 ? 4 : 5, release: false, shift: false, meta: false, control: false)
                terminal.sendEvent(buttonFlags: button, x: wheelPlace.col, y: wheelPlace.row)
            }
        }
    }

    @objc private func clicked() {
        typingChanged(true)
        guard isFirstResponder else {
            _ = becomeFirstResponder()
            return
        }

        let terminal = getTerminal()
        let place = click.location(in: self)
        let y = place.y - bottom
        guard y >= 0 else { return }

        let isControlHeld = controlModifier
        for isRelease in [false, true] {
            let button = terminal.encodeButton(button: 0, release: isRelease, shift: false, meta: false, control: isControlHeld)
            terminal.sendEvent(buttonFlags: button, x: min(Int(place.x / cell.width), terminal.cols - 1), y: min(Int(y / cell.height), terminal.rows - 1), pixelX: Int(place.x), pixelY: Int(y))
        }
    }

    // MARK: Keyboard

    override func insertText(_ text: String) {
        super.insertText(text)
        if !hasText { fillInput(with: filler) }

        // iOS turns two spaces into ". " when it finds the first one in the text.
        if text == " ", let end = selectedTextRange?.end, let start = position(from: end, offset: -1) {
            selectedTextRange = textRange(from: start, to: end)
            fillInput(with: "\n")
        }
    }

    private func fillInput(with text: String) {
        setMarkedText(text, selectedRange: NSRange(location: text.count, length: 0))
        markedTextRange = nil
    }

    @objc private func tapped() {
        typingChanged(true)
    }

    override func resignFirstResponder() -> Bool {
        typingChanged(false)
        return super.resignFirstResponder()
    }

    // MARK: Copy and paste

    @objc private func held(_ hold: UILongPressGestureRecognizer) {
        let place = hold.location(in: self)
        guard hold.state == .began, CGRect(origin: .zero, size: contentSize).contains(place) else { return }

        let character = getTerminal().buffer.getChar(atBufferRelative: Position(col: Int(place.x / cell.width), row: Int(place.y / cell.height)))
        guard ![" ", "\0"].contains(character.getCharacter()) else { return }

        // Without a selection this only hides the menu, which has no Copy. Selecting shows it again.
        selectionChanged(source: getTerminal())
        DispatchQueue.main.async { self.select(nil) }
    }

    // A hold selects a word by itself. On empty space "Select" would take the blank row.
    override func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        action == #selector(select(_:)) ? nil : super.target(forAction: action, withSender: sender)
    }

    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        // Otherwise SwiftTerm drops the selection at the next output.
        allowMouseReporting = !selectionActive
    }

    override func copy(_ sender: Any?) {
        UIPasteboard.general.string = getSelection()?.replacing(#/ +$/#.anchorsMatchLineEndings(), with: "")
        selectNone()
    }

    override func paste(_ sender: Any?) {
        if let text = UIPasteboard.general.string { paste(text: text) }
    }

    func paste(text: String) {
        // Otherwise a text could end the bracketed paste itself, with an escape sequence or Ctrl-C, and its next line would run.
        let lines = text.replacing("\r\n", with: "\r").replacing("\n", with: "\r")
        let text = String(lines.unicodeScalars.filter { $0 == "\t" || $0 == "\r" || $0.properties.generalCategory != .control })
        send(txt: getTerminal().bracketedPasteMode ? "\u{1B}[200~" + text + "\u{1B}[201~" : text)
    }
}
#endif
