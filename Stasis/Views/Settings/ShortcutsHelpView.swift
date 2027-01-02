import AppKit
import Defaults
import SwiftUI
import smc_power

struct ShortcutsHelpView: View {
    private let capabilities: DeviceCapabilities
    private let scrollRequest: SettingsScrollRequest?
    private let signing: ShortcutSigning
    private let setup: ShortcutSetup

    @Default(.chargeLimit) private var chargeLimit
    @Default(.calibrationStatus) private var calibrationStatus
    @State private var copiedURL: String?
    @State private var failure: ShortcutSetup.Failure?

    init(
        capabilities: DeviceCapabilities,
        scrollRequest: SettingsScrollRequest? = nil,
        signing: ShortcutSigning = .current,
        setup: ShortcutSetup = ShortcutSetup()
    ) {
        self.capabilities = capabilities
        self.scrollRequest = scrollRequest
        self.signing = signing
        self.setup = setup
    }

    private var shortcuts: [ShortcutItem] {
        ShortcutItem.available(
            for: capabilities,
            chargeLimit: chargeLimit,
            calibrationInProgress: calibrationStatus != .idle
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Shortcuts & Automation")
                        .font(.title2.bold())
                        .id(SettingsSectionID.shortcutsOverview)

                    setupGuide

                    Text("URL Scheme Reference")
                        .font(.headline)
                        .id(SettingsSectionID.shortcutsURLReference)

                    VStack(spacing: 10) {
                        ForEach(shortcuts) { item in
                            shortcutRow(item)
                        }
                    }

                    terminalGuide
                }
                .padding(24)
            }
            .settingsScrollSync(scrollRequest, using: proxy)
        }
        .alert(item: $failure) { failure in
            Alert(title: Text("Stasis Error"), message: Text(failure.message))
        }
        .task(id: copiedURL) {
            guard copiedURL != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedURL = nil
        }
    }

    private var setupGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Set up a shortcut for Siri", systemImage: "bolt.fill")
                .font(.headline)

            if signing == .noTeamID {
                Text("This copy of Stasis has no signing Team ID. If built-in Stasis actions stall or fail in Shortcuts, use the URLs below.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            StepView(step: 1, text: "Choose **Copy & Create Shortcut** below to copy a URL and open a blank shortcut. Try **Get Battery Status** first.")
            StepView(step: 2, text: "Add the **URL** action and paste the copied address. Add **Open URLs** below it.")
            StepView(step: 3, text: "Name the shortcut, then say its name to Siri to run it.")

            if let notice = ShortcutItem.calibrationNotice(for: capabilities) {
                Divider()
                Label {
                    Text(notice)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func shortcutRow(_ item: ShortcutItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title)
                .font(.subheadline.weight(.semibold))
            Text(item.description)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: item.urlString)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)

            ViewThatFits(in: .horizontal) {
                HStack { actions(for: item) }
                VStack(alignment: .leading) { actions(for: item) }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func actions(for item: ShortcutItem) -> some View {
        Button {
            prepare(item, createShortcut: true)
        } label: {
            Label("Copy & Create Shortcut", systemImage: "plus.square")
        }
        .buttonStyle(.bordered)

        Button {
            prepare(item, createShortcut: false)
        } label: {
            if copiedURL == item.urlString {
                Label("Copied", systemImage: "checkmark")
            } else {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
        }
        .buttonStyle(.bordered)
    }

    private var terminalGuide: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("CLI & Terminal Usage", systemImage: "terminal.fill")
                .font(.headline)

            Text("You can run any Stasis command from Terminal, shell scripts, Raycast, or Alfred using the `open` command:")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Text(verbatim: "open \"\(ShortcutItem.batteryStatus.urlString)\"")
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func prepare(_ item: ShortcutItem, createShortcut: Bool) {
        failure = setup.prepare(item.urlString, createShortcut: createShortcut)
        copiedURL = failure == .copy ? nil : item.urlString
    }
}

private struct StepView: View {
    let step: Int
    let text: LocalizedStringResource

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(step)")
                .font(.caption)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor))
            Text(text)
                .font(.subheadline)
        }
    }
}
