import ApplicationServices
import Foundation
import LimberCore

/// 所有 AX IPC 都在这条串行队列上执行。
final class AXReader: @unchecked Sendable {
    private let front: @Sendable () -> FrontApp
    private let isBlocked: @Sendable (String) -> Bool
    private let screen: @Sendable () -> Box
    private let queue = DispatchQueue(label: "limber.perception.ax", qos: .userInitiated)
    private let tree = UITreeReader()

    init(front: @escaping @Sendable () -> FrontApp,
         isBlocked: @escaping @Sendable (String) -> Bool,
         screen: @escaping @Sendable () -> Box) {
        self.front = front
        self.isBlocked = isBlocked
        self.screen = screen
    }

    func readUI(expand: Int?) async -> UIReading {
        await onQueue(fallback: .empty) { request in
            let readDeadline = ProcessInfo.processInfo.systemUptime + UITreeReader.traversalBudget
            let app = self.front()
            guard Self.usable(app) else { return .empty }
            if self.isBlocked(app.bundleID) {
                // 只返回用户允许露出的应用标识，不提示截图兜底。
                return UIReading(appName: app.name, bundleID: app.bundleID, windowTitle: "", elements: [])
            }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed() else { return .empty }
            let application = AXUIElementCreateApplication(app.pid)
            guard Self.elementBelongs(application, to: app, allowed: { context.isAllowed() }) else { return .empty }

            let selection = self.selectWindow(application, app: app, context: context, deadline: readDeadline)
            var root = selection.node
            if root == nil, selection.emptyWindowList, request.isActive, context.isAllowed() {
                Thread.sleep(forTimeInterval: min(0.2, max(0, readDeadline - ProcessInfo.processInfo.systemUptime)))
                guard request.isActive, context.isAllowed() else { return .empty }
                root = self.selectWindow(application, app: app, context: context, deadline: readDeadline).node
            }
            guard let root, context.isAllowed() else {
                return UIReading(appName: app.name, bundleID: app.bundleID, windowTitle: "", elements: [], isPoor: true)
            }

            let bounds = self.screen()
            if let expand {
                guard let target = self.tree.node(for: expand) as? AXTreeNodeProxy, target.matches(app),
                      self.tree.isInWindow(expand, root.identity),
                      let windowHeader = root.header(timeout: { min(0.15, max(0, readDeadline - ProcessInfo.processInfo.systemUptime)) },
                                                     allowed: { context.isAllowed() }),
                      !windowHeader.isHidden, context.isAllowed() else {
                    return UIReading(appName: app.name, bundleID: app.bundleID, windowTitle: "", elements: [], isPoor: true)
                }
                let reading = self.tree.read(root: target, appName: app.name, bundleID: app.bundleID,
                                             screen: bounds, windowFrame: windowHeader.frame,
                                             budget: max(0, readDeadline - ProcessInfo.processInfo.systemUptime), pruneMissing: false,
                                             allowed: { context.isAllowed() }, windowTitleOverride: windowHeader.title ?? "",
                                             windowIdentity: root.identity, defaultButton: windowHeader.defaultButton)
                return context.isAllowed() ? reading : .empty
            }

            var reading = self.tree.read(root: root, appName: app.name, bundleID: app.bundleID,
                                         screen: bounds,
                                         budget: max(0, readDeadline - ProcessInfo.processInfo.systemUptime),
                                         allowed: { context.isAllowed() })
            if reading.elements.isEmpty, reading.omitted == 0, request.isActive, context.isAllowed() {
                let fallbackDeadline = ProcessInfo.processInfo.systemUptime + 0.8
                // 两种开关互不短路。支持写入但未声明 settable 的 Electron 也会被尝试。
                _ = self.setFlag(application, app: app, name: "AXManualAccessibility", enabled: true,
                                 context: context, deadline: fallbackDeadline)
                let enabledEnhanced = self.setFlag(application, app: app, name: "AXEnhancedUserInterface",
                                                   enabled: true, context: context, deadline: fallbackDeadline)
                defer {
                    if enabledEnhanced {
                        _ = self.setFlag(application, app: app, name: "AXEnhancedUserInterface", enabled: false,
                                         context: context, cleanup: true)
                    }
                }
                let stop = fallbackDeadline
                while request.isActive, context.isAllowed(), ProcessInfo.processInfo.systemUptime < stop {
                    Thread.sleep(forTimeInterval: min(0.1, max(0, stop - ProcessInfo.processInfo.systemUptime)))
                    guard request.isActive, context.isAllowed() else { break }
                    let remaining = max(0, stop - ProcessInfo.processInfo.systemUptime)
                    guard remaining > 0 else { break }
                    reading = self.tree.read(root: root, appName: app.name, bundleID: app.bundleID,
                                             screen: bounds, budget: min(0.1, remaining),
                                             pruneMissing: false, allowed: { context.isAllowed() })
                    if !reading.elements.isEmpty { break }
                }
            }
            return context.isAllowed() ? reading : .empty
        }
    }

    func check(_ seen: UIElement) async -> ElementCheck {
        await onQueue(fallback: .gone) { request in
            let app = self.front()
            guard Self.usable(app), !self.isBlocked(app.bundleID),
                  let node = self.tree.node(for: seen.id) as? AXTreeNodeProxy, node.matches(app) else { return .gone }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed(), let window = self.selectWindow(AXUIElementCreateApplication(app.pid), app: app,
                                                                      context: context).node,
                  self.tree.isInWindow(seen.id, window.identity),
                  let current = self.tree.element(node, screen: self.screen(), window: window.identity,
                                                  allowed: { context.isAllowed() }),
                  context.isAllowed() else { return .gone }
            return ElementCheck.compare(seen, current)
        }
    }

    func element(at point: Vec, in app: FrontApp) async -> UIElement? {
        await onQueue(fallback: nil) { request in
            guard Self.usable(app), !self.isBlocked(app.bundleID), self.screen().contains(point) else { return nil }
            let context = self.context(app, requireFront: false, request: request)
            guard context.isAllowed() else { return nil }
            let application = AXUIElementCreateApplication(app.pid)
            guard Self.elementBelongs(application, to: app, allowed: { context.isAllowed() }),
                  let hit = self.copyElementAtPosition(application, point: point, app: app, context: context),
                  let node = self.node(hit, app: app, timeout: { 0.15 }, allowed: { context.isAllowed() }),
                  context.isAllowed() else { return nil }
            let windowValue = self.copyAttribute(hit, name: "AXWindow", app: app, timeout: { 0.15 },
                                                 allowed: { context.isAllowed() })
            let window = windowValue.error == .success
                ? windowValue.value.flatMap(Self.axElement).flatMap { self.node($0, app: app, timeout: { 0.15 }, allowed: { context.isAllowed() }) }
                : nil
            return self.tree.element(node, screen: self.screen(), window: window?.identity,
                                     allowed: { context.isAllowed() })
        }
    }

    func press(_ id: Int) async -> Bool {
        await onQueue(fallback: false) { request in
            let app = self.front()
            guard Self.usable(app), !self.isBlocked(app.bundleID),
                  let node = self.tree.node(for: id) as? AXTreeNodeProxy, node.matches(app) else { return false }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed(),
                  let window = self.selectWindow(AXUIElementCreateApplication(app.pid), app: app, context: context).node,
                  self.tree.isInWindow(id, window.identity) else { return false }
            guard context.isAllowed(), let header = node.header(timeout: { 0.8 }, allowed: { context.isAllowed() }),
                  header.roleKnown, header.isEnabled, header.actions.contains("AXPress"),
                  node.prepare(timeout: { 0.8 }, allowed: { context.isAllowed() }), context.isAllowed() else { return false }
            let result = AXUIElementPerformAction(node.element, "AXPress" as CFString)
            return result == .success
        }
    }

    func setText(_ id: Int, _ text: String) async -> Bool {
        await onQueue(fallback: false) { request in
            let app = self.front()
            guard Self.usable(app), !self.isBlocked(app.bundleID),
                  let node = self.tree.node(for: id) as? AXTreeNodeProxy, node.matches(app) else { return false }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed(),
                  let window = self.selectWindow(AXUIElementCreateApplication(app.pid), app: app, context: context).node,
                  self.tree.isInWindow(id, window.identity) else { return false }
            guard context.isAllowed(), let header = node.header(timeout: { 0.8 }, allowed: { context.isAllowed() }),
                  header.roleKnown, header.subroleKnown, !UITreeReader.isSecure(header), UITreeReader.editable(header),
                  node.valueIsSettable(timeout: { 0.8 }, allowed: { context.isAllowed() }),
                  node.prepare(timeout: { 0.8 }, allowed: { context.isAllowed() }), context.isAllowed() else { return false }
            let result = AXUIElementSetAttributeValue(node.element, "AXValue" as CFString, text as CFString)
            return result == .success
        }
    }

    func focus(_ id: Int) async -> Bool {
        await onQueue(fallback: false) { request in
            let app = self.front()
            guard Self.usable(app), !self.isBlocked(app.bundleID),
                  let node = self.tree.node(for: id) as? AXTreeNodeProxy, node.matches(app) else { return false }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed(),
                  let window = self.selectWindow(AXUIElementCreateApplication(app.pid), app: app, context: context).node,
                  self.tree.isInWindow(id, window.identity) else { return false }
            guard context.isAllowed(), let header = node.header(timeout: { 0.8 }, allowed: { context.isAllowed() }),
                  header.roleKnown, header.subroleKnown, !UITreeReader.isSecure(header),
                  node.prepare(timeout: { 0.8 }, allowed: { context.isAllowed() }), context.isAllowed() else { return false }
            let result = AXUIElementSetAttributeValue(node.element, "AXFocused" as CFString, kCFBooleanTrue)
            return result == .success
        }
    }

    func focusToken() async -> String? {
        await onQueue(fallback: nil) { request in
            let app = self.front()
            guard Self.usable(app), !self.isBlocked(app.bundleID) else { return nil }
            let context = self.context(app, requireFront: true, request: request)
            guard context.isAllowed() else { return nil }
            let application = AXUIElementCreateApplication(app.pid)
            guard Self.elementBelongs(application, to: app, allowed: { context.isAllowed() }),
                  let window = self.selectWindow(application, app: app, context: context).node else { return nil }
            let result = self.copyAttribute(application, name: "AXFocusedUIElement", app: app,
                                            timeout: { 0.8 }, allowed: { context.isAllowed() })
            guard result.error == .success, let raw = result.value,
                  let element = Self.axElement(raw),
                  let node = self.node(element, app: app, timeout: { 0.8 }, allowed: { context.isAllowed() }),
                  let id = self.tree.id(for: node, window: window.identity), context.isAllowed() else { return nil }
            return "\(app.pid):\(app.bundleID):\(id)"
        }
    }

    private func context<T>(_ app: FrontApp, requireFront: Bool, request: AXRequestGate<T>) -> AXContext {
        AXContext(app: app, requireFront: requireFront, front: front, isBlocked: isBlocked,
                  requestIsActive: { request.isActive })
    }

    private func selectWindow(_ application: AXUIElement, app: FrontApp, context: AXContext,
                              deadline totalDeadline: TimeInterval? = nil) -> WindowSelection {
        let deadline = min(ProcessInfo.processInfo.systemUptime + 0.15, totalDeadline ?? .infinity)
        for name in ["AXFocusedWindow", "AXMainWindow"] {
            guard context.isAllowed(), deadline > ProcessInfo.processInfo.systemUptime else {
                return WindowSelection(node: nil, emptyWindowList: false)
            }
            let result = copyAttribute(application, name: name, app: app,
                                       timeout: { deadline - ProcessInfo.processInfo.systemUptime },
                                       allowed: { context.isAllowed() })
            if result.error == .success, let raw = result.value, let element = Self.axElement(raw),
               let node = self.visibleWindow(element, app: app,
                                             timeout: { deadline - ProcessInfo.processInfo.systemUptime },
                                             context: context) {
                return WindowSelection(node: node, emptyWindowList: false)
            }
            if result.error == .cannotComplete || result.error == .apiDisabled { break }
        }
        guard context.isAllowed(), deadline > ProcessInfo.processInfo.systemUptime else {
            return WindowSelection(node: nil, emptyWindowList: false)
        }
        let result = copyAttribute(application, name: "AXWindows", app: app,
                                   timeout: { deadline - ProcessInfo.processInfo.systemUptime },
                                   allowed: { context.isAllowed() })
        guard result.error == .success, let raw = result.value,
              let values = Self.array(raw), context.isAllowed() else {
            return WindowSelection(node: nil, emptyWindowList: false)
        }
        guard !values.isEmpty else { return WindowSelection(node: nil, emptyWindowList: true) }
        for raw in values {
            guard let element = Self.axElement(raw) else { continue }
            if let node = self.visibleWindow(element, app: app,
                                             timeout: { deadline - ProcessInfo.processInfo.systemUptime },
                                             context: context) {
                return WindowSelection(node: node, emptyWindowList: false)
            }
        }
        return WindowSelection(node: nil, emptyWindowList: false)
    }

    private func visibleWindow(_ element: AXUIElement, app: FrontApp, timeout: () -> TimeInterval,
                               context: AXContext) -> AXTreeNodeProxy? {
        let allowed = { context.isAllowed() }
        guard let node = self.node(element, app: app, timeout: timeout, allowed: allowed) else { return nil }
        let hidden = copyAttribute(element, name: "AXHidden", app: app, timeout: timeout, allowed: allowed)
        if hidden.error == .attributeUnsupported || hidden.error == .noValue { return node }
        guard hidden.error == .success, let value = hidden.value, let isHidden = Self.boolean(value), !isHidden else { return nil }
        return node
    }

    private func setFlag(_ application: AXUIElement, app: FrontApp, name: String, enabled: Bool,
                         context: AXContext, deadline: TimeInterval? = nil, cleanup: Bool = false) -> Bool {
        let allowed = { context.isAllowed(checkFront: !cleanup, checkCancellation: !cleanup, checkBlocked: !cleanup) }
        let timeout = { min(0.8, cleanup ? 0.8 : (deadline ?? (ProcessInfo.processInfo.systemUptime + 0.8)) - ProcessInfo.processInfo.systemUptime) }
        guard allowed(), Self.pidMatches(application, app: app), setTimeout(application, seconds: timeout()) else { return false }
        if cleanup {
            return AXUIElementSetAttributeValue(application, name as CFString, kCFBooleanFalse) == .success
        }
        let current = copyAttribute(application, name: name, app: app, timeout: timeout, allowed: allowed)
        if current.error == .success, Self.boolean(current.value) == enabled { return false }
        guard allowed(), Self.pidMatches(application, app: app), setTimeout(application, seconds: timeout()) else { return false }
        let value: CFTypeRef = enabled ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(application, name as CFString, value) == .success
    }

    private func copyAttribute(_ element: AXUIElement, name: String, app: FrontApp, timeout: () -> TimeInterval,
                               allowed: () -> Bool) -> AttributeRead {
        guard allowed(), Self.pidMatches(element, app: app), setTimeout(element, seconds: timeout()) else {
            return AttributeRead(error: .cannotComplete, value: nil)
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard allowed() else {
            return AttributeRead(error: .cannotComplete, value: nil)
        }
        return AttributeRead(error: error, value: value)
    }

    private func copyElementAtPosition(_ application: AXUIElement, point: Vec, app: FrontApp,
                                       context: AXContext) -> AXUIElement? {
        let allowed = { context.isAllowed() }
        guard allowed(), Self.pidMatches(application, app: app), setTimeout(application, seconds: 0.15) else { return nil }
        var hit: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit)
        guard result == .success, allowed(), let hit, Self.pidMatches(hit, app: app) else { return nil }
        return hit
    }

    private func node(_ element: AXUIElement, app: FrontApp, timeout: () -> TimeInterval,
                      allowed: () -> Bool) -> AXTreeNodeProxy? {
        guard allowed(), Self.pidMatches(element, app: app), setTimeout(element, seconds: timeout()) else { return nil }
        return AXTreeNodeProxy(element: element, app: app)
    }

    private func setTimeout(_ element: AXUIElement, seconds: TimeInterval) -> Bool {
        let value = min(0.8, seconds)
        guard value > 0.001 else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(value)) == .success
    }

    private static func elementBelongs(_ element: AXUIElement, to app: FrontApp, allowed: () -> Bool) -> Bool {
        allowed() && pidMatches(element, app: app) && allowed()
    }

    private static func pidMatches(_ element: AXUIElement, app: FrontApp) -> Bool {
        var pid: pid_t = 0
        let result = AXUIElementGetPid(element, &pid)
        return result == .success && pid == app.pid && pid != getpid()
    }

    private static func usable(_ app: FrontApp) -> Bool {
        app.pid > 0 && app.pid != getpid() && !app.bundleID.isEmpty
    }

    fileprivate static func axElement(_ value: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    fileprivate static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }

    fileprivate static func axError(_ value: CFTypeRef?) -> AXError? {
        guard let value, let wrapped = axValue(value), AXValueGetType(wrapped) == .axError else { return nil }
        var error = AXError.success
        return AXValueGetValue(wrapped, .axError, &error) ? error : nil
    }

    fileprivate static func string(_ value: CFTypeRef?) -> String? {
        guard let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return unsafeBitCast(value, to: CFString.self) as String
    }

    fileprivate static func boolean(_ value: CFTypeRef?) -> Bool? {
        guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }

    fileprivate static func array(_ value: CFTypeRef) -> [CFTypeRef]? {
        guard CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        let objects = unsafeBitCast(value, to: NSArray.self) as [AnyObject]
        return objects.map { $0 }
    }

    private func onQueue<T>(fallback: T, operation: @escaping (AXRequestGate<T>) -> T) async -> T {
        let request = AXRequestGate(fallback: fallback)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.install(continuation)
                queue.async {
                    guard request.isActive else { return }
                    request.finish(operation(request))
                }
            }
        } onCancel: {
            request.cancel()
        }
    }
}

private struct AttributeRead {
    var error: AXError
    var value: CFTypeRef?
}

private struct WindowSelection {
    var node: AXTreeNodeProxy?
    var emptyWindowList: Bool
}

private final class AXContext {
    let app: FrontApp
    private let requireFront: Bool
    private let front: @Sendable () -> FrontApp
    private let isBlocked: @Sendable (String) -> Bool
    private let requestIsActive: () -> Bool

    init(app: FrontApp, requireFront: Bool, front: @escaping @Sendable () -> FrontApp,
         isBlocked: @escaping @Sendable (String) -> Bool, requestIsActive: @escaping () -> Bool) {
        self.app = app
        self.requireFront = requireFront
        self.front = front
        self.isBlocked = isBlocked
        self.requestIsActive = requestIsActive
    }

    func isAllowed(checkFront: Bool = true, checkCancellation: Bool = true, checkBlocked: Bool = true) -> Bool {
        guard Self.usable(app), (!checkBlocked || !isBlocked(app.bundleID)),
              (!checkCancellation || requestIsActive()) else { return false }
        guard requireFront && checkFront else { return true }
        let current = front()
        return current.pid == app.pid && current.bundleID == app.bundleID
    }

    private static func usable(_ app: FrontApp) -> Bool {
        app.pid > 0 && app.pid != getpid() && !app.bundleID.isEmpty
    }
}

private final class AXRequestGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let fallback: Value
    private var continuation: CheckedContinuation<Value, Never>?
    private var cancelled = false
    private var completed = false

    init(fallback: Value) { self.fallback = fallback }

    var isActive: Bool { lock.withLock { !cancelled && !completed } }

    func install(_ value: CheckedContinuation<Value, Never>) {
        let shouldResume = lock.withLock { () -> Bool in
            if cancelled || completed { return true }
            continuation = value
            return false
        }
        if shouldResume { value.resume(returning: fallback) }
    }

    func finish(_ value: Value) {
        let pending = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard !cancelled, !completed, let continuation else { return nil }
            completed = true
            self.continuation = nil
            return continuation
        }
        pending?.resume(returning: value)
    }

    func cancel() {
        let pending = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard !cancelled, !completed else { return nil }
            cancelled = true
            let value = continuation
            continuation = nil
            return value
        }
        pending?.resume(returning: fallback)
    }
}

private struct AXElementIdentity: Hashable {
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

private final class AXTreeNodeProxy: UITreeNode {
    let element: AXUIElement
    let app: FrontApp
    var identity: AnyHashable { AnyHashable(AXElementIdentity(element: element)) }
    var scope: AnyHashable { AnyHashable("\(app.bundleID):\(app.pid)") }

    init(element: AXUIElement, app: FrontApp) {
        self.element = element
        self.app = app
    }

    func matches(_ target: FrontApp) -> Bool { app.pid == target.pid && app.bundleID == target.bundleID }

    func header(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeHeader? {
        let names = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXPosition", "AXSize",
                     "AXFocused", "AXEnabled", "AXChildren", "AXDefaultButton", "AXHidden"]
        guard let values = multiple(names, timeout: timeout, allowed: allowed), allowed() else { return nil }

        let batchRole = values.count > 0 ? AXReader.string(values[0]) : nil
        let batchSubrole = values.count > 1 ? AXReader.string(values[1]) : nil
        let roleFailure = values.indices.contains(0) ? AXReader.axError(values[0]) : nil
        let roleProbe: (known: Bool, value: String?)
        if let batchRole {
            roleProbe = (true, batchRole)
        } else if roleFailure != nil {
            roleProbe = (false, nil)
        } else {
            roleProbe = probeString("AXRole", timeout: timeout, allowed: allowed, missingIsKnown: false)
        }
        let subroleFailure = values.indices.contains(1) ? AXReader.axError(values[1]) : nil
        let subroleProbe: (known: Bool, value: String?)
        if let batchSubrole {
            subroleProbe = (true, batchSubrole)
        } else if subroleFailure == .attributeUnsupported || subroleFailure == .noValue {
            subroleProbe = (true, nil)
        } else if subroleFailure != nil {
            subroleProbe = (false, nil)
        } else {
            subroleProbe = probeString("AXSubrole", timeout: timeout, allowed: allowed, missingIsKnown: true)
        }
        guard allowed() else { return nil }

        let title = values.count > 2 ? AXReader.string(values[2]) : nil
        let description = values.count > 3 ? AXReader.string(values[3]) : nil
        let placeholder = values.count > 4 ? AXReader.string(values[4]) : nil
        let frame = Self.frame(values: values)
        let focused = values.count > 7 ? AXReader.boolean(values[7]) ?? false : false
        let enabled = values.count > 8 ? AXReader.boolean(values[8]) ?? true : true
        let childRead = values.count > 9 ? Self.childNodes(values[9], app: app, timeout: timeout, allowed: allowed) : (nodes: [], omitted: 0)
        let defaultButton = values.count > 10 ? Self.node(values[10], app: app, allowed: allowed) : nil
        let hidden = values.count > 11 ? AXReader.boolean(values[11]) ?? false : false
        var actions = Set<String>()
        if let role = roleProbe.value, Self.isPressable(role) {
            guard prepare(timeout: timeout, allowed: allowed) else { return nil }
            var raw: CFArray?
            let error = AXUIElementCopyActionNames(element, &raw)
            if error == .success, let raw, let entries = AXReader.array(raw as CFTypeRef) {
                actions = Set(entries.compactMap(AXReader.string))
            }
            guard allowed() else { return nil }
        }
        return UITreeHeader(role: roleProbe.value, roleKnown: roleProbe.known,
                            subrole: subroleProbe.value, subroleKnown: subroleProbe.known,
                            title: title, description: description, placeholder: placeholder, frame: frame,
                            isFocused: focused, isEnabled: enabled, isHidden: hidden, omittedChildren: childRead.omitted,
                            actions: actions, children: childRead.nodes,
                            defaultButton: defaultButton)
    }

    func details(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeDetails {
        let values = multiple(["AXValue"], timeout: timeout, allowed: allowed)
        let value = values?.first.flatMap(AXReader.string)
        let settable = valueIsSettable(timeout: timeout, allowed: allowed)
        return UITreeDetails(value: value, canSetValue: settable)
    }

    func valueIsSettable(timeout: () -> TimeInterval, allowed: () -> Bool) -> Bool {
        guard prepare(timeout: timeout, allowed: allowed) else { return false }
        var settable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(element, "AXValue" as CFString, &settable)
        return result == .success && settable.boolValue && allowed()
    }

    func prepare(timeout: () -> TimeInterval, allowed: () -> Bool) -> Bool {
        let seconds = min(0.8, timeout())
        guard seconds > 0.001, allowed(), Self.pidMatches(element, app: app) else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(seconds)) == .success
    }

    private func probeString(_ name: String, timeout: () -> TimeInterval, allowed: () -> Bool,
                             missingIsKnown: Bool) -> (known: Bool, value: String?) {
        guard prepare(timeout: timeout, allowed: allowed) else { return (false, nil) }
        var raw: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &raw)
        guard allowed() else { return (false, nil) }
        if error == .success { return (true, AXReader.string(raw)) }
        if missingIsKnown && (error == .attributeUnsupported || error == .noValue) { return (true, nil) }
        return (false, nil)
    }

    private func multiple(_ names: [String], timeout: () -> TimeInterval, allowed: () -> Bool) -> [CFTypeRef]? {
        guard prepare(timeout: timeout, allowed: allowed) else { return nil }
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, names.map { $0 as CFString } as CFArray, [], &raw)
        guard allowed(),
              error == .success || error == .attributeUnsupported || error == .noValue,
              let raw else { return nil }
        return AXReader.array(raw as CFTypeRef)
    }

    private static func frame(values: [CFTypeRef]) -> Box? {
        guard values.count > 6, let position = AXReader.axValue(values[5]), let size = AXReader.axValue(values[6]) else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width > 0, dimensions.height > 0 else { return nil }
        return Box(point.x, point.y, dimensions.width, dimensions.height)
    }

    private static func node(_ value: CFTypeRef, app: FrontApp, allowed: () -> Bool) -> AXTreeNodeProxy? {
        guard let element = AXReader.axElement(value), pidMatches(element, app: app) else { return nil }
        return AXTreeNodeProxy(element: element, app: app)
    }

    private static func childNodes(_ value: CFTypeRef, app: FrontApp, timeout: () -> TimeInterval,
                                   allowed: () -> Bool) -> (nodes: [any UITreeNode], omitted: Int) {
        guard let values = AXReader.array(value) else { return ([], 0) }
        var nodes: [any UITreeNode] = []
        for (index, value) in values.enumerated() {
            guard timeout() > 0.001 else { return (nodes, values.count - index) }
            if index.isMultiple(of: 32), !allowed() { return (nodes, values.count - index) }
            if let child = node(value, app: app, allowed: allowed) { nodes.append(child) }
        }
        return (nodes, 0)
    }

    private static func pidMatches(_ element: AXUIElement, app: FrontApp) -> Bool {
        var pid: pid_t = 0
        let error = AXUIElementGetPid(element, &pid)
        return error == .success && pid == app.pid && pid != getpid()
    }

    private static func isPressable(_ role: String) -> Bool {
        ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXLink",
         "AXTab", "AXSwitch", "AXDisclosureTriangle"].contains(role)
    }
}
