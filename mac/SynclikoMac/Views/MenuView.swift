import AppKit
import SwiftUI
import SynclikoProtocol

/// Content of the menu bar popover, laid out like the system's own menu bar panels (Wi-Fi, Bluetooth):
/// a header with the on/off switch, the paired devices, files, recent clips, and menu-style actions.
struct MenuView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 12)
            notices
            if model.devices.isEmpty {
                emptyState
            } else {
                devicesSection
                FilesSection()
                // With files above it, a long list would make the menu too tall for a small screen.
                RecentClips(menuHeight: model.files.items.isEmpty ? 330 : 240)
            }
            Divider().padding(.horizontal, 14).padding(.top, 6)
            footer.padding(6)
        }
        .frame(width: 340)
        .onAppear { model.refreshPasteboardAccess() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Syncliko").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(model.headline)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("Sync", isOn: Binding(get: { !model.isPaused }, set: { model.isPaused = !$0 }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .help(model.isPaused ? "Resume syncing" : "Pause syncing")
        }
        .animation(.smooth, value: model.headline)
    }

    private var statusColor: Color {
        if model.isPaused { return .orange }
        if case .failed = model.status { return .red }
        return model.isConnected ? .green : Color.secondary.opacity(0.5)
    }

    // MARK: Notices

    @ViewBuilder private var notices: some View {
        let failed: Bool = { if case .failed = model.status { true } else { model.network.failure != nil } }()
        let update = model.updates.isPostponed ? nil : model.updates.available
        let network = model.network, comparison: Comparison? = if case .compare(let comparison) = network.pairing { comparison } else { nil }
        if model.pendingPairing != nil || comparison != nil || failed || model.isFromAnotherMac || model.pasteboardAccess != .alwaysAllow || update != nil
            || network.notice != nil || !network.requests.isEmpty || !network.offers.isEmpty {
            VStack(spacing: 8) {
                if let candidate = model.pendingPairing {
                    PairingRequestCard(name: candidate.request.deviceName, code: candidate.code, consequence: Comparison.oldPhone)
                } else if let comparison {
                    PairingRequestCard(name: comparison.name, code: comparison.digits, isPhone: comparison.isPhone, consequence: comparison.consequence)
                }
                ForEach(network.requests) { ClipRequestCard(request: $0) }
                ForEach(network.offers) { OfferCard(offer: $0) }
                if failed { failureNotice }
                if let notice = network.notice {
                    NoticeCard(icon: "exclamationmark.triangle.fill", tint: .orange, title: "\(notice.title)", message: "\(notice.message)", action: nil,
                               dismiss: ("OK", { withAnimation(.smooth) { network.notice = nil } }))
                }
                if model.isFromAnotherMac {
                    NoticeCard(
                        icon: "laptopcomputer.and.arrow.down",
                        tint: .accentColor,
                        title: "This Mac was set up from another one",
                        message: "Two Macs can’t share one Syncliko key, so this one got its own. Add your devices again.",
                        action: nil
                    )
                }
                if let update {
                    NoticeCard(
                        icon: "arrow.down.circle.fill",
                        tint: .accentColor,
                        title: "Syncliko \(update.version) is available",
                        message: "You have version \(model.updates.currentVersion). Download the new disk image and drag Syncliko to Applications.",
                        action: ("Download", model.updates.openDownload),
                        dismiss: ("Later", { withAnimation(.smooth) { model.updates.postpone() } })
                    )
                }
                if model.pasteboardAccess != .alwaysAllow {
                    NoticeCard(
                        icon: model.pasteboardAccess == .alwaysDeny ? "hand.raised.fill" : "exclamationmark.triangle.fill",
                        tint: model.pasteboardAccess == .alwaysDeny ? .red : .orange,
                        title: model.pasteboardAccess == .alwaysDeny ? "Clipboard access is blocked" : "Allow clipboard access",
                        message: "In Privacy & Security → Paste from Other Apps, set Syncliko to “Always Allow”. Otherwise macOS asks on every copy.",
                        action: ("Open Settings", model.openPasteboardPrivacySettings)
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    private var failureNotice: some View {
        let icon = "network.slash"
        let title: LocalizedStringKey = "Syncliko can’t accept connections"
        if let error = model.connectionProblem {
            return NoticeCard(icon: icon, tint: .red, title: title, message: "\(error)", action: nil)
        }
        return NoticeCard(
            icon: icon,
            tint: .red,
            title: title,
            message: "Allow Local Network access for Syncliko in System Settings → Privacy & Security, then reopen the app.",
            action: ("Open Settings", model.openLocalNetworkSettings)
        )
    }

    // MARK: First run

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your phone or another computer").font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: 9) {
                Step(n: 1, text: "Install Syncliko on the other device", link: ("Get it", AppLinks.website))
                Step(n: 2, text: "Click Add Device and scan the code with the phone")
                Step(n: 3, text: "Copy on one device, paste on the other")
            }
            Button {
                showPairing()
            } label: {
                Text("Add Device…").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(.horizontal, 14)
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    // MARK: Devices

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            SectionTitle("Devices")
            ForEach(model.deviceStates) { state in
                DeviceRow(state: state)
            }
            if model.waitingForPhone {
                Label("Your last copy will get there if a device connects within 2 minutes", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
            }
        }
        .padding(.bottom, 8)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            if !model.devices.isEmpty {
                MenuActionRow(title: "Send Files…", systemImage: "paperplane") {
                    closeMenu()
                    FileSender.shared.chooseFiles()
                }
                MenuActionRow(title: "Add Device…", systemImage: "plus") { showPairing() }
            }
            MenuActionRow(title: "Settings…", systemImage: "gearshape", shortcut: "⌘,") {
                closeMenu()
                WindowPresenter.shared.showSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
            MenuActionRow(title: "Quit Syncliko", systemImage: "power", shortcut: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
    }

    /// Before opening a window, so the menu doesn't hang over it.
    private func closeMenu() { NSApp.keyWindow?.close() }

    private func showPairing() {
        closeMenu()
        model.beginPairing()
        WindowPresenter.shared.showPairing()
    }
}

/// Section label in the system's menu panel style.
struct SectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 4)
    }
}

/// A paired device: a round icon that fills with the accent colour while it's connected.
private struct DeviceRow: View {
    let state: DeviceState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: state.device.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(state.online ? .white : .secondary)
                .frame(width: 28, height: 28)
                .background(state.online ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.device.name).font(.callout).lineLimit(1)
                Text(state.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .animation(.smooth, value: state.online)
        .accessibilityElement(children: .combine)
        .help(state.online || state.device.kind != .phone ? "" : String(localized: "Phones disconnect while their screen is off. If this one is on, check that it’s on the same Wi-Fi or Tailscale and that Syncliko there doesn’t ask to pair again."))
    }
}

/// A menu-style action row: icon, title, an optional shortcut hint, and a hover highlight.
private struct MenuActionRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    var shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(.secondary)
                Text(title)
                Spacer()
                if let shortcut {
                    Text(shortcut).foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct Step: View {
    let n: Int
    let text: LocalizedStringKey
    var link: (LocalizedStringKey, URL)?

    var body: some View {
        HStack(spacing: 10) {
            Text("\(n)")
                .font(.caption.weight(.bold))
                .frame(width: 20, height: 20)
                .background(.tint.opacity(0.15), in: Circle())
                .foregroundStyle(.tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let link {
                Spacer(minLength: 0)
                Link(link.0, destination: link.1).font(.callout)
            }
        }
    }
}

private struct PairingRequestCard: View {
    @Environment(AppModel.self) private var model
    let name: String
    let code: String
    var isPhone = true
    let consequence: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(name) wants to pair", systemImage: isPhone ? "smartphone" : "laptopcomputer")
                .font(.callout.weight(.semibold))
            Text("Code on \(name): \(code)")
                .font(.callout.monospacedDigit())
            Text(consequence)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Decline") { model.answerPairing(false) }
                Spacer()
                Button("Pair") { model.answerPairing(true) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .disabled(model.isConfirmingPairing)
        }
        .padding(10)
        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// A server wants to read the clipboard. It may, but only when the user says so: a server that was broken into would otherwise ask every second.
private struct ClipRequestCard: View {
    @Environment(AppModel.self) private var model
    let request: NetworkCenter.ClipRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(Notifier.asks(request.name), systemImage: "server.rack").font(.callout.weight(.semibold))
            Text(Notifier.gets(isSecret: model.isLastCopySecret))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Don’t Give") { withAnimation(.smooth) { model.network.refuse(request.id) } }
                Spacer()
                Button("For 10 Minutes") { withAnimation(.smooth) { model.give(request, minutes: 10) } }
                Button("Give Once") { withAnimation(.smooth) { model.give(request) } }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Copied on a server: offered here, but not put on the clipboard.
private struct OfferCard: View {
    @Environment(AppModel.self) private var model
    let offer: NetworkCenter.Offer

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Copied on \(offer.from)", systemImage: "server.rack").font(.callout.weight(.semibold))
            Text(Notifier.preview(offer.clip))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            HStack {
                Button("Dismiss") { withAnimation(.smooth) { model.network.dismissOffer(offer.id) } }
                Spacer()
                Button("Copy") { withAnimation(.smooth) { model.take(offer) } }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct NoticeCard: View {
    let icon: String
    let tint: Color
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let action: (LocalizedStringKey, () -> Void)?
    var dismiss: (LocalizedStringKey, () -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if action != nil || dismiss != nil {
                    HStack(spacing: 8) {
                        if let action { Button(action.0, action: action.1) }
                        if let dismiss { Button(dismiss.0, action: dismiss.1).buttonStyle(.borderless) }
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
