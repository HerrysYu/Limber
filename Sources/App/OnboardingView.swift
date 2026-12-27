import LimberCore
import LimberOperator
import SwiftUI

@MainActor
struct OnboardingView: View {
    @ObservedObject private var model: AppModel
    @StateObject private var flow: OnboardingFlow
    @ScaledMetric(relativeTo: .title) private var titleSize = 26.0
    @ScaledMetric(relativeTo: .body) private var bodySize = 15.0

    init(model: AppModel, step: Int? = nil, progressStore: OnboardingProgressStore? = nil) {
        _model = ObservedObject(wrappedValue: model)
        _flow = StateObject(wrappedValue: OnboardingFlow(model: model, step: step, progressStore: progressStore))
    }

    var body: some View {
        VStack(spacing: 0) {
            RibbonView(mood: ribbonMood, large: true)
                .background(UIInk.deep)
            ScrollView(.vertical) {
                page
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 56)
                    .padding(.top, 26)
                    .padding(.bottom, 16)
            }
            .accessibilityLabel("引导内容")
            footer
        }
        .frame(width: 720, height: 560)
        .background(UIInk.page)
        .foregroundStyle(UIInk.ink)
        .onDisappear { flow.windowDidClose() }
        .onChange(of: model.permissions) { _, permissions in flow.permissionsChanged(permissions) }
        .onChange(of: model.hasKey) { _, hasKey in flow.keyAvailabilityChanged(hasKey) }
    }

    private var ribbonMood: Status.Mood {
        switch flow.step {
        case 1: return .yielded
        case 2: return .thinking
        case 3: return .listening
        case 4: return .done
        default: return .idle
        }
    }

    @ViewBuilder
    private var page: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let notice = flow.notice {
                Text(notice)
                    .font(.system(size: bodySize - 2))
                    .foregroundStyle(UIInk.bad)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            switch flow.step {
            case 0: introduction
            case 1: permissions
            case 2: keyPage
            case 3: voices
            case 4: trial
            default: introduction
            }
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("你说，它动手")
            Text("你说要做什么，它看着屏幕替你点、替你打字。你随时可以插话，一碰鼠标它就让开。")
            Text("用的时候，你的声音和主屏幕画面会实时传给 OpenAI，用的是你自己的 API key，费用记在你的账上。")
        }
        .font(.system(size: bodySize))
        .lineSpacing(4)
        .frame(maxWidth: bodySize * 32, alignment: .leading)
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("先给它三样权限")
            VStack(spacing: 10) {
                PermissionRow(
                    model: model,
                    permission: .control,
                    name: "辅助功能",
                    reason: "替你点按钮、打字，也靠它听见你伸手了"
                )
                PermissionRow(
                    model: model,
                    permission: .screen,
                    name: "屏幕录制",
                    reason: "看得见屏幕，知道自己点对没有"
                )
                PermissionRow(
                    model: model,
                    permission: .microphone,
                    name: "麦克风",
                    reason: "听你说话"
                )
            }
        }
    }

    private var keyPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("填上你的 OpenAI API key")
            Text("只存在这台 Mac 的钥匙串里，不进日志，也不传给别人。")
                .padding(.bottom, 6)
            if model.hasKey {
                Label("已经有 key，可以直接下一步。", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(UIInk.accent)
                    .padding(.bottom, 2)
            }
            Text("API key")
                .font(.system(size: bodySize - 2, weight: .medium))
            SecureField("sk-", text: Binding(
                get: { flow.keyEntry.text },
                set: { flow.keyEntry.text = $0 }
            ))
                .font(.system(size: bodySize))
                .textFieldStyle(.plain)
                .padding(.horizontal, 16)
                .frame(height: 48)
                .background(UIInk.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(UIInk.edge, lineWidth: 1)
                }
                .accessibilityLabel("OpenAI API key")
                .privacySensitive()
                .disabled(flow.keyEntry.isBusy)
                .onSubmit { flow.advance() }
            if let error = flow.keyEntry.error {
                Text(error)
                    .font(.system(size: bodySize - 2))
                    .foregroundStyle(UIInk.bad)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Text("语音加画面每分钟 $0.07，连续开一小时约 $4.2。设置里可以定一个每天的上限。")
                .font(.system(size: bodySize - 2))
                .foregroundStyle(UIInk.quiet)
                .padding(.top, 2)
        }
    }

    private var voices: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("挑一个声音")
            HStack(alignment: .top, spacing: 12) {
                voiceCard(.bailin, name: "女声")
                voiceCard(.tanyang, name: "男声")
            }
            Text("之后在设置里随时能换。")
                .font(.system(size: bodySize - 2))
                .foregroundStyle(UIInk.quiet)
                .padding(.top, 2)
        }
    }

    private var trial: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("试一次")
            Text("对它说：")
                .padding(.top, 2)
            Text("“打开备忘录，新建一条，标题写今天的日期。”")
                .font(.system(size: bodySize + 6, weight: .semibold))
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.bottom, 4)
            Text("做到一半可以改口，也可以伸手去动鼠标。要它立刻停手，连按两次 Esc。")
                .lineSpacing(4)
        }
        .font(.system(size: bodySize))
    }

    private var footer: some View {
        HStack {
            Button {
                flow.goBack()
            } label: {
                Text("上一步")
                    .foregroundStyle(UIInk.secondary)
                    .frame(minWidth: 88, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .opacity(flow.step == 0 ? 0 : 1)
                .disabled(flow.step == 0)
                .accessibilityHidden(flow.step == 0)

            Spacer()
            Text("\(flow.step + 1) / 5")
                .font(.system(size: bodySize - 2, weight: .medium, design: .rounded))
                .foregroundStyle(UIInk.quiet)
                .monospacedDigit()
                .accessibilityLabel("第 \(flow.step + 1) 步，共五步")
            Spacer()

            Button {
                flow.advance()
            } label: {
                Text(nextTitle)
                    .font(.system(size: bodySize, weight: .semibold))
                    .foregroundStyle(UIInk.onAccent)
                    .padding(.horizontal, 20)
                    .frame(minWidth: 120, minHeight: 46)
                    .background(UIInk.accent, in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .opacity(flow.canContinue ? 1 : 0.55)
            }
                .buttonStyle(.plain)
                .disabled(!flow.canContinue)
                .keyboardShortcut(.defaultAction)
                .accessibilityHint(nextAccessibilityHint)
        }
        .padding(.horizontal, 56)
        .frame(height: 84)
    }

    private var nextTitle: String {
        if flow.step == 4 { return "开始用" }
        if flow.step == 2 {
            if flow.keyEntry.isBusy { return "正在验证…" }
            if !flow.keyEntry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "验证并保存" }
        }
        return "下一步"
    }

    private var nextAccessibilityHint: String {
        guard flow.step == 2 else { return flow.step == 4 ? "检查条件并开始使用" : "继续引导" }
        if flow.keyEntry.isBusy { return "正在验证 API key" }
        if flow.keyEntry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "可以先跳过。开始用时会检查 API key。"
        }
        return "验证并保存 API key 后继续"
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: titleSize, weight: .semibold))
            .lineSpacing(2)
            .accessibilityAddTraits(.isHeader)
    }

    private func voiceCard(_ voice: Preferences.Voice, name: String) -> some View {
        let selected = model.preferences.voice == voice
        return Button {
            model.change { $0.voice = voice }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: bodySize + 2, weight: .semibold))
                Text(voice == .bailin ? "bailin" : "tanyang")
                    .font(.system(size: bodySize - 2))
                    .foregroundStyle(UIInk.quiet)
            }
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .choiceCard(selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name)，\(voice.displayName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private struct PermissionRow: View {
    @ObservedObject var model: AppModel
    let permission: AppPermission
    let name: String
    let reason: String
    @ScaledMetric(relativeTo: .body) private var bodySize = 15.0

    private var isGranted: Bool { model.permissions.contains(permission) }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: bodySize + 1, weight: .semibold))
                Text(reason).font(.system(size: bodySize - 2)).foregroundStyle(UIInk.quiet)
            }
            Spacer(minLength: 10)
            Button {
                model.requestPermission(permission)
            } label: {
                HStack(spacing: 6) {
                    if isGranted { Image(systemName: "checkmark") }
                    Text(isGranted ? "给好了" : "去打开")
                }
                .font(.system(size: bodySize - 1, weight: .semibold))
                .foregroundStyle(isGranted ? UIInk.ink : UIInk.onAccent)
                .frame(width: 104, height: 44)
                .background(isGranted ? UIInk.field : UIInk.accent, in: RoundedRectangle(cornerRadius: 11))
                .contentShape(RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .disabled(isGranted)
            .accessibilityLabel("\(name)，\(isGranted ? "已给好" : "去打开")")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .background(UIInk.card, in: RoundedRectangle(cornerRadius: 12))
    }
}
