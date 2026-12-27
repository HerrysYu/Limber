import AppKit
import LimberCore
import LimberOperator
import SwiftUI

struct RibbonView: View {
    var mood: Status.Mood
    var large = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var motion: RibbonMotion
    @State private var isVisible = false
    @State private var lastFrame: Date?
    @State private var settleUntil: Date?
    @State private var largeWave = 0.0
    @State private var largePhase = 0.0

    init(mood: Status.Mood, large: Bool = false) {
        self.mood = mood
        self.large = large
        _motion = State(initialValue: RibbonMotion(mood.ribbon))
    }

    private var isPaused: Bool {
        !isVisible || reduceMotion || scenePhase != .active || (!mood.ribbonMoves && settleUntil == nil)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: isPaused)) { timeline in
            Canvas { context, size in
                guard size.width > 0, size.height > 0 else { return }
                let strips = large
                    ? largeStrips(width: Double(size.width))
                    : motion.strips(in: Box(6, 0, 72, 48))
                let back = Path(Paint.path(strips, front: false))
                let front = Path(Paint.path(strips, front: true))
                context.fill(back, with: .color(UIInk.yellow))
                context.stroke(back, with: .color(UIInk.yellow), lineWidth: large ? 0.8 : 0.7)
                context.fill(front, with: .color(UIInk.red))
                context.stroke(front, with: .color(UIInk.red), lineWidth: large ? 0.8 : 0.7)
            }
            .onChange(of: timeline.date) { _, date in advance(at: date) }
        }
        .overlay { VisibilityProbe { isVisible = $0 }.allowsHitTesting(false) }
        .frame(width: large ? nil : 84, height: large ? 164 : 48)
        .frame(maxWidth: large ? .infinity : nil)
        .accessibilityHidden(true)
        .onAppear {
            isVisible = true
            lastFrame = nil
            if reduceMotion {
                motion = RibbonMotion(mood.ribbon)
                largeWave = 0
                largePhase = 0
                settleUntil = nil
            } else if !mood.ribbonMoves {
                settleUntil = Date().addingTimeInterval(0.55)
            }
        }
        .onDisappear {
            isVisible = false
            lastFrame = nil
        }
        .onChange(of: mood) { _, next in
            if reduceMotion {
                motion = RibbonMotion(next.ribbon)
                largeWave = 0
                largePhase = 0
                settleUntil = nil
            } else {
                settleUntil = next.ribbonMoves ? nil : Date().addingTimeInterval(0.55)
            }
            lastFrame = nil
        }
        .onChange(of: reduceMotion) { _, reduced in
            lastFrame = nil
            if reduced {
                motion = RibbonMotion(mood.ribbon)
                largeWave = 0
                largePhase = 0
                settleUntil = nil
            }
        }
    }

    private func advance(at date: Date) {
        let dt = min(max(date.timeIntervalSince(lastFrame ?? date.addingTimeInterval(-1.0 / 60)), 0), 0.05)
        lastFrame = date
        motion.advance(toward: mood.ribbon, dt: dt)
        let full = 2 * Double.pi
        largeWave = (largeWave + motion.mood.drift * dt * full).truncatingRemainder(dividingBy: full * 1000)
        if mood.ribbon.roll != 0 {
            largePhase += motion.mood.roll * dt * full
        } else {
            largePhase += ((largePhase / full).rounded() * full - largePhase) * (1 - exp(-dt / 0.090))
        }
        if let settleUntil, date >= settleUntil {
            motion.advance(toward: mood.ribbon, dt: 1)
            largeWave = (largeWave + motion.mood.drift * full).truncatingRemainder(dividingBy: full * 1000)
            if mood.ribbon.roll != 0 {
                largePhase += motion.mood.roll * full
            } else {
                largePhase = (largePhase / full).rounded() * full
            }
            self.settleUntil = nil
        }
    }

    private func largeStrips(width: Double) -> [Ribbon.Strip] {
        let current = motion.mood
        let full = 2 * Double.pi
        return Ribbon.strips(count: 110, along: { u in
            let envelope = 0.9
            let y = 84 + 4.4 * current.amplitude * sin(full * current.waves * u - largeWave) * envelope
            return Vec(-30 + (width + 60) * u, y)
        }, half: { u in
            4.6 * current.half * (0.55 + 0.45 * sin(.pi * u))
        }, angle: { u in current.bias + largePhase + current.turns * full * u })
    }
}

private struct VisibilityProbe: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> RibbonVisibilityView {
        let view = RibbonVisibilityView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: RibbonVisibilityView, context: Context) {
        view.onChange = onChange
        view.refreshVisibility()
    }
}

@MainActor
private final class RibbonVisibilityView: NSView {
    var onChange: (Bool) -> Void = { _ in }
    private var observers: [NSObjectProtocol] = []
    private var lastVisible: Bool?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeClipping()
        refreshVisibility()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeClipping()
        refreshVisibility()
    }

    private func observeClipping() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()

        if let window {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVisibility() }
            })
        }

        var ancestor = superview
        while let view = ancestor {
            if let clip = view as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clip,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshVisibility() }
                })
            }
            ancestor = view.superview
        }
    }

    func refreshVisibility() {
        let visible = window?.occlusionState.contains(.visible) == true && !visibleRect.isEmpty
        guard visible != lastVisible else { return }
        lastVisible = visible
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastVisible == visible else { return }
            self.onChange(visible)
        }
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
}
