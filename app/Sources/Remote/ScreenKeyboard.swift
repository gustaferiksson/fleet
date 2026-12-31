#if os(iOS)
import RoyalVNCKit
import SwiftUI

final class ScreenKeyboard: UIView, UIKeyInput {
    let hasText = true
    var autocorrectionType = UITextAutocorrectionType.no
    var autocapitalizationType = UITextAutocapitalizationType.none
    var spellCheckingType = UITextSpellCheckingType.no
    var smartQuotesType = UITextSmartQuotesType.no
    var smartDashesType = UITextSmartDashesType.no
    var keyboardAppearance = UIKeyboardAppearance.dark
    private let session: ScreenSession
    private let stopped: () -> Void
    private let bar: UIView

    init(session: ScreenSession, stopped: @escaping () -> Void) {
        self.session = session
        self.stopped = stopped
        bar = UIHostingConfiguration { SessionKeyBar(session: session) }
            .margins(.all, 0)
            .makeContentView()
        bar.autoresizingMask = .flexibleHeight
        bar.overrideUserInterfaceStyle = .dark
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { bar }

    override func resignFirstResponder() -> Bool {
        session.release()
        stopped()
        return super.resignFirstResponder()
    }

    func insertText(_ text: String) {
        session.type(text)
    }

    func deleteBackward() {
        session.strike(.delete)
    }
}

private struct SessionKeyBar: View {
    let session: ScreenSession

    var body: some View {
        KeyBar(keys: [.escape, .tab, .control, .option, .command], held: session.held, press: session.press, paste: session.isOpen ? session.paste : nil)
    }
}

extension UIKey {
    private static let special: [UIKeyboardHIDUsage: VNCKeyCode] = [
        .keyboardReturnOrEnter: .return, .keypadEnter: .ansiKeypadEnter, .keyboardEscape: .escape, .keyboardTab: .tab,
        .keyboardDeleteOrBackspace: .delete, .keyboardDeleteForward: .forwardDelete,
        .keyboardLeftArrow: .leftArrow, .keyboardRightArrow: .rightArrow, .keyboardUpArrow: .upArrow, .keyboardDownArrow: .downArrow,
        .keyboardHome: .home, .keyboardEnd: .end, .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
        .keyboardF1: .f1, .keyboardF2: .f2, .keyboardF3: .f3, .keyboardF4: .f4, .keyboardF5: .f5, .keyboardF6: .f6,
        .keyboardF7: .f7, .keyboardF8: .f8, .keyboardF9: .f9, .keyboardF10: .f10, .keyboardF11: .f11, .keyboardF12: .f12,
    ]
    private static let modifiers: [UIKeyboardHIDUsage: VNCKeyCode] = [
        .keyboardLeftShift: .shift, .keyboardRightShift: .rightShift, .keyboardLeftControl: .control, .keyboardRightControl: .rightControl,
        .keyboardLeftAlt: .option, .keyboardRightAlt: .rightOption, .keyboardLeftGUI: .command, .keyboardRightGUI: .rightCommand,
    ]

    var isModifier: Bool { Self.modifiers[keyCode] != nil }

    var codes: [VNCKeyCode] {
        if let code = Self.modifiers[keyCode] ?? Self.special[keyCode] { return [code] }
        let text = modifierFlags.isDisjoint(with: [.control, .alternate, .command]) ? characters : charactersIgnoringModifiers
        return VNCKeyCode.keyCodesFrom(characters: text)
    }
}
#endif
