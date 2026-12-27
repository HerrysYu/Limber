import SwiftUI
import LimberCore
import LimberOperator

enum MenuPanelValues {
    static let recentStepLimit = 5

    static func recentSteps(_ note: TaskNote) -> [TaskNote.Step] {
        Array(note.steps.suffix(recentStepLimit))
    }

    static func stepEnding(_ step: TaskNote.Step) -> String {
        switch step.state {
        case .done:
            return String(format: "%.1f 秒", Double(max(0, step.milliseconds)) / 1000)
        case .failed:
            return step.remark ?? "没完成"
        case .cancelled:
            return step.remark ?? "你改主意了"
        case .denied:
            return step.remark ?? "你不同意了"
        }
    }

    static func usageText(_ meter: Meter) -> String {
        let dollars = meter.dollars.isFinite ? min(1_000_000, max(0, meter.dollars)) : 0
        let seconds = meter.seconds.isFinite ? max(0, meter.seconds) : 0
        let minutes = Int(min(1_000_000, floor(seconds / 60)))
        return String(format: "$%.2f，%d 分钟", dollars, minutes)
    }

    static func connectionNotice(isRunning: Bool, isConnected: Bool, mood: Status.Mood) -> String? {
        MenuSessionPresentation.connectionNotice(isRunning: isRunning, isConnected: isConnected, mood: mood)
    }
}

/// 菜单栏里的主面板。
@MainActor
struct MenuPanel: View {
    @ObservedObject var model: AppModel
    @State private var instruction = ""
    private let onSubmitInstruction: (String) -> Void
    private let onStartSession: () -> Void
    private let onFinishSession: () -> Void
    @ScaledMetric(relativeTo: .title2) private var titleSize = 20.0
    @ScaledMetric(relativeTo: .body) private var bodySize = 14.0
    @ScaledMetric(relativeTo: .footnote) private var smallSize = 12.0

    init(model: AppModel, onSubmitInstruction: ((String) -> Void)? = nil,
         onStartSession: (() -> Void)? = nil, onFinishSession: (() -> Void)? = nil) {
        self.model = model
        self.onSubmitInstruction = onSubmitInstruction ?? { model.instruct($0) }
        self.onStartSession = onStartSession ?? { model.toggleSession() }
        self.onFinishSession = onFinishSession ?? { model.toggleSession() }
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            panelContent
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical) {
                panelContent
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 680)
        }
        .frame(width: 360)
        .background(UIInk.card)
        .accessibilityElement(children: .contain)
        .onChange(of: model.isRunning) { _, isRunning in
            if !isRunning { instruction = "" }
        }
    }

    private var panelContent: some View {
        VStack(spacing: 0) {
            if model.isRunning {
                runningContent
            } else {
                idleContent
            }
            instructionEntry
            footer
        }
        .frame(width: 360)
    }

    private var idleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            noticeView
                .padding(.bottom, 12)
            Text("顺手")
                .font(.system(size: titleSize, weight: .bold))
                .foregroundStyle(UIInk.ink)
            Text("开始之后，声音和主屏幕的画面会实时传给 OpenAI，直到你点“收工”。")
                .font(.system(size: bodySize))
                .foregroundStyle(UIInk.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 18)

            Button(action: onStartSession) {
                Text("开始")
                    .font(.system(size: bodySize + 1, weight: .semibold))
                    .foregroundStyle(UIInk.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(UIInk.accent, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("开始语音和屏幕会话"))

            if model.hotkeyUnavailable {
                Text("快捷键不可用，请从菜单开始")
                    .font(.system(size: smallSize))
                    .foregroundStyle(UIInk.quiet)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
            } else {
                Text("或者按 \(model.preferences.hotkey.displayName)")
                    .font(.system(size: smallSize))
                    .foregroundStyle(UIInk.quiet)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .overlay(alignment: .bottom) { Rectangle().fill(UIInk.line).frame(height: 1) }
    }

    private var runningContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                RibbonView(mood: model.status.mood)
                    .frame(width: 84, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.status.mood.tag)
                        .font(.system(size: smallSize, weight: .semibold))
                        .foregroundStyle(model.status.mood == .yielded ? UIInk.yellow : UIInk.tag)
                    Text(model.status.line)
                        .font(.system(size: bodySize, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onFinishSession) {
                    Text("收工")
                        .font(.system(size: bodySize, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("结束当前会话"))
            }
            .padding(10)
            .background(UIInk.deep)

            noticeView
                .padding(.horizontal, 20)
                .padding(.top, 12)

            VStack(alignment: .leading, spacing: 6) {
                detailRow("目标", value: model.note.goal)
                if !model.note.now.isEmpty && model.note.now != model.status.line {
                    detailRow("现在", value: model.note.now)
                }
                detailRow("下一步", value: model.note.next)
                detailRow("你说过", value: model.note.wishes.suffix(3).joined(separator: "；"))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            if !MenuPanelValues.recentSteps(model.note).isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(MenuPanelValues.recentSteps(model.note)) { step in
                        stepRow(step)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { Rectangle().fill(UIInk.line).frame(height: 1) }
            }

        }
    }

    private var instructionEntry: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("不方便说话就打字")
                .font(.system(size: smallSize))
                .foregroundStyle(UIInk.quiet)
            InstructionField(
                text: $instruction,
                placeholder: "例如：先别发，标题改一下",
                fontSize: bodySize,
                onSubmit: onSubmitInstruction
            )
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .center)
            .padding(.horizontal, 14)
            .background(UIInk.card, in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).stroke(UIInk.edge, lineWidth: 1) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if !model.isRunning {
                HStack {
                    Text("今天用了")
                        .foregroundStyle(UIInk.quiet)
                    Spacer()
                    Text(MenuPanelValues.usageText(model.today))
                        .foregroundStyle(UIInk.ink)
                        .monospacedDigit()
                }
                .font(.system(size: bodySize))
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .overlay(alignment: .bottom) { Rectangle().fill(UIInk.line).frame(height: 1) }
            }

            HStack(spacing: 0) {
                footerButton("设置") { model.openSettings() }
                Rectangle().fill(UIInk.line).frame(width: 1, height: 44)
                footerButton("日志") { model.openLog() }
                Rectangle().fill(UIInk.line).frame(width: 1, height: 44)
                footerButton("退出") { model.quit() }
            }
            .frame(height: 44)
            .overlay(alignment: .top) {
                if model.isRunning { Rectangle().fill(UIInk.line).frame(height: 1) }
            }
        }
    }

    @ViewBuilder
    private var noticeView: some View {
        if let notice = model.notice, !notice.isEmpty {
            SettingsNotice(text: notice)
        } else if let notice = MenuPanelValues.connectionNotice(
            isRunning: model.isRunning,
            isConnected: model.isConnected,
            mood: model.status.mood
        ) {
            SettingsNotice(text: notice)
        }
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .foregroundStyle(UIInk.quiet)
                .frame(width: 44, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .foregroundStyle(UIInk.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: bodySize))
    }

    private func stepRow(_ step: TaskNote.Step) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(step.state == .cancelled || step.state == .denied ? "–" : "\(step.id)")
                .foregroundStyle(UIInk.quiet)
                .monospacedDigit()
                .frame(width: 18, alignment: .leading)
            Text(step.text + (step.state == .done ? (step.remark.map { "，\($0)" } ?? "") : ""))
                .foregroundStyle(step.state == .done ? UIInk.ink : UIInk.secondary)
                .strikethrough(step.state == .cancelled || step.state == .denied)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(MenuPanelValues.stepEnding(step))
                .font(.system(size: smallSize))
                .foregroundStyle(UIInk.quiet)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 88, alignment: .trailing)
        }
        .font(.system(size: bodySize))
        .accessibilityElement(children: .combine)
    }

    private func footerButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: bodySize))
                .foregroundStyle(UIInk.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
