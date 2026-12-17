import AppKit
import Combine
import SwiftUI

/// What the floating pill is showing right now.
final class BarModel: ObservableObject {
    enum Phase: Equatable { case idle, recording, handsFree, processing, done(String), error(String), speaking, countdown(String) }
    @Published var phase: Phase = .idle
    @Published var hovering = false
    @Published var noteMode = false
    /// Recording a "Hey UC" command (blue stop button).
    @Published var commandMode = false
    @Published var hint = "Click or hold Fn to dictate"
    @Published var levels: [CGFloat] = Array(repeating: 0, count: 13)
    @Published var tick = 0 // drives the "processing" animation
    /// Words recognized so far, shown above the pill while you speak.
    @Published var liveText = ""
    /// Writing mode tag on the recording pill: "EN" or "HI". Scroll up/down on the pill to switch.
    @Published var modeTag = "HI"
    /// +1 slid up (to EN), -1 slid down (to HI): drives the chip's slide animation.
    @Published var modeFlip = 0

    /// Where the pill sits. On the left/right side it stands upright.
    enum Spot: String, CaseIterable { case bottomCenter, bottomLeft, bottomRight, left, right }
    @Published var spot: Spot = .bottomCenter
    /// Stay-on mode: the resting pill glows blue so you know it's listening.
    @Published var awake = false
    var isSideways: Bool { spot == .left || spot == .right }

    /// States whose content is only icons/waveform: these turn upright on the sides. Text states stay readable.
    var rotates: Bool {
        guard isSideways else { return false }
        switch phase {
        case .idle: return !hovering
        case .recording, .handsFree, .processing, .speaking: return true
        default: return false
        }
    }

    func push(_ level: Float) {
        levels.removeFirst()
        levels.append(CGFloat(level))
    }

    static func size(for phase: Phase, hovering: Bool) -> CGSize {
        switch phase {
        case .idle: return hovering ? CGSize(width: 206, height: 30) : CGSize(width: 38, height: 8)
        case .recording, .handsFree: return CGSize(width: 164, height: 32)
        case .processing: return CGSize(width: 76, height: 32)
        case .done(let text): return CGSize(width: max(96, CGFloat(text.count) * 7 + 48), height: 30)
        case .error: return CGSize(width: 340, height: 44)
        case .speaking: return CGSize(width: 128, height: 32)
        case .countdown(let text): return CGSize(width: max(150, CGFloat(text.count) * 7 + 64), height: 32)
        }
    }

    /// The pill as laid out before turning upright.
    var flatSize: CGSize { Self.size(for: phase, hovering: hovering) }
    var size: CGSize { rotates ? CGSize(width: flatSize.height, height: flatSize.width) : flatSize }

    var alignment: Alignment {
        switch spot {
        case .bottomCenter: return .bottom
        case .bottomLeft: return .bottomLeading
        case .bottomRight: return .bottomTrailing
        case .left: return .leading
        case .right: return .trailing
        }
    }
}

// MARK: - Look

/// The window is a fixed transparent canvas; SwiftUI animates the pill's own size inside it,
/// so the pill grows and shrinks smoothly and its content is always clipped to the capsule.
struct BarView: View {
    @ObservedObject var model: BarModel
    let bottomInset: CGFloat

    var body: some View {
        VStack(spacing: 6) {
            if showCaption && !model.isSideways {
                caption.transition(.opacity.combined(with: .offset(y: 4)))
            }
            pill
                .frame(width: model.size.width, height: model.size.height)
        }
        .padding(.bottom, model.isSideways ? 0 : bottomInset)
        .padding(.horizontal, model.isSideways || model.spot != .bottomCenter ? bottomInset : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.alignment)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: model.size)
        .animation(.easeOut(duration: 0.18), value: showCaption)
    }

    /// One clean label style for every state.
    static let label = Font.system(size: 12, weight: .medium, design: .default)

    private var isTiny: Bool { model.phase == .idle && !model.hovering }

    private var showCaption: Bool {
        guard !model.liveText.isEmpty else { return false }
        switch model.phase {
        case .recording, .handsFree, .processing: return true
        default: return false
        }
    }

    /// Live words, newest at the right; older words scroll off to the left.
    private var caption: some View {
        Text(String(model.liveText.suffix(80)))
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white.opacity(model.phase == .processing ? 0.6 : 0.95))
            .lineLimit(1)
            .truncationMode(.head)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: 360)
            .background(Capsule().fill(Color.black.opacity(0.82)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .animation(.easeOut(duration: 0.12), value: model.liveText)
    }

    private var pill: some View {
        ZStack {
            Capsule().fill(isTiny && model.awake ? Color.blue.opacity(0.85) : Color.black.opacity(isTiny ? 0.7 : 0.94))
            if model.rotates { verticalContent } else { content }
        }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(isTiny ? 0.35 : 0.14), lineWidth: 1))
        .shadow(color: .black.opacity(isTiny ? 0 : 0.3), radius: 6, y: 2)
    }

    /// Content fades in only after the pill has had time to grow, and leaves instantly.
    private var appear: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.12)),
                    removal: .opacity.animation(.linear(duration: 0.05)))
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle:
            if model.hovering {
                Text(model.awake ? "Listening · say “okay bye” to stop" : model.hint)
                    .font(Self.label)
                    .foregroundColor(.white)
                    .fixedSize()
                    .transition(appear)
            }
        case .recording, .handsFree:
            HStack(spacing: 0) {
                circleButton("xmark", fill: Color.white.opacity(0.14))
                Spacer(minLength: 6)
                waveform
                Spacer(minLength: 6)
                modeChip
                    .padding(.trailing, 5)
                circleButton("stop.fill", fill: model.commandMode ? Color.blue : (model.noteMode ? Color.yellow : Color.red), iconSize: 8)
            }
            .padding(.horizontal, 5)
            .transition(appear)
        case .processing:
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(Color.white)
                        .frame(width: 5, height: 5)
                        .opacity(model.tick % 3 == i ? 1 : 0.3)
                }
            }
            .transition(appear)
        case .done(let message):
            HStack(spacing: 6) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundColor(.green)
                Text(message).font(Self.label).foregroundColor(.white).lineLimit(1)
            }
            .padding(.horizontal, 14)
            .fixedSize()
            .transition(appear)
        case .speaking:
            HStack(spacing: 7) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                    .opacity(model.tick % 2 == 0 ? 1 : 0.55)
                Text("Reading").font(Self.label).foregroundColor(.white)
                Spacer(minLength: 4)
                circleButton("stop.fill", fill: Color.white.opacity(0.18), iconSize: 8)
            }
            .padding(.leading, 12).padding(.trailing, 5)
            .transition(appear)
        case .countdown(let message):
            HStack(spacing: 7) {
                Image(systemName: "paperplane.fill").font(.system(size: 11)).foregroundColor(.green)
                Text(message).font(Self.label).monospacedDigit().foregroundColor(.white).fixedSize()
                Spacer(minLength: 4)
                circleButton("xmark", fill: Color.red.opacity(0.85), iconSize: 8)
            }
            .padding(.leading, 12).padding(.trailing, 5)
            .transition(appear)
        case .error(let message):
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange)
                Text(message).font(.system(size: 11.5, weight: .regular)).foregroundColor(.white.opacity(0.95)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .frame(width: 340)
            .transition(appear)
        }
    }

    /// Upright layout for the left/right side: icons stay straight, no sideways text.
    @ViewBuilder private var verticalContent: some View {
        switch model.phase {
        case .recording, .handsFree:
            VStack(spacing: 0) {
                circleButton("xmark", fill: Color.white.opacity(0.14))
                Spacer(minLength: 6)
                VStack(spacing: 2.5) {
                    ForEach(model.levels.indices, id: \.self) { i in
                        Capsule().fill(Color.white)
                            .frame(width: 3 + min(1, model.levels[i] * 1.4) * 17, height: 2.5)
                    }
                }
                .animation(.easeOut(duration: 0.08), value: model.levels)
                Spacer(minLength: 6)
                circleButton("stop.fill", fill: model.commandMode ? Color.blue : (model.noteMode ? Color.yellow : Color.red), iconSize: 8)
            }
            .padding(.vertical, 5)
            .transition(appear)
        case .processing:
            VStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(Color.white).frame(width: 5, height: 5).opacity(model.tick % 3 == i ? 1 : 0.3)
                }
            }
            .transition(appear)
        case .speaking:
            VStack(spacing: 0) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                    .opacity(model.tick % 2 == 0 ? 1 : 0.55)
                    .padding(.top, 10)
                Spacer(minLength: 6)
                circleButton("stop.fill", fill: Color.white.opacity(0.18), iconSize: 8)
            }
            .padding(.bottom, 5)
            .transition(appear)
        default:
            EmptyView()
        }
    }

    /// EN / HI tag. Slides up or down when the mode changes.
    private var modeChip: some View {
        Text(model.modeTag)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.6)
            .foregroundColor(.white)
            .id(model.modeTag)
            .transition(.asymmetric(insertion: .offset(y: model.modeFlip > 0 ? 9 : -9).combined(with: .opacity),
                                    removal: .offset(y: model.modeFlip > 0 ? -9 : 9).combined(with: .opacity)))
            .frame(width: 26, height: 18)
            .clipped()
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.16)))
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: model.modeTag)
            .help("Scroll up for English, down for Hinglish (⌃⌥E)")
    }

    private var waveform: some View {
        HStack(spacing: 2.5) {
            ForEach(model.levels.indices, id: \.self) { i in
                Capsule().fill(Color.white)
                    .frame(width: 2.5, height: 3 + min(1, model.levels[i] * 1.4) * 17)
            }
        }
        .animation(.easeOut(duration: 0.08), value: model.levels)
    }

    private func circleButton(_ symbol: String, fill: Color, iconSize: CGFloat = 9) -> some View {
        ZStack {
            Circle().fill(fill).frame(width: 22, height: 22)
            Image(systemName: symbol).font(.system(size: iconSize, weight: .bold)).foregroundColor(.white)
        }
    }
}

// MARK: - Window plumbing

/// Floats above everything but never steals keyboard focus from the app you're typing in.
private final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Transparent layer over the SwiftUI view: click vs. drag, right-click.
private final class BarInteractionView: NSView {
    var onClick: ((NSPoint) -> Void)?
    var onRightClick: ((NSEvent, NSView) -> Void)?
    var onDragEnded: (() -> Void)?
    /// true = swiped up (English), false = down (Hinglish). Once per gesture.
    var onSwipe: ((Bool) -> Void)?
    private var scrollSum: CGFloat = 0
    private var swipedThisGesture = false
    private var lastScroll = Date.distantPast

    private var startMouse = NSPoint.zero
    private var startOrigin = NSPoint.zero
    private var dragged = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startOrigin = window?.frame.origin ?? .zero
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        let dx = p.x - startMouse.x, dy = p.y - startMouse.y
        if abs(dx) + abs(dy) > 4 { dragged = true }
        if dragged { window?.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)) }
    }

    override func mouseUp(with event: NSEvent) {
        if dragged { onDragEnded?() } else { onClick?(NSEvent.mouseLocation) }
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event, self) }

    /// Two-finger swipe (or mouse wheel) up / down over the pill.
    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began || Date().timeIntervalSince(lastScroll) > 0.45 { scrollSum = 0; swipedThisGesture = false }
        lastScroll = Date()
        // Direction the fingers / wheel actually moved, whatever "natural scrolling" is set to.
        let dy = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        scrollSum += event.hasPreciseScrollingDeltas ? dy : dy * 10
        if !swipedThisGesture, abs(scrollSum) > 14 {
            swipedThisGesture = true
            onSwipe?(scrollSum > 0)
        }
    }
}

/// The floating pill. Lives just above the Dock by default; drag it anywhere and it remembers the spot.
final class FloatingBarController {
    enum Click { case main, cancel, stop }

    let model = BarModel()
    var onClick: ((Click) -> Void)?
    /// Swiped up (true = English) or down (Hinglish) on the recording pill, or clicked its EN/HI tag.
    var onModeSwipe: ((Bool?) -> Void)?
    var menuProvider: (() -> NSMenu)?

    private let panel: BarPanel
    private var cancellables = Set<AnyCancellable>()
    private var levelTimer: Timer?
    private var tickTimer: Timer?
    private var hoverTimer: Timer?
    private var hoverSince: Date?
    private var resetWork: DispatchWorkItem?

    /// Fixed canvas big enough for the largest pill state. Clicks pass through it except over the pill.
    private let canvas = CGSize(width: 380, height: 380)
    private let bottomInset: CGFloat = 8

    init() {
        panel = BarPanel(contentRect: NSRect(origin: .zero, size: canvas),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        model.spot = BarModel.Spot(rawValue: UserDefaults.standard.string(forKey: "pillSpot") ?? "") ?? .bottomCenter

        let container = NSView(frame: NSRect(origin: .zero, size: canvas))
        let hosting = NSHostingView(rootView: BarView(model: model, bottomInset: bottomInset))
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        let interaction = BarInteractionView(frame: container.bounds)
        interaction.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        container.addSubview(interaction)
        panel.contentView = container

        interaction.onClick = { [weak self] point in self?.handleClick(at: point) }
        interaction.onDragEnded = { [weak self] in self?.dragEnded() }
        interaction.onSwipe = { [weak self] up in
            guard let self else { return }
            switch self.model.phase { case .recording, .handsFree: self.onModeSwipe?(up); default: break }
        }
        interaction.onRightClick = { [weak self] event, view in
            guard let menu = self?.menuProvider?() else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }

        model.$phase
            .sink { [weak self] phase in
                if phase == .processing || phase == .speaking { self?.startTicking() } else { self?.stopTicking() }
            }
            .store(in: &cancellables)

        place()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.checkMouse() }
    }


    var isVisible: Bool { panel.isVisible }
    func show() { place(); panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }

    func resetPosition() {
        model.spot = .bottomCenter
        UserDefaults.standard.set(BarModel.Spot.bottomCenter.rawValue, forKey: "pillSpot")
        show()
    }

    func set(_ phase: BarModel.Phase, resetAfter delay: TimeInterval? = nil) {
        resetWork?.cancel()
        if phase != .idle { model.hovering = false }
        if case .recording = phase { model.liveText = "" }
        if case .done = phase { model.liveText = "" }
        if case .error = phase { model.liveText = "" }
        if phase == .idle { model.liveText = "" }
        model.phase = phase
        if let delay {
            let work = DispatchWorkItem { [weak self] in self?.model.phase = .idle }
            resetWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Shows the writing mode; [up] picks the slide direction.
    func showMode(_ tag: String, up: Bool) {
        guard tag != model.modeTag else { return }
        model.modeFlip = up ? 1 : -1
        model.modeTag = tag
    }

    func startLevels(_ source: @escaping () -> Float) {
        stopLevels()
        model.levels = Array(repeating: 0, count: model.levels.count)
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.model.push(source())
        }
    }

    func stopLevels() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    // MARK: Mouse

    /// The pill's current rectangle on screen.
    private var pillRect: NSRect {
        let s = model.size, f = panel.frame, m = bottomInset
        switch model.spot {
        case .bottomCenter: return NSRect(x: f.midX - s.width / 2, y: f.minY + m, width: s.width, height: s.height)
        case .bottomLeft: return NSRect(x: f.minX + m, y: f.minY + m, width: s.width, height: s.height)
        case .bottomRight: return NSRect(x: f.maxX - m - s.width, y: f.minY + m, width: s.width, height: s.height)
        case .left: return NSRect(x: f.minX + m, y: f.midY - s.height / 2, width: s.width, height: s.height)
        case .right: return NSRect(x: f.maxX - m - s.width, y: f.midY - s.height / 2, width: s.width, height: s.height)
        }
    }

    /// Runs 20x a second: makes only the pill itself clickable, and opens the hint after a short rest on it.
    private func checkMouse() {
        guard panel.isVisible else { return }
        let mouse = NSEvent.mouseLocation
        let dragging = NSEvent.pressedMouseButtons != 0 && !panel.ignoresMouseEvents
        let inside = pillRect.insetBy(dx: -4, dy: -4).contains(mouse)
        if !dragging { panel.ignoresMouseEvents = !inside }

        if inside {
            if hoverSince == nil { hoverSince = Date() }
            if !model.hovering, model.phase == .idle, Date().timeIntervalSince(hoverSince!) >= 0.2 {
                model.hovering = true
            }
        } else if !dragging {
            hoverSince = nil
            if model.hovering { model.hovering = false }
        }
    }

    private func handleClick(at point: NSPoint) {
        switch model.phase {
        case .recording, .handsFree:
            // The ✕ is at the left end, or at the top when the pill stands upright on a side.
            let fromStart = model.rotates ? pillRect.maxY - point.y : point.x - pillRect.minX
            let fromEnd = model.rotates ? point.y - pillRect.minY : pillRect.maxX - point.x
            if !model.rotates, fromEnd > 30, fromEnd < 62 { onModeSwipe?(nil); return } // the EN/HI tag
            onClick?(fromStart < 32 ? .cancel : .stop)
        default:
            onClick?(.main)
        }
    }

    private func startTicking() {
        guard tickTimer == nil else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { [weak self] _ in self?.model.tick += 1 }
    }

    private func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    // MARK: Positioning

    private var screenFrame: NSRect {
        (NSScreen.screens.first { $0.frame.contains(NSPoint(x: panel.frame.midX, y: panel.frame.midY)) } ?? NSScreen.main)?
            .visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// The window frame that puts the pill at `spot` on a screen.
    private func frame(for spot: BarModel.Spot, in f: NSRect) -> NSRect {
        let w = canvas.width, h = canvas.height
        switch spot {
        case .bottomCenter: return NSRect(x: f.midX - w / 2, y: f.minY + 4, width: w, height: h)
        case .bottomLeft: return NSRect(x: f.minX + 4, y: f.minY + 4, width: w, height: h)
        case .bottomRight: return NSRect(x: f.maxX - 4 - w, y: f.minY + 4, width: w, height: h)
        case .left: return NSRect(x: f.minX, y: f.midY - h / 2, width: w, height: h)
        case .right: return NSRect(x: f.maxX - w, y: f.midY - h / 2, width: w, height: h)
        }
    }

    /// Where the middle of the pill ends up for a spot (used to find the nearest spot after a drag).
    private func pillCenter(for spot: BarModel.Spot, in f: NSRect) -> NSPoint {
        switch spot {
        case .bottomCenter: return NSPoint(x: f.midX, y: f.minY + 16)
        case .bottomLeft: return NSPoint(x: f.minX + 40, y: f.minY + 16)
        case .bottomRight: return NSPoint(x: f.maxX - 40, y: f.minY + 16)
        case .left: return NSPoint(x: f.minX + 12, y: f.midY)
        case .right: return NSPoint(x: f.maxX - 12, y: f.midY)
        }
    }

    private func place(animated: Bool = false) {
        let target = frame(for: model.spot, in: screenFrame)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
    }

    /// Dropped somewhere: jump to the nearest spot (bottom center / bottom corners / left / right side).
    private func dragEnded() {
        let mouse = NSEvent.mouseLocation
        let f = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame ?? screenFrame
        let nearest = BarModel.Spot.allCases.min { a, b in
            let pa = pillCenter(for: a, in: f), pb = pillCenter(for: b, in: f)
            return hypot(pa.x - mouse.x, pa.y - mouse.y) < hypot(pb.x - mouse.x, pb.y - mouse.y)
        } ?? .bottomCenter
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { model.spot = nearest }
        UserDefaults.standard.set(nearest.rawValue, forKey: "pillSpot")
        // Same screen the pill was dropped on.
        let target = frame(for: nearest, in: f)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
        }
    }
}
