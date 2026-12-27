import CoreGraphics
import Foundation
import LimberCore
import LimberPerception

/// 验证三：拼图看不看得懂。画面是攒题时截的，鼠标是画上去的，路线用正式的曲线，不动真的鼠标。
enum MosaicSpike {
    static let ways: [(String, Vec)] = [("左", Vec(-1, 0)), ("右", Vec(1, 0)), ("上", Vec(0, -1)), ("下", Vec(0, 1)),
                                        ("左上", Vec(-0.7, -0.7)), ("右上", Vec(0.7, -0.7)), ("左下", Vec(-0.7, 0.7)), ("右下", Vec(0.7, 0.7))]

    private struct Case {
        var item: AimItem
        var landing: Vec
        var isHit: Bool
        var took: Int
        var result: CGImage
        var frames: [CGImage]
        var times: [Double]
        var path: [PathPoint]
        var press: PathPoint
    }

    static func run(_ models: [BackendModel]) async throws {
        let items = try AimSpike.load().filter { $0.box.w >= 20 }.shuffled()
        guard items.count >= 13 else { throw Oops("题不够，先多攒几道") }
        // 十次点偏，外加三次点中，防着它不管三七二十一都说偏了。
        let cases = try items.prefix(13).enumerated().map { try make($0.element, isHit: $0.offset >= 10) }
        let api = Responses(key: try Secret.apiKey())
        for model in models {
            for scale in [0.5, 1.0 / 3] {
                var good = 0, side = 0, fixed = 0, hits = 0, meter = Meter(), notes: [String] = [], pixels = ""
                for (i, c) in cases.enumerated() {
                    let screen = Box(0, 0, Double(c.result.width), Double(c.result.height))
                    let plan = MosaicPlan.layout(frames: MosaicPlan.pick(times: c.times, press: c.press.time), times: c.times, origin: 0,
                                                 screen: (screen.w, screen.h), scale: scale)
                    guard let m = MosaicPainter.paint(plan, frames: c.frames, times: c.times, path: c.path, presses: [c.press], screen: screen),
                          let a = Shot(m), let b = Shot(c.result) else { continue }
                    if i == 0 { try a.data.write(to: outFolder.appendingPathComponent("拼图样子-\(scale == 0.5 ? "二分之一" : "三分之一").jpg")) }
                    pixels = "\(plan.width)×\(plan.height)"
                    let r = try await api.ask(model: model, effort: .low, text: """
                        你刚才想点\(c.item.app)窗口里的“\(c.item.title)”（\(c.item.role)）。结果：点了 (\(Int(c.landing.x)),\(Int(c.landing.y)))，用时 \(c.took) 毫秒。变化：界面没有变化。
                        后面两张图依次是过程拼图和结果图。对照着看点中了没有。没点中就说落点在目标的哪一边，再给出应该点的坐标。
                        """, pictures: [a, b], tool: tool)
                    if let u = r.usage { meter.add(u, model: model, priority: true) }
                    let said = r.arguments?["landed"]?.string ?? "没回答"
                    if c.isHit {
                        if said == "点中了" { hits += 1 }
                        continue
                    }
                    let off = c.landing - c.item.box.center
                    let sideOK = ways.first { $0.0 == said }.map { ($0.1.x * off.x + $0.1.y * off.y) / off.length / $0.1.length > 0.64 } ?? false
                    let p = Vec(r.arguments?["x"]?.number ?? -1, r.arguments?["y"]?.number ?? -1), fixOK = c.item.box.inset(by: -2).contains(p)
                    side += sideOK ? 1 : 0
                    fixed += fixOK ? 1 : 0
                    if sideOK, fixOK { good += 1 } else {
                        notes.append("“\(c.item.title)” 偏了 (\(Int(off.x)),\(Int(off.y)))，它说在\(said)，\(fixOK ? "修对了" : "修正后还差 \(Int(c.item.box.center.distance(to: p))) 点")")
                    }
                }
                say(String(format: "%@，每格 %@（整张 %@）：答对 %d/10（方向对 %d，修得准 %d），点中的认出 %d/3，花了 $%.3f",
                           model.displayName, scale == 0.5 ? "1/2" : "1/3", pixels, good, side, fixed, hits, meter.dollars))
                notes.forEach { say("    \($0)") }
            }
        }
    }

    private static let tool: JSON = [
        "type": "function", "name": "report", "description": "说清楚刚才那一下点到了哪", "strict": true,
        "parameters": ["type": "object", "additionalProperties": false, "required": ["landed", "x", "y"], "properties": [
            "landed": ["type": "string", "enum": .array((["点中了"] + ways.map(\.0)).map(JSON.string)), "description": "落点在目标的哪一边；点中了就选点中了"],
            "x": ["type": "number", "description": "应该点的横坐标，整屏的点坐标"], "y": ["type": "number", "description": "应该点的纵坐标"]]]]

    private static func make(_ item: AimItem, isHit: Bool) throws -> Case {
        let base = try AimSpike.image(item), screen = Box(0, 0, Double(base.width), Double(base.height)), c = item.box.center
        var landing = c
        if !isHit {
            // 落在目标外面 12 到 60 点。
            repeat {
                let w = ways.randomElement()!.1, reach = Double.random(in: 12...60)
                landing = c + Vec(w.x * (item.box.w / 2 + reach), w.y * (item.box.h / 2 + reach))
            } while !screen.inset(by: 20).contains(landing)
        }
        var start = c
        while start.distance(to: landing) < 260 { start = Vec(.random(in: 60...(screen.w - 60)), .random(in: 60...(screen.h - 60))) }
        let tune = MotionTuning(), d = tune.duration(distance: start.distance(to: landing), targetWidth: 40)
        let glide = Glide(from: .resting(at: start), to: landing, duration: d, bow: tune.bow(from: start, to: landing))
        let press = PathPoint(time: d + 0.017, position: landing), end = d + 0.30
        let path = stride(from: 0, through: d, by: 1.0 / 120).map { PathPoint(time: $0, position: glide.at($0).position) } + [PathPoint(time: d, position: landing)]
        let times = Array(stride(from: -1.0 / 15, through: end, by: 1.0 / 15))
        let frames = times.map { t in cursor(on: base, at: t <= 0 ? start : glide.at(t).position) }
        return Case(item: item, landing: landing, isHit: isHit, took: Int((d + 0.067) * 1000), result: cursor(on: base, at: landing),
                    frames: frames, times: times, path: path, press: press)
    }

    /// 录屏里本来就带光标，这里画一个差不多的。
    private static func cursor(on image: CGImage, at p: Vec) -> CGImage {
        let g = MosaicPainter.canvas(image.width, image.height)!
        MosaicPainter.draw(image, in: Box(0, 0, Double(image.width), Double(image.height)), on: g)
        g.translateBy(x: p.x, y: p.y)
        g.addLines(between: [(0, 0), (0, 17), (4, 13), (6.5, 19), (9, 18), (6.5, 12), (12, 12)].map { CGPoint(x: $0.0, y: $0.1) })
        g.closePath()
        g.setFillColor(CGColor(gray: 0, alpha: 1))
        g.setStrokeColor(CGColor(gray: 1, alpha: 1))
        g.setLineWidth(1.2)
        g.drawPath(using: .fillStroke)
        return g.makeImage()!
    }
}
