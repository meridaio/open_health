import Foundation

enum DayAnalysisKind: String, CaseIterable {
    case sleep = "Sleep", activity = "Activity"
}

/// Last successfully rendered summary. It is display-only: the SQLite store remains
/// the source of truth and a fresh summary always replaces this after launch. Keeping
/// it out of UserDefaults avoids loading a potentially large signal payload there.
enum SummaryCache {
    private static let queue = DispatchQueue(label: "io.merida.openoura.summary-cache", qos: .utility)
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("summary-cache.json")
    }

    private struct CachedSummary: Codable {
        var summary: Summary
    }
    static func load() -> Summary? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let cached = try? JSONDecoder().decode(CachedSummary.self, from: data), cached.summary.error == nil {
            return cached.summary
        }
        guard let legacy = try? JSONDecoder().decode(Summary.self, from: data), legacy.error == nil else { return nil }
        return legacy
    }

    static func save(_ summary: Summary) {
        guard summary.error == nil else { return }
        queue.async {
            guard let data = try? JSONEncoder().encode(CachedSummary(summary: summary)) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func clear() {
        queue.sync { try? FileManager.default.removeItem(at: url) }
    }
}

enum Core {
    /// The full summary, straight from the shared-core JSON. Call off the main thread.
    static func base() -> Summary {
        let path = DB.readPath()   // synced DB if present, else the bundled seed
        // the phone's actual UTC offset, so night labels / sleep windows / digest
        // timing match the wearer's local clock — not a hardcoded constant. The whole
        // stack (web --tz-offset, this FFI) takes whole
        // hours, so round to the nearest hour (best representable value for the rare
        // sub-hour zones like IST +5:30).
        let secs = TimeZone.current.secondsFromGMT()
        let tzOffset = Int64((Double(secs) / 3600).rounded())
        let writable = DB.url.path
        let json = path == writable
            ? summaryJson(dbPath: path, tzOffset: tzOffset)
            : summaryWithTagsJson(dbPath: path, tzOffset: tzOffset, tagsDbPath: writable)
        guard let data = json.data(using: .utf8) else { return Summary(error: "decode failed") }
        do { return try JSONDecoder().decode(Summary.self, from: data) }
        catch {
            dlog("core", "summary decode failed: \(error) json=\(json.prefix(300))")
            return Summary(error: "decode failed")
        }
    }
}

