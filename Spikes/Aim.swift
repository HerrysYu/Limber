import AppKit
import ApplicationServices
import Foundation
import LimberCore
import LimberOperator
import LimberPerception
import ScreenCaptureKit
import Vision

/// 一道题：一张整屏的图，和要点的那个东西在哪。
struct AimItem: Codable {
    var file: String
    var app: String
    var role: String
    var title: String
    var box: Box
}

/// 验证二：点得准不准。先在本机攒题，用户看过、点了头，才传出去。
enum AimSpike {
    static let folder = outFolder.appendingPathComponent("aim")
    /// 密码类的应用不拍。还有别的不想拍，把 bundle id 写进 `LIMBER_SKIP_APPS`，用逗号隔开。
    static let skip = Set(["com.apple.Passwords", "com.apple.keychainaccess", "com.agilebits.onepassword7", "com.1password.1password",
                           "com.bitwarden.desktop"] + (ProcessInfo.processInfo.environment["LIMBER_SKIP_APPS"] ?? "").split(separator: ",").map(String.init))
    /// 图上看不出叫这个名字的，考了不公平。
    static let murky: Set<String> = ["document actions", "Bundle Contents", "language", "elements"]
    /// 在本机认一遍图上的字，露出 key 的不要：传出去就得作废。
    private static func showsKey(_ i: CGImage) -> Bool {
        let r = VNRecognizeTextRequest()
        (r.recognitionLanguages, r.usesLanguageCorrection) = (["en-US", "zh-Hans"], false)
        // 认不了字就当有，宁可少一个窗口。
        guard (try? VNImageRequestHandler(cgImage: i).perform([r])) != nil else { return true }
        let text = (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        return text.range(of: #"(^|[^a-z])sk-|gh[pos]_|api[ _-]?key|secret key|密钥|private key"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func capture(_ w: SCWindow, scale: Double) async -> CGImage? {
        let c = SCStreamConfiguration()
        (c.width, c.height, c.showsCursor, c.ignoreShadowsSingleWindow) = (Int(w.frame.width * scale), Int(w.frame.height * scale), false, true)
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c)
    }

    static func load() throws -> [AimItem] {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent("items.json")) else { throw Oops("还没有题，先跑：swift run Spikes collect") }
        return try JSONDecoder().decode([AimItem].self, from: d)
    }

    static func image(_ item: AimItem) throws -> CGImage {
        guard let s = CGImageSourceCreateWithURL(folder.appendingPathComponent(item.file) as CFURL, nil),
              let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { throw Oops("读不出 \(item.file)") }
        return i
    }

    private typealias Scene = (app: String, window: SCWindow, picture: CGImage, targets: [(role: String, title: String, box: Box)])

    /// 眼前桌面上能拍的窗口，每个应用最多两个，免得题都出在它身上。
    private static func scenes(_ bounds: CGRect) async throws -> [Scene] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter { w in
            guard let app = w.owningApplication, w.windowLayer == 0, !skip.contains(app.bundleIdentifier) else { return false }
            return w.frame.width >= 480 && w.frame.height >= 320 && w.frame.width <= bounds.width && w.frame.height <= bounds.height
        }
        // 应用太少就先不读，多半是用户在看全屏的东西，别的桌面上的窗口读不到。
        guard Set(windows.map { $0.owningApplication!.bundleIdentifier }).count >= 5 else { return [] }
        var pool: [Scene] = []
        for w in windows {
            let name = w.owningApplication!.applicationName
            guard pool.filter({ $0.app == name }).count < 2 else { continue }
            let (targets, why) = Reader.targets(in: w)
            guard targets.count >= 2 else {
                say("  \(name)：没用上，\(why ?? "只读到 \(targets.count) 个")")
                continue
            }
            // 认字要用两倍大的图，小字才认得准。
            guard let big = await capture(w, scale: 2), let i = await capture(w, scale: 1) else { continue }
            if showsKey(big) {
                say("  \(name)：窗口里有 key 的字样，跳过")
                continue
            }
            pool.append((name, w, i, targets))
            say("  \(name)：能当题的有 \(targets.count) 个")
        }
        return pool
    }

    static func collect(_ want: Int = 30) async throws {
        let bounds = CGDisplayBounds(CGMainDisplayID()), size = (w: Int(bounds.width), h: Int(bounds.height)), start = now()
        var pool: [Scene] = []
        while Set(pool.map(\.app)).count < 5 {
            guard now() - start < 1200 else { throw Oops("等了 20 分钟，桌面上一直没有五个能用的应用。") }
            try await Task.sleep(for: .seconds(2))
            pool = try await scenes(bounds)
        }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // 应用轮着来，同一个应用再轮窗口。
        let apps = Dictionary(grouping: pool.indices, by: { pool[$0].app }).values.sorted { $0[0] < $1[0] }
        var items: [AimItem] = [], used: Set<String> = [], turn = 0
        while items.count < want, turn < want * 8 {
            let own = apps[turn % apps.count], n = own[(turn / apps.count) % own.count], one = pool[n]
            turn += 1
            guard let t = one.targets.filter({ !used.contains("\(n)/\($0.title)") }).randomElement() else { continue }
            used.insert("\(n)/\(t.title)")
            // 窗口叠着摆，要点的那个在最上面，和平时的桌面差不多。后面只放别的应用，免得同一个名字出现两遍。
            let g = MosaicPainter.canvas(size.w, size.h)!
            g.setFillColor(CGColor(srgbRed: 0.72, green: 0.80, blue: 0.83, alpha: 1))
            g.fill(CGRect(x: 0, y: 0, width: size.w, height: size.h))
            for back in pool.indices.filter({ pool[$0].app != one.app }).shuffled().prefix(2) { MosaicPainter.draw(pool[back].picture, in: spot(pool[back].window, bounds), on: g) }
            let place = spot(one.window, bounds)
            MosaicPainter.draw(one.picture, in: place, on: g)
            guard let image = g.makeImage(), let shot = Shot(image) else { continue }
            let file = String(format: "%02d.jpg", items.count + 1)
            try shot.data.write(to: folder.appendingPathComponent(file))
            items.append(AimItem(file: file, app: one.app, role: t.role, title: t.title,
                                 box: Box(place.x + t.box.x, place.y + t.box.y, t.box.w, t.box.h)))
        }
        try JSONEncoder().encode(items).write(to: folder.appendingPathComponent("items.json"))
        try sheet(items, size)
        say("攒了 \(items.count) 道题，来自 \(Set(items.map(\.app)).count) 个应用。都还在本机，没有传出去。")
        say("一览图：\(folder.appendingPathComponent("一览.jpg").path)")
    }

    /// 窗口在主屏上的位置。不在主屏的挪进来。
    private static func spot(_ w: SCWindow, _ screen: CGRect) -> Box {
        let f = w.frame
        return Box(min(max(f.minX - screen.minX, 0), screen.width - f.width).rounded(),
                   min(max(f.minY - screen.minY, 24), max(24, screen.height - f.height)).rounded(), f.width.rounded(), f.height.rounded())
    }

    /// 改过 `items.json` 之后重画一览图，不重截。
    static func redraw() throws {
        let items = try load()
        guard let first = items.first else { return }
        let i = try image(first)
        try sheet(items, (i.width, i.height))
        say("重画好了，\(items.count) 道题：\(folder.appendingPathComponent("一览.jpg").path)")
    }

    /// 给用户过目的一览图，要点的地方画了红框。
    private static func sheet(_ items: [AimItem], _ size: (w: Int, h: Int)) throws {
        let cw = 640.0, ch = cw * Double(size.h) / Double(size.w), rows = (items.count + 4) / 5
        guard let g = MosaicPainter.canvas(Int(cw) * 5, Int(ch) * rows) else { return }
        for (i, item) in items.enumerated() {
            let b = Box(Double(i % 5) * cw, Double(i / 5) * ch, cw, ch), k = cw / Double(size.w)
            MosaicPainter.draw(try image(item), in: b, on: g)
            g.setStrokeColor(CGColor(srgbRed: 1, green: 0, blue: 0.2, alpha: 1))
            g.stroke(CGRect(x: b.x + item.box.x * k, y: b.y + item.box.y * k, width: item.box.w * k, height: item.box.h * k).insetBy(dx: -3, dy: -3), width: 3)
        }
        if let i = g.makeImage(), let s = Shot(i) { try s.data.write(to: folder.appendingPathComponent("一览.jpg")) }
    }

    static func run(_ setups: [(BackendModel, Preferences.Effort)]) async throws {
        let items = try load(), api = Responses(key: try Secret.apiKey())
        for (model, effort) in setups {
            var hits = 0, waits: [Double] = [], misses: [String] = [], meter = Meter()
            for item in items {
                guard let shot = Shot(try image(item)) else { continue }
                let t = now()
                let r = try await api.ask(model: model, effort: effort,
                                          text: "这是整个屏幕的截图，\(shot.width)×\(shot.height)。最前面是\(item.app)的窗口。点一下“\(item.title)”（\(item.role)）。",
                                          pictures: [shot], tool: Toolbox.definitions.first { $0["name"]?.string == "click" }!)
                waits.append(now() - t)
                if let u = r.usage { meter.add(u, model: model, priority: true) }
                guard let x = r.arguments?["x"]?.number, let y = r.arguments?["y"]?.number else {
                    misses.append("\(item.file) 没给坐标")
                    continue
                }
                if item.box.inset(by: -2).contains(Vec(x, y)) { hits += 1 } else {
                    misses.append("\(item.file) “\(item.title)” 差 \(Int(item.box.center.distance(to: Vec(x, y)))) 点")
                }
            }
            say(String(format: "%@（强度 %@）：中 %d/%d，中位 %.0f 毫秒，花了 $%.3f", model.displayName, effort.rawValue, hits, items.count, (percentile(waits, 0.5) ?? 0) * 1000, meter.dollars))
            misses.forEach { say("    \($0)") }
        }
    }
}

/// 从别的应用的窗口里挑能当题的元素。只在攒题时用，正式的读界面在 `Perception`。
private enum Reader {
    static let roles = ["AXButton": "按钮", "AXCheckBox": "复选框", "AXRadioButton": "单选按钮", "AXPopUpButton": "弹出菜单", "AXMenuButton": "菜单按钮",
                        "AXTextField": "文本框", "AXLink": "链接", "AXTab": "标签页", "AXStaticText": "文字"]

    static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func box(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// 读不到的时候说清楚为什么。
    static func targets(in w: SCWindow) -> (found: [(role: String, title: String, box: Box)], why: String?) {
        guard let pid = w.owningApplication?.processID else { return ([], "找不到进程") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let all = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        // 几个窗口会叠在同一个位置，只看位置会认错，标题也要对上。
        let same = all.filter { e in
            guard let b = box(e), abs(b.minX - w.frame.minX) < 3, abs(b.minY - w.frame.minY) < 3, abs(b.width - w.frame.width) < 3 else { return false }
            // 无障碍给的标题常常多一截，比如 Chrome 会在后面加上自己的名字。
            let mine = value(e, kAXTitleAttribute) as? String ?? "", theirs = w.title ?? ""
            return mine == theirs || (!mine.isEmpty && !theirs.isEmpty && (mine.hasPrefix(theirs) || theirs.hasPrefix(mine)))
        }
        guard same.count == 1, let window = same.first else { return ([], "无障碍给了 \(all.count) 个窗口，对上的有 \(same.count) 个") }
        var found: [(role: String, title: String, box: Box)] = [], everything: [String] = [], left = 1500
        func walk(_ e: AXUIElement, _ clip: CGRect, _ depth: Int) {
            guard left > 0, depth < 40 else { return }
            left -= 1
            let frame = box(e) ?? clip, seen = frame.intersection(clip)
            guard !seen.isNull, seen.width >= 8, seen.height >= 8 else { return }
            if let role = value(e, kAXRoleAttribute) as? String, let name = roles[role] {
                let texts = [kAXTitleAttribute, kAXDescriptionAttribute, role == "AXStaticText" ? kAXValueAttribute : kAXPlaceholderValueAttribute]
                    .compactMap { value(e, $0) as? String }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                if let t = texts.first(where: { !$0.isEmpty }) { everything.append(t) }
                if let t = texts.first(where: { !$0.isEmpty }), (role == "AXStaticText" ? 2...24 : 1...24).contains(t.count), !t.contains("\n"),
                   seen.width >= frame.width - 1, seen.height >= frame.height - 1, frame.width <= 420, frame.height <= 80, frame.height >= 12 {
                    found.append((name, t, Box(frame.minX - w.frame.minX, frame.minY - w.frame.minY, frame.width, frame.height)))
                }
            }
            for c in value(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(c, seen, depth + 1) }
        }
        walk(window, w.frame, 0)
        // 这几个字在窗口里出现不止一处，就分不清要点哪个，不当题。
        return (found.filter { t in everything.filter { $0.contains(t.title) }.count == 1 && !AimSpike.murky.contains(t.title) }, nil)
    }
}

/// 直接问后台模型，不经过语音会话。只在验证里用。
struct Responses {
    var key: String

    struct Reply { var arguments: JSON?; var usage: TokenUsage? }

    /// 必须用这个工具回答。
    func ask(model: BackendModel, effort: Preferences.Effort, text: String, pictures: [Shot], tool: JSON) async throws -> Reply {
        var content: [JSON] = [["type": "input_text", "text": .string(text)]]
        content += pictures.map { ["type": "input_image", "image_url": .string("data:\($0.mime);base64," + $0.data.base64EncodedString()), "detail": "original"] }
        let body: JSON = ["model": .string(model.rawValue), "instructions": .string(Prompts.backend), "reasoning": ["effort": .string(effort.rawValue)],
                          "service_tier": "priority", "store": false, "tools": [tool],
                          "tool_choice": ["type": "function", "name": tool["name"] ?? .null],
                          "input": [["type": "message", "role": "user", "content": .array(content)]]]
        var r = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!, timeoutInterval: 90)
        r.httpMethod = "POST"
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(body.text.utf8)
        let (data, response) = try await URLSession.shared.data(for: r)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let j = JSON.parse(data) else {
            throw Oops("HTTP \(code)：\(JSON.parse(data)?["error"]?["message"]?.string ?? "没说原因")")
        }
        let call = j["output"]?.array?.first { $0["type"]?.string == "function_call" }
        let u = j["usage"]
        return Reply(arguments: call?["arguments"]?.string.flatMap(JSON.parse),
                     usage: u?["input_tokens"]?.int.map { TokenUsage(input: $0, cached: u?["input_tokens_details"]?["cached_tokens"]?.int ?? 0, output: u?["output_tokens"]?.int ?? 0) })
    }
}
