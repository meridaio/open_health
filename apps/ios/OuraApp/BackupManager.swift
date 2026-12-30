import Foundation
import CryptoKit
import CommonCrypto
import Network
import Security
import UIKit
import zlib

// LAN-only backup & restore client talking to `oura-backup-server` on your FreeBSD
// home server. Never contacts any cloud endpoint: uses pinned self-signed TLS +
// bearer auth, safe `VACUUM INTO` SQLite snapshots, RFC 1952 gzip compression, and
// optional passphrase-encrypted `ring-auth-key` backup.

struct BackupServerConfig: Equatable {
    var serverURL: String
    var token: String
    var tlsPinSHA256: String
    var autoBackupOnWifi: Bool

    var isConfigured: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && token.trimmingCharacters(in: .whitespacesAndNewlines).count >= 32
    }

    /// Parse `ourabackup://v1?url=<encoded>&token=<hex>&pin=<sha256>` printed by
    /// `oura-backup-server init` or `oura-backup-server print-pairing`.
    static func parse(pairingURI raw: String, autoBackupOnWifi: Bool = true) -> BackupServerConfig? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A double-pasted URI would otherwise parse: its second copy supplies clean values
        // for every key, hiding the garbled join.
        guard trimmed.lowercased().components(separatedBy: "ourabackup://").count == 2,
              let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "ourabackup",
              let items = comps.queryItems else { return nil }
        let dict = Dictionary(
            items.compactMap { item -> (String, String)? in
                guard let v = item.value else { return nil }
                return (item.name.lowercased(), v)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        guard let rawURL = dict["url"]?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
              !rawURL.isEmpty,
              let parsedURL = URL(string: rawURL),
              let scheme = parsedURL.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = parsedURL.host, !host.isEmpty,
              let token = dict["token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              token.count >= 32,
              !token.contains(where: { $0.isWhitespace }) else { return nil }
        let pin = (dict["pin"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !pin.isEmpty && (pin.count != 64 || !pin.allSatisfy({ $0.isHexDigit })) {
            return nil
        }
        return BackupServerConfig(
            serverURL: rawURL,
            token: token,
            tlsPinSHA256: pin,
            autoBackupOnWifi: autoBackupOnWifi
        )
    }
}

struct RemoteSnapshot: Identifiable, Codable, Equatable {
    let id: String
    let filename: String
    let created_unix: Int64
    let compressed_bytes: UInt64
    let db_bytes: UInt64
    let sha256: String
    let db_sha256: String
    let event_count: Int64
    let workout_count: Int64
    let device_serial: String?
    let device_id: String?
    let app_version: String?

    var createdDate: Date { Date(timeIntervalSince1970: TimeInterval(created_unix)) }
}

private struct RemoteSnapshotList: Codable {
    let snapshots: [RemoteSnapshot]
}

struct EncryptedKeyBundle: Codable, Equatable {
    let version: Int
    let kdf: String
    let iterations: Int
    let salt_b64: String
    let nonce_b64: String
    let ciphertext_b64: String
}

struct RingKeyPayload: Codable, Equatable {
    let ring_auth_key: String
    let ring_serial: String?
}

// MARK: - RFC 1952 Gzip Codec (via system libz)

enum GzipCodec {
    enum CodecError: LocalizedError {
        case initFailed(Int32)
        case streamFailed(Int32)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .initFailed(let c): return "Gzip init failed (\(c))"
            case .streamFailed(let c): return "Gzip stream failed (\(c))"
            case .tooLarge: return "Backup exceeds safety decompression limit"
            }
        }
    }

    static func compress(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer {
            stream.deinitialize(count: 1)
            stream.deallocate()
        }
        let initStatus = deflateInit2_(
            stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,   // RFC 1952 gzip header/trailer
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw CodecError.initFailed(initStatus) }
        defer { deflateEnd(stream) }

        var out = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = input.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: base)
            stream.pointee.avail_in = uInt(input.count)

            var rc: Int32 = Z_OK
            while rc != Z_STREAM_END {
                rc = buffer.withUnsafeMutableBytes { outPtr in
                    stream.pointee.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
                    stream.pointee.avail_out = uInt(chunkSize)
                    return deflate(stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.pointee.avail_out)
                if produced > 0 {
                    out.append(buffer, count: produced)
                }
                if rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR {
                    return rc
                }
            }
            return Z_STREAM_END
        }
        guard status == Z_STREAM_END else { throw CodecError.streamFailed(status) }
        return out
    }

    static func decompress(_ input: Data, maxBytes: Int = 512 * 1024 * 1024) throws -> Data {
        guard !input.isEmpty else { return Data() }
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer {
            stream.deinitialize(count: 1)
            stream.deallocate()
        }
        let initStatus = inflateInit2_(
            stream,
            MAX_WBITS + 32,   // auto-detect gzip or zlib header
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw CodecError.initFailed(initStatus) }
        defer { inflateEnd(stream) }

        var out = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = input.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: base)
            stream.pointee.avail_in = uInt(input.count)

            var rc: Int32 = Z_OK
            while rc != Z_STREAM_END {
                rc = buffer.withUnsafeMutableBytes { outPtr in
                    stream.pointee.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
                    stream.pointee.avail_out = uInt(chunkSize)
                    return inflate(stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.pointee.avail_out)
                if produced > 0 {
                    if out.count + produced > maxBytes { return Z_MEM_ERROR }
                    out.append(buffer, count: produced)
                }
                if rc != Z_OK && rc != Z_STREAM_END {
                    return rc
                }
            }
            return Z_STREAM_END
        }
        if status == Z_MEM_ERROR { throw CodecError.tooLarge }
        guard status == Z_STREAM_END else { throw CodecError.streamFailed(status) }
        return out
    }
}

// MARK: - Passphrase Encryption for Ring Auth Key Bundle

enum KeyBundleCrypto {
    static let pbkdf2Iterations = 310_000

    enum CryptoError: LocalizedError {
        case weakPassphrase
        case keyDerivationFailed
        case invalidBundle
        case decryptFailed

        var errorDescription: String? {
            switch self {
            case .weakPassphrase: return "Use a passphrase of at least 8 characters."
            case .keyDerivationFailed: return "Key derivation failed."
            case .invalidBundle: return "Invalid encrypted key bundle format."
            case .decryptFailed: return "Wrong passphrase or corrupted key bundle."
            }
        }
    }

    static func encrypt(payload: RingKeyPayload, passphrase: String) throws -> EncryptedKeyBundle {
        guard passphrase.count >= 8 else { throw CryptoError.weakPassphrase }
        var salt = Data(count: 16)
        let rc = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw CryptoError.keyDerivationFailed }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: pbkdf2Iterations)
        let plaintext = try JSONEncoder().encode(payload)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        let nonceData = Data(sealed.nonce)
        var ctAndTag = Data()
        ctAndTag.append(sealed.ciphertext)
        ctAndTag.append(sealed.tag)

        return EncryptedKeyBundle(
            version: 1,
            kdf: "pbkdf2-hmac-sha256",
            iterations: pbkdf2Iterations,
            salt_b64: salt.base64EncodedString(),
            nonce_b64: nonceData.base64EncodedString(),
            ciphertext_b64: ctAndTag.base64EncodedString()
        )
    }

    static func decrypt(bundle: EncryptedKeyBundle, passphrase: String) throws -> RingKeyPayload {
        guard bundle.version == 1,
              bundle.kdf == "pbkdf2-hmac-sha256",
              bundle.iterations >= 100_000,
              let salt = Data(base64Encoded: bundle.salt_b64),
              let nonceData = Data(base64Encoded: bundle.nonce_b64),
              let combined = Data(base64Encoded: bundle.ciphertext_b64),
              combined.count > 16 else {
            throw CryptoError.invalidBundle
        }
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: bundle.iterations)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let ciphertext = combined.dropLast(16)
        let tag = combined.suffix(16)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plaintext = try AES.GCM.open(box, using: key)
            return try JSONDecoder().decode(RingKeyPayload.self, from: plaintext)
        } catch {
            throw CryptoError.decryptFailed
        }
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let passData = Data(passphrase.utf8)
        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { outPtr in
            salt.withUnsafeBytes { saltPtr in
                passData.withUnsafeBytes { passPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.bindMemory(to: Int8.self).baseAddress,
                        passData.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outPtr.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw CryptoError.keyDerivationFailed }
        return SymmetricKey(data: derived)
    }
}

// MARK: - Pinned TLS URLSession Delegate

private final class PinnedTLSDelegate: NSObject, URLSessionDelegate {
    let expectedPinHex: String

    init(expectedPinHex: String) {
        self.expectedPinHex = expectedPinHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // If no custom pin is configured, fall back to standard OS trust evaluation.
        guard !expectedPinHex.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let der = SecCertificateCopyData(leaf) as Data
        let actualHex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if actualHex == expectedPinHex {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            dlog("backup", "TLS pin mismatch: expected=\(expectedPinHex.prefix(12))… actual=\(actualHex.prefix(12))…")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// MARK: - Keychain + Persistence Helpers

private enum BackupConfigStore {
    private static let tokenAccount = "backup-server-token"
    private static let urlKey = "backup.server.url"
    private static let pinKey = "backup.server.pin"
    private static let autoKey = "backup.server.auto-wifi"
    private static let lastAtKey = "backup.last.at"
    private static let lastRingHashKey = "backup.last.db-sha256"
    private static let lastWorkoutsHashKey = "backup.last.workouts-sha256"

    static func load() -> BackupServerConfig {
        let d = UserDefaults.standard
        let auto = d.object(forKey: autoKey) as? Bool ?? true
        return BackupServerConfig(
            serverURL: d.string(forKey: urlKey) ?? "",
            token: loadSecret(account: tokenAccount) ?? "",
            tlsPinSHA256: d.string(forKey: pinKey) ?? "",
            autoBackupOnWifi: auto
        )
    }

    static func save(_ config: BackupServerConfig) {
        let d = UserDefaults.standard
        d.set(config.serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), forKey: urlKey)
        d.set(config.tlsPinSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), forKey: pinKey)
        d.set(config.autoBackupOnWifi, forKey: autoKey)
        saveSecret(account: tokenAccount, value: config.token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func loadLastBackupAt() -> Date? {
        let ts = UserDefaults.standard.double(forKey: lastAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static func loadLastRingDBHash() -> String? {
        UserDefaults.standard.string(forKey: lastRingHashKey)
    }

    static func loadLastWorkoutsDBHash() -> String? {
        UserDefaults.standard.string(forKey: lastWorkoutsHashKey)
    }

    static func recordRingBackup(dbHash: String, at date: Date = Date()) {
        UserDefaults.standard.set(date.timeIntervalSince1970, forKey: lastAtKey)
        UserDefaults.standard.set(dbHash, forKey: lastRingHashKey)
    }

    static func recordWorkoutsBackup(dbHash: String, at date: Date = Date()) {
        UserDefaults.standard.set(date.timeIntervalSince1970, forKey: lastAtKey)
        UserDefaults.standard.set(dbHash, forKey: lastWorkoutsHashKey)
    }

    private static func saveSecret(account: String, value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func loadSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - BackupManager

final class BackupManager: ObservableObject {
    static let shared = BackupManager()

    @Published var config: BackupServerConfig
    @Published private(set) var isOnWifi: Bool = false
    @Published private(set) var busy: Bool = false
    @Published private(set) var statusMessage: String = ""
    @Published private(set) var lastError: String?
    @Published private(set) var lastBackupAt: Date?
    @Published private(set) var snapshots: [RemoteSnapshot] = []
    @Published private(set) var workoutSnapshots: [RemoteSnapshot] = []

    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let monitorQueue = DispatchQueue(label: "openoura.backup.wifi")

    enum BackupError: LocalizedError {
        case notConfigured
        case badURL
        case syncInProgress
        case serverError(Int, String)
        case hashMismatch
        case corruptDatabase(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "Configure your FreeBSD backup server first."
            case .badURL: return "Invalid server URL."
            case .syncInProgress: return "Wait for the ring sync to finish before restoring."
            case .serverError(let code, let body): return "Server returned HTTP \(code): \(body)"
            case .hashMismatch: return "Downloaded backup failed SHA-256 verification."
            case .corruptDatabase(let msg): return "Backup failed SQLite integrity check: \(msg)"
            }
        }
    }

    private init() {
        self.config = BackupConfigStore.load()
        self.lastBackupAt = BackupConfigStore.loadLastBackupAt()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async { self?.isOnWifi = wifi }
        }
        monitor.start(queue: monitorQueue)
    }

    func updateConfig(_ newConfig: BackupServerConfig) {
        config = newConfig
        BackupConfigStore.save(newConfig)
    }

    private func makeSession(timeout: TimeInterval = 60) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 120)
        cfg.allowsExpensiveNetworkAccess = false
        return URLSession(
            configuration: cfg,
            delegate: PinnedTLSDelegate(expectedPinHex: config.tlsPinSHA256),
            delegateQueue: nil
        )
    }

    private func endpoint(_ path: String) throws -> URL {
        let base = config.serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + path) else { throw BackupError.badURL }
        return url
    }

    private func authedRequest(_ path: String, method: String = "GET") throws -> URLRequest {
        guard config.isConfigured else { throw BackupError.notConfigured }
        var req = URLRequest(url: try endpoint(path))
        req.httpMethod = method
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    /// Quick LAN reachability check (`GET /v1/health`).
    func probeHealth() async -> Result<String, Error> {
        do {
            let url = try endpoint("/v1/health")
            let session = makeSession(timeout: 3.0)
            defer { session.finishTasksAndInvalidate() }
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse else {
                return .failure(BackupError.badURL)
            }
            guard http.statusCode == 200 else {
                let text = String(data: data, encoding: .utf8) ?? ""
                return .failure(BackupError.serverError(http.statusCode, text))
            }
            return .success("Connected to home server")
        } catch {
            return .failure(error)
        }
    }

    /// Fire-and-forget automatic backup triggered after ring sync or workout save
    /// whenever the phone is on home Wi-Fi and the FreeBSD server responds.
    func triggerAutoBackupIfHome(reason: String) {
        guard config.isConfigured, config.autoBackupOnWifi, isOnWifi, !busy else { return }
        Task {
            if case .success = await probeHealth() {
                dlog("backup", "auto-backup triggered (\(reason))")
                _ = await backupNow(force: false)
            }
        }
    }

    private func uploadPreparedSnapshot(
        gz: Data,
        gzSha: String,
        dbSha: String,
        path: String
    ) async throws -> RemoteSnapshot {
        var req = try authedRequest(path, method: "POST")
        req.setValue("application/gzip", forHTTPHeaderField: "Content-Type")
        req.setValue(gzSha, forHTTPHeaderField: "X-Backup-SHA256")
        req.setValue(dbSha, forHTTPHeaderField: "X-Backup-DB-SHA256")
        req.setValue(UIDevice.current.identifierForVendor?.uuidString ?? "iphone", forHTTPHeaderField: "X-Device-ID")
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        req.setValue(shortVer, forHTTPHeaderField: "X-App-Version")
        req.setValue("1", forHTTPHeaderField: "X-Schema-Version")
        req.httpBody = gz

        let session = makeSession(timeout: 120)
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackupError.badURL }
        guard http.statusCode == 201 || http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BackupError.serverError(http.statusCode, msg)
        }
        return try JSONDecoder().decode(RemoteSnapshot.self, from: data)
    }

    /// Create atomic `VACUUM INTO` snapshots of `oura.db` and `workouts.db`, gzip them,
    /// and upload whichever changed to your FreeBSD server.
    @MainActor
    @discardableResult
    func backupNow(force: Bool = true) async -> Bool {
        guard config.isConfigured else {
            lastError = BackupError.notConfigured.localizedDescription
            return false
        }
        guard !busy else { return false }
        busy = true
        lastError = nil
        statusMessage = "Snapshotting databases…"
        defer { busy = false }

        do {
            let ringPath = DB.url.path
            let workoutsPath = WorkoutStore.shared.databaseURL.path
            let hasRing = FileManager.default.fileExists(atPath: ringPath)
            let hasWorkouts = FileManager.default.fileExists(atPath: workoutsPath)

            guard hasRing || hasWorkouts else {
                statusMessage = "Nothing to back up yet."
                return false
            }

            var uploadedParts: [String] = []
            var anyUploaded = false

            if hasRing {
                let prepared: (gz: Data, gzSha: String, dbSha: String) = try await Task.detached(priority: .userInitiated) {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("oura-upload-\(UUID().uuidString).db")
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    _ = try backupDatabase(dbPath: ringPath, destPath: tmp.path)
                    let raw = try Data(contentsOf: tmp)
                    let dbSha = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                    let gz = try GzipCodec.compress(raw)
                    let gzSha = SHA256.hash(data: gz).map { String(format: "%02x", $0) }.joined()
                    return (gz, gzSha, dbSha)
                }.value

                if force || BackupConfigStore.loadLastRingDBHash() != prepared.dbSha {
                    statusMessage = "Uploading ring DB (\(ByteCountFormatter.string(fromByteCount: Int64(prepared.gz.count), countStyle: .file)))…"
                    let meta = try await uploadPreparedSnapshot(
                        gz: prepared.gz, gzSha: prepared.gzSha, dbSha: prepared.dbSha, path: "/v1/backups"
                    )
                    BackupConfigStore.recordRingBackup(dbHash: prepared.dbSha)
                    lastBackupAt = Date()
                    anyUploaded = true
                    uploadedParts.append("\(meta.event_count) events")
                    dlog("backup", "uploaded ring snapshot \(meta.id) (\(meta.compressed_bytes) B)")
                }
            }

            if hasWorkouts {
                let prepared: (gz: Data, gzSha: String, dbSha: String) = try await Task.detached(priority: .userInitiated) {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("workouts-upload-\(UUID().uuidString).db")
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    try WorkoutStore.shared.backup(to: tmp.path)
                    let raw = try Data(contentsOf: tmp)
                    let dbSha = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                    let gz = try GzipCodec.compress(raw)
                    let gzSha = SHA256.hash(data: gz).map { String(format: "%02x", $0) }.joined()
                    return (gz, gzSha, dbSha)
                }.value

                if force || BackupConfigStore.loadLastWorkoutsDBHash() != prepared.dbSha {
                    statusMessage = "Uploading workouts DB (\(ByteCountFormatter.string(fromByteCount: Int64(prepared.gz.count), countStyle: .file)))…"
                    let meta = try await uploadPreparedSnapshot(
                        gz: prepared.gz, gzSha: prepared.gzSha, dbSha: prepared.dbSha, path: "/v1/workouts/backups"
                    )
                    BackupConfigStore.recordWorkoutsBackup(dbHash: prepared.dbSha)
                    lastBackupAt = Date()
                    anyUploaded = true
                    uploadedParts.append("\(meta.workout_count) workouts")
                    dlog("backup", "uploaded workouts snapshot \(meta.id) (\(meta.compressed_bytes) B)")
                }
            }

            statusMessage = anyUploaded
                ? "Backed up (\(uploadedParts.joined(separator: " · ")))"
                : "Server already has the latest data."
            return true
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            dlog("backup", "backup failed: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    func refreshSnapshots() async {
        guard config.isConfigured else { return }
        do {
            let session = makeSession(timeout: 15)
            defer { session.finishTasksAndInvalidate() }

            let ringReq = try authedRequest("/v1/backups")
            let (ringData, ringResp) = try await session.data(for: ringReq)
            guard let http = ringResp as? HTTPURLResponse else { throw BackupError.badURL }
            guard http.statusCode == 200 else {
                let msg = String(data: ringData, encoding: .utf8) ?? ""
                throw BackupError.serverError(http.statusCode, msg)
            }
            snapshots = try JSONDecoder().decode(RemoteSnapshotList.self, from: ringData).snapshots

            // Older servers without /v1/workouts/backups simply leave workoutSnapshots empty.
            if let wReq = try? authedRequest("/v1/workouts/backups"),
               let (wData, wResp) = try? await session.data(for: wReq),
               let wHttp = wResp as? HTTPURLResponse, wHttp.statusCode == 200,
               let wList = try? JSONDecoder().decode(RemoteSnapshotList.self, from: wData) {
                workoutSnapshots = wList.snapshots
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func downloadAndVerify(endpointPath: String) async throws -> (stagingURL: URL, dbSha: String) {
        let req = try authedRequest(endpointPath)
        let session = makeSession(timeout: 120)
        defer { session.finishTasksAndInvalidate() }
        let (gzData, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackupError.badURL }
        guard http.statusCode == 200 else {
            let msg = String(data: gzData, encoding: .utf8) ?? ""
            throw BackupError.serverError(http.statusCode, msg)
        }

        let expectedGzSha = http.value(forHTTPHeaderField: "X-Backup-SHA256")?.lowercased()
        let expectedDbSha = http.value(forHTTPHeaderField: "X-Backup-DB-SHA256")?.lowercased()

        return try await Task.detached(priority: .userInitiated) {
            let actualGzSha = SHA256.hash(data: gzData).map { String(format: "%02x", $0) }.joined()
            if let expectedGzSha, !expectedGzSha.isEmpty, actualGzSha != expectedGzSha {
                throw BackupError.hashMismatch
            }
            let rawDB = try GzipCodec.decompress(gzData)
            let actualDbSha = SHA256.hash(data: rawDB).map { String(format: "%02x", $0) }.joined()
            if let expectedDbSha, !expectedDbSha.isEmpty, actualDbSha != expectedDbSha {
                throw BackupError.hashMismatch
            }

            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("oura-restore-\(UUID().uuidString).db")
            try rawDB.write(to: staging, options: .atomic)
            return (staging, actualDbSha)
        }.value
    }

    /// Download, verify SHA-256 + SQLite integrity, acquire `WorkGate`, and atomically
    /// swap `oura.db` without ever deleting the live database first. Refuses to run while
    /// a ring sync is active.
    @MainActor
    func restoreSnapshot(id: String, ring: RingSync) async throws -> String {
        guard config.isConfigured else { throw BackupError.notConfigured }
        guard !ring.busy else { throw BackupError.syncInProgress }
        guard !busy else { throw BackupError.serverError(409, "Backup operation already running") }
        busy = true
        lastError = nil
        statusMessage = "Downloading ring backup…"
        defer { busy = false }

        do {
            let (staging, actualDbSha) = try await downloadAndVerify(endpointPath: "/v1/backups/\(id)")
            defer { try? FileManager.default.removeItem(at: staging) }

            statusMessage = "Verifying integrity…"
            let verdict = try await Task.detached(priority: .userInitiated) {
                try databaseIntegrity(dbPath: staging.path)
            }.value
            guard verdict.lowercased().contains("ok") else {
                throw BackupError.corruptDatabase(verdict)
            }

            statusMessage = "Waiting for database lock…"
            await WorkGate.shared.acquire()
            defer { Task { await WorkGate.shared.release() } }

            // Re-check after acquiring WorkGate in case a sync started while downloading.
            guard !ring.busy else { throw BackupError.syncInProgress }
            WorkCoordinator.shared.invalidateAnalysis()

            statusMessage = "Replacing ring database…"
            try await Task.detached(priority: .userInitiated) {
                try AtomicSQLiteFile.replace(liveURL: DB.url, withVerifiedStaging: staging)
                BackupConfigStore.recordRingBackup(dbHash: actualDbSha)
            }.value

            statusMessage = "Restored ring database from home server."
            dlog("backup", "atomically restored ring snapshot \(id)")
            return "Restored ring backup \(id) successfully."
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            throw error
        }
    }

    /// Download, verify SHA-256 + `PRAGMA quick_check`, and atomically replace `workouts.db`.
    @MainActor
    func restoreWorkoutsSnapshot(id: String) async throws -> String {
        guard config.isConfigured else { throw BackupError.notConfigured }
        guard !busy else { throw BackupError.serverError(409, "Backup operation already running") }
        busy = true
        lastError = nil
        statusMessage = "Downloading workouts backup…"
        defer { busy = false }

        do {
            let (staging, actualDbSha) = try await downloadAndVerify(endpointPath: "/v1/workouts/backups/\(id)")
            defer { try? FileManager.default.removeItem(at: staging) }

            statusMessage = "Verifying workouts integrity…"
            try await Task.detached(priority: .userInitiated) {
                let verdict = try WorkoutStore.integrityCheck(path: staging.path)
                guard verdict.lowercased().contains("ok") else {
                    throw BackupError.corruptDatabase(verdict)
                }
                try WorkoutStore.shared.replaceDatabase(withVerifiedStaging: staging)
                BackupConfigStore.recordWorkoutsBackup(dbHash: actualDbSha)
            }.value

            statusMessage = "Restored workouts from home server."
            dlog("backup", "atomically restored workouts snapshot \(id)")
            return "Restored workouts backup \(id) successfully."
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            throw error
        }
    }

    @MainActor
    func uploadEncryptedKeyBundle(passphrase: String) async throws {
        guard let keyHex = Keychain.loadKey(), keyHex.count == 32 else {
            throw BackupError.serverError(400, "No paired ring key found in Keychain.")
        }
        let serial = UserDefaults.standard.string(forKey: "ring.serial")
        let bundle = try KeyBundleCrypto.encrypt(
            payload: RingKeyPayload(ring_auth_key: keyHex, ring_serial: serial),
            passphrase: passphrase
        )
        let body = try JSONEncoder().encode(bundle)
        var req = try authedRequest("/v1/key-bundle", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let session = makeSession(timeout: 30)
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackupError.badURL }
        guard http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BackupError.serverError(http.statusCode, msg)
        }
        statusMessage = "Encrypted ring key backed up."
    }

    @MainActor
    func restoreEncryptedKeyBundle(passphrase: String) async throws -> RingKeyPayload {
        let req = try authedRequest("/v1/key-bundle")
        let session = makeSession(timeout: 30)
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackupError.badURL }
        guard http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BackupError.serverError(http.statusCode, msg)
        }
        let bundle = try JSONDecoder().decode(EncryptedKeyBundle.self, from: data)
        let payload = try KeyBundleCrypto.decrypt(bundle: bundle, passphrase: passphrase)
        Keychain.saveKey(payload.ring_auth_key)
        if let serial = payload.ring_serial, !serial.isEmpty {
            UserDefaults.standard.set(serial, forKey: "ring.serial")
        }
        statusMessage = "Ring pairing key restored to Keychain."
        return payload
    }
}
