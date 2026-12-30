#if os(iOS)
import RoyalVNCKit
import SwiftUI

struct ScreenCanvas: UIViewRepresentable {
    let session: ScreenSession
    let isTrackpad: Bool
    @Binding var isTyping: Bool

    func makeUIView(context: Context) -> ScreenControlView {
        ScreenControlView(session: session) { isTyping = false }
    }

    func updateUIView(_ view: ScreenControlView, context: Context) {
        view.pixels = session.size
        view.cursor = session.cursor
        view.isTrackpad = isTrackpad
        view.isTyping = isTyping
    }
}

private final class ZoomView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer, gesture.numberOfTouches > 1 { return false }
        return super.gestureRecognizerShouldBegin(gesture)
    }
}

// A pan starts after 10 points, too late to move a cursor by a few pixels. A quick tap can still wobble that much.
private final class GlideRecognizer: UIPanGestureRecognizer {
    private var start = (place: CGPoint.zero, time: TimeInterval.zero)

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let touch = touches.first else { return }
        start = (touch.location(in: view), touch.timestamp)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard state == .possible, event.allTouches?.count == 1, let touch = touches.first, touch.timestamp - start.time > 0.15 else { return }

        let place = touch.location(in: view)
        if hypot(place.x - start.place.x, place.y - start.place.y) > 3 { state = .began }
    }
}

final class ScreenControlView: UIView, UIScrollViewDelegate, UIPointerInteractionDelegate {
    private struct Fit: Equatable {
        let bounds: CGSize
        let safeArea: UIEdgeInsets
        let pixels: CGSize
    }

    var pixels = CGSize.zero {
        didSet {
            guard pixels != oldValue else { return }
            lastClick = nil
            pointer = CGPoint(x: pixels.width / 2, y: pixels.height / 2)
            setNeedsLayout()
        }
    }

    var cursor: ScreenCursor? {
        didSet {
            if cursor != oldValue { drawCursor() }
        }
    }

    var isTrackpad = false {
        didSet {
            guard isTrackpad != oldValue else { return }
            glide.isEnabled = isTrackpad
            zoom.isScrollEnabled = !isTrackpad
            drawCursor()
            guard isTrackpad else { return }
            session.point(at: pointer)
            reveal(pointer)
        }
    }

    var isTyping = false {
        didSet {
            if isTyping != oldValue { focus() }
        }
    }

    private let session: ScreenSession
    private let zoom = ZoomView()
    private let screen = UIView()
    // Never seen: it gives two fingers and trackpads the system's own scrolling momentum.
    private let wheel = UIScrollView()
    private let keyboard: ScreenKeyboard
    private let cursorView = UIImageView()
    private let glide = GlideRecognizer()
    private var pointer = CGPoint.zero
    private var isHovering = false
    private var fit: Fit?
    private var coversBars = false
    private var keyboardHeight: CGFloat = 0
    private var wheelTurned = CGPoint.zero
    private var wheelPlace = CGPoint.zero
    private var lastClick: (place: CGPoint, time: TimeInterval)?
    private var dragStart: CGPoint?
    private var finger = CGPoint.zero
    private var isDragging = false
    private weak var swipeBack: UIGestureRecognizer?
    private var pointerButton = ScreenSession.Button.left
    private var pressed: [UIKeyboardHIDUsage: [VNCKeyCode]] = [:]
    private var repeating: (key: UIKeyboardHIDUsage, task: Task<Void, Never>)?

    init(session: ScreenSession, stoppedTyping: @escaping () -> Void) {
        self.session = session
        keyboard = ScreenKeyboard(session: session, stopped: stoppedTyping)
        super.init(frame: .zero)

        zoom.delegate = self
        zoom.contentInsetAdjustmentBehavior = .never
        zoom.showsVerticalScrollIndicator = false
        zoom.showsHorizontalScrollIndicator = false
        zoom.delaysContentTouches = false
        zoom.topEdgeEffect.isHidden = true
        zoom.panGestureRecognizer.allowedScrollTypesMask = []
        screen.layer.addSublayer(session.picture.layer)
        screen.addSubview(cursorView)
        zoom.addSubview(screen)

        wheel.isHidden = true
        wheel.isDirectionalLockEnabled = true
        wheel.contentSize = CGSize(width: 1e7, height: 1e7)
        wheel.contentOffset = CGPoint(x: 5e6, y: 5e6)
        wheel.delegate = self
        wheel.panGestureRecognizer.minimumNumberOfTouches = 2
        [wheel, zoom, keyboard].forEach(addSubview)

        let fingers = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = fingers
        let secondaryTap = UITapGestureRecognizer(target: self, action: #selector(secondaryTapped))
        secondaryTap.allowedTouchTypes = fingers
        secondaryTap.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.allowedTouchTypes = fingers
        glide.addTarget(self, action: #selector(glided))
        glide.allowedTouchTypes = fingers
        glide.allowedScrollTypesMask = []
        glide.maximumNumberOfTouches = 1
        glide.isEnabled = false
        [wheel.panGestureRecognizer, tap, secondaryTap, hold, glide, UIHoverGestureRecognizer(target: self, action: #selector(hovered))].forEach(addGestureRecognizer)
        addInteraction(UIPointerInteraction(delegate: self))

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var canBecomeFirstResponder: Bool { true }

    // iOS keeps shortcuts such as Command-F and Command-N to itself unless they are claimed. They then arrive as presses.
    private static let shortcuts = "abcdefghijklmnopqrstuvwxyz0123456789,.[]-=/".flatMap { key in
        [UIKeyModifierFlags.command, [.command, .shift], [.command, .alternate]].map { modifiers in
            let shortcut = UIKeyCommand(input: String(key), modifierFlags: modifiers, action: #selector(claimed))
            shortcut.wantsPriorityOverSystemBehavior = true
            return shortcut
        }
    }

    override var keyCommands: [UIKeyCommand]? { Self.shortcuts }

    @objc private func claimed() {}

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Without this a swipe to the right anywhere on the picture goes back.
        swipeBack = swipeBack ?? sequence(first: self as UIResponder, next: \.next).lazy.compactMap { $0 as? UINavigationController }.first?.interactiveContentPopGestureRecognizer
        swipeBack?.isEnabled = window == nil
        guard window != nil else {
            repeating?.task.cancel()
            return
        }
        focus()
    }

    private func focus() {
        // Moving the keyboard during a SwiftUI update can lock the app in an endless loop.
        Task { _ = isTyping ? keyboard.becomeFirstResponder() : becomeFirstResponder() }
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let current = Fit(bounds: bounds.size, safeArea: safeAreaInsets, pixels: pixels)
        guard current != fit, pixels.width > 0, bounds.width > 0 else { return }

        fit = current
        let clear = bounds.inset(by: safeAreaInsets).size
        session.room = clear
        let whole = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let beside = (bounds.width - pixels.width * whole) / 2 - max(safeAreaInsets.left, safeAreaInsets.right)
        coversBars = pixels.height * whole > clear.height && beside >= 60
        let scale = coversBars ? whole : min(clear.width / pixels.width, clear.height / pixels.height)

        zoom.zoomScale = 1
        zoom.frame = bounds
        screen.frame = CGRect(x: 0, y: 0, width: pixels.width * scale, height: pixels.height * scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        session.picture.layer.frame = screen.bounds
        CATransaction.commit()
        zoom.contentSize = screen.frame.size
        zoom.maximumZoomScale = max(4, 1 / scale)
        centre()
        zoom.contentOffset = CGPoint(x: -zoom.contentInset.left, y: -zoom.contentInset.top)
        sharpen()
        drawCursor()
        revealAboveKeyboard()
    }

    private func centre() {
        let content = screen.frame.size
        var inset = safeAreaInsets
        if coversBars {
            let grown = CGSize(width: max(0, content.width - screen.bounds.width), height: max(0, content.height - screen.bounds.height))
            inset = UIEdgeInsets(top: min(inset.top, grown.height), left: min(inset.left, grown.width), bottom: min(inset.bottom, grown.height), right: min(inset.right, grown.width))
        }
        inset.bottom = max(inset.bottom, keyboardHeight)

        let spareWidth = max(0, bounds.width - content.width - inset.left - inset.right) / 2
        let spareHeight = max(0, bounds.height - content.height - inset.top - inset.bottom) / 2
        zoom.contentInset = UIEdgeInsets(top: inset.top + spareHeight, left: inset.left + spareWidth, bottom: inset.bottom + spareHeight, right: inset.right + spareWidth)
    }

    private func sharpen() {
        session.picture.sharpen(to: screen.frame.size.applying(CGAffineTransform(scaleX: traitCollection.displayScale, y: traitCollection.displayScale)))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        scrollView === zoom ? screen : nil
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        session.picture.sharpen(to: pixels)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        drawCursor()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        sharpen()
        if isTrackpad { reveal(pointer) }
    }

    @objc private func keyboardMoved(_ notification: Notification) {
        guard let window, let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }

        let covered = convert(end, from: window.screen.coordinateSpace).intersection(bounds)
        keyboardHeight = isTyping && !covered.isNull ? covered.height : 0
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25) { [self] in
            centre()
            zoom.contentOffset.y = max(-zoom.contentInset.top, min(zoom.contentOffset.y, zoom.contentSize.height + zoom.contentInset.bottom - bounds.height))
            revealAboveKeyboard()
        }
    }

    private func revealAboveKeyboard() {
        guard keyboardHeight > 0, let place = isTrackpad ? pointer : lastClick?.place else { return }
        reveal(place)
    }

    private func reveal(_ place: CGPoint) {
        let scale = zoom.contentSize.width / pixels.width
        let around = CGRect(x: place.x * scale - 44, y: place.y * scale - 44, width: 88, height: 88)
        zoom.scrollRectToVisible(around.intersection(CGRect(origin: .zero, size: zoom.contentSize)), animated: false)
    }

    // MARK: Cursor

    private func drawCursor() {
        cursorView.isHidden = !isTrackpad && !isHovering
        guard !cursorView.isHidden, pixels.width > 0 else { return }

        let shape = cursor ?? .arrow
        let scale = screen.bounds.width / pixels.width
        let size = max(scale, 20 / max(shape.image.size.width, shape.image.size.height) / zoom.zoomScale)
        cursorView.image = shape.image
        cursorView.frame = CGRect(
            x: pointer.x * scale - shape.hotspot.x * size, y: pointer.y * scale - shape.hotspot.y * size,
            width: shape.image.size.width * size, height: shape.image.size.height * size
        )
    }

    private func move(to place: CGPoint, holding button: ScreenSession.Button? = nil) {
        pointer = CGPoint(x: min(max(place.x, 0), pixels.width - 1), y: min(max(place.y, 0), pixels.height - 1))
        session.point(at: pointer, holding: button)
        drawCursor()
    }

    private func steer(by distance: CGPoint, speed: CGFloat, holding button: ScreenSession.Button? = nil) {
        let reach = min(max(speed / 400, 0.6), 2.5) * pixels.width / zoom.contentSize.width
        move(to: CGPoint(x: pointer.x + distance.x * reach, y: pointer.y + distance.y * reach), holding: button)
        reveal(pointer)
    }

    @objc private func glided(_ glide: UIPanGestureRecognizer) {
        let (distance, velocity) = (glide.translation(in: self), glide.velocity(in: self))
        glide.setTranslation(.zero, in: self)
        steer(by: distance, speed: hypot(velocity.x, velocity.y))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }

    // MARK: Fingers

    private func place(at point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * pixels.width / screen.bounds.width, y: point.y * pixels.height / screen.bounds.height)
    }

    private func click(_ button: ScreenSession.Button, at place: CGPoint) {
        session.click(button, at: place)
        pointer = place
        lastClick = (place, ProcessInfo.processInfo.systemUptime)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !isTrackpad else { return click(.left, at: pointer) }
        let point = tap.location(in: screen)
        guard screen.bounds.contains(point) else { return }

        let place = place(at: point)
        let near = 30 * pixels.width / zoom.contentSize.width
        // A Mac counts two clicks as a double click only when they land on nearly the same spot.
        if let lastClick, ProcessInfo.processInfo.systemUptime - lastClick.time < 0.5, hypot(lastClick.place.x - place.x, lastClick.place.y - place.y) < near {
            click(.left, at: lastClick.place)
        } else {
            click(.left, at: place)
        }
    }

    @objc private func secondaryTapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: screen)
        guard isTrackpad || screen.bounds.contains(point) else { return }
        click(.right, at: isTrackpad ? pointer : place(at: point))
    }

    @objc private func held(_ hold: UILongPressGestureRecognizer) {
        let point = hold.location(in: screen)
        let current = hold.location(in: self)

        switch hold.state {
        case .began where isTrackpad || screen.bounds.contains(point):
            UIImpactFeedbackGenerator(style: .medium, view: self).impactOccurred(at: current)
            dragStart = isTrackpad ? pointer : place(at: point)
            finger = current
        case .changed:
            guard let dragStart else { return }
            if !isDragging {
                guard hypot(current.x - finger.x, current.y - finger.y) > 10 else { return }
                isDragging = true
                session.point(at: dragStart, holding: .left)
            }
            if isTrackpad {
                steer(by: CGPoint(x: current.x - finger.x, y: current.y - finger.y), speed: 400, holding: .left)
                finger = current
            } else {
                session.point(at: place(at: point), holding: .left)
            }
        case .ended, .cancelled:
            if isDragging {
                move(to: isTrackpad ? pointer : place(at: point))
                lastClick = (pointer, 0)
            } else if hold.state == .ended, let dragStart {
                click(.right, at: dragStart)
            }
            dragStart = nil
            isDragging = false
        default: break
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === wheel else { return }
        wheelPlace = isTrackpad ? pointer : place(at: wheel.panGestureRecognizer.location(in: screen))
        wheelTurned = wheel.contentOffset
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === wheel, wheel.isDragging || wheel.isDecelerating else { return }

        let columns = ((wheel.contentOffset.x - wheelTurned.x) / 12).rounded(.towardZero)
        let rows = ((wheel.contentOffset.y - wheelTurned.y) / 12).rounded(.towardZero)
        wheelTurned.x += columns * 12
        wheelTurned.y += rows * 12
        session.scroll(rows: Int(rows), columns: Int(columns), at: wheelPlace)
    }

    // MARK: Mouse and trackpad

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        isHovering = hover.state == .began || hover.state == .changed
        guard isHovering else { return drawCursor() }
        move(to: place(at: hover.location(in: screen)))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch.type == .indirectPointer else { return super.touchesBegan(touches, with: event) }
        pointerButton = event?.buttonMask.contains(.secondary) == true ? .right : .left
        isHovering = true
        move(to: place(at: touch.location(in: screen)), holding: pointerButton)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch.type == .indirectPointer else { return super.touchesMoved(touches, with: event) }
        move(to: place(at: touch.location(in: screen)), holding: pointerButton)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, touch.type == .indirectPointer else { return super.touchesEnded(touches, with: event) }
        move(to: place(at: touch.location(in: screen)))
        lastClick = (pointer, 0)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touches.first?.type == .indirectPointer else { return super.touchesCancelled(touches, with: event) }
        touchesEnded(touches, with: event)
    }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let keys = presses.compactMap(\.key)
        guard !keys.isEmpty else { return super.pressesBegan(presses, with: event) }

        for key in keys {
            let codes = key.codes
            pressed[key.keyCode] = codes
            codes.forEach { session.send($0, isDown: true) }
            guard !key.isModifier else { continue }

            repeating?.task.cancel()
            repeating = (key.keyCode, Task { [session] in
                try? await Task.sleep(for: .milliseconds(400))
                while !Task.isCancelled {
                    codes.forEach { session.send($0, isDown: true) }
                    try? await Task.sleep(for: .milliseconds(80))
                }
            })
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let keys = presses.compactMap(\.key)
        guard !keys.isEmpty else { return super.pressesEnded(presses, with: event) }

        for key in keys {
            pressed.removeValue(forKey: key.keyCode)?.forEach { session.send($0, isDown: false) }
            guard !key.isModifier else { continue }
            if repeating?.key == key.keyCode { repeating?.task.cancel() }
            session.release()
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}
#endif
