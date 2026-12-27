import AppKit
import LimberCore

/// 画影子光标的那一层。坐标和身体用的一样：原点在左上角，y 朝下。
@MainActor
final class GhostView: NSView {
    private var trail: RibbonLayers!, flag: RibbonLayers!
    private let rings = (0..<3).map { _ in CAShapeLayer() }
    private let pointer = CAShapeLayer(), caret = CALayer()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard let root = layer else { return }
        trail = RibbonLayers(in: root, seam: 0.8)
        for r in rings {
            r.fillColor = nil
            r.strokeColor = Paint.red.cgColor
            r.lineWidth = 3
            root.addSublayer(r)
        }
        flag = RibbonLayers(in: root, seam: 0.6)
        caret.backgroundColor = Paint.red.cgColor
        caret.cornerRadius = 2.25
        caret.bounds = CGRect(x: 0, y: 0, width: 4.5, height: 32)
        root.addSublayer(caret)
        pointer.path = Paint.pointer
        pointer.strokeColor = NSColor.white.cgColor
        pointer.lineWidth = 2.2
        pointer.lineJoin = .round
        pointer.anchorPoint = .zero
        pointer.shadowPath = Paint.pointer
        pointer.shadowColor = Paint.color(0x0B2730).cgColor
        pointer.shadowOpacity = 0.35
        pointer.shadowRadius = 2.5
        pointer.shadowOffset = CGSize(width: 0, height: 3)
        root.addSublayer(pointer)
        show(nil)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ look: GhostMotion.Look?) {
        CALayer.atOnce {
            guard let look else {
                [pointer, caret].forEach { $0.opacity = 0 }
                rings.forEach { $0.opacity = 0 }
                trail.show([])
                flag.show([])
                return
            }
            let p = CGPoint(x: look.position.x, y: look.position.y)
            trail.show(look.trail)
            flag.show(look.flag)
            pointer.opacity = look.isCaret ? 0 : Float(look.opacity)
            pointer.fillColor = (look.isYellow ? Paint.yellow : Paint.red).cgColor
            pointer.position = p
            pointer.transform = CATransform3DScale(CATransform3DMakeRotation(look.tilt * .pi / 180, 0, 0, 1), look.scale, look.scale, 1)
            caret.opacity = look.isCaret ? Float(look.opacity) : 0
            caret.position = p
            for (i, l) in rings.enumerated() {
                guard i < look.rings.count else { l.opacity = 0; continue }
                let r = look.rings[i]
                l.path = CGPath(ellipseIn: CGRect(x: r.center.x - r.radius, y: r.center.y - r.radius, width: r.radius * 2, height: r.radius * 2), transform: nil)
                l.opacity = Float(r.opacity)
            }
        }
    }

    func clearTrail() { trail.show([]) }
}

/// 铺满主屏的透明窗口，只画影子光标。不接收点击，也不进录屏。
@MainActor
final class GhostWindow: NSWindow {
    private let view = GhostView(frame: .zero)
    private var link: CADisplayLink?
    private var motion = GhostMotion()
    private var showsTrail = true
    private var last: Double?
    private var drawn: GhostMotion.Look?

    /// 每一帧问一次：这一帧亮起来的时候，影子光标在哪、手是不是让给用户了、窝在哪。
    var ask: (_ litAt: Double) -> (ghost: GhostFrame, isYielded: Bool, perch: Vec) = { _ in (.away, false, .zero) }

    init() {
        super.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        // 菜单和程序坞也盖得住。
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        sharingType = .none
        isReleasedWhenClosed = false
        setAccessibilityElement(false)
        contentView = view
        fit()
        NotificationCenter.default.addObserver(self, selector: #selector(fit), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func fit() {
        // `screens.first` 是有菜单栏的那块，和身体用的主屏是同一块。
        guard let s = NSScreen.screens.first else { clear(); return }
        let wasAwake = link.map { !$0.isPaused } ?? false
        setFrame(s.frame, display: false)
        link?.invalidate()
        let l = view.displayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(max(60, s.maximumFramesPerSecond)), preferred: Float(max(60, s.maximumFramesPerSecond)))
        l.add(to: .main, forMode: .common)
        l.isPaused = !wasAwake
        link = l
    }

    func setShowsTrail(_ yes: Bool) {
        showsTrail = yes
        motion.showsTrail = yes
        drawn = nil
        if !yes { view.clearTrail() }
    }

    func clear() {
        last = nil
        drawn = nil
        motion = GhostMotion()
        motion.showsTrail = showsTrail
        link?.isPaused = true
        view.show(nil)
        orderOut(nil)
    }

    /// 身体醒了，开始一帧一帧画。没东西可画时自己停下。
    func wake() {
        guard link?.isPaused ?? false else { return }
        orderFrontRegardless()
        last = nil
        link?.isPaused = false
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.targetTimestamp, dt = min(max(now - (last ?? now - l.duration), 0), 0.05)
        last = now
        motion.isStill = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let q = ask(now)
        let look = motion.advance(q.ghost, isYielded: q.isYielded, perch: q.perch, now: now, dt: dt)
        // 停在原地等下一步的时候，样子没变就不重画。
        if look != drawn { view.show(look) }
        drawn = look
        if look == nil {
            l.isPaused = true
            orderOut(nil)
        }
    }
}
