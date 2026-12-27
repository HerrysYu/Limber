import SwiftUI
import LimberCore

/// 六页设置。窗口默认内容尺寸为 880 × 600 点。
@MainActor
struct SettingsView: View {
    static let defaultContentSize = SettingsValues.contentSize

    @ObservedObject var model: AppModel
    @State var section: SettingsSection
    @State var detailsExpanded = false
    @State var customWordDraft = ""
    @State var isChoosingApp = false
    @State var candidateApps: [Preferences.BlockedApp] = []
    @State var isEditingKey = false
    @FocusState var customWordsFocused: Bool
    @StateObject var keyEntry: KeyEntry
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @ScaledMetric(relativeTo: .body) private var sidebarItemHeight = 44.0
    @ScaledMetric(relativeTo: .body) private var sidebarFontSize = 14.0
    @ScaledMetric(relativeTo: .title2) private var headerFontSize = 22.0
    @ScaledMetric(relativeTo: .body) var bodyFontSize = 14.0
    @ScaledMetric(relativeTo: .footnote) var smallFontSize = 13.0
    @ScaledMetric(relativeTo: .title3) var cardTitleFontSize = 16.0

    init(model: AppModel, section: SettingsSection = .general) {
        self.model = model
        _section = State(initialValue: section)
        _keyEntry = StateObject(wrappedValue: KeyEntry())
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if let notice = model.notice, !notice.isEmpty {
                        SettingsNotice(text: notice)
                            .padding(.bottom, 16)
                    }
                    Text(section.title)
                        .font(.system(size: headerFontSize, weight: .bold))
                        .foregroundStyle(UIInk.ink)
                        .padding(.bottom, 10)
                    page
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 40)
                .padding(.top, 32)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.defaultContentSize.width, height: Self.defaultContentSize.height)
        .background(UIInk.card)
        .onAppear(perform: syncCustomWordDraft)
        .onChange(of: model.preferences.risk.customWords) { _, words in
            if !customWordsFocused { customWordDraft = SettingsValues.riskWordsText(words) }
        }
        .onChange(of: section) { _, newSection in
            if newSection != .modelsAndCosts, isEditingKey {
                keyEntry.cancel()
                isEditingKey = false
            }
        }
        .onDisappear {
            keyEntry.cancel()
            isEditingKey = false
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SettingsSection.allCases) { item in
                Button {
                    section = item
                } label: {
                    Text(item.title)
                        .font(.system(size: sidebarFontSize, weight: section == item ? .semibold : .regular))
                        .foregroundStyle(section == item ? Color.white : UIInk.ink)
                        .frame(maxWidth: .infinity, minHeight: sidebarItemHeight, alignment: .leading)
                        .padding(.horizontal, 14)
                        .background(section == item ? UIInk.deep : .clear, in: RoundedRectangle(cornerRadius: 11))
                        .contentShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 28)
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .background(UIInk.field)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("设置分类"))
    }

    @ViewBuilder
    var page: some View {
        switch section {
        case .general: generalPage
        case .voice: voicePage
        case .motion: motionPage
        case .askFirst: askFirstPage
        case .blockedApps: blockedAppsPage
        case .modelsAndCosts: modelsAndCostsPage
        }
    }

}
