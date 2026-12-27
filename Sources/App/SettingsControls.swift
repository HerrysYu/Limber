import SwiftUI

/// 右侧控件保留完整宽度，标题和说明在剩余空间折行。
struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    private let control: () -> Control

    @ScaledMetric(relativeTo: .body) private var verticalInset = 14.0
    @ScaledMetric(relativeTo: .body) private var titleSize = 14.0
    @ScaledMetric(relativeTo: .footnote) private var detailSize = 13.0

    init(
        title: String,
        detail: String? = nil,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.detail = detail
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(UIInk.ink)
                if let detail {
                    Text(detail)
                        .font(.system(size: detailSize))
                        .foregroundStyle(UIInk.quiet)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)

            control()
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, verticalInset)
        .overlay(alignment: .bottom) {
            Rectangle().fill(UIInk.line).frame(height: 1)
        }
    }
}

struct SettingsToggleRow: View {
    let title: String
    let detail: String?
    @Binding var isOn: Bool

    init(title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(SettingsPillToggleStyle(title: title))
        }
    }
}

struct SettingsPillToggleStyle: ToggleStyle {
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        SettingsPillToggle(title: title, isOn: configuration.isOn) {
            configuration.isOn.toggle()
        }
    }
}

private struct SettingsPillToggle: View {
    let title: String
    let isOn: Bool
    let action: () -> Void

    @ScaledMetric(relativeTo: .body) private var width = 52.0
    @ScaledMetric(relativeTo: .body) private var trackHeight = 30.0
    @ScaledMetric(relativeTo: .body) private var thumbSize = 24.0
    @ScaledMetric(relativeTo: .body) private var hitHeight = 44.0

    var body: some View {
        Button {
            action()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? UIInk.accent : UIInk.edge)
                    .frame(width: width, height: trackHeight)
                Circle().fill(isOn ? UIInk.onAccent : Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .padding(3)
            }
            .frame(width: width, height: hitHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(isOn ? "开" : "关"))
        .accessibilityHint(Text("切换\(title)"))
    }
}

struct SettingsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let label: (Value) -> String
    var width: CGFloat = 150

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(values, id: \.self) { value in
                Text(label(value)).tag(value)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .buttonStyle(.borderless)
        .frame(width: width, height: 44)
        .background(UIInk.card, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).stroke(UIInk.edge, lineWidth: 1)
        }
        .accessibilityLabel(Text(title))
    }
}

struct SettingsNumberField: View {
    let title: String
    @Binding var value: Double
    var width: CGFloat = 92
    var places: ClosedRange<Int> = 0...3

    @ScaledMetric(relativeTo: .body) private var height = 44.0

    var body: some View {
        TextField(title, value: $value, format: .number.precision(.fractionLength(places)))
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .frame(width: width, height: height)
            .padding(.horizontal, 12)
            .background(UIInk.card, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11).stroke(UIInk.edge, lineWidth: 1)
            }
            .accessibilityLabel(Text(title))
    }
}

struct SettingsDisclosure<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    private let content: () -> Content

    init(
        _ title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        _isExpanded = isExpanded
        self.content = content
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(spacing: 0, content: content)
                .padding(.leading, 18)
        } label: {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(UIInk.ink)
        }
        .tint(UIInk.deep)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) {
            Rectangle().fill(UIInk.line).frame(height: 1)
        }
    }
}

struct SettingsNotice: View {
    let text: String

    @ScaledMetric(relativeTo: .footnote) private var fontSize = 13.0

    var body: some View {
        Label(text, systemImage: "exclamationmark.circle.fill")
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(UIInk.bad)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(UIInk.field, in: RoundedRectangle(cornerRadius: 11))
            .accessibilityAddTraits(.updatesFrequently)
    }
}

struct SettingsActionButton: View {
    let title: String
    var prominent = false
    let action: () -> Void

    @ScaledMetric(relativeTo: .body) private var fontSize = 14.0
    @ScaledMetric(relativeTo: .body) private var minHeight = 44.0

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(prominent ? UIInk.onAccent : UIInk.secondary)
                .padding(.horizontal, 18)
                .frame(minHeight: minHeight)
                .background(prominent ? UIInk.accent : UIInk.card, in: RoundedRectangle(cornerRadius: 11))
                .overlay {
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(prominent ? UIInk.accent : UIInk.edge, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }
}
