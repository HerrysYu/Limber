import AppKit
import LimberBody
import LimberCore
import LimberOperator

/// 状态浮窗里的内容：左边绸带，中间两行字，右边一个按钮。
@MainActor
final class FloatView: NSView {
    static let size = NSSize(width: 462, height: 70)
    /// 绸带区的位置，外面一圈 1 个点是描边。
    static let ribbonBox = Box(11, 11, 84, 48)

    private var ribbon: RibbonLayers!
    private let shell = CAShapeLayer()
    private let tagLabel = NSTextField(labelWithString: ""), lineLabel = NSTextField(labelWithString: "")
    private let button = FloatPushButton()
    private let card = ConfirmationCardSurface()
    private let actionCaption = NSTextField(labelWithString: "要按")
    private let summaryCaption = NSTextField(labelWithString: "内容")
    private let actionValue = NSTextField(labelWithString: "")
    private let summaryValue = NSTextField(labelWithString: "")
    private let allowButton = ConfirmationButton(choice: .allow)
    private let denyButton = ConfirmationButton(choice: .deny)
    private let hint = NSTextField(labelWithString: "也可以直接说“可以”或者“不要”")
    private var motion = RibbonMotion(.idle)
    private var confirmation: Question?
    private var cardHeight: CGFloat = 0
    private(set) var status = Status(.idle, "说一声就动手")
    var onPress: (FloatButton) -> Void = { _ in }
    var onConfirmationDown: (Int, ConfirmationChoice, NSEvent) -> ConfirmationPress? = { _, _, _ in nil }
    var onConfirmationUp: (ConfirmationPress, ConfirmationChoice, NSEvent, Bool) -> Void = { _, _, _, _ in }
    var onCancelConfirmation: () -> Void = {}
    /// 听的时候绸带跟着音量起伏，从 0 到 1。
    var loudness: () -> Double = { 1 }

    var desiredHeight: CGFloat { confirmation == nil ? Self.size.height : cardHeight }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        guard let root = layer else { return }
        shell.path = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: 461, height: 69), cornerWidth: 22.5, cornerHeight: 22.5, transform: nil)
        shell.fillColor = Paint.deep.cgColor
        shell.strokeColor = Paint.color(0xFFFFFF, 0.2).cgColor
        shell.lineWidth = 1
        root.addSublayer(shell)
        let place = CALayer()
        place.frame = CGRect(x: Self.ribbonBox.x, y: Self.ribbonBox.y, width: 84, height: 48)
        root.addSublayer(place)
        ribbon = RibbonLayers(in: place, seam: 0.7)

        tagLabel.font = Self.preferredFont(.caption1, weight: .semibold)
        lineLabel.font = Self.preferredFont(.headline, weight: .semibold)
        lineLabel.textColor = .white
        lineLabel.lineBreakMode = .byTruncatingTail
        lineLabel.cell?.truncatesLastVisibleLine = true
        button.target = self
        button.action = #selector(pressed)
        tagLabel.setAccessibilityLabel("状态")
        lineLabel.setAccessibilityLabel("当前状态")

        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.white.cgColor
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true
        card.setAccessibilityLabel("确认卡片")
        card.isHidden = true
        for label in [actionCaption, summaryCaption] {
            label.font = Self.preferredFont(.body, weight: .regular)
            label.textColor = Paint.quiet
        }
        Self.configureValue(actionValue, maximumLines: 2)
        Self.configureValue(summaryValue, maximumLines: 3)
        allowButton.show("允许", background: Paint.red, foreground: Paint.color(0x0B2730), font: Self.preferredFont(.body, weight: .bold))
        denyButton.show("拒绝", background: Paint.color(0xE3ECEE), foreground: Paint.ink, font: Self.preferredFont(.body, weight: .semibold))
        hint.font = Self.preferredFont(.caption1, weight: .regular)
        hint.textColor = Paint.quiet
        hint.usesSingleLineMode = false
        hint.maximumNumberOfLines = 2
        hint.lineBreakMode = .byTruncatingTail
        hint.cell?.wraps = true
        hint.cell?.isScrollable = false
        [actionCaption, actionValue, summaryCaption, summaryValue, allowButton, denyButton, hint].forEach(card.addSubview)
        addSubview(card)
        for confirmButton in [allowButton, denyButton] {
            confirmButton.onDown = { [weak self] choice, event in
                guard let self, let q = self.confirmation else { return nil }
                return self.onConfirmationDown(q.id, choice, event)
            }
            confirmButton.onUp = { [weak self] token, choice, event, inside in
                self?.onConfirmationUp(token, choice, event, inside)
            }
        }
        [tagLabel, lineLabel, button].forEach(addSubview)
        setAccessibilityLabel("顺手的状态浮窗")
        show(status)
        step(dt: 10)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func pressed() {
        let wasConfirming = confirmation != nil
        if let confirmation { onCancelConfirmation(); dismissConfirmation(questionID: confirmation.id) }
        onPress(wasConfirming ? .stop : status.mood.button)
    }

    func show(_ s: Status) {
        let changed = s != status
        status = s
        tagLabel.stringValue = s.mood.tag
        tagLabel.textColor = s.mood == .yielded ? Paint.yellow : Paint.tag
        lineLabel.stringValue = confirmation?.kind.question ?? s.line
        lineLabel.toolTip = lineLabel.stringValue
        button.show(s.mood.button.title)
        needsLayout = true
        if changed { NSAccessibility.post(element: lineLabel, notification: .valueChanged) }
    }

    /// 显示问题卡片。静态图测试也可以直接调用这个方法。
    func presentConfirmation(_ q: Question) {
        confirmation = q
        show(Status(.asking, q.kind.question))
        lineLabel.stringValue = q.kind.question
        lineLabel.toolTip = q.kind.question
        actionValue.stringValue = q.action.isEmpty ? "当前操作" : q.action
        summaryValue.stringValue = q.summary.flatMap { $0.isEmpty ? nil : $0 } ?? "没有补充说明"
        actionValue.toolTip = actionValue.stringValue
        summaryValue.toolTip = summaryValue.stringValue
        allowButton.show(q.kind.yes, background: Paint.red, foreground: Paint.color(0x0B2730), font: Self.preferredFont(.body, weight: .bold))
        denyButton.show(q.kind.no, background: Paint.color(0xE3ECEE), foreground: Paint.ink, font: Self.preferredFont(.body, weight: .semibold))
        cardHeight = Self.confirmationHeight(action: actionValue.stringValue, summary: summaryValue.stringValue)
        card.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    @discardableResult
    func dismissConfirmation(questionID id: Int) -> Bool {
        guard confirmation?.id == id else { return false }
        confirmation = nil
        card.isHidden = true
        lineLabel.stringValue = status.line
        lineLabel.toolTip = status.line
        needsLayout = true
        NSAccessibility.post(element: self, notification: .layoutChanged)
        return true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        shell.path = CGPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: max(0, width - 1), height: max(0, bounds.height - 1)),
                            cornerWidth: 22.5, cornerHeight: 22.5, transform: nil)
        let w = max(64, ceil(button.titleWidth) + 28)
        button.frame = NSRect(x: width - 11 - w, y: 13, width: w, height: 44)
        let x = 107.0, room = button.frame.minX - 12 - x
        let tagHeight = tagLabel.fittingSize.height, lineHeight = lineLabel.fittingSize.height
        let headerY = 10 + (Self.headerHeight - tagHeight - lineHeight) / 2
        tagLabel.frame = NSRect(x: x - 2, y: headerY, width: room, height: tagHeight)
        lineLabel.frame = NSRect(x: x - 2, y: headerY + tagHeight, width: room, height: lineHeight)
        guard confirmation != nil else { return }
        let bodyWidth = width - 22
        let textWidth = bodyWidth - 28 - 52
        let actionHeight = Self.textHeight(actionValue.stringValue, font: actionValue.font ?? .systemFont(ofSize: 14, weight: .semibold), width: textWidth, maximumLines: 2)
        let summaryHeight = Self.textHeight(summaryValue.stringValue, font: summaryValue.font ?? .systemFont(ofSize: 14, weight: .semibold), width: textWidth, maximumLines: 3)
        let captionFont = actionCaption.font ?? .systemFont(ofSize: 14)
        let captionHeight = Self.textHeight(actionCaption.stringValue, font: captionFont, width: 52, maximumLines: 1)
        let actionRowHeight = max(actionHeight, captionHeight)
        let summaryRowHeight = max(summaryHeight, captionHeight)
        let headerHeight = Self.headerHeight
        card.frame = NSRect(x: 11, y: 10 + headerHeight + 11, width: bodyWidth, height: cardHeight - headerHeight - 31)
        actionCaption.frame = NSRect(x: 14, y: 14, width: 52, height: captionHeight)
        actionValue.frame = NSRect(x: 66, y: 14, width: textWidth, height: actionHeight)
        let summaryY = 14 + actionRowHeight + 4
        summaryCaption.frame = NSRect(x: 14, y: summaryY + 1, width: 52, height: captionHeight)
        summaryValue.frame = NSRect(x: 66, y: summaryY, width: textWidth, height: summaryHeight)
        let buttonsY = summaryY + summaryRowHeight + 12
        let buttonWidth = (bodyWidth - 36) / 2
        allowButton.frame = NSRect(x: 14, y: buttonsY, width: buttonWidth, height: 44)
        denyButton.frame = NSRect(x: 22 + buttonWidth, y: buttonsY, width: buttonWidth, height: 44)
        let hintHeight = Self.textHeight(hint.stringValue, font: hint.font ?? .systemFont(ofSize: 12), width: bodyWidth - 28, maximumLines: 2)
        hint.frame = NSRect(x: 14, y: buttonsY + 54, width: bodyWidth - 28, height: hintHeight)
    }

    private static func configureValue(_ field: NSTextField, maximumLines: Int) {
        field.font = preferredFont(.body, weight: .semibold)
        field.textColor = Paint.ink
        field.usesSingleLineMode = false
        field.maximumNumberOfLines = maximumLines
        field.lineBreakMode = .byTruncatingTail
        field.cell?.wraps = true
        field.cell?.isScrollable = false
    }

    private static func textHeight(_ text: String, font: NSFont, width: CGFloat, maximumLines: Int) -> CGFloat {
        let lineHeight = max(22, ceil(font.ascender - font.descender + font.leading))
        let measured = (text as NSString).boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude),
                                                       options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                       attributes: [.font: font]).height
        return min(CGFloat(maximumLines) * lineHeight, max(lineHeight, ceil(measured)))
    }

    private static func confirmationHeight(action: String, summary: String) -> CGFloat {
        let valueFont = preferredFont(.body, weight: .semibold)
        let textWidth = size.width - 22 - 28 - 52
        let actionHeight = textHeight(action, font: valueFont, width: textWidth, maximumLines: 2)
        let summaryHeight = textHeight(summary, font: valueFont, width: textWidth, maximumLines: 3)
        let captionFont = preferredFont(.body, weight: .regular)
        let captionHeight = textHeight("要按", font: captionFont, width: 52, maximumLines: 1)
        let actionRowHeight = max(actionHeight, captionHeight)
        let summaryRowHeight = max(summaryHeight, captionHeight)
        let hintFont = preferredFont(.caption1, weight: .regular)
        let hintHeight = textHeight("也可以直接说“可以”或者“不要”", font: hintFont, width: size.width - 22 - 28, maximumLines: 2)
        let bodyHeight = max(160, 14 + actionRowHeight + 4 + summaryRowHeight + 12 + 44 + 10 + hintHeight + 14)
        return 10 + headerHeight + 11 + bodyHeight + 10
    }

    private static var headerHeight: CGFloat {
        let tag = preferredFont(.caption1, weight: .semibold)
        let title = preferredFont(.headline, weight: .semibold)
        return max(48, ceil(tag.ascender - tag.descender + title.ascender - title.descender + 5))
    }

    private static func preferredFont(_ style: NSFont.TextStyle, weight: NSFont.Weight) -> NSFont {
        let minimum: CGFloat = style == .caption1 ? 12 : (style == .headline ? 15 : 14)
        let size = max(minimum, NSFont.preferredFont(forTextStyle: style).pointSize)
        return .systemFont(ofSize: size, weight: weight)
    }

    /// 绸带走一帧。
    func step(dt: Double) {
        motion.advance(toward: status.mood.ribbon, dt: dt)
        let strips = motion.strips(in: Box(6, 0, 72, 48), loudness: status.mood == .listening ? loudness() : 1)
        CALayer.atOnce { ribbon.show(strips) }
    }
}

/// 浮窗上的按钮。用系统的 `NSButton`，朗读和键盘都不用另外接。
@MainActor
final class FloatPushButton: NSButton {
    init() {
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.backgroundColor = Paint.color(0xFFFFFF, 0.14).cgColor
        setButtonType(.momentaryChange)
    }

    required init?(coder: NSCoder) { nil }

    var titleWidth: Double { attributedTitle.size().width }

    func show(_ text: String) {
        attributedTitle = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white])
    }

    override var isHighlighted: Bool {
        didSet { layer?.backgroundColor = Paint.color(0xFFFFFF, isHighlighted ? 0.26 : 0.14).cgColor }
    }

    // 浮窗从不抢焦点，第一下点击就要算数。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// 确认卡片按钮只认硬件鼠标的一次完整点击。
@MainActor
    fileprivate final class ConfirmationButton: NSButton {
    let choice: ConfirmationChoice
    var onDown: (ConfirmationChoice, NSEvent) -> ConfirmationPress? = { _, _ in nil }
    var onUp: (ConfirmationPress, ConfirmationChoice, NSEvent, Bool) -> Void = { _, _, _, _ in }

    init(choice: ConfirmationChoice) {
        self.choice = choice
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 11
        setButtonType(.momentaryChange)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ text: String, background: NSColor, foreground: NSColor, font: NSFont) {
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: foreground
        ])
        layer?.backgroundColor = background.cgColor
        setAccessibilityLabel(text)
    }

    override var isHighlighted: Bool {
        didSet { alphaValue = isHighlighted ? 0.78 : 1 }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown else { return }
        (window as? FloatPanel)?.beginConfirmationPress(self, event: event)
    }

    func setTracking(_ value: Bool) { isHighlighted = value }

    func release(_ token: ConfirmationPress, event: NSEvent, insideButton: Bool) {
        onUp(token, choice, event, insideButton)
    }

    /// 键盘、辅助功能和程序调用都不能替用户回答。
    override func performClick(_ sender: Any?) {}
    override func keyDown(with event: NSEvent) {}
}

@MainActor
private final class ConfirmationCardSurface: NSView {
    override var isFlipped: Bool { true }
}

/// 浮窗的影子。系统自带的影子会描一圈带锯齿的黑边，所以自己画。
///
/// 单独一个窗口，不接收点击：影子底下的东西，用户照样点得到。
@MainActor
private final class FloatShadow: NSWindow {
    /// 影子要伸到浮窗外面这么远。
    static let margin = 90.0
    private let shadow = CAShapeLayer()
    private let surface = NSView()

    init() {
        let size = NSSize(width: FloatView.size.width + Self.margin * 2, height: FloatView.size.height + Self.margin * 2)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        setAccessibilityElement(false)
        surface.frame = NSRect(origin: .zero, size: size)
        surface.autoresizingMask = [.width, .height]
        surface.wantsLayer = true
        shadow.frame = surface.bounds
        shadow.shadowColor = Paint.color(0x092028).cgColor
        shadow.shadowOpacity = 0.42
        shadow.shadowRadius = 24
        shadow.shadowOffset = CGSize(width: 0, height: -20)
        surface.layer?.addSublayer(shadow)
        contentView = surface
        follow(frame: NSRect(origin: .zero, size: FloatView.size))
    }

    func follow(frame parent: NSRect) {
        let contentSize = NSSize(width: parent.width + Self.margin * 2, height: parent.height + Self.margin * 2)
        setFrame(NSRect(x: parent.minX - Self.margin, y: parent.minY - Self.margin, width: contentSize.width, height: contentSize.height), display: false)
        shadow.frame = NSRect(origin: .zero, size: contentSize)
        shadow.shadowPath = CGPath(roundedRect: CGRect(x: Self.margin, y: Self.margin, width: parent.width, height: parent.height),
                                   cornerWidth: 23, cornerHeight: 23, transform: nil)
    }
}

/// 状态浮窗。浮在所有桌面上，不抢焦点，拖着空白处可以挪地方。
@MainActor
final class FloatPanel: NSPanel, NSWindowDelegate {
    private struct ActiveConfirmationPress {
        let button: ConfirmationButton
        let token: ConfirmationPress
    }

    private struct Resize {
        let from: CGFloat
        let to: CGFloat
        let anchor: PanelAnchor
        let coordinate: CGFloat
        let started: Double
        let duration: Double
    }

    private enum PanelAnchor: Equatable { case bottom, top }

    let view = FloatView()
    private let shade = FloatShadow()
    private let confirmation = ConfirmationSession()
    private var link: CADisplayLink?
    private var last: Double?
    private var settle: DispatchWorkItem?
    private var activePress: ActiveConfirmationPress?
    private var resize: Resize?
    private var cardAnchor = PanelAnchor.bottom
    private var latestStatus = Status(.idle, "说一声就动手")
    private var temporarilyHidden = false
    /// 挪了地方，影子光标的窝也跟着挪。
    var onMove: (Vec) -> Void = { _ in }

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: FloatView.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentView = view
        delegate = self
        view.onConfirmationDown = { [weak self] id, choice, event in
            guard let self else { return nil }
            return self.confirmation.begin(questionID: id, choice: choice, input: self.input(event), ownMark: Mark.ours)
        }
        view.onConfirmationUp = { [weak self] token, choice, event, inside in
            self?.endConfirmationPress(token, choice: choice, event: event, insideButton: inside)
        }
        view.onCancelConfirmation = { [weak self] in self?.cancelConfirmationSilently() }
        shade.level = level
        shade.collectionBehavior = collectionBehavior
        // 挂在下面，挪浮窗的时候一起走。
        addChildWindow(shade, ordered: .below)
        settleDown()
        NotificationCenter.default.addObserver(self, selector: #selector(settleDown), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionPreferenceChanged),
                                                           name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    /// 程序坞上方居中。
    @objc private func settleDown() {
        guard let s = NSScreen.screens.first else { return }
        resize = nil
        cardAnchor = .bottom
        let p = NSPoint(x: (s.frame.midX - FloatView.size.width / 2).rounded(), y: s.visibleFrame.minY + 24)
        let next = NSRect(origin: p, size: NSSize(width: FloatView.size.width, height: view.desiredHeight))
        setFrame(next, display: true)
        shade.follow(frame: next)
        onMove(perch)
        link?.invalidate()
        let l = view.displayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
        pace()
    }

    /// 影子光标的窝：绸带区偏右一点，用身体的坐标。
    var perch: Vec {
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - frame.maxY
        return Vec(frame.minX + 65, top + 27)
    }

    func windowDidMove(_ notification: Notification) { onMove(perch) }

    func windowWillClose(_ notification: Notification) {
        settle?.cancel()
        settle = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        cancelConfirmationSilently(restoreStatus: false)
        if abs(frame.height - FloatView.size.height) > 0.5 {
            let coordinate = cardAnchor == .top ? frame.maxY : frame.minY
            setPanelHeight(FloatView.size.height, anchor: cardAnchor, coordinate: coordinate)
        }
        cardAnchor = .bottom
        resize = nil
        link?.invalidate()
        link = nil
    }

    func show(_ s: Status) {
        settle?.cancel()
        settle = nil
        if s.mood != .asking { latestStatus = s }
        if confirmation.questionID != nil {
            if s.mood == .offline || s.mood == .stopped {
                cancelConfirmationSilently(restoreStatus: false)
                displayStatus(s)
            } else {
                view.show(Status(.asking, ""))
                pace()
            }
            return
        }
        displayStatus(s)
    }

    private func displayStatus(_ s: Status) {
        view.show(s)
        pace()
        guard s.mood == .done else { return }
        // 打一个圈，两秒后回到“在这儿”。
        let back = DispatchWorkItem { [weak self] in self?.show(Status(.idle, "说一声就动手")) }
        settle = back
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: back)
    }

    /// 展开确认卡片。回调在确认按钮完成一次有效点击后只触发一次。
    func ask(_ q: Question, answer: @escaping (Bool) -> Void) {
        settle?.cancel()
        settle = nil
        cancelActivePress()
        confirmation.ask(q.id) { [weak self] yes in
            self?.finishQuestion(questionID: q.id)
            answer(yes)
        }
        view.presentConfirmation(q)
        if temporarilyHidden { showAfterTemporaryHide() }
        animateHeight(to: view.desiredHeight)
        pace()
    }

    /// 撤回当前问题，不调用回答闭包。
    func withdraw(questionID id: Int) {
        guard confirmation.withdraw(questionID: id) else { return }
        cancelActivePress()
        _ = view.dismissConfirmation(questionID: id)
        displayStatus(latestStatus)
        animateHeight(to: view.desiredHeight)
        pace()
    }

    /// 菜单待机时调用；隐藏期间停掉节拍，并作废尚未完成的确认手势。
    func hideTemporarily() {
        guard !temporarilyHidden else { return }
        cancelConfirmationSilently()
        temporarilyHidden = true
        resize = nil
        let coordinate = cardAnchor == .top ? frame.maxY : frame.minY
        setPanelHeight(FloatView.size.height, anchor: cardAnchor, coordinate: coordinate)
        cardAnchor = .bottom
        link?.isPaused = true
        orderOut(nil)
    }

    /// 用户重新打开菜单时调用。
    func showAfterTemporaryHide() {
        guard temporarilyHidden else { return }
        temporarilyHidden = false
        orderFrontRegardless()
        pace()
    }

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type),
           let cg = event.cgEvent, Mark.isOurs(cg) {
            cancelActivePress()
            return
        }
        switch event.type {
        case .leftMouseDown:
            cancelActivePress()
            super.sendEvent(event)
        case .leftMouseDragged:
            guard let activePress else { return super.sendEvent(event) }
            let point = activePress.button.convert(event.locationInWindow, from: nil)
            activePress.button.setTracking(activePress.button.bounds.contains(point))
        case .leftMouseUp:
            guard let activePress else { return super.sendEvent(event) }
            let point = activePress.button.convert(event.locationInWindow, from: nil)
            activePress.button.release(activePress.token, event: event,
                                       insideButton: activePress.button.bounds.contains(point))
        default:
            super.sendEvent(event)
        }
    }

    fileprivate func beginConfirmationPress(_ button: ConfirmationButton, event: NSEvent) {
        guard event.type == .leftMouseDown else { return }
        cancelActivePress()
        guard let token = button.onDown(button.choice, event) else { return }
        activePress = ActiveConfirmationPress(button: button, token: token)
        button.setTracking(true)
    }

    private func endConfirmationPress(_ token: ConfirmationPress, choice: ConfirmationChoice, event: NSEvent, insideButton: Bool) {
        guard let activePress, activePress.token == token, activePress.button.choice == choice else { return }
        self.activePress = nil
        activePress.button.setTracking(false)
        _ = confirmation.end(token, over: choice, insideButton: insideButton, input: input(event), ownMark: Mark.ours)
    }

    private func input(_ event: NSEvent) -> ConfirmationSession.MouseInput {
        guard let cg = event.cgEvent else {
            return ConfirmationSession.MouseInput(hasCGEvent: false, isHardwareMouse: false, userData: 0)
        }
        let hardware = cg.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
        return ConfirmationSession.MouseInput(hasCGEvent: true, isHardwareMouse: hardware,
                                               userData: cg.getIntegerValueField(.eventSourceUserData))
    }

    private func finishQuestion(questionID id: Int) {
        cancelActivePress()
        guard view.dismissConfirmation(questionID: id) else { return }
        displayStatus(latestStatus)
        animateHeight(to: view.desiredHeight)
        pace()
    }

    private func cancelConfirmationSilently(restoreStatus: Bool = true) {
        let id = confirmation.questionID
        confirmation.cancel()
        cancelActivePress()
        if let id, view.dismissConfirmation(questionID: id) {
            if restoreStatus { displayStatus(latestStatus) }
            animateHeight(to: view.desiredHeight)
            pace()
        }
    }

    private func cancelActivePress() {
        activePress?.button.setTracking(false)
        activePress = nil
        confirmation.cancelPress()
    }

    private func animateHeight(to target: CGFloat) {
        let current = frame.height
        let anchor: PanelAnchor
        let coordinate: CGFloat
        if let resize {
            anchor = resize.anchor
            coordinate = resize.coordinate
        } else if target > current {
            let visible = NSScreen.screens.first?.visibleFrame ?? frame
            let needed = target - current
            let roomAbove = visible.maxY - frame.maxY
            let roomBelow = frame.minY - visible.minY
            anchor = roomAbove < needed && roomBelow >= needed ? .top : .bottom
            coordinate = anchor == .top ? frame.maxY : frame.minY
            cardAnchor = anchor
        } else {
            anchor = cardAnchor
            coordinate = anchor == .top ? frame.maxY : frame.minY
        }
        guard abs(current - target) > 0.5 else { resize = nil; setPanelHeight(target, anchor: anchor, coordinate: coordinate); return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !temporarilyHidden else {
            resize = nil
            setPanelHeight(target, anchor: anchor, coordinate: coordinate)
            return
        }
        resize = Resize(from: current, to: target, anchor: anchor, coordinate: coordinate, started: CACurrentMediaTime(),
                        duration: max(0.08, 0.24 * Double(abs(current - target) / max(FloatView.size.height, max(current, target)))))
        link?.isPaused = false
    }

    private func setPanelHeight(_ height: CGFloat, anchor: PanelAnchor, coordinate: CGFloat) {
        var next = frame
        next.origin.y = anchor == .bottom ? coordinate : coordinate - height
        next.size.height = height
        setFrame(next, display: true)
        shade.follow(frame: next)
        onMove(perch)
    }

    @objc private func motionPreferenceChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let resize {
            self.resize = nil
            setPanelHeight(resize.to, anchor: resize.anchor, coordinate: resize.coordinate)
        }
        pace()
    }

    /// 慢慢晃的时候少画几帧，绷直不动就停下不画。
    private func pace() {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if still { view.step(dt: 10) }
        let hz: Float = view.status.mood == .idle ? 30 : 60
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: hz / 2, maximum: hz, preferred: hz)
        last = nil
        link?.isPaused = still || temporarilyHidden
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.targetTimestamp, dt = min(max(now - (last ?? now - l.duration), 0), 0.05)
        last = now
        view.step(dt: dt)
        if let resize {
            let progress = min(1, max(0, (CACurrentMediaTime() - resize.started) / resize.duration))
            let eased = 1 - pow(1 - progress, 3)
            setPanelHeight(resize.from + (resize.to - resize.from) * eased, anchor: resize.anchor, coordinate: resize.coordinate)
            if progress >= 1 { self.resize = nil }
        }
        if resize != nil { quietFor = 0; return }
        // 变过去要不了一秒，之后不动的样子就不用再画了。
        if !view.status.mood.ribbonMoves {
            quietFor += dt
            if quietFor > 1 { l.isPaused = true }
        } else {
            quietFor = 0
        }
    }

    private var quietFor = 0.0
}
