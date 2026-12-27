import AppKit
import LimberCore
import LimberOperator
import XCTest
@testable import Limber

/// 界面画出来对不对。平时全在内存里画。
///
/// 想亲眼看：`LIMBER_PICTURES=某个文件夹 scripts/test.py AppTests`。这时会把窗口藏到屏幕左下角，
/// 只露两个点，存下系统真正合成出来的样子。要有录屏权限。
@MainActor
final class LooksTests: XCTestCase {
    static let states: [Status] = [
        Status(.idle, "说一声就动手"), Status(.listening, "“把下载里最新的 PDF 发给王老师”"), Status(.thinking, "找最新的那份 PDF"),
        Status(.acting, "拖进邮件当附件"), Status(.yielded, "你先用，停手我再接着做"), Status(.asking, "要发出去吗？"),
        Status(.stopped, "做到第 3 步，按住的都松开了"), Status(.done, "发好了"), Status(.offline, "连不上 OpenAI，正在重连"),
        Status(.unable, "这个窗口我看不清，你来点一下")
    ]

    /// 按两倍画成图，`back` 垫在底下。
    static func paint(_ view: NSView, on back: NSColor, name: String) throws -> NSBitmapImageRep {
        let size = view.bounds.size, window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: true)
        let appearance = view.appearance ?? NSAppearance(named: .aqua)
        view.appearance = appearance
        window.appearance = appearance
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        view.wantsLayer = true
        window.backgroundColor = back
        view.cacheDisplay(in: view.bounds, to: rep)
        if let folder = ProcessInfo.processInfo.environment["LIMBER_PICTURES"], !folder.isEmpty {
            // 整个放到外面，系统就不合成它了。
            window.setFrameOrigin(NSPoint(x: 2 - size.width, y: 2 - size.height))
            window.orderFrontRegardless()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let p = try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "-o", "-l\(window.windowNumber)", "\(folder)/\(name).png"])
            p.waitUntilExit()
            window.orderOut(nil)
        }
        return rep
    }

    static func near(_ rep: NSBitmapImageRep, _ x: Double, _ y: Double, _ want: NSColor, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let c = rep.colorAt(x: Int(x * 2), y: Int(y * 2)) else { return XCTFail("没画到 \(why)", file: file, line: line) }
        let d = abs(c.redComponent - want.redComponent) + abs(c.greenComponent - want.greenComponent) + abs(c.blueComponent - want.blueComponent)
        XCTAssertLessThan(d, 0.25, "\(why)：\(c)", file: file, line: line)
    }

    func testFloatInEveryState() throws {
        let desk = Paint.color(0xB9CDD2)
        for s in Self.states {
            let v = FloatView()
            v.show(s)
            v.step(dt: 10)
            for _ in 0..<20 { v.step(dt: 1.0 / 60) }
            let r = try Self.paint(v, on: desk, name: "浮窗-\(s.mood.rawValue)")
            XCTAssertEqual(r.colorAt(x: 1, y: 1)?.alphaComponent, 0, "圆角外面是透的")
            Self.near(r, 200, 5, Paint.deep, "底色")
            switch s.mood {
            case .yielded: Self.near(r, 11 + 42, 11 + 24, Paint.yellow, "让开是黄面")
            case .asking: Self.near(r, 11 + 42, 11 + 24, Paint.red, "等点头是红面")
            default: break
            }
        }
    }

    /// 说到一半的长句子不能顶到按钮上，也不能换行。
    func testLongLineStopsBeforeTheButton() {
        let v = FloatView()
        v.show(Status(.stopped, String(repeating: "很长的一句话", count: 20)))
        v.layoutSubtreeIfNeeded()
        let line = v.subviews.compactMap { $0 as? NSTextField }.last!, button = v.subviews.compactMap { $0 as? NSButton }.first!
        XCTAssertLessThanOrEqual(line.frame.maxX, button.frame.minX - 8)
        XCTAssertLessThan(line.frame.height, 24)
        XCTAssertGreaterThan(button.frame.width, 64, "“接着做”比“停”宽")
        XCTAssertEqual(button.frame.maxX, FloatView.size.width - 11)
    }

    func testButtonSaysAndDoesWhatTheStateNeeds() {
        let v = FloatView()
        var pressed: [FloatButton] = []
        v.onPress = { pressed.append($0) }
        for s in Self.states {
            v.show(s)
            let b = v.subviews.compactMap { $0 as? NSButton }.first!
            XCTAssertEqual(b.attributedTitle.string, s.mood.button.title)
            b.performClick(nil)
        }
        XCTAssertEqual(pressed, Self.states.map(\.mood.button))
    }

    func testGhostInEveryPose() throws {
        let field = Paint.color(0xEDF2F3), perch = Vec(260, 300)
        func look(_ name: String, _ frames: [(GhostFrame, Bool)]) throws -> NSBitmapImageRep {
            let v = GhostView(frame: NSRect(x: 0, y: 0, width: 300, height: 330))
            var m = GhostMotion(), t = 0.0
            for (g, yielded) in frames {
                t += 1.0 / 120
                v.show(m.advance(g, isYielded: yielded, perch: perch, now: t, dt: 1.0 / 120))
            }
            return try Self.paint(v, on: field, name: "光标-\(name)")
        }
        func hold(_ pose: GhostFrame.Pose, _ p: Vec, _ n: Int, _ yielded: Bool = false) -> [(GhostFrame, Bool)] {
            Array(repeating: (GhostFrame(pose: pose, position: p), yielded), count: n)
        }
        // 尖往里一点，正好在光标肚子上。
        func belly(_ p: Vec) -> (Double, Double) { (p.x + 6, p.y + 12) }

        let end = Vec(210, 80)
        let way = (0..<36).map { i -> (GhostFrame, Bool) in
            let u = Double(i) / 35, k = u * u * u * (10 - 15 * u + 6 * u * u), from = Vec(40, 290)
            let v = 30 * u * u * (1 - u) * (1 - u) / 0.3
            return (GhostFrame(pose: .gliding, position: from + (end - from) * k, velocity: (end - from) * v), false)
        }
        let glide = try look("滑过去", way)
        Self.near(glide, belly(end).0, belly(end).1, Paint.red, "滑到了")

        let p = Vec(150, 150)
        let press = try look("按下", hold(.gliding, p, 40) + hold(.pressing, p, 14))
        Self.near(press, belly(p).0, belly(p).1, Paint.red, "按下")
        _ = try look("拎着走", hold(.gliding, p, 40) + hold(.carrying, p, 60))
        let type = try look("打字", hold(.gliding, p, 40) + hold(.typing, p, 40))
        Self.near(type, p.x, p.y + 10, Paint.red, "竖线")
        let away = try look("让开", hold(.gliding, p, 40) + hold(.away, p, 6, true))
        let yellow = (0..<600).flatMap { x in (0..<660).map { (x, $0) } }.contains { x, y in
            guard let c = away.colorAt(x: x, y: y) else { return false }
            return c.redComponent > 0.9 && c.blueComponent < 0.6 && c.greenComponent > 0.75
        }
        XCTAssertTrue(yellow, "让开时翻成黄的")
    }

    /// 真的窗口、真的屏幕节拍：叫得醒，跟得上，收了工自己歇下。会在屏幕左下角亮半秒，所以平时不跑。
    func testGhostWindowWakesAndRests() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["LIMBER_PICTURES"] == nil)
        let w = GhostWindow(), hz = Double(NSScreen.screens[0].maximumFramesPerSecond)
        var asked: [Double] = []
        let t0 = CACurrentMediaTime(), home = Vec(200, 1200)
        w.ask = { t in
            asked.append(t)
            let u = t - t0
            return (GhostFrame(pose: u < 0.6 ? .gliding : .away, position: Vec(150 + 300 * u, 1100)), false, home)
        }
        w.wake()
        XCTAssertTrue(w.isVisible)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(w.isVisible, "没东西可画了还亮着")
        let count = asked.count
        XCTAssertGreaterThan(Double(count), 0.6 * hz * 0.9)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(asked.count, count, "歇下以后不该再画")
        w.wake()
        XCTAssertTrue(w.isVisible, "歇过还能再叫醒")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        print("影子光标：\(count) 帧，先画的那一帧等了 \(Int((asked[0] - t0) * 1000)) 毫秒")
    }

    /// 浮窗不能抢用户的焦点，影子光标不能挡住用户的点击。
    func testWindowsStayOutOfTheWay() {
        let float = FloatPanel(), ghost = GhostWindow()
        XCTAssertTrue(float.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(float.canBecomeMain)
        XCTAssertTrue(ghost.ignoresMouseEvents)
        XCTAssertFalse(ghost.canBecomeKey)
        XCTAssertGreaterThan(ghost.level.rawValue, float.level.rawValue)
        XCTAssertFalse(float.isVisible)
        XCTAssertFalse(ghost.isVisible)
        // 窝在浮窗的绸带上，用的是左上角起算的坐标。
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        XCTAssertEqual(float.perch.x, float.frame.minX + 65, accuracy: 0.5)
        XCTAssertEqual(float.perch.y, top - float.frame.maxY + 27, accuracy: 0.5)
    }
}
