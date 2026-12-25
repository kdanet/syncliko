import SwiftUI

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppDelegate.showInMenuBarKey) private var showInMenuBar = true

    var body: some View {
        @Bindable var model = model
        Form {
            if model.pasteboardAccess != .alwaysAllow {
                Section {
                    LabeledContent {
                        Button("Open Privacy Settings…") { model.openPasteboardPrivacySettings() }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.pasteboardAccess == .alwaysDeny ? "Clipboard access is blocked" : "Allow clipboard access")
                                Text("Paste from Other Apps → Syncliko → Always Allow")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(model.pasteboardAccess == .alwaysDeny ? .red : .orange)
                        }
                    }
                }
            }
            Section {
                Toggle("Sync clipboard", isOn: Binding(get: { !model.isPaused }, set: { model.isPaused = !$0 }))
                Toggle("Open at login", isOn: $model.launchAtLogin)
                if model.loginItemStatus == .requiresApproval {
                    SettingsWarning("Approve Syncliko in System Settings → General → Login Items.")
                }
                Toggle("Show in menu bar", isOn: $showInMenuBar)
                if !showInMenuBar {
                    Text("Syncliko keeps syncing in the background. To get back here, open Syncliko again from Applications or Spotlight.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Everything you copy is synced, including passwords and codes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            QuickPasteSection(quickPaste: model.quickPaste)
            Section {
                Picker("Keep in Recent", selection: $model.historyLimit) {
                    ForEach(AppModel.historyLimits, id: \.self) { limit in
                        Text(limit == 0 ? "Nothing" : "\(limit) clips").tag(limit)
                    }
                }
                if !model.removedClips.isEmpty {
                    LabeledContent("Removed: \(model.removedClips.count)") {
                        Button("Undo") { model.undoRemoval() }
                    }
                }
                Toggle("Hide passwords", isOn: $model.hidesSecrets)
            } header: {
                Text("Recent")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.keepsLocalCopies
                         ? "Recent keeps everything you copy on this Mac, even with no other device around, and what your devices send. It’s stored on this Mac only, passwords included."
                         : "Recent keeps what this Mac and your other devices send each other. It’s stored on this Mac only, passwords included.")
                    Text("Copies a password manager marks as secret show as “Password or code” until you reveal them.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            CommandLineSection()
            UpdatesSection(updates: model.updates)
        }
        .formStyle(.grouped)
        .onAppear { model.refreshPasteboardAccess() }
    }
}

/// How to call `syncliko` in Terminal. Only a line to copy: nothing here needs an administrator, and the user sees what changes.
private struct CommandLineSection: View {
    @Environment(AppModel.self) private var model
    @State private var isCopied = false
    private let line = CommandLineSetup.line(for: Bundle.main.bundleURL)

    var body: some View {
        Section {
            if let line {
                LabeledContent {
                    Button(isCopied ? "Copied" : "Copy") {
                        model.copyCommandLineSetup(line)
                        isCopied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            isCopied = false
                        }
                    }
                } label: {
                    Text(line).font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Move Syncliko to the Applications folder first.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Terminal")
        } footer: {
            Text("To copy, paste and send files in Terminal, add this line to the file .zprofile in your home folder and open a new window. Then type syncliko help.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

enum CommandLineSetup {
    /// What makes the shell find `syncliko`. Nil while macOS runs the app from a random place, as it does with one that was never moved out of Downloads.
    static func line(for app: URL) -> String? {
        let helpers = app.appending(path: "Contents/Helpers").path(percentEncoded: false)
        if helpers.contains("/AppTranslocation/") { return nil }
        let quoted = helpers.map { "\\\"$`".contains($0) ? "\\\($0)" : String($0) }.joined()
        return "export PATH=\"$PATH:\(quoted)\""
    }
}

/// "Updates": the automatic check, a manual one, and what the last check found.
private struct UpdatesSection: View {
    @Bindable var updates: UpdateChecker

    var body: some View {
        Section("Updates") {
            Toggle("Check for updates automatically", isOn: $updates.automatic)
            LabeledContent {
                HStack(spacing: 8) {
                    if updates.checking { ProgressView().controlSize(.small) }
                    if updates.available != nil {
                        Button("Download…") { updates.openDownload() }
                    }
                    Button("Check Now") { Task { await updates.check() } }
                        .disabled(updates.checking)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Version \(updates.currentVersion)")
                    Text(status).font(.caption).foregroundStyle(updates.available != nil ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                }
            }
        }
    }

    private var status: String {
        if let update = updates.available { return String(localized: "Version \(update.version) is available") }
        if updates.failed { return String(localized: "Couldn’t reach GitHub") }
        if let date = updates.lastChecked {
            return String(localized: "Up to date · checked \(date.formatted(.relative(presentation: .named)))")
        }
        return String(localized: "Not checked yet")
    }
}

/// Who shares the clipboard with this Mac.
struct DevicesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var deviceToRemove: Device?
    /// Lost or stolen: what else goes with it.
    @State var lost: Device?
    @State private var asksToLeave = false
    @State private var asksToStartOver = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                if model.isFromAnotherMac {
                    SettingsWarning("This Mac was set up from another one. Add your devices again.")
                } else if model.devices.isEmpty {
                    Text("No devices yet. Add your phone or another computer.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.deviceStates) { row($0) }
            } header: {
                Text("Paired devices")
            } footer: {
                if !model.network.unaware.isEmpty {
                    // Without a server there is nobody else to tell them.
                    Text("Still to hear that you removed \(model.network.removed.formatted()): \(model.network.unaware.formatted()). Until then copies from there may reach it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.network.orphans.isEmpty { orphans }
            Section {
                Button("Add Device…") {
                    model.beginPairing()
                    WindowPresenter.shared.showPairing()
                }
            }
            Section("This Mac") {
                LabeledContent("Name", value: model.deviceName)
                LabeledContent("Status", value: model.statusLine)
                if case .listening(let port) = model.status {
                    LabeledContent("Ports") { Text(verbatim: [Int(port), model.network.port.map(Int.init)].compactMap(\.self).map(String.init).joined(separator: ", ")).textSelection(.enabled) }
                }
                LabeledContent("Fingerprint") { Text(model.macFingerprintShort).font(.body.monospaced()).textSelection(.enabled) }
                if let error = model.connectionProblem { Text(error).foregroundStyle(.red).font(.caption) }
                if model.network.isInUse {
                    LabeledContent("Something wrong?") {
                        Menu("More") {
                            Button("Leave…") { asksToLeave = true }
                            Button("Start Over…") { asksToStartOver = true }
                        }
                        .fixedSize()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Remove \(deviceToRemove?.name ?? "")?",
            isPresented: Binding(get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }),
            presenting: deviceToRemove
        ) { device in
            Button("No Longer Used") { act { await model.remove(device) } }
            Button("Lost or Stolen…", role: .destructive) { lost = device }
        } message: { _ in
            Text("It keeps what it has already received. If it’s also in another network, for example at work, remove it there, too.")
        }
        .sheet(item: $lost) { device in
            LostDeviceView(device: device, others: othersInNetwork(of: device)) { others in act { await model.remove(device, others) } }
        }
        .confirmationDialog("Leave your devices?", isPresented: $asksToLeave) {
            Button("Leave", role: .destructive) { act { await model.leave() } }
        } message: {
            Text("This Mac stops sharing the clipboard; the others go on without it. To come back it has to be added again.")
        }
        .confirmationDialog("Start over?", isPresented: $asksToStartOver) {
            Button("Start Over", role: .destructive) {
                act { await model.startOver() }
            }
        } message: {
            Text("All devices have to be added again. Do this if somebody else controls one of them.")
        }
        .alert("It didn’t work", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
    }

    /// A phone connected over version 1 can't have added any.
    private func othersInNetwork(of device: Device) -> [Device] {
        let members = model.deviceStates.filter { $0.isOff != nil }.map(\.device)
        return members.contains { $0.id == device.id } ? members.filter { $0.id != device.id } : []
    }

    /// Runs an action that may return what went wrong.
    private func act(_ action: @escaping @MainActor () async -> String?) { Task { problem = await action() } }

    private func row(_ state: DeviceState) -> some View {
        let device = state.device
        return HStack(spacing: 10) {
            Image(systemName: device.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(state.online ? .white : .secondary)
                .frame(width: 30, height: 30)
                .background(state.online ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(caption(state)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                if let isOff = state.isOff, device.kind != .server {
                    Button(isOff ? "Share Again" : "Don’t Share from This Mac") { model.network.setOn(device.id, isOff) }
                    Divider()
                }
                Button("Remove…") { deviceToRemove = device }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for \(device.name)")
        }
        .help(Self.short(device.id))
    }

    private func caption(_ state: DeviceState) -> String {
        if !state.online, state.isOff != true, let date = state.device.addedAt { return String(localized: "Added \(date.formatted(date: .abbreviated, time: .omitted))") }
        guard let by = state.device.addedBy, by != model.deviceName else { return state.summary }
        return String(localized: "\(state.summary) · added by \(by)")
    }

    private var orphans: some View {
        Section {
            ForEach(model.network.orphans) { device in
                LabeledContent {
                    Button("It’s Mine") { act { await model.adopt(device) } }.controlSize(.small)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            if let by = device.addedBy { Text("Added by \(by)").font(.caption).foregroundStyle(.secondary) }
                        }
                    } icon: { Image(systemName: device.symbol).foregroundStyle(.secondary) }
                }
            }
        } header: {
            Text("Are these yours?")
        } footer: {
            Text("They were added by a device that has been removed, and get nothing until you say so.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private static func short(_ id: String) -> String {
        stride(from: 0, to: min(16, id.count), by: 4).map { i in
            String(id[id.index(id.startIndex, offsetBy: i)..<id.index(id.startIndex, offsetBy: min(i + 4, id.count))])
        }.joined(separator: " ")
    }
}

/// Whoever has a lost device may have added others with it. So the user goes through the list, and what isn't ticked goes, too.
struct LostDeviceView: View {
    @Environment(\.dismiss) private var dismiss
    let device: Device
    let others: [Device]
    let onRemove: (Set<Device.ID>) -> Void
    @State private var mine: Set<Device.ID>

    init(device: Device, others: [Device], onRemove: @escaping (Set<Device.ID>) -> Void) {
        (self.device, self.others, self.onRemove) = (device, others, onRemove)
        _mine = State(initialValue: Self.trusted(others, without: device))
    }

    /// What came through the lost one has to be ticked by hand, also by way of another device that came through it.
    static func trusted(_ others: [Device], without lost: Device) -> Set<Device.ID> {
        var suspects: Set<String> = [lost.name], left = others
        while let index = left.firstIndex(where: { $0.addedBy.map(suspects.contains) == true }) { suspects.insert(left.remove(at: index).name) }
        return Set(left.map(\.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(others.isEmpty ? "Remove \(device.name)?" : "Which of these are yours?").font(.headline)
            if !others.isEmpty {
                Text("Whoever has \(device.name) may have added others with it. What you don’t tick is removed, too.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(others) { other in
                            Toggle(isOn: Binding(get: { mine.contains(other.id) }, set: { if $0 { mine.insert(other.id) } else { mine.remove(other.id) } })) {
                                HStack(spacing: 8) {
                                    Image(systemName: other.symbol).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(other.name)
                                        if let by = other.addedBy { Text("Added by \(by)").font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .frame(height: min(CGFloat(others.count) * 44 + 14, 220))
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Label("Change the passwords you have copied lately.", systemImage: "key").font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    onRemove(Set(others.map(\.id)).subtracting(mine))
                    dismiss()
                }
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Files and recent clips in a window of their own: the only way to them while the menu bar icon is hidden.
struct RecentSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.devices.isEmpty { FilesSection(offersSending: true) }
            RecentClips(style: .window)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

struct AboutSettings: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return String(localized: "Version \(short) (\(build))")
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            BrandMark(size: 72)
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            VStack(spacing: 4) {
                Text("Syncliko").font(.title2.weight(.semibold))
                Text(version).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("One clipboard for your devices, over Wi-Fi or Tailscale. No account, no cloud.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 18) {
                Link("Website", destination: AppLinks.website)
                Link("What’s New", destination: UpdateChecker.releasesPage)
                Link("Report a Problem", destination: AppLinks.issues)
            }
            .font(.callout)
            .focusEffectDisabled()
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }
}
