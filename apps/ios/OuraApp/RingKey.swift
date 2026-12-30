import SwiftUI

// The pairing key and the pieces that use it. The pairing screen (SyncView with no ring)
// shows them inline; once a ring is paired they live on RingKeyView, under Help & diagnostics.

/// The 32-character key, masked until asked, with a hint while it is malformed.
struct RingKeyField: View {
    @Binding var key: String
    var disabled = false
    @State private var showKey = false
    @FocusState private var focused: Bool

    static func isValid(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count == 32 && trimmed.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    if showKey { TextField("Paste your pairing key", text: $key) }
                    else { SecureField("Paste your pairing key", text: $key) }
                }
                .font(.system(.subheadline, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .accessibilityLabel("Pairing key")
                .disabled(disabled)
                Button { showKey.toggle() } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(showKey ? "Hide pairing key" : "Show pairing key")
            }
            .foregroundStyle(Obs.ink)
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(Obs.rule.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(focused ? Obs.muted : Obs.rule))
            if !key.isEmpty && !Self.isValid(key) {
                Text("Use all 32 characters: numbers 0–9 and letters A–F.")
                    .font(.footnote)
                    .foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focused = false }
            }
        }
    }
}

/// Adopt a factory-reset ring without a computer: mint the key on this iPhone.
struct PairResetRing: View {
    @ObservedObject var ring: RingSync
    let onPaired: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Task { if let minted = await ring.pair() { onPaired(minted) } }
            } label: {
                (Text("No key? ").foregroundStyle(Obs.ink2)
                 + Text("Pair a factory-reset ring").foregroundStyle(Obs.ink).underline())
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .disabled(ring.busy)
            Text("Write the new key down: it cannot be read back from the ring.")
                .font(.footnote)
                .foregroundStyle(Obs.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What the ring is doing, or how the last attempt went. Empty when there is nothing to say.
struct SyncStatusCard: View {
    @ObservedObject var ring: RingSync
    var body: some View {
        if ring.busy || !ring.status.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                if ring.busy {
                    ProgressView().tint(Obs.ink).frame(width: 24, height: 24)
                } else {
                    Image(systemName: ring.lastReport != nil ? "checkmark.circle" : "info.circle")
                        .font(.title3)
                        .foregroundStyle(ring.lastReport != nil ? Obs.good : Obs.ink2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(ring.busy ? "Sync in progress" : (ring.connectionIssue ?? (ring.lastReport != nil ? "Your ring is up to date" : "Sync status")))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Obs.ink)
                    Text(ring.status)
                        .font(.subheadline).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    if ring.busy {
                        Text("Keep the app open. If the connection drops, sync resumes automatically.")
                            .font(.footnote).foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Obs.rule.opacity(0.3), in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

/// The filled primary action of the ring screens.
struct SyncNowButton: View {
    let title: String
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                Image(systemName: "arrow.right")
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(enabled ? Obs.paper : Obs.muted)
            .background(enabled ? Obs.ink : Obs.rule, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// The paired ring's key. Edits stay on this page until a sync proves the new key works,
/// so leaving halfway never breaks the pairing.
struct RingKeyView: View {
    @ObservedObject var ring: RingSync
    let onSynced: (SyncReport) -> Void
    @State private var key = Keychain.loadKey() ?? ""

    private var changed: Bool {
        key.trimmingCharacters(in: .whitespacesAndNewlines) != Keychain.loadKey()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("This key lets the app talk to your ring and is saved on this iPhone. Keep a copy somewhere safe: the ring cannot give it back.")
                    .font(.subheadline).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                RingKeyField(key: $key, disabled: ring.busy)
                SyncStatusCard(ring: ring)
                if changed && !ring.busy {
                    SyncNowButton(title: "Sync with this key", enabled: RingKeyField.isValid(key)) {
                        Task {
                            if let report = await ring.run(keyHex: key) { onSynced(report) }
                        }
                    }
                }
                PairResetRing(ring: ring) { key = $0 }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Obs.paper)
        .navigationTitle("Ring key")
        .navigationBarTitleDisplayMode(.inline)
    }
}
