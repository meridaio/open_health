import SwiftUI
import UniformTypeIdentifiers

// The SwiftUI screens for OuraApp. Data types live in Models.swift, the FFI
// call and summary cache in Core.swift, the reusable charts/cells in Components.swift, and the
// full-page sleep/activity reports in Reports.swift, the Today tab in HomeView.swift and
// the graded screens in Readiness.swift.
// SIBLING CLIENT: the web dashboard (dashboard/web/app.js) renders the SAME summary
// JSON — a user-facing change here usually belongs there too (docs/clients.md).

// "show all days" → a page listing every day; tap one for its full report.
struct AllDaysView: View {
    let s: Summary

    private static let ymd: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    private static let month: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMMM yyyy"; return f
    }()
    private static let weekday: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE"; return f
    }()
    private static let number: NumberFormatter = { let f = NumberFormatter(); f.numberStyle = .decimal; return f }()

    /// Days grouped by month, newest first, keeping the summary's own order.
    private func groups(_ days: [String]) -> [(title: String, days: [String])] {
        var out: [(String, [String])] = []
        for day in days {
            let title = Self.ymd.date(from: day).map { Self.month.string(from: $0) } ?? "undated"
            if let last = out.last, last.0 == title { out[out.count - 1].1.append(day) }
            else { out.append((title, [day])) }
        }
        return out.map { (title: $0.0, days: $0.1) }
    }

    var body: some View {
        ZStack {
            Obs.canvas.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups(s.days), id: \.title) { group in
                        Text(group.title).font(Obs.prose(17, .semibold))
                            .foregroundStyle(Obs.ink)
                            .padding(.top, 22).padding(.bottom, 8)
                        ForEach(group.days, id: \.self) { day in
                            NavigationLink(value: AppRoute.dayReport(ReportSel(day: day, sleep: true))) { row(s, day) }
                                .buttonStyle(.plain)
                            if day != group.days.last { Rectangle().fill(Obs.rule).frame(height: 1) }
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 32)
            }
        }
        .navigationTitle("All days")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    @ViewBuilder private func row(_ s: Summary, _ day: String) -> some View {
        let date = Self.ymd.date(from: day)
        let night = s.night(forDay: day)
        let stat = s.activity_daily[day]
        HStack(spacing: 12) {
            // weekday over day-of-month, a fixed column so the rows line up
            VStack(alignment: .leading, spacing: 1) {
                Text(date.map { Self.weekday.string(from: $0) } ?? "")
                    .font(Obs.prose(11)).foregroundStyle(Obs.muted)
                Text(String(day.suffix(2))).font(Obs.mono(17, .medium)).foregroundStyle(Obs.ink)
            }
            .frame(width: 36, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(night?.in_bed_h.map { String(format: "%.1fh", $0) } ?? "–")
                        .font(Obs.mono(12, .medium)).foregroundStyle(night == nil ? Obs.muted : Obs.ink)
                    if let st = stat, let steps = st.steps {
                        Text("·").foregroundStyle(Obs.trace)
                        Text("\(Self.number.string(from: NSNumber(value: Int(steps))) ?? "0") steps")
                            .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                    }
                    if let st = stat, let kcal = st.active_kcal, kcal > 0 {
                        Text("·").foregroundStyle(Obs.trace)
                        Text("\(Int(kcal)) kcal").font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                    }
                }
                if let n = night, n.hasHypnogram {
                    Hypnogram(stages: n.chartStages, height: 12)
                } else if let n = night, let start = n.start, let end = n.end {
                    Text("\(start) → \(end)").font(Obs.mono(12)).foregroundStyle(Obs.muted)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Obs.trace)
        }
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }
}

// The ring's own page. Without a paired ring it walks through pairing (paste the auth key
// exported on the desktop, or adopt a factory-reset ring); with one it shows the sync state
// and the device. BLE only works on a physical device.
struct SyncView: View {
    @ObservedObject var ring: RingSync
    let summary: Summary?
    let onSynced: (SyncReport) -> Void
    let onReset: () -> Void
    @State private var key = Keychain.loadKey() ?? ""
    @ObservedObject private var diag = RingDiag.shared
    @ObservedObject private var store = DiagStore.shared
    @State private var diagnosticFile: URL?
    @State private var clockReport: String?
    @State private var confirmReset = false
    @State private var confirmWipeRing = false
    @State private var showRestorePicker = false
    @State private var restoreNote: String?

    /// Validate the chosen file before it replaces anything: a truncated download or
    /// the wrong file entirely must not destroy a working database.
    private func restore(from result: Result<[URL], Error>) -> String {
        guard case .success(let urls) = result, let picked = urls.first else { return "Restore cancelled." }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-candidate.db")
        do {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.copyItem(at: picked, to: staging)
        } catch { return "Could not read that file: \(error.localizedDescription)" }

        do {
            let verdict = try databaseIntegrity(dbPath: staging.path)
            guard verdict.lowercased().contains("ok") else {
                return "That file is not a healthy database (\(verdict)). Nothing changed."
            }
        } catch { return "That file is not a Tracen backup. Nothing changed." }

        do {
            try DB.resetWritableStore()
            try FileManager.default.copyItem(at: staging, to: DB.url)
            try? FileManager.default.removeItem(at: staging)
        } catch { return "Restore failed midway: \(error.localizedDescription)" }
        return "Restored. The next sync continues from where the backup left off."
    }

    private var validKey: Bool { RingKeyField.isValid(key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if ring.isPaired {
                        if let pct = summary?.device?.battery_pct { battery(pct) }
                        SyncStatusCard(ring: ring)
                        syncAction
                        if let device = summary?.device { deviceSection(device) }
                    } else {
                        pairing
                    }
                    support
                    BuildStamp(prefix: historySummary)
                }
                .frame(maxWidth: 520)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Obs.canvas)
            .navigationTitle("Your ring")
            .toolbarTitleDisplayMode(.inlineLarge)
            .alert("Reset local sync data?", isPresented: $confirmReset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset local data", role: .destructive) {
                    Task { if await ring.resetLocalDatabase() { onReset() } }
                }
            } message: {
                Text("This removes the synced data on this iPhone. Your next sync will download the history still available on your ring.")
            }
            .alert("Factory-reset \(ring.knownSerial ?? "the ring")?", isPresented: $confirmWipeRing) {
                Button("Cancel", role: .cancel) {}
                Button("Erase the ring", role: .destructive) {
                    let serial = ring.knownSerial ?? ""
                    let current = key
                    Task {
                        if await ring.factoryReset(keyHex: current, confirmSerial: serial) {
                            key = ""
                        }
                    }
                }
            } message: {
                Text("Erases the ring's pairing key, its Bluetooth bonds, any events it hasn't sent yet, and your stored body profile. Sync first if you want those events. This cannot be undone — but the ring stays yours: pair it again right here afterwards.")
            }
        }
        .tint(Obs.ink)
        .onAppear { ring.refreshPairing() }
        // A sync or pairing, here or on the Ring key page, can change the saved key.
        .onChange(of: ring.busy) { _, busy in
            if !busy, let saved = Keychain.loadKey() { key = saved }
        }
        .sheet(isPresented: Binding(get: { diagnosticFile != nil }, set: { if !$0 { diagnosticFile = nil } })) {
            if let diagnosticFile { DiagnosticsShare(url: diagnosticFile) }
        }
        .fileImporter(isPresented: $showRestorePicker,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            restoreNote = restore(from: result)
            if restoreNote?.hasPrefix("Restored") == true { onReset() }
        }
    }

    @ViewBuilder private var pairing: some View {
        Text("Pair your ring")
            .font(Obs.serif(28))
            .foregroundStyle(Obs.ink)
        if ring.connectionIssue != nil { SyncStatusCard(ring: ring) }
        else { preparation }
        if !ring.busy {
            VStack(alignment: .leading, spacing: 10) {
                RingKeyField(key: $key, disabled: ring.busy)
                PairResetRing(ring: ring) { key = $0 }
            }
        }
        if ring.connectionIssue == nil { SyncStatusCard(ring: ring) }
        syncAction
    }

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 12) {
            setupRow(icon: "bolt", title: "Put the ring on its charger, next to this iPhone", detail: nil)
            setupRow(icon: "antenna.radiowaves.left.and.right", title: "Free the Bluetooth link",
                     detail: "Turn Bluetooth off on other phones running the Oura app.")
        }
    }

    private func setupRow(icon: String, title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Obs.muted)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Obs.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var syncAction: some View {
        VStack(alignment: .leading, spacing: 16) {
            if ring.busy {
                Button { ring.pause() } label: {
                    ActionLabel(title: "Pause sync", icon: "pause")
                }
                .glassButton()
            } else {
                SyncNowButton(title: ring.isPaired ? "Sync now" : "Connect & sync",
                              enabled: validKey) {
                    Task {
                        if let report = await ring.run(keyHex: key) { onSynced(report) }
                    }
                }
                if ring.lastSuccessfulSyncAt == nil {
                    Text("Your first sync may take a few minutes.")
                        .font(.footnote).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func battery(_ pct: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(pct)%").font(Obs.mono(48, .semibold)).foregroundStyle(Obs.ink)
                Text(summary?.device?.battery_recorded.map { "Battery, \($0)" } ?? "Battery")
                    .font(Obs.prose(15)).foregroundStyle(Obs.muted)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Obs.rule)
                    Capsule().fill(Obs.battery(pct)).frame(width: geo.size.width * CGFloat(min(100, max(0, pct))) / 100)
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }

    private func deviceSection(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Device")
                .font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
            VStack(spacing: 10) {
                ObsStat(label: "synced",
                        value: device.synced.map { "\($0) \(device.synced_hm ?? "")" } ?? "–")
                if let raw = device.raw_events ?? device.total_events {
                    ObsStat(label: "events",
                            value: device.decoded_events.map { "\(raw) raw · \($0) decoded" } ?? "\(raw)")
                }
                ObsStat(label: "serial", value: device.serial ?? "–")
                ObsStat(label: "firmware", value: device.firmware ?? "–")
            }
            .obsCard()
        }
    }

    /// How much history this iPhone holds, for the line at the bottom.
    private var historySummary: String? {
        guard let device = summary?.device, let span = device.days_of_data else { return nil }
        let observed = device.observed_days.map { " (\($0) observed)" } ?? ""
        return "\(String(format: "%.0f", span)) days\(observed) · \(device.nights ?? summary?.nights.count ?? 0) nights"
    }

    // Help & diagnostics: one quiet card of grouped rows instead of nested disclosures.
    // Everyday actions first, the technical transcript one tap deeper, destructive last.
    private var support: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Help and diagnostics")
                    .font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
                Spacer()
                Text(appVersion).font(Obs.mono(13)).foregroundStyle(Obs.muted)
            }
            VStack(spacing: 0) {
                NavigationLink {
                    BackupSettingsView(ring: ring, onRestored: onReset, onKeyRestored: { restored in
                        key = restored
                        ring.refreshPairing()
                    })
                } label: {
                    SupportRowLabel(icon: "externaldrive.connected.to.line.below",
                                    title: "Home server backup",
                                    detail: BackupManager.shared.config.isConfigured
                                        ? (BackupManager.shared.statusMessage.isEmpty ? "LAN backup & restore (FreeBSD)" : BackupManager.shared.statusMessage)
                                        : "Configure your FreeBSD server",
                                    trailing: "chevron.right")
                }
                .buttonStyle(.plain)
                SupportDivider()
                SupportRow(icon: "arrow.down.doc", title: "Export data",
                           detail: ring.exportStatus ?? "One file with every synced event",
                           disabled: ring.busy || ring.exportStatus != nil) {
                    Task { if let url = await ring.exportRawDatabase() { diagnosticFile = url } }
                }
                SupportDivider()
                NavigationLink {
                    ResearchExportView()
                } label: {
                    SupportRowLabel(icon: "tablecells", title: "Research export",
                                    detail: "Every heart beat and movement as CSV", trailing: "chevron.right")
                }
                .buttonStyle(.plain)
                SupportDivider()
                SupportRow(icon: "arrow.up.doc", title: "Restore from a backup",
                           detail: restoreNote ?? "Replaces what this iPhone holds",
                           disabled: ring.busy) { showRestorePicker = true }
                SupportDivider()
                NavigationLink {
                    RawDataView()
                } label: {
                    SupportRowLabel(icon: "waveform.path.ecg", title: "Raw data & charts",
                                    detail: "Every event the ring sent", trailing: "chevron.right")
                }
                .buttonStyle(.plain)
                SupportDivider()
                NavigationLink {
                    TechnicalReportsView(clockReport: $clockReport,
                                         checkDisabled: ring.busy,
                                         onCheck: { Task { await ring.checkDatabase() } },
                                         onShare: {
                                             Task {
                                                 let url = await Task.detached { DiagStore.shared.exportFile() }.value
                                                 if let url { diagnosticFile = url }
                                             }
                                         })
                } label: {
                    SupportRowLabel(icon: "doc.text.magnifyingglass", title: "Technical reports",
                                    detail: technicalSummary, trailing: "chevron.right")
                }
                .buttonStyle(.plain)
                if ring.isPaired {
                    SupportDivider()
                    NavigationLink {
                        RingKeyView(ring: ring, onSynced: onSynced)
                    } label: {
                        SupportRowLabel(icon: "key", title: "Ring key",
                                        detail: "View, back up or replace the pairing key",
                                        trailing: "chevron.right")
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Obs.panel, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            VStack(spacing: 0) {
                SupportRow(icon: "trash", title: "Reset local sync data",
                           detail: "The next sync fetches it again",
                           tint: Obs.alert, disabled: ring.busy) { confirmReset = true }
                SupportDivider()
                SupportRow(icon: "exclamationmark.triangle", title: "Factory-reset the ring",
                           detail: ring.knownSerial == nil
                               ? "Available after the first sync"
                               : "Wipes the ring. Pair it again afterwards",
                           tint: Obs.alert,
                           disabled: ring.busy || ring.knownSerial == nil || !validKey) { confirmWipeRing = true }
            }
            .background(Obs.panel, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    private var appVersion: String {
        // The plain swiftc simulator build ships Info.plist with unexpanded $(…) values.
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        guard !short.isEmpty, !short.contains("$(") else { return "" }
        return build.isEmpty || build.contains("$(") ? "v\(short)" : "v\(short) (\(build))"
    }

    private var technicalSummary: String {
        var parts: [String] = []
        if !store.incidents.isEmpty { parts.append("\(store.incidents.count) incidents") }
        if !store.sessions.isEmpty { parts.append("\(store.sessions.count) sessions") }
        if diag.totalLines > 0 { parts.append("\(diag.totalLines) log lines") }
        return parts.isEmpty ? "Ring clock, incidents and the live log" : parts.joined(separator: " · ")
    }
}

/// One tappable row of the Help & diagnostics card.
private struct SupportRow: View {
    let icon: String
    let title: String
    let detail: String
    var tint: Color = Obs.ink
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            SupportRowLabel(icon: icon, title: title, detail: detail, tint: tint, trailing: nil)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

private struct SupportRowLabel: View {
    let icon: String
    let title: String
    let detail: String
    var tint: Color = Obs.ink
    let trailing: String?
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(tint == Obs.ink ? Obs.ink2 : tint)
                .frame(width: 32, height: 32)
                .background(Obs.rule, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(tint)
                Text(detail).font(.footnote).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let trailing {
                Image(systemName: trailing).font(.system(size: 12, weight: .semibold)).foregroundStyle(Obs.trace)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

private struct SupportDivider: View {
    var body: some View { Rectangle().fill(Obs.rule).frame(height: 0.6).padding(.leading, 60) }
}

/// The technical transcript on its own page: ring clock anchors, recorded incidents,
/// previous sessions and the live log, each with a copy action.
private struct TechnicalReportsView: View {
    @Binding var clockReport: String?
    var checkDisabled: Bool = false
    var onCheck: () -> Void = {}
    var onShare: () -> Void = {}
    @ObservedObject private var diag = RingDiag.shared
    @ObservedObject private var store = DiagStore.shared
    @State private var copied: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) {
                    Button { onShare() } label: {
                        ActionLabel(title: "Share report", icon: "square.and.arrow.up", minHeight: 32)
                    }
                    Button { onCheck() } label: {
                        ActionLabel(title: "Check data", icon: "externaldrive", minHeight: 32)
                    }
                    .disabled(checkDisabled)
                }
                .glassButton()
                section("Ring clock", copy: clockReport) {
                    Text(clockReport ?? "No summary rendered yet.")
                        .font(.caption.monospaced()).foregroundStyle(clockReport == nil ? Obs.muted : Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                section("Incidents · \(store.incidents.count)", copy: nil) {
                    if store.incidents.isEmpty {
                        Text("No incidents recorded.").font(.caption).foregroundStyle(Obs.muted)
                    }
                    ForEach(store.incidents.prefix(8)) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(item.title).font(.caption.weight(.medium)).foregroundStyle(Obs.ink)
                                Spacer()
                                Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.caption2).foregroundStyle(Obs.muted)
                            }
                            Text(item.preview).font(.caption.monospaced()).foregroundStyle(Obs.ink2)
                                .lineLimit(5).frame(maxWidth: .infinity, alignment: .leading)
                            copyButton("incident-\(item.id)", text: item.body)
                        }
                        .padding(10)
                        .background(Obs.panel, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if !store.sessions.isEmpty {
                    section("Previous sessions · \(store.sessions.count)", copy: nil) {
                        ForEach(store.sessions.prefix(4)) { item in
                            HStack {
                                Text(item.title).font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                                Spacer()
                                copyButton("session-\(item.id)", text: item.body)
                            }
                        }
                    }
                }
                section("Current session · \(diag.totalLines) lines", copy: nil) {
                    HStack {
                        Spacer()
                        Button(copied == "summary" ? "Copied" : "Copy summary") {
                            Task {
                                let text = await Task.detached { DiagStore.shared.exportSummary() }.value
                                UIPasteboard.general.string = text
                                flash("summary")
                            }
                        }
                        .font(.caption.weight(.medium)).foregroundStyle(Obs.ink).frame(minHeight: 32)
                    }
                    if diag.totalLines > 0 {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(diag.tail.enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.caption2.monospaced()).foregroundStyle(Obs.ink2)
                                        .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(8)
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(maxHeight: 260)
                        .background(Obs.panel, in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        Text("Nothing logged yet.").font(.caption).foregroundStyle(Obs.muted)
                    }
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Obs.canvas)
        .navigationTitle("Technical reports")
        .navigationBarTitleDisplayMode(.inline)
        .task { if clockReport == nil { clockReport = await Task.detached { ClockReport.text() }.value } }
    }

    private func section<Content: View>(_ title: String, copy: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(Obs.prose(15, .semibold)).foregroundStyle(Obs.ink)
                Spacer()
                if let copy { copyButton(title, text: copy) }
            }
            content()
        }
        .padding(14)
        .background(Obs.panel, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func copyButton(_ id: String, text: String) -> some View {
        Button(copied == id ? "Copied" : "Copy") {
            UIPasteboard.general.string = text
            flash(id)
        }
        .font(.caption.weight(.medium)).foregroundStyle(Obs.ink).frame(minHeight: 32)
    }

    private func flash(_ id: String) {
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == id { copied = nil } }
    }
}

/// Human-readable rendering of the shared brain's `clock` block (per-boot ring clock
/// anchors), from the last rendered summary. Shown in Technical reports and appended
/// to the shared diagnostic report so a misdated night can be diagnosed remotely.
enum ClockReport {
    static func text() -> String? {
        guard let clock = SummaryCache.load()?.clock else { return nil }
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm"; fmt.timeZone = .current
        let day = { (unix: Int64?) -> String in unix.map { fmt.string(from: Date(timeIntervalSince1970: Double($0))) } ?? "–" }
        var lines: [String] = []
        for (i, e) in clock.epochs.enumerated() {
            let sources = (e.anchor_sources ?? []).joined(separator: ",")
            lines.append("boot \(i + 1): ds \(e.min_ds ?? 0)…\(e.max_ds ?? 0) (\(e.span_h ?? 0)h) synced \(day(e.capture_min))…\(day(e.capture_max)) anchors=\(e.anchors ?? 0)\(sources.isEmpty ? "" : " [\(sources)]") latest=\(day(e.latest_anchor_unix))")
        }
        for n in clock.undated_nights {
            lines.append("undated night: ds \(n.start_ds ?? 0)…\(n.end_ds ?? 0) \(n.in_bed_h ?? 0)h captured \(day(n.captured_unix)) (\(n.source ?? "?"))")
        }
        lines.append(contentsOf: clock.warnings.map { "warning: \($0)" })
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

struct DiagnosticsShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Opens the Ring tab and is the home's sync indicator: the arrows turn during a sync,
/// and the ring around them is its battery level as of the last one.
struct SyncIndicatorButton: View {
    @ObservedObject var ring: RingSync
    let batteryPct: Int?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isSpinning: Bool {
        Self.shouldSpin(busy: ring.busy, reduceMotion: reduceMotion)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .stroke(Obs.rule, lineWidth: 2.5)
                if let batteryPct {
                    Circle()
                        .trim(from: 0, to: min(1, max(0, Double(batteryPct) / 100)))
                        .stroke(Obs.battery(batteryPct), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                // Drive the spin via a TimelineView that only exists while syncing instead of
                // a `repeatForever` animation on a persistent Image: an off-screen tab's
                // `withAnimation` reset can leave a `repeatForever` animation running forever
                // when returning to the Home tab after sync finishes.
                if isSpinning {
                    SpinningSyncIcon()
                        .transition(.identity)
                } else {
                    SyncIcon()
                        .transition(.identity)
                }
            }
            .padding(1.25)
            .frame(width: 28, height: 28)
        }
        .accessibilityLabel(ring.busy ? "Ring sync in progress" : "Your ring")
        .accessibilityValue(batteryPct.map { "Battery \($0) percent" } ?? "")
        .accessibilityHint("Opens sync, device details and diagnostics")
    }

    nonisolated static func shouldSpin(busy: Bool, reduceMotion: Bool) -> Bool {
        busy && !reduceMotion
    }

    nonisolated static func rotationDegrees(since start: Date, at now: Date, period: TimeInterval = 1.6) -> Double {
        guard period.isFinite, period > 0 else { return 0 }
        let delta = now.timeIntervalSince(start)
        guard delta.isFinite else { return 0 }
        let remainder = delta.truncatingRemainder(dividingBy: period)
        var normalized = remainder < 0 ? remainder + period : remainder
        if normalized >= period { normalized = 0 }
        return (normalized / period) * 360
    }
}

private struct SyncIcon: View {
    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Obs.ink)
    }
}

private struct SpinningSyncIcon: View {
    @State private var startedAt = Date()

    var body: some View {
        TimelineView(.animation) { context in
            SyncIcon()
                .rotationEffect(.degrees(SyncIndicatorButton.rotationDegrees(since: startedAt, at: context.date)))
        }
    }
}

enum AppRoute: Hashable {
    case dayReport(ReportSel)
    case allDays
    case workoutDetail(PersonalWorkout)
    case sleepDebt
    case vital(VitalKind)
    case readiness
    case stress(String)
    case resilience
}

enum AppTab: Hashable { case today, sleep, workouts, ring }

// ── root ─────────────────────────────────────────────────────────────────────
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var s: Summary? = SummaryCache.load()
    @State private var navPath: [AppRoute] = []
    @State private var launchArgsApplied = false
    /// QA hooks for `simctl launch … -openSync` / `-openDay YYYY-MM-DD [activity]`, so
    /// a screen can be captured without driving the UI. Ignored in normal launches.
    private func applyLaunchArguments() {
        guard !launchArgsApplied else { return }
        launchArgsApplied = true
        let args = CommandLine.arguments
        if args.contains("-openSync") { tab = .ring }
        if args.contains("-openSleep") { tab = .sleep }
        if args.contains("-openWorkouts") { tab = .workouts }
        if args.contains("-openRun") { tab = .workouts; showRunRecorder = true }
        if args.contains("-openReadiness") { push(.readiness) }
        if args.contains("-openAllDays") { push(.allDays) }
        if let index = args.firstIndex(of: "-openDay"), index + 1 < args.count {
            push(.dayReport(ReportSel(day: args[index + 1], sleep: !args.contains("activity"))))
        }
    }
    private func push(_ route: AppRoute) {
        guard navPath.last != route else { return }
        navPath.append(route)
    }
    @State private var tab = AppTab.today
    @ObservedObject private var sky = Sky.shared
    @State private var showProfile = false
    @State private var showRunRecorder = false
    @State private var showSwimLog = false
    @State private var personalWorkouts: [PersonalWorkout] = []
    @State private var loadGeneration = 0
    @State private var isRefreshingSummary = false
    @State private var automaticSyncRequested = false
    @State private var reloadPending = false
    @StateObject private var ring = RingSync()
    var body: some View {
        tabs
        .tint(Obs.ink)
        .preferredColorScheme(sky.isDay ? .light : .dark)
        .fullScreenCover(isPresented: $showRunRecorder) { RunRecorderView() }
        .sheet(isPresented: $showSwimLog) { SwimLogSheet() }
        .onAppear(perform: applyLaunchArguments)
        .sheet(isPresented: $showProfile) { ProfileSettingsView(profile: s?.profile, onSaved: refreshDerivedData) }
        .environment(\.reloadSummary, refreshDerivedData)
        .onAppear {
            // A cached summary makes launch immediate; this forced load replaces it
            // with the current SQLite data without blanking the existing Today card.
            reloadWorkouts()
            requestAutomaticSync()
            // Reopen an indoor run that was still going when iOS closed the app.
            if RunRecorder.hasIndoorRunInProgress() { showRunRecorder = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: WorkoutStore.didChangeNotification)) { _ in
            reloadWorkouts()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            requestAutomaticSync()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                NowClock.shared.refresh()
                reloadWorkouts()
                requestAutomaticSync()
            } else if phase == .background {
                NowClock.shared.pause()
                WorkCoordinator.shared.invalidateAnalysis()
            }
        }
    }

    @ViewBuilder private var tabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $tab) {
                Tab("Today", systemImage: "heart", value: AppTab.today) { todayTab }
                Tab("Sleep", systemImage: "moon", value: AppTab.sleep) { sleepTab }
                Tab("Workouts", systemImage: "figure.run", value: AppTab.workouts) { workoutsTab }
                Tab("Ring", systemImage: "arrow.triangle.2.circlepath", value: AppTab.ring) { ringTab }
            }
        } else {
            TabView(selection: $tab) {
                todayTab.tabItem { Label("Today", systemImage: "heart") }.tag(AppTab.today)
                sleepTab.tabItem { Label("Sleep", systemImage: "moon") }.tag(AppTab.sleep)
                workoutsTab.tabItem { Label("Workouts", systemImage: "figure.run") }.tag(AppTab.workouts)
                ringTab.tabItem { Label("Ring", systemImage: "arrow.triangle.2.circlepath") }.tag(AppTab.ring)
            }
        }
    }

    private var todayTab: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                Obs.canvas
                if let s {
                    HomeView(s: s, ring: ring, workouts: personalWorkouts, open: push,
                             onProfile: { showProfile = true }, onRing: { tab = .ring },
                             onWorkouts: { tab = .workouts })
                } else {
                    VStack(spacing: 14) {
                        ProgressView().tint(Obs.ink)
                        Text("Loading your data…").font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                    }
                }
            }
            .navigationDestination(for: AppRoute.self) { destinationView(for: $0) }
        }
    }

    /// The latest night, with every other day behind the calendar button.
    private var sleepTab: some View {
        NavigationStack {
            Group {
                if let s, let day = s.days.first(where: { s.night(forDay: $0) != nil }) {
                    DayReportView(s: s, day: day, tab: .sleep, isRoot: true).id(day)
                } else {
                    ZStack {
                        Obs.canvas
                        if s == nil { ProgressView().tint(Obs.ink) }
                        else {
                            Text("Sleep with the ring on, then sync, to see your night here.")
                                .font(Obs.prose(16)).foregroundStyle(Obs.ink2)
                                .multilineTextAlignment(.center).padding(40)
                        }
                    }
                    .navigationTitle("Sleep")
                }
            }
            .navigationDestination(for: AppRoute.self) { destinationView(for: $0) }
        }
    }

    private var workoutsTab: some View {
        NavigationStack {
            WorkoutsListView(onStartRun: { showRunRecorder = true },
                             onLogSwim: { showSwimLog = true })
                .navigationDestination(for: AppRoute.self) { destinationView(for: $0) }
        }
    }

    private var ringTab: some View {
        SyncView(ring: ring, summary: s, onSynced: refreshAfterSync, onReset: resetAndReload)
    }

    @ViewBuilder
    private func destinationView(for route: AppRoute) -> some View {
        switch route {
        case .dayReport(let sel):
            if let s {
                DayReportView(s: s, day: sel.day, tab: sel.sleep ? .sleep : .activity)
            } else {
                loadingDestination
            }
        case .allDays:
            if let s {
                AllDaysView(s: s)
            } else {
                loadingDestination
            }
        case .workoutDetail(let w):
            WorkoutDetailView(workout: w)
        case .readiness:
            if let s {
                ReadinessView(s: s)
            } else {
                loadingDestination
            }
        case .sleepDebt:
            if let debt = s?.sleepDebt {
                SleepDebtDetail(debt: debt)
            } else {
                loadingDestination
            }
        case .vital(let kind):
            if let s {
                VitalTrendView(s: s, kind: kind)
            } else {
                loadingDestination
            }
        case .stress(let day):
            if let s {
                DaytimeStressDetailView(s: s, day: day)
            } else {
                loadingDestination
            }
        case .resilience:
            if let resilience = s?.resilience {
                ResilienceDetailView(resilience: resilience)
            } else {
                loadingDestination
            }
        }
    }

    private var loadingDestination: some View {
        ZStack {
            Obs.canvas.ignoresSafeArea()
            ProgressView().tint(Obs.ink)
        }
        .toolbar(.visible, for: .navigationBar)
    }

    private func reloadWorkouts() {
        personalWorkouts = WorkoutStore.shared.list(limit: 50)
    }

    // re-read the DB after a sync brought in new events
    private func reload() {
        reloadWorkouts()
        load(force: true, clearCurrent: true)
    }

    private func resetAndReload() {
        SummaryCache.clear()
        reload()
    }

    /// A profile or bedtime edit changes derived values, but does not invalidate the
    /// summary already on screen. Keep it visible until the new one is ready.
    private func refreshDerivedData() {
        load(force: true, clearCurrent: false)
    }

    /// New ring events invalidate every derived view.
    private func refreshAfterSync(_ report: SyncReport) {
        guard report.inserted > 0 else { return }
        load(force: true, clearCurrent: false)
        BackupManager.shared.triggerAutoBackupIfHome(reason: "ring sync")
    }

    private func requestAutomaticSync() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard !automaticSyncRequested else { return }
        automaticSyncRequested = true
        Task {
            defer { automaticSyncRequested = false }
            let report = await ring.syncAutomaticallyIfNeeded()
            if WorkCoordinator.shared.available { load(force: true, clearCurrent: false) }
            if let report, report.inserted > 0 {
                BackupManager.shared.triggerAutoBackupIfHome(reason: "auto ring sync")
            }
        }
    }

    private func load(force: Bool = false, clearCurrent: Bool = false) {
        guard force || s == nil else { return }
        // Lifecycle notifications and sync completion can request the same load.
        // Queue one refresh instead of repeatedly cancelling its predecessor.
        guard !isRefreshingSummary else { reloadPending = true; return }
        let run = WorkCoordinator.shared.newAnalysis()
        loadGeneration += 1
        let generation = loadGeneration
        if clearCurrent { s = nil }
        isRefreshingSummary = true
        Task {
            defer {
                if reloadPending {
                    reloadPending = false
                    load(force: true, clearCurrent: false)
                }
            }
            dlog("summary", "waiting for work gate run=\(run.id)")
            await WorkGate.shared.acquire()
            guard !run.isCancelled, WorkCoordinator.shared.available else {
                await WorkGate.shared.release()
                WorkCoordinator.shared.finishAnalysis(run)
                if generation == loadGeneration { isRefreshingSummary = false }
                return
            }
            IdleTimerLock.acquire("summary")
            dlog("summary", "start run=\(run.id)")
            let started = ProcessInfo.processInfo.systemUptime
            let full: Summary = await withCheckedContinuation { completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    completion.resume(returning: Core.base())
                }
            }
            if generation == loadGeneration {
                if !run.isCancelled, WorkCoordinator.shared.available {
                    if full.error == nil {
                        s = full
                        SummaryCache.save(full)
                        HealthExport.shared.push(full)
                    } else if s == nil { s = full }
                }
                isRefreshingSummary = false
            }
            dlog("summary", "end run=\(run.id) cancelled=\(run.isCancelled) duration=\(Int(ProcessInfo.processInfo.systemUptime - started))s")
            IdleTimerLock.release("summary")
            WorkCoordinator.shared.finishAnalysis(run)
            await WorkGate.shared.release()
        }
    }
}

/// Which build is actually on this phone. A sideloaded app has no App Store version
/// to compare against, and a failed install looks exactly like a successful one — so
/// show the version, when this binary was signed, and when its free-account
/// certificate stops launching (7 days).
struct BuildStamp: View {
    var prefix: String? = nil
    private static let signedAt: Date? = {
        guard let path = Bundle.main.executableURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }()

    private static let stampFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d HH:mm"
        return f
    }()

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    private var line: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var out = "Tracen \(short) (\(build)) · \(coreVersion())"
        if let prefix { out = prefix + " · " + out }
        if let signed = Self.signedAt {
            out += " · built \(Self.stampFormat.string(from: signed))"
            if let expiry = Calendar.current.date(byAdding: .day, value: 7, to: signed) {
                let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
                out += days < 0
                    ? " · signing expired"
                    : " · signing good to \(Self.dayFormat.string(from: expiry))"
            }
        }
        return out
    }

    var body: some View {
        Text(line)
            .font(Obs.mono(12))
            .foregroundStyle(Obs.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 6)
            .textSelection(.enabled)
    }
}

@main
struct OuraApp: App {
    init() { DiagStore.shared.bootstrap() }
    var body: some Scene { WindowGroup { RootView() } }
}
