import SwiftUI
import SynclikoTransport

/// Window with the pairing QR code, the confirmation step (with a matching code), and the result.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    var onClose: () -> Void = {}
    /// Shows the download page's code instead: people often get here before the phone has the app.
    @State private var showsDownload = false
    @State private var linkCopied = false
    /// As it was when pairing finished, so the switch doesn't vanish the moment it's turned on.
    @State private var openedAtLogin = true

    var body: some View {
        VStack(spacing: 18) {
            if let candidate = model.pendingPairing {
                confirm(candidate)
            } else if showsDownload, model.pairing != nil {
                download
            } else if let pairing = model.pairing {
                invite(pairing)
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
        .animation(.smooth, value: model.pairingOutcome)
        .animation(.smooth, value: showsDownload)
        .onChange(of: model.pairing) { showsDownload = false }
        .onChange(of: model.pairingOutcome, initial: true) { openedAtLogin = model.launchAtLogin }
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
            VStack(spacing: 8) {
                BrandMark(size: 44)
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(.bottom, 4)
                Text("Get Syncliko on the Phone").font(.title2.weight(.semibold))
                Text("Scan this code with the phone’s camera, download the app and install it.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            code(AppLinks.website.absoluteString, label: "QR code of the download page")
            Link(AppLinks.website.absoluteString.replacingOccurrences(of: "https://", with: ""), destination: AppLinks.website)
                .font(.caption)
            Button { showsDownload = false } label: { Text("It’s Installed, Continue").frame(minWidth: 180) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .transition(.opacity)
    }

    private func invite(_ pairing: PairingSession) -> some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                BrandMark(size: 44)
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(.bottom, 4)
                Text("Add a Device").font(.title2.weight(.semibold))
                Text("Open Syncliko on your Android phone and scan this code. The Samsung camera works too.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            code(pairing.invite.url.absoluteString, label: "Pairing QR code")
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, Int(pairing.expiresAt.timeIntervalSince(context.date)))
                Label("Code expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))", systemImage: "timer")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 16) {
                Button("The phone doesn’t have Syncliko yet") { showsDownload = true }
                Button(linkCopied ? "Copied" : "Copy Link") {
                    model.copyPairingLink()
                    linkCopied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        linkCopied = false
                    }
                }
                .help("For a phone that can’t scan: send yourself the link and tap “Paste pairing link” in Syncliko")
            }
            .buttonStyle(.link)
            .font(.callout)
            DisclosureGroup("Connection details") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Port", value: "\(pairing.invite.port)")
                    LabeledContent("Addresses", value: pairing.invite.hosts.joined(separator: "\n"))
                    LabeledContent("This Mac", value: model.macFingerprintShort)
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(.top, 4)
            }
            .font(.caption)
        }
        .transition(.opacity)
    }

    private func confirm(_ candidate: PairingCandidate) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "smartphone")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tint)
                .symbolEffect(.variableColor.iterative, options: .repeating)
            Text("Pair with “\(candidate.request.deviceName)”?")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text("Check that your phone shows the same code:")
                .foregroundStyle(.secondary)
            Text(candidate.code)
                .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                .tracking(2)
                .textSelection(.enabled)
            Text("The phone will be able to read and change your Mac’s clipboard.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Decline") { model.resolvePairing(accept: false) }
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                // No Return shortcut: this step appears by itself, and a Return meant for something else would let
                // a device in without anyone comparing the codes.
                Button("Pair") { model.resolvePairing(accept: true) }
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
                    Text(model.startupError ?? String(localized: "Allow Local Network access for Syncliko in System Settings → Privacy & Security, then reopen the app."))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
