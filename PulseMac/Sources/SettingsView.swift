import SwiftUI
import PulseCore

/// One data source in the settings list: a plain navigation row (name, summary, state, ›).
/// The enable switch and any connection flow live on the source's own detail page, so every
/// provider — connectable or not — shares one row shape and one behavior.
struct ProviderRow: View {
    @Environment(AppState.self) private var appState
    let descriptor: ProviderDescriptor
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.name)
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(PulseLocalization.localizedString(statusKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private var statusKey: String {
        // One question per row: does this source participate in quotes? The
        // credential story lives on the detail page, where an unverified account
        // source keeps its enable switch locked — so "not enabled" covers it.
        appState.isProviderConfigured(descriptor.id) && appState.isProviderEnabled(descriptor.id)
            ? "provider.status.on"
            : "provider.status.off"
    }

    private var summary: String {
        // The list only previews market coverage; capabilities and freshness live on
        // the detail page. Derive this from the descriptor so the two stay in sync.
        let separator = PulseLocalization.localizedString("provider.summary.separator")
        // Metals present as one asset class across two markets; the preview
        // should name it once.
        var names: [String] = []
        for market in Market.allCases where descriptor.markets.contains(market) {
            let name = market.displayName
            if !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: separator)
    }
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.pulseHost) private var host
    @Binding var route: PopoverRoute
    @StateObject private var softwareUpdate = SoftwareUpdateController.shared
    @State private var diagnosticsFeedback: ShareFeedback?
    @AppStorage(PanoramaData.enabledKey) private var collectsPanorama = false

    var body: some View {
        @Bindable var settings = appState.settings

        VStack(spacing: 0) {
            header

            Form {
                Section {
                    Toggle(
                        PulseLocalization.localizedString("settings.general.launchAtLogin"),
                        isOn: $settings.launchAtLogin
                    )
                    settingsDestinationRow(
                        titleKey: "settings.appearance.row",
                        route: .appearanceSettings
                    )
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.general"))
                }

                Section {
                    IntradayTFeeSettingsSection()
                } header: {
                    Text(tCopy("做 T", "Intraday T"))
                } footer: {
                    Text(tCopy("按账户和品种设置，用于估算净盈亏，不影响已录入的成交费用。",
                                 "Set fees by account and security. Recorded fill fees stay unchanged."))
                }

                Section {
                    Toggle("在这台 Mac 采集全景", isOn: $collectsPanorama)
                    if collectsPanorama {
                        Text(appState.panorama.collectorStatus ?? "等待交易时段")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("A 股全景")
                } footer: {
                    Text("只在一台 Mac 开启。FFF 运行时每分钟采集一次，保存到同步文件夹。")
                }

                Section("计划提醒") {
                    PlanAlertSettingsView()
                }

                Section {
                    providerGroupRow(titleKey: "settings.section.providers.accounts", kind: .accounts)
                    providerGroupRow(titleKey: "settings.section.providers.builtin", kind: .builtin)
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.providers"))
                } footer: {
                    if appState.providerDescriptors.allSatisfy({ !appState.isProviderEnabled($0.id) }) {
                        Text(PulseLocalization.localizedString("settings.providers.allDisabled"))
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Button {
                        route = .mcpSettings
                    } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(PulseLocalization.localizedString(mcpRowStatusKey))
                                    .foregroundStyle(.secondary)
                                settingsChevron
                            }
                        } label: {
                            Text(PulseLocalization.localizedString("settings.mcp.row"))
                        }
                    }
                    .buttonStyle(.pressable)
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.agents"))
                }

                Section {
                    settingsDestinationRow(
                        titleKey: "settings.data.row",
                        route: .dataSettings,
                        statusKey: dataRowStatusKey
                    )
                    Toggle(
                        PulseLocalization.localizedString("settings.general.anonymousAnalytics"),
                        isOn: $settings.shareAnonymousUsageData
                    )
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.data"))
                } footer: {
                    Text(PulseLocalization.localizedString("settings.general.anonymousAnalyticsHelp"))
                }

                Section {
                    LabeledContent(
                        PulseLocalization.localizedString("settings.updates.currentVersion"),
                        value: "\(softwareUpdate.currentVersion) (\(softwareUpdate.currentBuild))"
                    )
                    Button(PulseLocalization.localizedString("settings.updates.check")) {
                        softwareUpdate.checkForUpdates()
                    }
                    .disabled(!softwareUpdate.isConfigured)
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.updates"))
                }

                Section {
                    // The address is a value, not a link: it has to be readable and
                    // copyable even on a Mac with no mail client configured.
                    LabeledContent(PulseLocalization.localizedString("feedback.emailLabel")) {
                        HStack(spacing: 4) {
                            Text(SupportLinks.supportEmail)
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            IconButton(
                                systemName: "doc.on.doc",
                                help: PulseLocalization.localizedString("feedback.copyEmail")
                            ) {
                                showDiagnosticsFeedback(content: .text, isSuccess: SupportLinks.copyEmailAddress())
                            }
                        }
                    }
                    Button(PulseLocalization.localizedString("feedback.sendEmail")) {
                        switch SupportDiagnostics.emailReport(appState: appState, host: host) {
                        case .drafted: break
                        case .copiedInstead: showDiagnosticsFeedback(content: .emailFallback, isSuccess: true)
                        case .failed: showDiagnosticsFeedback(content: .emailFallback, isSuccess: false)
                        }
                    }
                    Button(PulseLocalization.localizedString("feedback.copyDiagnostics")) {
                        showDiagnosticsFeedback(
                            content: .diagnostics,
                            isSuccess: SupportDiagnostics.copyReport(appState: appState, host: host)
                        )
                    }
                } header: {
                    Text(PulseLocalization.localizedString("settings.section.support"))
                } footer: {
                    Text(PulseLocalization.localizedString("settings.support.help"))
                }

                #if DEBUG
                Section {
                    Button(PulseLocalization.localizedString("diagnostics.copyReorderLog")) {
                        showDiagnosticsFeedback(
                            content: .text,
                            isSuccess: ReorderDiagnostics.shared.copyLog()
                        )
                    }
                    Button(PulseLocalization.localizedString("onboarding.reset")) {
                        appState.onboarding.reset()
                    }
                }
                #endif
            }
            .formStyle(.grouped)
            .controlSize(.small)
            .scrollContentBackground(.hidden)
            .softScrollEdgeEffect(for: .all)
        }
        .onAppear { PulseTelemetry.signal(.settingsOpened) }
    }

    private func settingsDestinationRow(
        titleKey: String,
        route destination: PopoverRoute,
        statusKey: String? = nil
    ) -> some View {
        Button {
            route = destination
        } label: {
            LabeledContent {
                HStack(spacing: 6) {
                    if let statusKey {
                        Text(PulseLocalization.localizedString(statusKey))
                            .foregroundStyle(.secondary)
                    }
                    settingsChevron
                }
            } label: {
                Text(PulseLocalization.localizedString(titleKey))
            }
        }
        .buttonStyle(.pressable)
    }

    /// Navigation row into one class of data sources, in the same shape as the
    /// data-and-privacy row below.
    private func providerGroupRow(titleKey: String, kind: ProviderListKind) -> some View {
        Button {
            route = .providerList(kind)
        } label: {
            LabeledContent {
                settingsChevron
            } label: {
                Text(PulseLocalization.localizedString(titleKey))
            }
        }
        .buttonStyle(.pressable)
    }

    private var settingsChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private var header: some View {
        HStack(spacing: 8) {
            IconButton(systemName: "chevron.left", help: PulseLocalization.localizedString("action.backHelp")) {
                route = .list
            }
            Text(PulseLocalization.localizedString("settings.title"))
                .font(.system(size: 13, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, host == .pinnedWindow ? 2 : 8)
        .padding(.bottom, 8)
        .overlay(alignment: .trailing) {
            if let diagnosticsFeedback {
                ShareFeedbackHUD(feedback: diagnosticsFeedback)
                    .padding(.trailing, 10)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))
                    .allowsHitTesting(false)
            }
        }
    }

    /// The Data row reports sync at a glance. A conflict the user never opens
    /// the page to see is a conflict that never gets resolved.
    private var dataRowStatusKey: String {
        let sync = appState.folderSync
        if sync.lastError != nil || !sync.conflictSummaries.isEmpty || !sync.boardConflicts.isEmpty {
            return "settings.data.rowStatus.attention"
        }
        return sync.isConfigured ? "settings.data.rowStatus.on" : "settings.data.rowStatus.off"
    }

    private var mcpRowStatusKey: String {
        switch appState.agentServer?.status {
        case .running:
            "settings.mcp.rowStatus.on"
        case .failed:
            "settings.mcp.rowStatus.attention"
        case .stopped, nil:
            "settings.mcp.rowStatus.off"
        }
    }

    @MainActor
    private func showDiagnosticsFeedback(content: ShareFeedback.Content, isSuccess: Bool) {
        let feedback = ShareFeedback(content: content, isSuccess: isSuccess)
        withAnimation(.snappy(duration: 0.2)) {
            diagnosticsFeedback = feedback
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(feedback.isSuccess ? 1.5 : 3))
            guard diagnosticsFeedback?.id == feedback.id else { return }
            withAnimation(.snappy(duration: 0.2)) {
                diagnosticsFeedback = nil
            }
        }
    }
}

// MARK: - Intraday-T fees

private struct IntradayTFeeSettingsSection: View {
    @Environment(AppState.self) private var appState
    @State private var otherAccount: BrokerageAccountID?
    @State private var security: IntradayTSecurity = .stock
    @State private var commission = ""
    @State private var minimum = ""
    @State private var tax = ""
    @State private var transfer = ""
    @State private var error: String?
    @State private var saved = false
    @State private var loadedFees: IntradayTFees?

    /// The actual active brokerage account, unless the user chose another one
    /// in the picker for a one-off edit.
    private var account: BrokerageAccountID {
        otherAccount ?? appState.watchlist.activeBrokerageAccountID
    }

    private var storedFees: IntradayTFees? {
        appState.intradayT.fees(for: account, kind: security)
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                if appState.watchlist.brokerageAccountsEnabled {
                    Picker(tCopy("账户", "Account"), selection: Binding(
                        get: { account }, set: { otherAccount = $0 }
                    )) {
                        ForEach(BrokerageAccountID.allCases) { id in
                            Text(AccountIdentity.title(id)).tag(id)
                        }
                    }
                } else {
                    Text(AccountIdentity.title(account)).font(.caption)
                }
                Picker(tCopy("品种", "Security"), selection: $security) {
                    Text(tCopy("股票", "Stocks")).tag(IntradayTSecurity.stock)
                    Text(tCopy("ETF", "ETFs")).tag(IntradayTSecurity.etf)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 3) {
                    GridRow {
                        feeField(tCopy("佣金 %", "Commission %"), text: $commission)
                        feeField(tCopy("最低佣金 ¥", "Minimum ¥"), text: $minimum)
                    }
                    GridRow {
                        feeField(tCopy("卖出税 %", "Sell tax %"), text: $tax)
                        feeField(tCopy("过户费 %", "Transfer %"), text: $transfer)
                    }
                }

                HStack(spacing: 4) {
                    Button(tCopy("恢复参考", "Use reference")) { save(nil) }
                    Spacer(minLength: 2)
                    Button(tCopy("保存", "Save")) { saveFromFields() }
                        .buttonStyle(.borderedProminent)
                }

                Text(storedFees == nil
                     ? tCopy("当前使用参考费率", "Using reference fees")
                     : tCopy("当前使用已保存费率", "Using saved fees"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if saved {
                    Label(tCopy("已保存", "Saved"), systemImage: "checkmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if let error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text(tCopy("交易费率", "Trading fees"))
        }
        .onAppear { load() }
        .onChange(of: account) { _, _ in load() }
        .onChange(of: security) { _, _ in load() }
        .onChange(of: storedFees) { _, _ in if loadedFees != storedFees { load() } }
        .onChange(of: appState.watchlist.activeBrokerageAccountID) { _, _ in otherAccount = nil }
    }

    private func feeField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField(label, text: Binding(get: { text.wrappedValue }, set: {
                text.wrappedValue = $0
                saved = false
                error = nil
            }))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saveFromFields() {
        guard let commission = tDecimal(commission), let minimum = tDecimal(minimum),
              let tax = tDecimal(tax), let transfer = tDecimal(transfer) else {
            saved = false
            error = tCopy("请填写各项费率，不收取的项目填 0。", "Enter each fee. Set unused fees to 0.")
            return
        }
        save(IntradayTFees(commissionRate: commission / 100,
                           minimumCommission: minimum,
                           sellTaxRate: tax / 100,
                           transferRate: transfer / 100))
    }

    private func save(_ fees: IntradayTFees?) {
        do {
            try appState.intradayT.setFees(fees, account: account, kind: security)
            load()
            saved = true
        } catch {
            saved = false
            self.error = error.localizedDescription
        }
    }

    private func load() {
        loadedFees = storedFees
        let fees = storedFees ?? .reference(for: security)
        func string(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }
        commission = string(fees.commissionRate * 100)
        minimum = string(fees.minimumCommission)
        tax = string(fees.sellTaxRate * 100)
        transfer = string(fees.transferRate * 100)
        error = nil
        saved = false
    }
}
