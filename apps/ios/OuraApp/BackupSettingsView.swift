import SwiftUI

/// Settings & restore screen for your FreeBSD home backup server.
/// Reachable from `SyncView` → "Home server backup".
struct BackupSettingsView: View {
    @ObservedObject var ring: RingSync
    let onRestored: () -> Void
    var onKeyRestored: ((String) -> Void)? = nil

    @ObservedObject private var backup = BackupManager.shared
    @State private var pairingURI = ""
    @State private var serverURL = ""
    @State private var token = ""
    @State private var tlsPin = ""
    @State private var autoWifi = true
    @State private var showToken = false
    @State private var healthNote: String?
    @State private var pendingRestore: PendingRestore?
    @State private var keySheetMode: KeySheetMode?
    @State private var keyPassphrase = ""
    @State private var keyActionNote: String?

    enum PendingRestore {
        case ring(RemoteSnapshot)
        case workouts(RemoteSnapshot)
    }

    enum KeySheetMode: Identifiable {
        case upload, restore
        var id: Int { self == .upload ? 1 : 2 }
        var title: String { self == .upload ? "Encrypt & back up ring key" : "Restore encrypted ring key" }
        var action: String { self == .upload ? "Upload encrypted key" : "Decrypt & restore key" }
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerCard
                pairingSection
                actionsSection
                encryptedKeySection
                snapshotsSection
                workoutSnapshotsSection
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(Obs.paper)
        .navigationTitle("Home server backup")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadFieldsFromConfig()
            Task { await backup.refreshSnapshots() }
        }
        .alert("Restore backup?", isPresented: Binding(
            get: { pendingRestore != nil },
            set: { if !$0 { pendingRestore = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingRestore = nil }
            Button("Restore", role: .destructive) {
                guard let target = pendingRestore else { return }
                pendingRestore = nil
                Task {
                    do {
                        switch target {
                        case .ring(let snap):
                            _ = try await backup.restoreSnapshot(id: snap.id, ring: ring)
                            onRestored()
                        case .workouts(let snap):
                            _ = try await backup.restoreWorkoutsSnapshot(id: snap.id)
                        }
                    } catch {
                        // Error is published on backup.lastError
                    }
                }
            }
        } message: {
            switch pendingRestore {
            case .ring(let snap):
                Text("Atomically replaces this iPhone's ring database (oura.db) with the snapshot from \(Self.dateFmt.string(from: snap.createdDate)) (\(snap.event_count) ring events). Your runs and swims in workouts.db are untouched.")
            case .workouts(let snap):
                Text("Atomically replaces this iPhone's workouts database (workouts.db) with the snapshot from \(Self.dateFmt.string(from: snap.createdDate)) (\(snap.workout_count) workouts). Your ring events are untouched.")
            case nil:
                Text("")
            }
        }
        .sheet(item: $keySheetMode) { mode in
            NavigationStack {
                Form {
                    Section {
                        SecureField("Passphrase (min 8 chars)", text: $keyPassphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text(mode.title)
                    } footer: {
                        Text(mode == .upload
                             ? "Your 16-byte ring auth key is encrypted on this iPhone with PBKDF2 + AES-256-GCM before upload. The FreeBSD server never sees the plaintext key."
                             : "Enter the passphrase you used when backing up your ring key. Restoring to the same iPhone reconnects immediately; a brand-new iPhone still needs a one-time ring re-pair.")
                    }

                    Section {
                        Button(mode.action) {
                            let pass = keyPassphrase
                            keyPassphrase = ""
                            keySheetMode = nil
                            Task {
                                do {
                                    if mode == .upload {
                                        try await backup.uploadEncryptedKeyBundle(passphrase: pass)
                                        keyActionNote = "Encrypted ring key saved on server."
                                    } else {
                                        let restored = try await backup.restoreEncryptedKeyBundle(passphrase: pass)
                                        onKeyRestored?(restored.ring_auth_key)
                                        keyActionNote = "Restored key\(restored.ring_serial.map { " for \($0)" } ?? "") to Keychain."
                                    }
                                } catch {
                                    keyActionNote = error.localizedDescription
                                }
                            }
                        }
                        .disabled(keyPassphrase.count < 8)
                    }
                }
                .navigationTitle("Ring key vault")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Cancel") { keyPassphrase = ""; keySheetMode = nil }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ObsTag("status", icon: "externaldrive.connected.to.line.below")
                Spacer()
                Text(backup.isOnWifi ? "wi-fi" : "offline / cellular")
                    .font(Obs.mono(10, .medium))
                    .foregroundStyle(backup.isOnWifi ? Obs.good : Obs.muted)
            }
            if let last = backup.lastBackupAt {
                ObsStat(label: "last backup", value: Self.dateFmt.string(from: last))
            } else {
                ObsStat(label: "last backup", value: "never")
            }
            if !backup.statusMessage.isEmpty {
                Text(backup.statusMessage)
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.good)
            }
            if let err = backup.lastError {
                Text(err)
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.alert)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let healthNote {
                Text(healthNote)
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.ink2)
            }
        }
        .obsCard()
    }

    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ObsTag("freebsd server", icon: "server.rack")

            HStack(spacing: 8) {
                TextField("Paste ourabackup://v1?… pairing URI", text: $pairingURI)
                    .font(Obs.mono(12))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Obs.rule.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                Button("Apply") {
                    if let parsed = BackupServerConfig.parse(pairingURI: pairingURI, autoBackupOnWifi: autoWifi) {
                        backup.updateConfig(parsed)
                        loadFieldsFromConfig()
                        pairingURI = ""
                        healthNote = "Pairing URI applied."
                        Task { await backup.refreshSnapshots() }
                    } else {
                        healthNote = "Invalid pairing URI. Run `oura-backup-server print-pairing` on FreeBSD."
                    }
                }
                .font(Obs.mono(12, .semibold))
                .foregroundStyle(Obs.paper)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Obs.ink, in: RoundedRectangle(cornerRadius: 10))
                .disabled(pairingURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            VStack(alignment: .leading, spacing: 8) {
                field("Server URL", text: $serverURL, placeholder: "https://oura-backup.home.arpa:8443")
                HStack(spacing: 6) {
                    if showToken {
                        field("Bearer token", text: $token, placeholder: "64-char hex token")
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("BEARER TOKEN").font(Obs.mono(9)).foregroundStyle(Obs.muted)
                            SecureField("64-char hex token", text: $token)
                                .font(Obs.mono(12))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(10)
                                .background(Obs.rule.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    Button { showToken.toggle() } label: {
                        Image(systemName: showToken ? "eye.slash" : "eye")
                            .foregroundStyle(Obs.ink2)
                            .padding(.top, 14)
                    }
                }
                field("Pinned TLS cert SHA-256 (optional)", text: $tlsPin, placeholder: "Leave blank to trust device CA")

                Toggle(isOn: $autoWifi) {
                    Text("Auto-backup on home Wi-Fi after sync or workout")
                        .font(Obs.prose(13))
                        .foregroundStyle(Obs.ink)
                }
                .tint(Obs.good)
                .padding(.top, 4)

                HStack(spacing: 10) {
                    Button("Save config") {
                        saveFieldsToConfig()
                        healthNote = "Saved."
                    }
                    .font(Obs.mono(12, .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(Obs.paper)
                    .background(Obs.ink, in: RoundedRectangle(cornerRadius: 10))

                    Button("Test connection") {
                        saveFieldsToConfig()
                        Task {
                            switch await backup.probeHealth() {
                            case .success(let msg):
                                healthNote = msg
                                await backup.refreshSnapshots()
                            case .failure(let err):
                                healthNote = "Unreachable: \(err.localizedDescription)"
                            }
                        }
                    }
                    .font(Obs.mono(12, .medium))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(Obs.ink)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Obs.rule))
                }
                .padding(.top, 4)
            }
            .obsCard()
        }
    }

    private var actionsSection: some View {
        Button {
            Task {
                if await backup.backupNow(force: true) {
                    await backup.refreshSnapshots()
                }
            }
        } label: {
            HStack(spacing: 10) {
                if backup.busy {
                    ProgressView().tint(Obs.paper)
                } else {
                    Image(systemName: "arrow.up.to.line")
                }
                Text(backup.busy ? "Working…" : "Back up now")
            }
            .font(Obs.mono(14, .semibold))
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(backup.config.isConfigured ? Obs.paper : Obs.muted)
            .background(backup.config.isConfigured ? Obs.ink : Obs.rule, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!backup.config.isConfigured || backup.busy)
    }

    private var encryptedKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ObsTag("encrypted ring key", icon: "key.fill")
            VStack(alignment: .leading, spacing: 10) {
                Text("Back up your 16-byte Gen 4 pairing key encrypted with a passphrase so reinstalling on this iPhone reconnects immediately.")
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Back up key") { keySheetMode = .upload }
                        .font(Obs.mono(12, .medium))
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .foregroundStyle(Obs.ink)
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Obs.rule))
                        .disabled(!backup.config.isConfigured)
                    Button("Restore key") { keySheetMode = .restore }
                        .font(Obs.mono(12, .medium))
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .foregroundStyle(Obs.ink)
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Obs.rule))
                        .disabled(!backup.config.isConfigured)
                }
                if let keyActionNote {
                    Text(keyActionNote).font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                }
            }
            .obsCard()
        }
    }

    private var snapshotsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ObsTag("ring snapshots (oura.db)", icon: "clock.arrow.circlepath")
                Spacer()
                Button("Refresh") { Task { await backup.refreshSnapshots() } }
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.ink2)
                    .disabled(!backup.config.isConfigured || backup.busy)
            }

            if ring.busy {
                Text("Ring sync is in progress — restore is paused until sync finishes.")
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.bad)
            }

            if backup.snapshots.isEmpty {
                Text("No ring snapshots found on server yet.")
                    .font(Obs.mono(12))
                    .foregroundStyle(Obs.muted)
                    .obsCard()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(backup.snapshots.prefix(20).enumerated()), id: \.element.id) { idx, snap in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(Self.dateFmt.string(from: snap.createdDate))
                                    .font(Obs.mono(12, .medium))
                                    .foregroundStyle(Obs.ink)
                                Text("\(snap.event_count) events · \(ByteCountFormatter.string(fromByteCount: Int64(snap.compressed_bytes), countStyle: .file))")
                                    .font(Obs.mono(10))
                                    .foregroundStyle(Obs.muted)
                            }
                            Spacer()
                            Button("Restore") { pendingRestore = .ring(snap) }
                                .font(Obs.mono(11, .semibold))
                                .foregroundStyle(Obs.ink)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Obs.rule))
                                .disabled(backup.busy || ring.busy)
                        }
                        .padding(.vertical, 10)
                        if idx < min(backup.snapshots.count, 20) - 1 {
                            Rectangle().fill(Obs.rule).frame(height: 0.6)
                        }
                    }
                }
                .obsCard(padding: 14)
            }
        }
    }

    private var workoutSnapshotsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ObsTag("workouts snapshots (workouts.db)", icon: "figure.run")

            if backup.workoutSnapshots.isEmpty {
                Text("No workouts snapshots found on server yet.")
                    .font(Obs.mono(12))
                    .foregroundStyle(Obs.muted)
                    .obsCard()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(backup.workoutSnapshots.prefix(20).enumerated()), id: \.element.id) { idx, snap in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(Self.dateFmt.string(from: snap.createdDate))
                                    .font(Obs.mono(12, .medium))
                                    .foregroundStyle(Obs.ink)
                                Text("\(snap.workout_count) workouts · \(ByteCountFormatter.string(fromByteCount: Int64(snap.compressed_bytes), countStyle: .file))")
                                    .font(Obs.mono(10))
                                    .foregroundStyle(Obs.muted)
                            }
                            Spacer()
                            Button("Restore") { pendingRestore = .workouts(snap) }
                                .font(Obs.mono(11, .semibold))
                                .foregroundStyle(Obs.ink)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Obs.rule))
                                .disabled(backup.busy)
                        }
                        .padding(.vertical, 10)
                        if idx < min(backup.workoutSnapshots.count, 20) - 1 {
                            Rectangle().fill(Obs.rule).frame(height: 0.6)
                        }
                    }
                }
                .obsCard(padding: 14)
            }
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(Obs.mono(9)).foregroundStyle(Obs.muted)
            TextField(placeholder, text: text)
                .font(Obs.mono(12))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Obs.rule.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func loadFieldsFromConfig() {
        serverURL = backup.config.serverURL
        token = backup.config.token
        tlsPin = backup.config.tlsPinSHA256
        autoWifi = backup.config.autoBackupOnWifi
    }

    private func saveFieldsToConfig() {
        backup.updateConfig(BackupServerConfig(
            serverURL: serverURL,
            token: token,
            tlsPinSHA256: tlsPin,
            autoBackupOnWifi: autoWifi
        ))
    }
}
