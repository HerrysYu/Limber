import Foundation
import LimberCore

/// 可替换的界面树节点。测试用假节点，真节点只在 AX 队列上访问。
protocol UITreeNode: AnyObject {
    var identity: AnyHashable { get }
    var scope: AnyHashable { get }
    func header(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeHeader?
    func details(timeout: () -> TimeInterval, allowed: () -> Bool) -> UITreeDetails
    func valueIsSettable(timeout: () -> TimeInterval, allowed: () -> Bool) -> Bool
}

struct UITreeHeader {
    var role: String?
    var roleKnown: Bool
    var subrole: String?
    var subroleKnown: Bool
    var title: String?
    var description: String?
    var placeholder: String?
    var frame: Box?
    var isFocused: Bool
    var isEnabled: Bool
    var isHidden: Bool
    var omittedChildren: Int
    var actions: Set<String>
    var children: [any UITreeNode]
    var defaultButton: (any UITreeNode)?

    init(role: String? = nil, roleKnown: Bool = true, subrole: String? = nil, subroleKnown: Bool = true,
         title: String? = nil, description: String? = nil, placeholder: String? = nil, frame: Box? = nil,
         isFocused: Bool = false, isEnabled: Bool = true, isHidden: Bool = false, omittedChildren: Int = 0,
         actions: Set<String> = [],
         children: [any UITreeNode] = [], defaultButton: (any UITreeNode)? = nil) {
        self.role = role
        self.roleKnown = roleKnown
        self.subrole = subrole
        self.subroleKnown = subroleKnown
        self.title = title
        self.description = description
        self.placeholder = placeholder
        self.frame = frame
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.isHidden = isHidden
        self.omittedChildren = omittedChildren
        self.actions = actions
        self.children = children
        self.defaultButton = defaultButton
    }
}

struct UITreeDetails {
    var value: String?
    var canSetValue: Bool
    init(value: String? = nil, canSetValue: Bool = false) {
        self.value = value
        self.canSetValue = canSetValue
    }
}

/// 把无障碍树折成有限、可操作的界面清单。
final class UITreeReader {
    static let maxElements = 300
    static let maxEntries = 1_200
    static let traversalBudget: TimeInterval = 0.6

    private struct Entry {
        var id: Int
        var node: any UITreeNode
        var window: AnyHashable?
        var used: UInt64
    }

    private struct Candidate {
        var key: AnyHashable
        var node: any UITreeNode
        var window: AnyHashable?
        var parent: AnyHashable?
        var header: UITreeHeader
        var role: String
        var title: String
        var value: String?
        var frame: Box
        var isSecure: Bool
        var canPress: Bool
        var canSetValue: Bool
    }

    private let now: () -> TimeInterval
    private var entries: [AnyHashable: Entry] = [:]
    private var keysByID: [Int: AnyHashable] = [:]
    private var nextID = 1
    private var useClock: UInt64 = 0

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    var count: Int { entries.count }

    func node(for id: Int) -> (any UITreeNode)? { keysByID[id].flatMap { entries[$0]?.node } }
    func isInWindow(_ id: Int, _ window: AnyHashable) -> Bool { keysByID[id].flatMap { entries[$0]?.window } == window }
    func id(for node: any UITreeNode, window: AnyHashable?) -> Int? {
        assign(node.identity, node: node, window: window, protecting: [node.identity])
    }

    /// windowFrame 和 windowIdentity 来自当前窗口，不从展开目标猜。
    func read(root: any UITreeNode, appName: String, bundleID: String, screen: Box,
              windowFrame: Box? = nil, budget: TimeInterval = traversalBudget,
              pruneMissing: Bool = true, allowed: @escaping () -> Bool = { true },
              windowTitleOverride: String? = nil, windowIdentity: AnyHashable? = nil,
              defaultButton: (any UITreeNode)? = nil) -> UIReading {
        let deadline = now() + max(0, budget)
        guard let windowClip = (windowFrame ?? screen).intersection(screen) else {
            return UIReading(appName: appName, bundleID: bundleID, windowTitle: windowTitleOverride ?? "", elements: [], isPoor: true)
        }
        var stack: [(node: any UITreeNode, parent: AnyHashable?, clip: Box, depth: Int)] = [(root, nil, windowClip, 0)]
        var visited = Set<AnyHashable>()
        var candidates: [Candidate] = []
        var omitted = 0
        var complete = true
        var windowTitle = windowTitleOverride ?? ""
        var defaultButtonNode = defaultButton
        var defaultButtonTitle: String?
        let activeWindow = windowIdentity ?? root.identity

        while let item = stack.popLast() {
            if now() >= deadline || visited.count >= 4_000 {
                omitted += stack.count + 1
                complete = false
                break
            }
            let key = item.node.identity
            guard visited.insert(key).inserted else { continue }
            guard allowed(), let header = item.node.header(timeout: { max(0, min(0.8, deadline - self.now())) }, allowed: allowed) else {
                omitted += 1
                complete = false
                if now() >= deadline { complete = false; omitted += stack.count; break }
                continue
            }
            if header.omittedChildren > 0 {
                omitted += header.omittedChildren
                complete = false
            }

            if item.depth == 0 {
                if windowTitleOverride == nil { windowTitle = header.title ?? "" }
                if defaultButtonNode == nil { defaultButtonNode = header.defaultButton }
                // 默认按钮先于整棵树读取，回车风险不受遍历耗尽影响。
                if !header.isHidden, let button = defaultButtonNode, now() < deadline, allowed(),
                   let buttonHeader = button.header(timeout: { max(0, min(0.8, deadline - self.now())) }, allowed: allowed) {
                    defaultButtonTitle = Self.firstText(buttonHeader.title, buttonHeader.description, buttonHeader.placeholder)
                }
            }
            if header.isHidden { continue }

            let visibleFrame = header.frame?.intersection(item.clip)?.intersection(screen)
            let childClip = header.frame == nil ? item.clip : (visibleFrame ?? Box(0, 0, 0, 0))
            let secure = Self.isSecure(header)
            let mappedRole = Self.role(header)
            let classificationKnown = header.roleKnown && header.subroleKnown
            var detail = UITreeDetails()
            if visibleFrame != nil, classificationKnown, !secure, Self.readsValue(header) {
                detail = item.node.details(timeout: { max(0, min(0.8, deadline - self.now())) }, allowed: allowed)
            }
            let title = Self.firstText(header.title, header.description, header.placeholder) ?? ""
            let hasText = !title.isEmpty || !(detail.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canPress = header.roleKnown && header.isEnabled && header.actions.contains("AXPress")
            let meaningful = mappedRole != nil && (canPress || Self.isEditable(header) || hasText || secure)
            var childParent = item.parent
            if meaningful, let role = mappedRole, let frame = visibleFrame {
                candidates.append(Candidate(key: key, node: item.node, window: activeWindow, parent: item.parent,
                                            header: header, role: role, title: title, value: secure ? nil : detail.value,
                                            frame: frame, isSecure: secure, canPress: canPress,
                                            canSetValue: !secure && classificationKnown && detail.canSetValue))
                childParent = key
            }
            // 不向密码框内部下探，避免静态子项暴露输入内容。
            if secure { continue }
            for child in header.children.reversed() {
                stack.append((child, childParent, childClip, item.depth + 1))
            }
        }

        if complete && pruneMissing {
            entries = entries.filter { $0.value.node.scope != root.scope || $0.value.window != activeWindow || visited.contains($0.key) }
            keysByID = keysByID.filter { entries[$0.value] != nil }
        }
        if candidates.count > Self.maxElements { omitted += candidates.count - Self.maxElements }

        var output: [UIElement] = []
        var emittedIDs: [AnyHashable: Int] = [:]
        let protected = Set(candidates.prefix(Self.maxElements).map(\.key))
        let newKeys = candidates.prefix(Self.maxElements).reduce(into: 0) { count, candidate in
            if entries[candidate.key] == nil { count += 1 }
        }
        let evictionCount = max(0, entries.count + newKeys - Self.maxEntries)
        if evictionCount > 0 {
            // 一轮预清理，避免每个新编号都复制整张表。
            let victims = entries
                .filter { !protected.contains($0.key) }
                .sorted { $0.value.used < $1.value.used }
                .prefix(evictionCount)
                .map { (key: $0.key, id: $0.value.id) }
            for victim in victims {
                entries[victim.key] = nil
                keysByID[victim.id] = nil
            }
        }
        for candidate in candidates.prefix(Self.maxElements) {
            guard let id = assign(candidate.key, node: candidate.node, window: candidate.window, protecting: protected) else {
                omitted += 1
                continue
            }
            emittedIDs[candidate.key] = id
            output.append(UIElement(id: id, role: candidate.role, title: candidate.title,
                                    value: candidate.isSecure ? nil : candidate.value, frame: candidate.frame,
                                    isFocused: candidate.header.isFocused, isEnabled: candidate.header.isEnabled,
                                    isSecure: candidate.isSecure, canPress: candidate.canPress,
                                    canSetValue: candidate.canSetValue,
                                    parent: parentID(candidate.parent, emittedIDs: emittedIDs)))
        }
        return UIReading(appName: appName, bundleID: bundleID, windowTitle: windowTitle, elements: output,
                         omitted: omitted, isPoor: output.isEmpty, defaultButton: defaultButtonTitle)
    }

    /// 命中目标必须有自己的真实位置，不能把父容器或整屏当成位置。
    func element(_ node: any UITreeNode, screen: Box, window: AnyHashable?,
                 allowed: @escaping () -> Bool = { true }) -> UIElement? {
        let deadline = now() + 0.15
        guard allowed(), let header = node.header(timeout: { max(0, min(0.8, deadline - self.now())) }, allowed: allowed) else { return nil }
        let secure = Self.isSecure(header)
        let classificationKnown = header.roleKnown && header.subroleKnown
        var detail = UITreeDetails()
        if !header.isHidden, header.frame?.intersection(screen) != nil, classificationKnown, !secure, Self.readsValue(header) {
            detail = node.details(timeout: { max(0, min(0.8, deadline - self.now())) }, allowed: allowed)
        }
        guard !header.isHidden, let frame = header.frame?.intersection(screen), let role = Self.role(header) else { return nil }
        let title = Self.firstText(header.title, header.description, header.placeholder) ?? ""
        let hasText = !title.isEmpty || !(detail.value ?? "").isEmpty
        let canPress = header.roleKnown && header.isEnabled && header.actions.contains("AXPress")
        guard canPress || Self.isEditable(header) || hasText || secure,
              let id = assign(node.identity, node: node, window: window, protecting: [node.identity]) else { return nil }
        return UIElement(id: id, role: role, title: title, value: secure ? nil : detail.value, frame: frame,
                         isFocused: header.isFocused, isEnabled: header.isEnabled, isSecure: secure,
                         canPress: canPress, canSetValue: !secure && classificationKnown && detail.canSetValue)
    }

    static func isSecure(_ header: UITreeHeader) -> Bool {
        (header.roleKnown && header.role == "AXSecureTextField")
            || (header.subroleKnown && header.subrole == "AXSecureTextField")
    }

    static func editable(_ header: UITreeHeader) -> Bool { isEditable(header) }

    static func role(_ header: UITreeHeader) -> String? {
        guard header.roleKnown, let source = header.role else { return nil }
        switch source {
        case "AXButton": return "button"
        case "AXTextField" where header.subroleKnown && header.subrole == "AXSearchField": return "searchfield"
        case "AXTextField", "AXSecureTextField": return "textfield"
        case "AXTextArea": return "textarea"
        case "AXSearchField": return "searchfield"
        case "AXComboBox": return "combobox"
        case "AXStaticText": return "text"
        case "AXLink": return "link"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radiobutton"
        case "AXPopUpButton": return "popupbutton"
        case "AXMenuButton": return "menubutton"
        case "AXMenuItem": return "menuitem"
        case "AXTab": return "tab"
        case "AXTable": return "table"
        case "AXList": return "list"
        case "AXOutline": return "outline"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXSlider": return "slider"
        case "AXSwitch": return "switch"
        case "AXProgressIndicator": return "progress"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXImage": return "image"
        default: return nil
        }
    }

    private static func isEditable(_ header: UITreeHeader) -> Bool {
        guard header.roleKnown, header.subroleKnown, !isSecure(header), let role = header.role else { return false }
        return ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role)
            || (role == "AXTextField" && header.subrole == "AXSearchField")
    }

    private static func readsValue(_ header: UITreeHeader) -> Bool {
        guard header.roleKnown, header.subroleKnown, !isSecure(header), let role = header.role else { return false }
        return ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXStaticText"].contains(role)
            || (role == "AXTextField" && header.subrole == "AXSearchField")
    }

    private static func firstText(_ values: String?...) -> String? {
        values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    private func assign(_ key: AnyHashable, node: any UITreeNode, window: AnyHashable?,
                        protecting protected: Set<AnyHashable>) -> Int? {
        useClock &+= 1
        if var entry = entries[key] {
            entry.node = node
            if let window { entry.window = window }
            entry.used = useClock
            entries[key] = entry
            return entry.id
        }
        if entries.count >= Self.maxEntries,
           let victim = entries.filter({ !protected.contains($0.key) }).min(by: { $0.value.used < $1.value.used })?.key,
           let removed = entries.removeValue(forKey: victim) {
            keysByID[removed.id] = nil
        }
        guard entries.count < Self.maxEntries else { return nil }
        let id = nextID
        nextID = nextID == Int.max ? 1 : nextID + 1
        entries[key] = Entry(id: id, node: node, window: window, used: useClock)
        keysByID[id] = key
        return id
    }

    private func parentID(_ key: AnyHashable?, emittedIDs: [AnyHashable: Int]) -> Int? {
        guard let key else { return nil }
        return emittedIDs[key] ?? entries[key]?.id
    }
}
