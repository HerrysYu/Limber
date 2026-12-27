import SwiftUI
import LimberCore

extension SettingsView {
    var generalPage: some View {
        VStack(spacing: 0) {
            SettingsRow(title: "开始和收工", detail: "在哪个应用里按都管用") {
                SettingsPicker(
                    title: "开始和收工的快捷键",
                    selection: model.binding(\.hotkey),
                    values: Preferences.Hotkey.allCases,
                    label: { $0.displayName }
                )
            }
            SettingsRow(title: "立刻停手", detail: "改不了，免得记错") {
                Text("连按两次 Esc")
                    .font(.system(size: bodyFontSize, weight: .medium, design: .monospaced))
                    .foregroundStyle(UIInk.ink)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(UIInk.field, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel(Text("立刻停手，连按两次 Escape"))
            }
            SettingsToggleRow(
                title: "登录后自动打开",
                detail: "只待在菜单栏，不会自己开始听",
                isOn: model.binding(\.opensAtLogin)
            )
            SettingsToggleRow(
                title: "记下每一步的截图",
                detail: "平时只记文字和耗时；找毛病时再打开",
                isOn: model.binding(\.keepsScreenshots)
            )
            SettingsRow(title: "首次引导", detail: "重新查看声音和画面会传给 OpenAI 的说明") {
                SettingsActionButton(title: "重新打开") {
                    model.change { $0.hasFinishedOnboarding = false }
                    model.openOnboarding()
                }
            }
        }
    }

    var voicePage: some View {
        VStack(spacing: 0) {
            SettingsRow(title: "说话的声音", detail: "下次开会话时生效") {
                SettingsPicker(
                    title: "说话的声音",
                    selection: model.binding(\.voice),
                    values: Preferences.Voice.allCases,
                    label: { $0.displayName },
                    width: 190
                )
            }
            SettingsRow(title: "麦克风") {
                Text("系统默认输入设备")
                    .font(.system(size: bodyFontSize))
                    .foregroundStyle(UIInk.ink)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 150, minHeight: 44)
                    .background(UIInk.card, in: RoundedRectangle(cornerRadius: 11))
                    .overlay { RoundedRectangle(cornerRadius: 11).stroke(UIInk.edge, lineWidth: 1) }
                    .accessibilityLabel(Text("麦克风，使用系统默认输入设备"))
            }
            SettingsRow(title: "插话有多灵", detail: "太灵会被咳嗽打断，太钝要喊两声") {
                HStack(spacing: 10) {
                    Text("钝").font(.system(size: smallFontSize)).foregroundStyle(UIInk.secondary)
                    Slider(value: model.binding(\.bargeInSensitivity), in: 0...1, step: 0.01)
                        .tint(UIInk.deep)
                        .frame(width: 180)
                        .accessibilityLabel(Text("插话有多灵"))
                    Text("灵").font(.system(size: smallFontSize)).foregroundStyle(UIInk.secondary)
                }
            }
            SettingsToggleRow(
                title: "边听边动手",
                detail: "下次会话会更早转交。你一开口，仍会停手。",
                isOn: model.binding(\.actsWhileListening)
            )
        }
    }

    var motionPage: some View {
        VStack(spacing: 0) {
            CursorPreview(
                reduceMotion: reduceMotion,
                tuning: model.preferences.motion,
                showsTrail: model.preferences.showsTrail
            )
                .frame(height: 112)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, 4)
                .accessibilityLabel(Text(reduceMotion ? "影子光标的静态预览" : "影子光标按当前速度往返的预览"))

            SettingsRow(
                title: "手有多快",
                detail: "上面这段路现在要 \(SettingsValues.motionMilliseconds(model.preferences.motion)) 毫秒"
            ) {
                HStack(spacing: 10) {
                    Text("稳").font(.system(size: smallFontSize)).foregroundStyle(UIInk.secondary)
                    Slider(value: motionBinding(\.motion.speed, range: 0.5...2), in: 0.5...2, step: 0.1)
                        .tint(UIInk.deep)
                        .frame(width: 200)
                        .accessibilityLabel(Text("手有多快"))
                    Text("快").font(.system(size: smallFontSize)).foregroundStyle(UIInk.secondary)
                }
            }
            SettingsRow(title: "你停手多久后它再接着做", detail: "停下时还按着键就不算停") {
                SettingsPicker(
                    title: "你停手多久后它再接着做",
                    selection: model.binding(\.patience),
                    values: patienceValues,
                    label: { String(format: "%.1f 秒", $0) },
                    width: 120
                )
            }
            SettingsToggleRow(
                title: "显示影子光标",
                detail: "关掉后，按元素时你看不到它在按哪",
                isOn: model.binding(\.showsGhost)
            )
            SettingsToggleRow(title: "绸带拖尾", isOn: model.binding(\.showsTrail))

            SettingsDisclosure("详细手感参数", isExpanded: $detailsExpanded) {
                motionParameterRow("移动速度", unit: "倍", keyPath: \.motion.speed, range: 0.5...2)
                motionParameterRow("基础时间", unit: "秒", keyPath: \.motion.base, range: 0...1)
                motionParameterRow("距离增量", unit: "秒", keyPath: \.motion.perBit, range: 0...1)
                motionParameterRow("最短时间", unit: "秒", keyPath: \.motion.shortest,
                                   range: 0.02...max(0.02, min(2, model.preferences.motion.longest)))
                motionParameterRow("最长时间", unit: "秒", keyPath: \.motion.longest,
                                   range: max(0.02, min(3, model.preferences.motion.shortest))...3)
                motionParameterRow("弧线比例", unit: "倍", keyPath: \.motion.bowRatio, range: 0...0.25)
                motionParameterRow("弧线最大高度", unit: "点", keyPath: \.motion.bowMax, range: 0...100)
                motionParameterRow("离屏幕边缘", unit: "点", keyPath: \.motion.edge, range: 0...100)
                motionParameterRow("开口刹停时间", unit: "秒", keyPath: \.motion.brake, range: 0.01...1)
            }
        }
    }

    var askFirstPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("打开的这些，它动手前一定先停下来等你点头。")
                .font(.system(size: bodyFontSize))
                .foregroundStyle(UIInk.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            SettingsToggleRow(title: "发送", detail: "邮件、消息、发帖", isOn: riskBinding(.send))
            SettingsToggleRow(title: "付款", detail: "下单、转账、订阅", isOn: riskBinding(.pay))
            SettingsToggleRow(title: "删除", detail: "文件、邮件、记录", isOn: riskBinding(.delete))
            SettingsToggleRow(title: "覆盖文件", detail: "存储时碰到同名文件", isOn: riskBinding(.overwrite))
            SettingsToggleRow(
                title: "按钮上有这些字也先问",
                detail: "自己的高风险词",
                isOn: riskBinding(.custom)
            )
            VStack(alignment: .leading, spacing: 8) {
                TextField("按钮上的词，用顿号分开", text: $customWordDraft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(UIInk.card, in: RoundedRectangle(cornerRadius: 11))
                    .overlay { RoundedRectangle(cornerRadius: 11).stroke(UIInk.edge, lineWidth: 1) }
                    .accessibilityLabel(Text("按钮上有这些字也先问"))
                    .focused($customWordsFocused)
                    .onChange(of: customWordDraft) { _, text in
                        model.change { $0.risk.customWords = SettingsValues.riskWords(from: text) }
                    }
            }
            .padding(.vertical, 14)
        }
    }

    var blockedAppsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("这些应用在最前面时，它停发画面，也不碰键盘鼠标。")
                .font(.system(size: bodyFontSize))
                .foregroundStyle(UIInk.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            ForEach(model.preferences.blockedApps) { app in
                HStack(spacing: 12) {
                    Text(app.name)
                        .font(.system(size: bodyFontSize, weight: .semibold))
                        .foregroundStyle(UIInk.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("移出") {
                        model.change { $0.blockedApps.removeAll { $0.bundleID == app.bundleID } }
                    }
                    .font(.system(size: bodyFontSize, weight: .medium))
                    .foregroundStyle(UIInk.secondary)
                    .buttonStyle(.plain)
                    .frame(minWidth: 52, minHeight: 44)
                    .accessibilityLabel(Text("将\(app.name)移出不看名单"))
                }
                .frame(minHeight: 56)
                .overlay(alignment: .bottom) { Rectangle().fill(UIInk.line).frame(height: 1) }
            }
            SettingsActionButton(title: "添加应用") {
                candidateApps = SettingsValues.availableApps(
                    model.runningApps(),
                    excluding: model.preferences.blockedApps
                )
                isChoosingApp = true
            }
            .padding(.top, 18)
            .popover(isPresented: $isChoosingApp, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("选择当前运行的应用")
                        .font(.system(size: bodyFontSize, weight: .semibold))
                        .foregroundStyle(UIInk.ink)
                    if candidateApps.isEmpty {
                        Text("没有可添加的运行中应用")
                            .font(.system(size: smallFontSize))
                            .foregroundStyle(UIInk.quiet)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(candidateApps) { app in
                                    Button {
                                        model.change { $0.blockedApps.append(app) }
                                        isChoosingApp = false
                                    } label: {
                                        Text(app.name)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 36)
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                    }
                }
                .padding(14)
                .frame(width: 270, alignment: .leading)
                .background(UIInk.card)
            }
        }
    }

    var modelsAndCostsPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ForEach(BackendModel.allCases, id: \.self) { backend in
                    let selected = model.preferences.model == backend
                    Button {
                        model.change { $0.model = backend }
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(backend.displayName)
                                .font(.system(size: cardTitleFontSize, weight: .semibold))
                                .foregroundStyle(UIInk.ink)
                            Text(backend == .luna ? "快，便宜，默认用它" : "更准，价钱是十倍")
                                .font(.system(size: smallFontSize))
                                .foregroundStyle(UIInk.quiet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                        .padding(.horizontal, 18)
                        .choiceCard(selected: selected)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityLabel(Text("\(backend.displayName)，\(backend == .luna ? "快，便宜，默认用它" : "更准，价钱是十倍")"))
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 8)

            SettingsRow(title: "想得多深", detail: "越深越稳，也越慢") {
                SettingsPicker(
                    title: "想得多深",
                    selection: model.binding(\.effort),
                    values: [.low, .none, .medium],
                    label: { $0.displayName },
                    width: 170
                )
            }
            SettingsToggleRow(
                title: "优先响应",
                detail: "反应更快，模型部分按两倍计价",
                isOn: model.binding(\.usesPriority)
            )
            SettingsRow(title: "每天最多花", detail: "到了就收工，当天不再开始") {
                HStack(spacing: 8) {
                    Text("$").foregroundStyle(UIInk.secondary)
                    SettingsNumberField(title: "每天最多花多少美元", value: dailyLimitBinding, width: 88, places: 0...2)
                }
            }
            SettingsRow(title: "API key", detail: model.hasKey ? "存在这台 Mac 的钥匙串里" : "还没有设置，保存在这台 Mac 的钥匙串里") {
                SettingsActionButton(title: model.hasKey ? "换一个" : "设置 key") {
                    isEditingKey.toggle()
                    if !isEditingKey { keyEntry.cancel() }
                }
            }
            if isEditingKey {
                VStack(alignment: .leading, spacing: 10) {
                    SecureField("粘贴新的 API key", text: $keyEntry.text)
                        .textFieldStyle(.roundedBorder)
                        .disabled(keyEntry.isBusy)
                        .accessibilityLabel(Text("新的 API key"))
                        .onSubmit { submitKey() }
                    if let error = keyEntry.error, !error.isEmpty {
                        Text(error)
                            .font(.system(size: smallFontSize))
                            .foregroundStyle(UIInk.bad)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SettingsActionButton(title: keyEntry.isBusy ? "正在检查…" : "保存") { submitKey() }
                            .disabled(keyEntry.isBusy || keyEntry.text.isEmpty)
                        Button("取消") {
                            keyEntry.cancel()
                            isEditingKey = false
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(UIInk.secondary)
                        .frame(minHeight: 44)
                    }
                }
                .padding(.vertical, 12)
            }
        }
    }

    var patienceValues: [Double] {
        let choices = [0.5, 0.8, 1.5, 3.0]
        guard choices.contains(where: { abs($0 - model.preferences.patience) < 0.001 }) else {
            return [model.preferences.patience] + choices
        }
        return choices
    }

    var dailyLimitBinding: Binding<Double> {
        Binding(
            get: { max(0, model.preferences.dailyLimit) },
            set: { value in
                guard value.isFinite else { return }
                model.change { $0.dailyLimit = max(0, value) }
            }
        )
    }

    func motionParameterRow(
        _ title: String,
        unit: String,
        keyPath: WritableKeyPath<Preferences, Double>,
        range: ClosedRange<Double>
    ) -> some View {
        SettingsRow(title: title) {
            HStack(spacing: 8) {
                SettingsNumberField(title: title, value: motionBinding(keyPath, range: range))
                Text(unit).font(.system(size: smallFontSize)).foregroundStyle(UIInk.quiet).frame(width: 24, alignment: .leading)
            }
        }
    }

    func motionBinding(
        _ keyPath: WritableKeyPath<Preferences, Double>,
        range: ClosedRange<Double>
    ) -> Binding<Double> {
        Binding(
            get: {
                let value = model.preferences[keyPath: keyPath]
                return value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : range.lowerBound
            },
            set: { value in
                guard value.isFinite else { return }
                model.change { $0[keyPath: keyPath] = min(max(value, range.lowerBound), range.upperBound) }
            }
        )
    }

    func riskBinding(_ kind: RiskKind) -> Binding<Bool> {
        Binding(
            get: { model.preferences.risk.enabled.contains(kind) },
            set: { enabled in
                model.change { SettingsValues.setRisk(kind, enabled: enabled, in: &$0.risk) }
            }
        )
    }

    func syncCustomWordDraft() {
        customWordDraft = SettingsValues.riskWordsText(model.preferences.risk.customWords)
    }

    func submitKey() {
        keyEntry.submit(to: model) {
            isEditingKey = false
        }
    }
}
