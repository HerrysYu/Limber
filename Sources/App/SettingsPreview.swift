import SwiftUI
import LimberCore

/// 只在设置页里画预览，不向系统发送鼠标事件。
struct CursorPreview: View {
    let reduceMotion: Bool
    let tuning: MotionTuning
    let showsTrail: Bool

    var body: some View {
        let duration = SettingsValues.motionSeconds(tuning)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { timeline in
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(UIInk.field))
                let start = CGPoint(x: 70, y: 62)
                let end = CGPoint(x: 510, y: 50)
                for point in [start, end] {
                    let dot = CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)
                    context.fill(Path(ellipseIn: dot), with: .color(UIInk.edge))
                }

                let now = timeline.date.timeIntervalSinceReferenceDate
                let position = reduceMotion
                    ? end
                    : point(at: now, duration: duration, start: start, end: end)

                if showsTrail && !reduceMotion {
                    var trail = RibbonTrail()
                    let cycle = duration + 0.90
                    let cyclePhase = now.truncatingRemainder(dividingBy: cycle)
                    let first = max(now - trail.memory, now - cyclePhase)
                    for index in 0...16 {
                        let time = first + (now - first) * Double(index) / 16
                        let p = point(at: time, duration: duration, start: start, end: end)
                        trail.add(Vec(p.x, p.y), at: time)
                    }
                    let strips = trail.strips(at: now)
                    if !strips.isEmpty {
                        context.fill(Path(Paint.path(strips, front: false)), with: .color(UIInk.yellow))
                        context.fill(Path(Paint.path(strips, front: true)), with: .color(UIInk.red))
                    }
                }

                let cursor = Path(Paint.pointer)
                    .applying(CGAffineTransform(scaleX: 1.3, y: 1.3))
                    .applying(CGAffineTransform(translationX: position.x, y: position.y))
                context.fill(cursor, with: .color(UIInk.red))
                context.stroke(cursor, with: .color(.white), lineWidth: 2.2)
            }
        }
    }

    private func point(at time: Double, duration: Double, start: CGPoint, end: CGPoint) -> CGPoint {
        let cycle = duration + 0.90
        let safeTime = max(0, time)
        let cycleNumber = Int(safeTime / cycle)
        let phase = safeTime.truncatingRemainder(dividingBy: cycle)
        let local = min(1, phase / duration)
        let eased = local * local * local * (10 - 15 * local + 6 * local * local)
        let progress = cycleNumber.isMultiple(of: 2) ? eased : 1 - eased
        return CGPoint(
            x: start.x + (end.x - start.x) * progress,
            y: start.y + (end.y - start.y) * progress - 20 * sin(.pi * progress)
        )
    }
}
