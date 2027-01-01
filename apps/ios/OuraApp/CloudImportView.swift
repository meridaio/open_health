import SwiftUI
import UniformTypeIdentifiers

/// Helper encapsulating UniFFI calls and security-scoped staging for Oura Cloud exports.
enum CloudHistoryStore {
    static func loadStatus(dbPath: String = DB.url.path) -> CloudImportStatus {
        let raw = cloudImportStatusJson(dbPath: dbPath)
        guard let data = raw.data(using: .utf8),
              let status = try? JSONDecoder().decode(CloudImportStatus.self, from: data) else {
            return CloudImportStatus()
        }
        return status
    }

    static func importFromPickedURL(_ picked: URL, dbPath: String = DB.url.path) throws -> CloudImportReport {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }

        // Stage into a clean temporary location so Rust gets reliable POSIX read access
        // even when the source lives in iCloud Drive or a third-party Files provider.
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oura-cloud-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let target = stagingDir.appendingPathComponent(picked.lastPathComponent)
        try FileManager.default.copyItem(at: picked, to: target)

        let raw = try importOuraCloud(dbPath: dbPath, importPath: target.path)
        guard let data = raw.data(using: .utf8),
              let report = try? JSONDecoder().decode(CloudImportReport.self, from: data) else {
            throw NSError(domain: "io.merida.openoura", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Import finished, but the report could not be decoded."])
        }
        return report
    }

    static func clear(dbPath: String = DB.url.path) throws -> Bool {
        try clearOuraCloud(dbPath: dbPath)
    }
}

/// Native importer for Oura Membership Hub ZIP/CSV exports, daily Trends CSV, and Oura API v2 JSON.
/// Writes only to the local sidecar `oura_cloud_history.db`; synced BLE ring data always takes precedence.
struct CloudImportView: View {
    let onChanged: () -> Void
    @State private var status = CloudImportStatus()
    @State private var showPicker = false
    @State private var importing = false
    @State private var showInstructions = false
    @State private var confirmClear = false
    @State private var lastReport: CloudImportReport?
    @State private var errorMessage: String?

    private static let allowedTypes: [UTType] = [
        .zip,
        .commaSeparatedText,
        .json,
        .folder,
        .data,
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerCard
                if status.has_data { statusCard }
                actionSection
                if let report = lastReport { reportCard(report) }
                if let errorMessage { errorBanner(errorMessage) }
                howToCard
                if status.has_data { clearSection }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Obs.canvas.ignoresSafeArea())
        .navigationTitle("Oura Cloud import")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadStatus() }
        .fileImporter(isPresented: $showPicker,
                      allowedContentTypes: Self.allowedTypes,
                      allowsMultipleSelection: false) { result in
            handlePick(result)
        }
        .alert("Clear imported Oura Cloud history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear imported history", role: .destructive) { performClear() }
        } message: {
            Text("Removes imported Oura Cloud data from this iPhone. Your synced BLE ring database (oura.db) is not touched.")
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bring your past Oura history into Tracen")
                .font(Obs.serif(24))
                .foregroundStyle(Obs.ink)
            Text("Import your official Membership Hub export (.zip or App Data folder), daily Trends CSV, or API v2 JSON. Everything is parsed locally on this iPhone, and live ring syncs always win on overlapping dates.")
                .font(Obs.prose(14))
                .foregroundStyle(Obs.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Imported history")
                .font(Obs.prose(17, .semibold))
                .foregroundStyle(Obs.ink)
            VStack(spacing: 10) {
                ObsStat(label: "sleep nights", value: status.sleep_sessions.formatted())
                ObsStat(label: "activity days", value: status.activity_days.formatted())
                if status.hr_samples > 0 {
                    ObsStat(label: "heart rate samples", value: status.hr_samples.formatted())
                }
                if let range = status.date_range {
                    ObsStat(label: "date range", value: "\(range.start) – \(range.end)")
                }
                if let src = status.last_source_name, !src.isEmpty {
                    ObsStat(label: "last source", value: src)
                }
            }
            .obsCard()
        }
    }

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                errorMessage = nil
                showPicker = true
            } label: {
                ActionLabel(title: importing ? "Importing…" : (status.has_data ? "Import another export" : "Choose Oura export"),
                            icon: importing ? nil : "square.and.arrow.down",
                            prominent: true)
            }
            .glassButton(prominent: true)
            .disabled(importing)
            .accessibilityLabel("Choose an Oura Cloud export file or folder to import")

            if importing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Parsing archive locally…")
                        .font(Obs.prose(13))
                        .foregroundStyle(Obs.ink2)
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func reportCard(_ report: CloudImportReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Import complete", systemImage: "checkmark.circle")
                .font(Obs.prose(15, .semibold))
                .foregroundStyle(Obs.good)
            let rangeText = report.date_range.map { " (\($0.start) – \($0.end))" } ?? ""
            Text("Imported \(report.sleep_sessions.formatted()) sleep nights and \(report.activity_days.formatted()) activity days\(rangeText).")
                .font(Obs.prose(14))
                .foregroundStyle(Obs.ink)
                .fixedSize(horizontal: false, vertical: true)
            if report.profile_updated {
                Text("Prefilled your body profile from personalinfo.csv.")
                    .font(Obs.prose(13))
                    .foregroundStyle(Obs.ink2)
            }
            ForEach(report.warnings, id: \.self) { warning in
                Text(warning)
                    .font(Obs.prose(13))
                    .foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .obsCard()
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Obs.bad)
                .accessibilityHidden(true)
            Text(message)
                .font(Obs.prose(14))
                .foregroundStyle(Obs.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .obsCard()
    }

    private var howToCard: some View {
        DisclosureGroup(isExpanded: $showInstructions) {
            VStack(alignment: .leading, spacing: 10) {
                stepRow(1, "Sign in at membership.ouraring.com → Export data → Request your data.")
                stepRow(2, "When Oura emails your download link, save the .zip archive to Files or iCloud Drive.")
                stepRow(3, "Tap Choose Oura export above and pick the .zip (or an unzipped App Data folder, daily Trends .csv, or API v2 .json).")
                Text("Weekly/monthly averaged Trends exports are skipped automatically because they don't carry per-night values.")
                    .font(Obs.prose(12))
                    .foregroundStyle(Obs.muted)
                    .padding(.top, 2)
            }
            .padding(.top, 10)
        } label: {
            Text("How to export your data from Oura")
                .font(Obs.prose(15, .medium))
                .foregroundStyle(Obs.ink)
        }
        .obsCard()
    }

    private func stepRow(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n).")
                .font(Obs.mono(13, .semibold))
                .foregroundStyle(Obs.muted)
                .frame(width: 18, alignment: .trailing)
            Text(text)
                .font(Obs.prose(14))
                .foregroundStyle(Obs.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var clearSection: some View {
        Button(role: .destructive) {
            confirmClear = true
        } label: {
            ActionLabel(title: "Clear imported history", icon: "trash")
        }
        .glassButton()
        .disabled(importing)
    }

    private func reloadStatus() {
        Task.detached(priority: .userInitiated) {
            let loaded = CloudHistoryStore.loadStatus()
            await MainActor.run { status = loaded }
        }
    }

    private func handlePick(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let picked = urls.first else { return }
            importing = true
            errorMessage = nil
            lastReport = nil
            Task.detached(priority: .userInitiated) {
                do {
                    let report = try CloudHistoryStore.importFromPickedURL(picked)
                    let updated = report.status ?? CloudHistoryStore.loadStatus()
                    SummaryCache.clear()
                    await MainActor.run {
                        importing = false
                        lastReport = report
                        status = updated
                        onChanged()
                    }
                } catch {
                    await MainActor.run {
                        importing = false
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func performClear() {
        importing = true
        errorMessage = nil
        lastReport = nil
        Task.detached(priority: .userInitiated) {
            do {
                _ = try CloudHistoryStore.clear()
                let updated = CloudHistoryStore.loadStatus()
                SummaryCache.clear()
                await MainActor.run {
                    importing = false
                    status = updated
                    onChanged()
                }
            } catch {
                await MainActor.run {
                    importing = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
