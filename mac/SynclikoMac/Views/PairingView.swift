import SwiftUI
import SynclikoNetwork
import SynclikoTransport

/// Window for adding a device: a code to scan or to paste, a computer nearby, or an invite made on the other device. Then the digits to compare
/// and the result.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    var onClose: () -> Void = {}
    /// Shown instead of the code.
    @State var detour: Detour?
    @State private var linkCopied = false
    @State private var pasted = ""
    @State private var isNoInvite = false
    /// As it was when pairing finished, so the switch doesn't vanish the moment it's turned on.
    @State private var openedAtLogin = true

    enum Detour {
        /// The download page's code: people often get here before the phone has the app.
        case download
        /// An invite from the other device.
        case invite
    }

    var body: some View {
        VStack(spacing: 18) {
            if let candidate = model.pendingPairing {
                compare(candidate.code, with: candidate.request.deviceName, isPhone: true,
                        consequence: Comparison.oldPhone)
            } else if let step = model.network.pairing {
                switch step {
                case .starting: busy("One moment…")
                case .code where detour == .download: download
                case .code where detour == .invite: invite
                case .code(let code):
                    show(code.link, until: code.expiresAt, port: Int(code.port), hosts: code.hosts, isOld: false)
                case .nearby: nearby
                case .connecting: busy("Connecting…", canCancel: true)
                case .compare(let comparison): compare(comparison)
                case .confirming(let comparison): busy("Now confirm on \(comparison.name)", canCancel: true)
                }
            } else if let old = model.pairing {
                if detour == .download { download } else {
                    show(old.invite.url.absoluteString, until: old.expiresAt, port: old.invite.port, hosts: old.invite.hosts, isOld: true)
                }
            } else {
                finished
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 28)
        .frame(width: 400)
        .animation(.smooth, value: model.pairing)
        .animation(.smooth, value: model.pendingPairing)
        .animation(.smooth, value: model.network.pairing)
        .animation(.smooth, value: model.pairingOutcome)
        .animation(.smooth, value: detour)
        .onChange(of: model.pairing) { detour = nil }
        .onChange(of: model.network.pairing) { detour = nil }
        .onChange(of: model.pairingOutcome, initial: true) { openedAtLogin = model.launchAtLogin }
    }

    private func title(_ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            BrandMark(size: 44)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                .padding(.bottom, 4)
            Text(title).font(.title2.weight(.semibold))
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func busy(_ text: LocalizedStringKey, canCancel: Bool = false) -> some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(text).font(.title3.weight(.semibold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            // The other device may have been put away, and would be waited for for minutes.
            if canCancel { Button("Cancel") { model.cancelPairing() }.controlSize(.large).keyboardShortcut(.cancelAction).padding(.top, 8) }
        }
        .padding(.vertical, 40)
        .transition(.opacity)
    }

    private func countdown(_ end: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(end.timeIntervalSince(context.date)))
            Label("Code expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))", systemImage: "timer")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func code(_ text: String, label: LocalizedStringKey) -> some View {
        QRCodeView(text: text)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .frame(width: 240, height: 240)
            .compositingGroup() // one shadow for the card, none for the code inside it
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    private var download: some View {
        VStack(spacing: 18) {
            title("Get Syncliko on the Phone", "Scan this code with the phone’s camera, download the app and install it.")
            code(AppLinks.website.absoluteString, label: "QR code of the download page")
            Link(AppLinks.website.absoluteString.replacingOccurrences(of: "https://", with: ""), destination: AppLinks.website)
                .font(.caption)
            Button { detour = nil } label: { Text("It’s Installed, Continue").frame(minWidth: 180) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .transition(.opacity)
    }

    private func show(_ link: String, until end: Date, port: Int, hosts: [String], isOld: Bool) -> some View {
        VStack(spacing: 18) {
            if isOld {
                title("Phone with Syncliko 0.5 or Older", "Open Syncliko on the phone and scan this code. After an update there you won’t have to add it again.")
            } else {
                title("Add a Device", "Open Syncliko on your phone and scan this code. It works once; don’t show it to others.")
            }
            code(link, label: "Pairing QR code")
            countdown(end)
            HStack(spacing: 16) {
                Button("The phone doesn’t have Syncliko yet") { detour = .download }
                Button(linkCopied ? "Copied" : "Copy Link") {
                    model.copyPairingLink()
                    linkCopied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        linkCopied = false
                    }
                }
                .help(isOld ? "For a phone that can’t scan: send yourself the link and tap “Paste pairing link” in Syncliko"
                    : "For a device that can’t scan: paste the link into Syncliko there")
            }
            .buttonStyle(.link)
            .font(.callout)
            if isOld, model.network.failure == nil {
                Button("Show the Usual Code") { model.beginPairing() }.buttonStyle(.link).font(.caption)
            } else if !isOld {
                Divider()
                HStack(spacing: 10) {
                    Button { model.pairNearby() } label: { Label("Computer Nearby…", systemImage: "laptopcomputer").frame(maxWidth: .infinity) }
                    Button { detour = .invite } label: { Label("Paste a Link…", systemImage: "link").frame(maxWidth: .infinity) }
                }
                // “Компьютер рядом…” is a letter too long for half of the window.
                .lineLimit(1).minimumScaleFactor(0.85)
                Button("Phone with Syncliko 0.5 or older") { model.beginOldPairing() }.buttonStyle(.link).font(.caption)
            }
            DisclosureGroup("Connection details") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Port") { Text(verbatim: "\(port)") }
                    LabeledContent("Addresses", value: hosts.joined(separator: "\n"))
                    if isOld { LabeledContent("This Mac", value: model.macFingerprintShort) }
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(.top, 4)
            }
            .font(.caption)
        }
        .transition(.opacity)
    }

    // MARK: Computers

    private var nearby: some View {
        VStack(spacing: 18) {
            title("Computer Nearby", "On the other computer, open Syncliko → Add Device → Computer Nearby, too. Then pick it here, or this Mac there.")
            VStack(spacing: 6) {
                ForEach(model.network.nearby) { device in
                    Button { DeviceKey(device.id).map { model.join(.nearby($0)) } } label: {
                        HStack(spacing: 10) {
                            Image(systemName: device.symbol)
                            Text(device.name).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                    }
                    .controlSize(.large)
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking in this network. Others see “\(model.deviceName)”.").foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.vertical, 8)
            }
            back
        }
        .transition(.opacity)
    }

    private var invite: some View {
        VStack(spacing: 18) {
            title("Paste a Link", "Paste the link that the other device shows. Only use one that you have just made there yourself.")
            TextField("syncliko://pair/…", text: $pasted)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .onSubmit(follow)
                .onChange(of: pasted) { isNoInvite = false }
            if isNoInvite {
                Label("This isn’t a link from Syncliko 0.6 or newer", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Button("Back") { detour = nil }.keyboardShortcut(.cancelAction)
                Button("Continue", action: follow).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(pasted.isEmpty)
            }
            .controlSize(.large)
        }
        .transition(.opacity)
    }

    private func follow() {
        guard NetworkInvite(pasted) != nil else { return isNoInvite = true }
        model.join(.invite(pasted))
        pasted = ""
    }

    private var back: some View { Button("Back") { model.beginPairing() }.controlSize(.large).keyboardShortcut(.cancelAction) }

    // MARK: Comparing

    private func compare(_ comparison: Comparison) -> some View {
        compare(comparison.digits, with: comparison.name, isPhone: comparison.isPhone,
                consequence: comparison.consequence)
    }

    private func compare(_ code: String, with name: String, isPhone: Bool, consequence: LocalizedStringKey) -> some View {
        VStack(spacing: 16) {
            Image(systemName: isPhone ? "smartphone" : "laptopcomputer")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tint)
                .symbolEffect(.variableColor.iterative, options: .repeating)
            Text("The same code on “\(name)”?")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text(code)
                .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                .tracking(2)
                .textSelection(.enabled)
            Text(consequence)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Decline") { model.answerPairing(false) }
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                // No Return shortcut: this step appears by itself, and a Return meant for something else would let
                // a device in without anyone comparing the codes.
                Button("Pair") { model.answerPairing(true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .disabled(model.isConfirmingPairing)
        }
        .transition(.scale(scale: 0.95).combined(with: .opacity))
    }

    private var finished: some View {
        VStack(spacing: 14) {
            switch model.pairingOutcome {
            case .paired(let name):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: name)
                Text("Paired with \(name)").font(.title3.weight(.semibold))
                Text("Copy something on either device and paste it on the other.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if model.pasteboardAccess != .alwaysAllow || !openedAtLogin { nextSteps }
            case .declined:
                outcome(icon: "xmark.circle", title: "Pairing declined")
            case .failed:
                outcome(icon: "exclamationmark.triangle", title: "The phone disconnected before pairing finished")
            case .unavailable:
                if case .starting = model.status {
                    ProgressView()
                    Text("Starting…").font(.title3.weight(.semibold))
                } else {
                    outcome(icon: "network.slash", title: "Syncliko can’t accept connections")
                    Text(model.connectionProblem ?? String(localized: "Allow Local Network access for Syncliko in System Settings → Privacy & Security, then reopen the app."))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .nobodyNearby:
                outcome(icon: "laptopcomputer", title: "No computer was picked within 2 minutes")
            case .problem(let why):
                outcome(icon: "exclamationmark.triangle", title: "It didn’t work")
                Text(Self.text(why))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                outcome(icon: "qrcode", title: "The pairing code has expired")
            }
            HStack(spacing: 12) {
                if case .paired = model.pairingOutcome {
                    Button("Done", action: onClose)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Close", action: onClose)
                        .keyboardShortcut(.cancelAction)
                    Button("Show New Code") { model.beginPairing() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .transition(.opacity)
    }

    private static func text(_ failure: PairingFailure) -> LocalizedStringKey {
        switch failure {
        case .badInvite: "This isn’t a link from Syncliko 0.6 or newer"
        case .unreachable: "The other device can’t be reached. Both have to be in the same network or in Tailscale."
        case .expired: "The code has expired or was used already."
        case .busy: "The other device is pairing with another one."
        case .declined: "Declined on the other device."
        case .twoNetworks: "Both devices already share a clipboard with others. On one of them choose Leave first (on a Mac: Settings → Devices → More), then try again."
        case .suspicious: "The check failed: somebody may be interfering. Start again with a new code."
        case .lost: "The connection was lost."
        case .notAllowed: "This device may not add others."
        }
    }

    /// The two settings that decide whether syncing keeps working after today.
    private var nextSteps: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 12) {
            if model.pasteboardAccess != .alwaysAllow {
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow clipboard access")
                        Text("Paste from Other Apps → Syncliko → Always Allow").font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Open Settings", action: model.openPasteboardPrivacySettings)
                }
            }
            if !openedAtLogin {
                HStack(spacing: 10) {
                    Image(systemName: "power").foregroundStyle(.secondary).frame(width: 20)
                    Text("Open at login")
                    Spacer(minLength: 0)
                    Toggle("Open at login", isOn: $model.launchAtLogin).labelsHidden().toggleStyle(.switch)
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.top, 4)
    }

    private func outcome(icon: String, title: LocalizedStringKey) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 44)).foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension Comparison {
    /// What a yes means.
    var consequence: LocalizedStringKey {
        adds && isLimited ? "It joins as a server: it gets only what you send to it." : "\(devices) devices will share the clipboard, passwords included."
    }

    /// The same for a phone with the old code.
    static var oldPhone: LocalizedStringKey { "The phone will be able to read and change your Mac’s clipboard." }
}
