import smc_power
import SwiftUI

nonisolated enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general = "General"
    case dashboard = "Dashboard"
    case charging = "Charging"
    case advanced = "Advanced"
    case shortcuts = "Shortcuts & Help"
    case about = "About"

    var id: String {
        rawValue
    }

    var title: LocalizedStringKey {
        switch self {
        case .general: return "General"
        case .dashboard: return "Dashboard"
        case .charging: return "Charging"
        case .advanced: return "Advanced"
        case .shortcuts: return "Shortcuts & Help"
        case .about: return "About"
        }
    }

    var iconName: String {
        switch self {
        case .general:
            return "SettingsIconGeneral"
        case .dashboard:
            return "SettingsIconDashboard"
        case .charging:
            return "SettingsIconCharging"
        case .advanced:
            return "SettingsIconAdvanced"
        case .shortcuts:
            return "SettingsIconShortcuts"
        case .about:
            return "SettingsIconAbout"
        }
    }
}

nonisolated enum SettingsSectionID: String, Hashable, CaseIterable, Sendable {
    case generalStartup
    case generalMenuBarIcon
    case generalNotchHUD
    case dashboardStatus
    case dashboardBatteryHealth
    case dashboardPower
    case dashboardEnergyImpact
    case dashboardVisuals
    case chargingManagement
    case chargingDischarge
    case chargingSleepPrevention
    case chargingSailingMode
    case chargingHeatProtection
    case chargingMagSafeLED
    case chargingCalibration
    case advancedBatteryReading
    case advancedMenuControls
    case shortcutsOverview
    case shortcutsURLReference
    case aboutApp
    case aboutDeveloper
    case aboutCommunity
    case aboutDiagnostics
    case aboutUpdates
}

nonisolated struct SettingsScrollRequest: Equatable, Sendable {
    let sectionID: SettingsSectionID
    let token: UUID

    init(sectionID: SettingsSectionID, token: UUID = UUID()) {
        self.sectionID = sectionID
        self.token = token
    }
}

nonisolated struct SettingsTopic: Identifiable, Hashable, Sendable {
    let id: SettingsSectionID
    let tab: SettingsTab
    let titleKey: String
    let keywords: [String]
    let requiresMagSafe: Bool
    let hiddenInNativeMode: Bool

    init(
        id: SettingsSectionID,
        tab: SettingsTab,
        titleKey: String,
        keywords: [String],
        requiresMagSafe: Bool = false,
        hiddenInNativeMode: Bool = false
    ) {
        self.id = id
        self.tab = tab
        self.titleKey = titleKey
        self.keywords = keywords
        self.requiresMagSafe = requiresMagSafe
        self.hiddenInNativeMode = hiddenInNativeMode
    }

    func isAvailable(for capabilities: DeviceCapabilities) -> Bool {
        if requiresMagSafe && !capabilities.hasMagSafe {
            return false
        }
        if hiddenInNativeMode && capabilities.nativeMode {
            return false
        }
        return true
    }

    func matches(
        _ query: String,
        localize: (String) -> String = { String(localized: String.LocalizationValue($0)) }
    ) -> Bool {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return true }

        let searchable = [titleKey, localize(titleKey), tab.rawValue, localize(tab.rawValue)]
            + keywords
            + keywords.map(localize)

        return tokens.allSatisfy { token in
            searchable.contains { $0.localizedCaseInsensitiveContains(token) }
        }
    }
}

nonisolated enum SettingsSearchCatalog {
    static let allTopics: [SettingsTopic] = [
        // General
        SettingsTopic(
            id: .generalStartup,
            tab: .general,
            titleKey: "Startup",
            keywords: ["Launch at login", "login", "boot", "autostart", "open at login"]
        ),
        SettingsTopic(
            id: .generalMenuBarIcon,
            tab: .general,
            titleKey: "Menu Bar Icon",
            keywords: [
                "Show battery icon", "Battery percentage", "Show battery state",
                "menu bar", "status bar", "percentage", "indicator"
            ]
        ),
        SettingsTopic(
            id: .generalNotchHUD,
            tab: .general,
            titleKey: "Notch HUD",
            keywords: [
                "Show charging state in Notch HUD", "Show on lock screen", "Display mode",
                "Sound", "Duration", "Dynamic Island", "hud", "banner", "chime", "lock screen"
            ]
        ),
        // Dashboard
        SettingsTopic(
            id: .dashboardStatus,
            tab: .dashboard,
            titleKey: "Status",
            keywords: [
                "Power source", "Time until discharge", "Uptime", "Battery mode",
                "remaining", "dropdown", "status"
            ]
        ),
        SettingsTopic(
            id: .dashboardBatteryHealth,
            tab: .dashboard,
            titleKey: "Battery Health",
            keywords: ["Cycle count", "Health", "Temperature", "cycles", "capacity", "celsius"]
        ),
        SettingsTopic(
            id: .dashboardPower,
            tab: .dashboard,
            titleKey: "Power",
            keywords: [
                "Battery Power Metrics", "Adapter Power Metrics", "Session Energy",
                "wattage", "watts", "wh", "external power", "internal power"
            ]
        ),
        SettingsTopic(
            id: .dashboardEnergyImpact,
            tab: .dashboard,
            titleKey: "Energy Impact",
            keywords: ["Apps using significant energy", "apps", "drain", "energy"]
        ),
        SettingsTopic(
            id: .dashboardVisuals,
            tab: .dashboard,
            titleKey: "Visuals",
            keywords: [
                "Power distribution diagram", "Two decimal places for power values",
                "Show outgoing output", "Output ports text row",
                "diagram", "chart", "decimal", "ports", "thunderbolt", "usb"
            ]
        ),
        // Charging
        SettingsTopic(
            id: .chargingManagement,
            tab: .charging,
            titleKey: "Charge Management",
            keywords: [
                "Manage charging", "Charge limit",
                "limit", "max charge", "helper", "login items", "approval", "optimize battery charging"
            ]
        ),
        SettingsTopic(
            id: .chargingDischarge,
            tab: .charging,
            titleKey: "Discharge",
            keywords: ["Automatic discharge", "discharge", "drain", "adapter control"]
        ),
        SettingsTopic(
            id: .chargingSleepPrevention,
            tab: .charging,
            titleKey: "Sleep Prevention",
            keywords: [
                "Disable sleep until charge limit", "Disable sleep while discharging",
                "sleep", "clamshell", "keep awake", "lid"
            ]
        ),
        SettingsTopic(
            id: .chargingSailingMode,
            tab: .charging,
            titleKey: "Sailing Mode",
            keywords: [
                "Enable sailing mode", "Threshold below limit", "Charging resumes at",
                "sailing", "hysteresis", "resume"
            ]
        ),
        SettingsTopic(
            id: .chargingHeatProtection,
            tab: .charging,
            titleKey: "Heat Protection",
            keywords: [
                "Enable heat protection", "Temperature limit",
                "heat", "thermal", "overheating", "hot", "temperature", "pause charging"
            ]
        ),
        SettingsTopic(
            id: .chargingMagSafeLED,
            tab: .charging,
            titleKey: "MagSafe LED Control",
            keywords: [
                "Manage MagSafe LED", "LED while charging", "LED when paused or limit reached",
                "LED while discharging", "LED during heat protection",
                "magsafe", "led", "light", "color", "green", "orange", "blinking"
            ],
            requiresMagSafe: true
        ),
        SettingsTopic(
            id: .chargingCalibration,
            tab: .charging,
            titleKey: "Battery Calibration",
            keywords: [
                "Enable automatic calibration", "Interval", "Time of Day",
                "Start Calibration Now", "Cancel Calibration",
                "calibrate", "calibration", "schedule", "full cycle"
            ],
            hiddenInNativeMode: true
        ),
        // Advanced
        SettingsTopic(
            id: .advancedBatteryReading,
            tab: .advanced,
            titleKey: "Battery Reading",
            keywords: [
                "Use hardware percentage", "Use raw hardware health",
                "hardware percentage", "raw health", "calibrated", "smc"
            ]
        ),
        SettingsTopic(
            id: .advancedMenuControls,
            tab: .advanced,
            titleKey: "Menu Controls",
            keywords: ["Show manual charging controls", "manual", "override", "top up", "force discharge"]
        ),
        // Shortcuts & Help
        SettingsTopic(
            id: .shortcutsOverview,
            tab: .shortcuts,
            titleKey: "Shortcuts & Automation",
            keywords: [
                "How to use in Apple's Shortcuts App", "CLI & Terminal Usage",
                "shortcuts", "automation", "cli", "terminal", "raycast", "alfred", "script"
            ]
        ),
        SettingsTopic(
            id: .shortcutsURLReference,
            tab: .shortcuts,
            titleKey: "URL Scheme Reference",
            keywords: [
                "stasis://", "dashboard", "menu", "status", "charge-limit", "sailing",
                "magsafe-led", "topup", "force-discharge", "calibrate", "heat-protection",
                "url scheme", "deep link"
            ]
        ),
        // About
        SettingsTopic(
            id: .aboutApp,
            tab: .about,
            titleKey: "About Stasis",
            keywords: ["version", "stasis", "about"]
        ),
        SettingsTopic(
            id: .aboutDeveloper,
            tab: .about,
            titleKey: "Developer",
            keywords: ["Dinanath Dash", "developer", "author", "credits"]
        ),
        SettingsTopic(
            id: .aboutCommunity,
            tab: .about,
            titleKey: "Community",
            keywords: ["Report a bug", "Request a feature", "View on GitHub", "github", "bug", "feature", "issue"]
        ),
        SettingsTopic(
            id: .aboutDiagnostics,
            tab: .about,
            titleKey: "Diagnostics",
            keywords: ["Diagnostic Logs", "Export…", "Reveal", "logs", "finder", "troubleshooting"]
        ),
        SettingsTopic(
            id: .aboutUpdates,
            tab: .about,
            titleKey: "Updates",
            keywords: [
                "Automatically check for updates", "Check frequency",
                "When updates are found", "Check for updates now",
                "sparkle", "update", "frequency", "auto-download"
            ]
        )
    ]

    private struct IndexedTopic: Sendable {
        let topic: SettingsTopic
        let searchableStrings: [String]
    }

    private struct IndexedTab: Sendable {
        let tab: SettingsTab
        let searchableStrings: [String]
    }

    private static let cachedIndexedTopics: [IndexedTopic] = allTopics.map { topic in
        let localize: (String) -> String = { String(localized: String.LocalizationValue($0)) }
        let strings = [topic.titleKey, localize(topic.titleKey), topic.tab.rawValue, localize(topic.tab.rawValue)]
            + topic.keywords
            + topic.keywords.map(localize)
        return IndexedTopic(topic: topic, searchableStrings: strings)
    }

    private static let cachedIndexedTabs: [IndexedTab] = SettingsTab.allCases.map { tab in
        let localize: (String) -> String = { String(localized: String.LocalizationValue($0)) }
        return IndexedTab(tab: tab, searchableStrings: [tab.rawValue, localize(tab.rawValue)])
    }

    struct SearchResults: Equatable, Sendable {
        let visibleTabs: [SettingsTab]
        let topicsByTab: [SettingsTab: [SettingsTopic]]

        func topics(for tab: SettingsTab) -> [SettingsTopic] {
            topicsByTab[tab] ?? []
        }
    }

    static func search(matching query: String, capabilities: DeviceCapabilities) -> SearchResults {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else {
            return SearchResults(visibleTabs: SettingsTab.allCases, topicsByTab: [:])
        }

        var topicsByTab: [SettingsTab: [SettingsTopic]] = [:]
        for indexed in cachedIndexedTopics where indexed.topic.isAvailable(for: capabilities) {
            let matched = tokens.allSatisfy { token in
                indexed.searchableStrings.contains { $0.localizedCaseInsensitiveContains(token) }
            }
            if matched {
                topicsByTab[indexed.topic.tab, default: []].append(indexed.topic)
            }
        }

        let visibleTabs = cachedIndexedTabs.compactMap { indexedTab -> SettingsTab? in
            let tabMatches = tokens.allSatisfy { token in
                indexedTab.searchableStrings.contains { $0.localizedCaseInsensitiveContains(token) }
            }
            if tabMatches || !(topicsByTab[indexedTab.tab]?.isEmpty ?? true) {
                return indexedTab.tab
            }
            return nil
        }

        return SearchResults(visibleTabs: visibleTabs, topicsByTab: topicsByTab)
    }

    static func topics(
        matching query: String,
        in tab: SettingsTab? = nil,
        capabilities: DeviceCapabilities,
        localize: ((String) -> String)? = nil
    ) -> [SettingsTopic] {
        guard let localize else {
            let tokens = query
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            return cachedIndexedTopics.compactMap { indexed in
                if let tab, indexed.topic.tab != tab {
                    return nil
                }
                guard indexed.topic.isAvailable(for: capabilities) else {
                    return nil
                }
                guard tokens.isEmpty || tokens.allSatisfy({ token in
                    indexed.searchableStrings.contains { $0.localizedCaseInsensitiveContains(token) }
                }) else {
                    return nil
                }
                return indexed.topic
            }
        }

        return allTopics.filter { topic in
            if let tab, topic.tab != tab {
                return false
            }
            guard topic.isAvailable(for: capabilities) else {
                return false
            }
            return topic.matches(query, localize: localize)
        }
    }

    static func tabs(
        matching query: String,
        capabilities: DeviceCapabilities,
        localize: ((String) -> String)? = nil
    ) -> [SettingsTab] {
        guard let localize else {
            return search(matching: query, capabilities: capabilities).visibleTabs
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SettingsTab.allCases }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        return SettingsTab.allCases.filter { tab in
            let tabStrings = [tab.rawValue, localize(tab.rawValue)]
            let tabMatches = tokens.allSatisfy { token in
                tabStrings.contains { $0.localizedCaseInsensitiveContains(token) }
            }
            return tabMatches || !topics(
                matching: trimmed,
                in: tab,
                capabilities: capabilities,
                localize: localize
            ).isEmpty
        }
    }
}

struct SettingsView: View {
    @State private var selectedTab: SettingsTab = .general
    @State private var navigationHistory: [SettingsTab] = [.general]
    @State private var historyIndex = 0
    @State private var isHistoryNavigation = false
    @State private var showLanguageDialog = false
    @State private var showHelperDialog = false
    @State private var searchText = ""
    @State private var searchResults: SettingsSearchCatalog.SearchResults
    @State private var scrollRequest: SettingsScrollRequest?
    @State private var pendingTopicSelection: SettingsSectionID?

    private let capabilities: DeviceCapabilities
    init(capabilities: DeviceCapabilities) {
        self.capabilities = capabilities
        _searchResults = State(initialValue: SettingsSearchCatalog.search(matching: "", capabilities: capabilities))
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleTabs: [SettingsTab] {
        searchResults.visibleTabs
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $selectedTab) {
                if !trimmedQuery.isEmpty && visibleTabs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No results")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("Try a different search term.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                } else {
                    ForEach(visibleTabs) { tab in
                        tabRow(tab)
                            .tag(tab)

                        if !trimmedQuery.isEmpty {
                            ForEach(searchResults.topics(for: tab)) { topic in
                                topicRow(topic)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 195, ideal: 210, max: 230)
            .listStyle(.sidebar)
            .scrollEdgeEffectStyleSoftIfAvailable()
            .navigationTitle("Settings")
            .searchable(text: $searchText, placement: .sidebar, prompt: "Search")
            .onSubmit(of: .search) {
                if let firstTab = visibleTabs.first {
                    if let firstTopic = searchResults.topics(for: firstTab).first {
                        selectTopic(firstTopic)
                    } else {
                        selectedTab = firstTab
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                SidebarBottomButtonsView(
                    showLanguageDialog: $showLanguageDialog,
                    showHelperDialog: $showHelperDialog
                )
            }
        } detail: {
            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsView(scrollRequest: scrollRequest)
                case .dashboard:
                    DashboardSettingsView(scrollRequest: scrollRequest)
                case .charging:
                    ChargingSettingsView(capabilities: capabilities, scrollRequest: scrollRequest)
                case .advanced:
                    AdvancedSettingsView(capabilities: capabilities, scrollRequest: scrollRequest)
                case .shortcuts:
                    ShortcutsHelpView(capabilities: capabilities, scrollRequest: scrollRequest)
                case .about:
                    AboutSettingsView(scrollRequest: scrollRequest)
                }
            }
            .navigationTitle(selectedTab.title)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationTitle("Settings")
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 700, minHeight: 450)
        .sheet(isPresented: $showLanguageDialog) {
            LanguageSelectionDialog()
        }
        .sheet(isPresented: $showHelperDialog) {
            HelperManagementDialog()
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!canGoBack)

                Button {
                    goForward()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!canGoForward)
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            if isHistoryNavigation {
                isHistoryNavigation = false
            } else {
                recordNavigation()
            }
            if let pending = pendingTopicSelection {
                pendingTopicSelection = nil
                scrollRequest = SettingsScrollRequest(sectionID: pending)
            } else if !trimmedQuery.isEmpty, let firstTopic = searchResults.topics(for: newTab).first {
                scrollRequest = SettingsScrollRequest(sectionID: firstTopic.id)
            }
        }
        .onChange(of: searchText) { _, newQuery in
            let nextResults = SettingsSearchCatalog.search(matching: newQuery, capabilities: capabilities)
            searchResults = nextResults

            let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                scrollRequest = nil
                pendingTopicSelection = nil
            } else if let firstTab = nextResults.visibleTabs.first {
                if !nextResults.visibleTabs.contains(selectedTab) {
                    if let firstTopic = nextResults.topics(for: firstTab).first {
                        pendingTopicSelection = firstTopic.id
                    }
                    selectedTab = firstTab
                } else if let firstTopic = nextResults.topics(for: selectedTab).first {
                    scrollRequest = SettingsScrollRequest(sectionID: firstTopic.id)
                }
            }
        }
    }

    @ViewBuilder
    private func tabRow(_ tab: SettingsTab) -> some View {
        Label {
            Text(tab.title)
        } icon: {
            Image(tab.iconName)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
        }
    }

    @ViewBuilder
    private func topicRow(_ topic: SettingsTopic) -> some View {
        Button {
            selectTopic(topic)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(LocalizedStringKey(topic.titleKey))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func selectTopic(_ topic: SettingsTopic) {
        if selectedTab != topic.tab {
            pendingTopicSelection = topic.id
            selectedTab = topic.tab
        } else {
            scrollRequest = SettingsScrollRequest(sectionID: topic.id)
        }
    }

    private var canGoBack: Bool {
        historyIndex > 0
    }

    private var canGoForward: Bool {
        historyIndex < navigationHistory.count - 1
    }

    private func goBack() {
        guard canGoBack else { return }
        historyIndex -= 1
        let targetTab = navigationHistory[historyIndex]
        if selectedTab != targetTab {
            isHistoryNavigation = true
            selectedTab = targetTab
        }
    }

    private func goForward() {
        guard canGoForward else { return }
        historyIndex += 1
        let targetTab = navigationHistory[historyIndex]
        if selectedTab != targetTab {
            isHistoryNavigation = true
            selectedTab = targetTab
        }
    }

    private func recordNavigation() {
        let tab = selectedTab
        if navigationHistory.last == tab {
            return
        }
        if historyIndex < navigationHistory.count - 1 {
            navigationHistory = Array(navigationHistory.prefix(historyIndex + 1))
        }
        navigationHistory.append(tab)
        historyIndex = navigationHistory.count - 1
    }
}

#Preview {
    SettingsView(
        capabilities: DeviceCapabilities(
            chargingControl: true,
            adapterControl: true,
            hasMagSafe: true,
            magsafeLEDControl: true
        )
    )
}

extension View {
    @ViewBuilder
    func scrollEdgeEffectStyleSoftIfAvailable() -> some View {
        if #available(macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }

    func settingsScrollSync(
        _ request: SettingsScrollRequest?,
        using proxy: ScrollViewProxy
    ) -> some View {
        task(id: request) {
            guard let sectionID = request?.sectionID else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(sectionID, anchor: .top)
            }
        }
    }
}
