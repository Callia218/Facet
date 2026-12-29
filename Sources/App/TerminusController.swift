// SPDX-License-Identifier: GPL-3.0-only
import Combine
import CryptoKit
import Darwin
import Foundation
import UIKit

/// Owns the vendored Terminus kernel read/write session.
///
/// All Terminus calls run on a private serial queue. The target is checked
/// against an exact machine/build profile before anything is initialized.
final class TerminusController: ObservableObject {
    /// The kernel session survives navigation so reopening the console cannot
    /// initialize a second session against the same global Terminus context.
    static let shared = TerminusController()

    enum Phase: Equatable {
        case idle
        case unsupported
        case initializing
        case ready
        case probing
        case shuttingDown
        case failed(String)
    }

    @Published private(set) var phase: Phase
    @Published private(set) var lines: [String] = []
    @Published private(set) var info: KRWInfo?
    @Published private(set) var lastError = ""
    /// The full log from the preceding launch. A panic kills the process before
    /// the app can show its in-memory console, so this is the only record of
    /// the last operations leading to the crash.
    @Published private(set) var previousSessionLog = ""

    let machine: String
    let build: String
    @Published private(set) var carrierName: String?

    private let queue = DispatchQueue(label: "com.huami.facet.terminus",
                                      qos: .userInitiated)
    private var busy = false
    private let logURL: URL = {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        return documents.appendingPathComponent("Terminus.log")
    }()
    private var logHandle: FileHandle?

    private static let logTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static let krwOK: Int32 = 0

    init() {
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        self.machine = machine.isEmpty ? "unknown" : machine
        self.build = build.isEmpty ? "unknown" : build

        // Never download a kernelcache or initialize ANE here: init runs on
        // the main thread and can exceed the 10-second scene-update watchdog.
        // All Terminus work happens on the private background queue below.
        self.carrierName = nil
        self.phase = .idle

        let previousURL = logURL.deletingLastPathComponent().appendingPathComponent("Terminus-previous.log")
        if let old = try? String(contentsOf: self.logURL, encoding: .utf8), !old.isEmpty {
            previousSessionLog = old
            try? old.write(to: previousURL, atomically: true, encoding: .utf8)
        } else if let old = try? String(contentsOf: previousURL, encoding: .utf8) {
            previousSessionLog = old
        }
        let header = "=== Terminus session \(ISO8601DateFormatter().string(from: Date())) target \(self.machine)/\(self.build) ===\n"
        try? header.write(to: self.logURL, atomically: true, encoding: .utf8)
        self.logHandle = try? FileHandle(forWritingTo: self.logURL)
        self.logHandle?.seekToEndOfFile()
    }

    var isSupported: Bool { carrierName != nil }

    var targetLine: String {
        "\(machine) / \(build)"
    }

    var statusText: String {
        switch phase {
        case .idle:
            return L("Ready to initialize")
        case .unsupported:
            return lastError.isEmpty ? L("Dynamic profile not resolved yet") : lastError
        case .initializing:
            return L("Resolving KASLR and preparing KRW…")
        case .ready:
            return L("Kernel read/write is ready")
        case .probing:
            return L("Running read/write probe…")
        case .shuttingDown:
            return L("Closing kernel session…")
        case .failed(let message):
            return message
        }
    }

    var canInitialize: Bool {
        guard !busy else { return false }
        switch phase {
        case .idle, .failed:
            return true
        default:
            return false
        }
    }

    var canProbe: Bool {
        !busy && phase == .ready
    }

    var canShutdown: Bool {
        guard !busy else { return false }
        switch phase {
        case .ready, .failed:
            return true
        default:
            return false
        }
    }

    var kernelBase: UInt64? { info?.kernelBase }
    var kernelSlide: UInt64? { info?.kernelSlide }

    func initialize() {
        guard canInitialize else { return }
        busy = true
        lastError = ""
        info = nil
        phase = .initializing
        setIdleTimerDisabled(true)
        append("Terminus: target \(targetLine)")
        append("Terminus: initializing (exact kernelcache layout + KASLR + carrier)")

        queue.async { [weak self] in
            guard let self else { return }
            let logger: (String) -> Void = { line in
                DispatchQueue.main.async {
                    self.append("Terminus: \(line)")
                }
            }

            // lara-f2 publishes signed profiles for unpublished preinstalled
            // builds that AppleDB has no kernelcache for. The profile only
            // selects a same-kernel public alias and supplies the expected
            // Terminus layout; Terminus still derives the layout from the
            // downloaded alias kernelcache and must match it exactly.
            let fallback = LaraProfileFallbackResolver.resolve(
                machine: self.machine, build: self.build, log: logger)
            krw_set_lara_kernelcache_fallback(
                fallback?.aliasBuild, fallback?.expectedLayout,
                fallback?.expectedKernelUUID, fallback?.kernelSHA256)

            var status = krw_init(logger)
            // The verified policy belongs to this call, not to subsequent sessions.
            krw_set_lara_kernelcache_fallback(nil, nil, nil, nil)
            var probeFailure = ""
            // Prove a reversible kernel read, write and restore before the UI
            // says ready or file access can write. This is part of the explicit
            // Initialize action, never page opening.
            if status == Self.krwOK && krw_is_ready() {
                DispatchQueue.main.async {
                    self.append("Terminus: verifying kernel read/write/restore")
                }
                let probeStatus = FacetKRWRunProbe()
                if probeStatus != Self.krwOK {
                    status = probeStatus
                    let detail = FacetKRWFileLastError()
                    probeFailure = detail.isEmpty
                        ? "read/write/restore probe failed (status \(probeStatus))"
                        : detail
                }
            }

            if status == Self.krwOK && krw_is_ready() {
                let current = krw_info()
                let carrier = krw_uses_socket_carrier() ? "socket" : "ANE-direct"
                DispatchQueue.main.async {
                    self.busy = false
                    self.info = current
                    self.carrierName = carrier
                    self.lastError = ""
                    self.phase = .ready
                    self.setIdleTimerDisabled(false)
                    self.append(String(format:
                        "Terminus: ready base=0x%016llx slide=0x%016llx carrier=%@",
                        current.kernelBase, current.kernelSlide,
                        carrier))
                }
            } else {
                let error = !probeFailure.isEmpty ? probeFailure : krw_last_error()
                let description = error.isEmpty ? "status \(status)" : error
                DispatchQueue.main.async {
                    self.busy = false
                    self.carrierName = nil
                    self.lastError = description
                    self.phase = .failed(description)
                    self.setIdleTimerDisabled(false)
                    self.append("Terminus: initialize FAILED — \(description)")
                }
            }
        }
    }

    func runProbe() {
        guard canProbe else { return }
        busy = true
        phase = .probing
        setIdleTimerDisabled(true)
        append("Terminus: read/write probe started")
        queue.async { [weak self] in
            guard let self else { return }
            let status = FacetKRWRunProbe()
            let current = krw_info()
            let ready = krw_is_ready()
            if status == Self.krwOK {
                DispatchQueue.main.async {
                    self.busy = false
                    self.info = current
                    self.lastError = ""
                    self.phase = .ready
                    self.setIdleTimerDisabled(false)
                    self.append("Terminus: read/write probe PASS")
                }
            } else {
                let probeError = FacetKRWFileLastError()
                let krwError = krw_last_error()
                let error = !probeError.isEmpty ? probeError : krwError
                let description = error.isEmpty ? "status \(status)" : error
                DispatchQueue.main.async {
                    self.busy = false
                    self.lastError = description
                    self.phase = ready ? .ready : .failed(description)
                    self.setIdleTimerDisabled(false)
                    self.append("Terminus: read/write probe FAILED — \(description)")
                }
            }
        }
    }

    func shutdown() {
        guard canShutdown else { return }
        busy = true
        phase = .shuttingDown
        setIdleTimerDisabled(true)
        append("Terminus: closing kernel session")
        queue.async { [weak self] in
            guard let self else { return }
            let status = krw_deinit()
            let error = krw_last_error()
            DispatchQueue.main.async {
                self.busy = false
                self.info = nil
                self.carrierName = nil
                self.setIdleTimerDisabled(false)
                if status == Self.krwOK {
                    self.lastError = ""
                    self.phase = .idle
                    self.append("Terminus: session closed")
                } else {
                    let description = error.isEmpty ? "status \(status)" : error
                    self.lastError = description
                    self.phase = .failed(description)
                    self.append("Terminus: close FAILED — \(description)")
                }
            }
        }
    }

    /// Queues behind initialization/probe work and always tears down the
    /// global context. Unlike the manual Shutdown button, background cleanup
    /// must not be skipped merely because an initialization is still busy.
    func shutdownForBackground(completion: @escaping () -> Void) {
        append("Terminus: closing kernel session for background")
        queue.async { [weak self] in
            guard let self else { return }
            let status = krw_deinit()
            let error = krw_last_error()
            DispatchQueue.main.async {
                self.busy = false
                self.info = nil
                self.carrierName = nil
                self.phase = .idle
                self.lastError = status == Self.krwOK ? "" : error
                self.setIdleTimerDisabled(false)
                self.append("Terminus: background close completed status=\(status)")
                completion()
            }
        }
    }

    /// Imports a kernelcache the user selected from Files into the exact cache
    /// path Terminus checks before falling back to the HTTP-range download.
    /// This is the escape hatch for devices or networks where the range
    /// download of the exact-build kernelcache cannot complete.
    func importKernelcache(from source: URL) -> (ok: Bool, message: String) {
        func sysctlString(_ name: String) -> String {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return "" }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
            return String(cString: buffer)
        }
        let machine = sysctlString("hw.machine")
        let build = sysctlString("kern.osversion")
        guard !machine.isEmpty, !build.isEmpty else {
            return (false, L("Could not read this device's model and build."))
        }
        guard let data = try? Data(contentsOf: source), data.count >= (1 << 20) else {
            return (false, L("The selected file is too small to be a kernelcache."))
        }
        // Soft format sanity check: an IPSW/OTA kernelcache is IM4P-wrapped.
        let head = data.prefix(64)
        if head.range(of: Data("IM4P".utf8)) == nil {
            append("KASLR manual import warning: no IM4P marker; importing anyway")
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("Kernelcaches", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("kernelcache.\(machine)-\(build).im4p")
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            return (false, error.localizedDescription)
        }
        append("KASLR manual kernelcache imported: \(dest.lastPathComponent) (\(data.count) bytes)")
        return (true, String(format: L("Imported kernelcache for %@ / %@. Initialize kernel read/write to use it."), machine, build))
    }

    private func append(_ line: String) {
        lines.append(line)
        let stamped = "[\(Self.logTime.string(from: Date()))] \(line)\n"
        NSLog("[Terminus] %@", line)
        if let handle = logHandle,
           let data = stamped.data(using: .utf8) {
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
            } catch {
                // File logging is diagnostic only; the console still has the line.
            }
        }
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        let apply = { UIApplication.shared.isIdleTimerDisabled = disabled }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else {
            return ""
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        return String(cString: buffer)
    }
}

// MARK: - lara-f2 signed-profile alias fallback

/// The same-kernel public build selected from lara-f2's signed profile data.
/// Terminus downloads that build's kernelcache and must derive
/// `expectedLayout` from it; no kernel address is taken from the profile.
private struct LaraProfileFallback {
    let aliasBuild: String
    let expectedLayout: [String: NSNumber]
    let expectedKernelUUID: String
    let kernelSHA256: String
}

private enum LaraProfileError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int, String)
    case invalidEnvelope(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "invalid profile URL: \(url)"
        case .httpStatus(let code, let url):
            return "HTTP \(code) for \(url)"
        case .invalidEnvelope(let reason):
            return "invalid signed profile: \(reason)"
        case .unsupported(let reason):
            return reason
        }
    }
}

/// Resolves an unpublished build through lara-f2's signed profile service.
/// The envelope signature and canonical-JSON SHA-256 are verified before any
/// value is used. Alias candidates come from the service index, but each
/// candidate's own signed profile must prove the same machine, kernel SHA-256
/// and Terminus layout; the index itself is only a discovery hint.
private final class LaraProfileFallbackResolver {
    // Preserve the signed responses verbatim, including the original JSON numbers.
    private struct CachedProfiles: Codable {
        let schema: Int
        let aliasBuild: String
        let target: Data
        let alias: Data
    }

    private static let bases = [
        "https://lara-f2-profiles.pages.dev/v1",
        "https://lara-f2.pages.dev/v1",
    ]
    private static let publicKey = Data([
        0x1b, 0x8f, 0x2c, 0xc3, 0xa0, 0xcb, 0x59, 0x26,
        0x6f, 0xd9, 0x0c, 0x27, 0x9c, 0x05, 0x4e, 0x6a,
        0x23, 0x6b, 0x19, 0xf8, 0xab, 0x40, 0xc3, 0x6c,
        0x2e, 0x5f, 0xd1, 0x32, 0x1c, 0xd4, 0x76, 0xf5,
    ])
    private static let terminusRef = "ab98ffe"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func resolve(machine: String, build: String,
                        log: @escaping (String) -> Void) -> LaraProfileFallback? {
        if let file = kernelcacheURL(machine: machine, build: build),
           FileManager.default.fileExists(atPath: file.path) {
            let marker = file.appendingPathExtension("lara-alias.plist")
            guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
            return loadCache(machine: machine, build: build, log: log)
        }
        do {
            let fallback = try resolveOnline(machine: machine, build: build, log: log)
            if fallback == nil {
                clearCache(machine: machine, build: build)
            }
            return fallback
        } catch {
            log("lara-f2 profile fallback unavailable: \(error.localizedDescription)")
            guard let networkError = error as? URLError,
                  [.notConnectedToInternet, .networkConnectionLost, .timedOut]
                    .contains(networkError.code) else { return nil }
            if let cached = loadCache(machine: machine, build: build, log: log) {
                log("lara-f2 using cached verified alias: \(machine)/\(cached.aliasBuild)")
                return cached
            }
            return nil
        }
    }

    private static func resolveOnline(
        machine: String, build: String,
        log: @escaping (String) -> Void) throws -> LaraProfileFallback? {
        let (targetProfile, targetBytes) = try fetchVerifiedProfile(
            machine: machine, build: build, log: log)
        guard let targetUUID = targetProfile["kernel_uuid"] as? String else {
            throw LaraProfileError.invalidEnvelope("missing kernel_uuid")
        }
        let deviceUUID = sysctlString("kern.uuid")
        if !deviceUUID.isEmpty && !targetUUID.isEmpty &&
            deviceUUID.caseInsensitiveCompare(targetUUID) != .orderedSame {
            throw LaraProfileError.unsupported(
                "signed profile kernel UUID does not match this device")
        }
        guard let targetLayout = supportedLayout(targetProfile) else {
            log("lara-f2 profile has no supported Terminus layout for this build")
            return nil
        }
        guard targetUUID.isEmpty else {
            log("lara-f2 profile has a concrete kernel UUID; no alias needed")
            return nil
        }

        guard let kernelSHA = checkedDigest(targetProfile) else {
            throw LaraProfileError.invalidEnvelope("invalid kernel_sha256")
        }
        log("lara-f2 signed profile verified for \(machine)/\(build) "
            + "(kernel UUID wildcard; alias policy)")
        let builds = try fetchIndexBuilds()
        let candidates = builds.filter { entry in
            guard let entryMachine = entry["machine"] as? String,
                  let entryBuild = entry["build"] as? String,
                  let entrySHA = entry["kernel_sha256"] as? String,
                  (entry["available"] as? Bool) != false else {
                return false
            }
            return entryMachine == machine && entryBuild != build
                && entrySHA == kernelSHA
        }
        for candidate in candidates {
            guard let aliasBuild = candidate["build"] as? String,
                  let (aliasProfile, aliasBytes) = try? fetchVerifiedProfile(
                      machine: machine, build: aliasBuild, log: log),
                  matchesTarget(aliasProfile, digest: kernelSHA, layout: targetLayout),
                  let expectedLayout = layoutRecord(from: targetLayout) else {
                continue
            }
            let proof = CachedProfiles(schema: 2, aliasBuild: aliasBuild,
                                       target: targetBytes, alias: aliasBytes)
            saveCache(proof, machine: machine, build: build, log: log)
            let version = candidate["version"] as? String ?? ""
            let versionNote = version.isEmpty ? "" : " (iOS \(version))"
            log("lara-f2 alias selected: \(machine)/\(build) -> "
                + "\(machine)/\(aliasBuild)\(versionNote)")
            log("lara-f2 alias checks: signed kernel_sha256 and Terminus layout match; "
                + "on-device validation still required")
            return LaraProfileFallback(
                aliasBuild: aliasBuild,
                expectedLayout: expectedLayout,
                expectedKernelUUID: targetUUID,
                kernelSHA256: kernelSHA)
        }
        log("lara-f2 alias: no signed same-kernel public build found for "
            + "\(machine)/\(build)")
        return nil
    }

    private static func checkedDigest(_ profile: [String: Any]) -> String? {
        guard let digest = profile["kernel_sha256"] as? String,
              digest.utf8.count == 64,
              digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return digest
    }

    private static func supportedLayout(_ profile: [String: Any]) -> [String: Any]? {
        guard let port = profile["terminus_port"] as? [String: Any],
              (port["terminus_ref"] as? String) == terminusRef,
              (port["terminus_supported"] as? Bool) == true,
              let layout = port["kernel_layout"] as? [String: Any],
              (layout["layout_supported"] as? Bool) == true else { return nil }
        return layout
    }

    private static func matchesTarget(_ alias: [String: Any], digest: String,
                                      layout: [String: Any]) -> Bool {
        guard let uuid = alias["kernel_uuid"] as? String, !uuid.isEmpty,
              checkedDigest(alias) == digest,
              let aliasLayout = supportedLayout(alias) else { return false }
        return sameLayout(layout, aliasLayout)
    }

    private static func kernelcacheURL(machine: String, build: String) -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent("Kernelcaches", isDirectory: true)
            .appendingPathComponent("kernelcache.\(machine)-\(build).im4p")
    }

    private static func cacheURL(machine: String, build: String) -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = caches.appendingPathComponent("Kernelcaches", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(
            "lara-fallback.\(machine)-\(build).plist")
    }

    private static func saveCache(_ proof: CachedProfiles, machine: String, build: String,
                                  log: (String) -> Void) {
        guard let url = cacheURL(machine: machine, build: build) else { return }
        do {
            let data = try PropertyListEncoder().encode(proof)
            try data.write(to: url, options: .atomic)
        } catch {
            clearCache(machine: machine, build: build)
            log("lara-f2 signed profile cache could not be saved")
        }
    }

    private static func clearCache(machine: String, build: String) {
        guard let url = cacheURL(machine: machine, build: build) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func loadCache(
        machine: String, build: String, log: (String) -> Void) -> LaraProfileFallback? {
        guard let url = cacheURL(machine: machine, build: build),
              let data = try? Data(contentsOf: url) else { return nil }
        // The local plist is untrusted. Only the signed profiles supply policy values.
        guard let proof = try? PropertyListDecoder().decode(CachedProfiles.self, from: data),
              proof.schema == 2, !proof.aliasBuild.isEmpty, proof.aliasBuild != build,
              let target = try? verifySignedProfile(proof.target, machine: machine, build: build),
              let kernelUUID = target["kernel_uuid"] as? String, kernelUUID.isEmpty,
              let kernelSHA = checkedDigest(target), let targetLayout = supportedLayout(target),
              let alias = try? verifySignedProfile(proof.alias, machine: machine, build: proof.aliasBuild),
              matchesTarget(alias, digest: kernelSHA, layout: targetLayout),
              let layout = layoutRecord(from: targetLayout) else {
            log("lara-f2 cached profile rejected: signature or policy check failed")
            return nil
        }
        return LaraProfileFallback(
            aliasBuild: proof.aliasBuild,
            expectedLayout: layout,
            expectedKernelUUID: kernelUUID,
            kernelSHA256: kernelSHA)
    }

    private static func fetchVerifiedProfile(
        machine: String, build: String,
        log: @escaping (String) -> Void) throws -> (profile: [String: Any], data: Data) {
        var lastError: Error = LaraProfileError.invalidURL("profile")
        var verificationFailure: LaraProfileError?
        for base in bases {
            let text = "\(base)/profile/\(machine)/\(build).json"
            guard let url = URL(string: text) else {
                lastError = LaraProfileError.invalidURL(text)
                continue
            }
            do {
                let data = try fetch(url)
                let profile = try verifySignedProfile(
                    data, machine: machine, build: build)
                log("lara-f2 profile verified: \(machine)/\(build) (\(url.host ?? base))")
                return (profile, data)
            } catch {
                // A mirror timeout must not mask a rejected signed response.
                if let failure = error as? LaraProfileError, case .invalidEnvelope = failure {
                    verificationFailure = failure
                }
                lastError = error
            }
        }
        if let verificationFailure { throw verificationFailure }
        throw lastError
    }

    private static func fetchIndexBuilds() throws -> [[String: Any]] {
        var lastError: Error = LaraProfileError.invalidURL("index")
        for base in bases {
            let text = "\(base)/index.json"
            guard let url = URL(string: text) else {
                lastError = LaraProfileError.invalidURL(text)
                continue
            }
            do {
                let data = try fetch(url)
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let builds = root["builds"] as? [[String: Any]] else {
                    throw LaraProfileError.invalidEnvelope("index has no builds array")
                }
                return builds
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func fetch(_ url: URL) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultError: Error?
        let task = session.dataTask(with: url) { data, response, error in
            if let error = error {
                resultError = error
            } else if let http = response as? HTTPURLResponse,
                      !(200...299).contains(http.statusCode) {
                resultError = LaraProfileError.httpStatus(
                    http.statusCode, url.absoluteString)
            } else if let data = data {
                resultData = data
            } else {
                resultError = LaraProfileError.invalidEnvelope("empty response")
            }
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 35) == .timedOut {
            task.cancel()
            throw URLError(.timedOut)
        }
        if let error = resultError { throw error }
        guard let data = resultData else {
            throw LaraProfileError.invalidEnvelope("empty response")
        }
        return data
    }

    private static func verifySignedProfile(
        _ data: Data, machine: String, build: String) throws -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw LaraProfileError.invalidEnvelope("not JSON")
        }
        guard let envelope = parsed as? [String: Any] else {
            throw LaraProfileError.invalidEnvelope("not an object")
        }
        if let value = envelope["machine"] as? String, value != machine {
            throw LaraProfileError.invalidEnvelope("envelope machine mismatch")
        }
        if let value = envelope["build"] as? String, value != build {
            throw LaraProfileError.invalidEnvelope("envelope build mismatch")
        }
        if let value = envelope["schema"] as? NSNumber, value.intValue != 1 {
            throw LaraProfileError.invalidEnvelope("envelope schema mismatch")
        }
        guard let profile = envelope["profile"] as? [String: Any],
              let canonical = canonicalJSON(profile) else {
            throw LaraProfileError.invalidEnvelope("missing profile object")
        }
        guard let expectedHash = (envelope["sha256"] as? String)?.lowercased(),
              expectedHash.count == 64,
              sha256Hex(canonical) == expectedHash else {
            throw LaraProfileError.invalidEnvelope("sha256 mismatch")
        }
        let signatureText = (envelope["signature_ed25519"] as? String)
            ?? (envelope["signature"] as? String)
        guard let signatureText,
              let signature = decodeSignature(signatureText) else {
            throw LaraProfileError.invalidEnvelope("bad signature encoding")
        }
        guard let key = try? Curve25519.Signing.PublicKey(
            rawRepresentation: publicKey),
            key.isValidSignature(signature, for: canonical) else {
            throw LaraProfileError.invalidEnvelope("Ed25519 signature mismatch")
        }
        guard (profile["machine"] as? String) == machine,
              (profile["build"] as? String) == build else {
            throw LaraProfileError.invalidEnvelope("profile identity mismatch")
        }
        if let schema = profile["schema"] as? NSNumber, schema.intValue != 1 {
            throw LaraProfileError.invalidEnvelope("profile schema mismatch")
        }
        return profile
    }

    private static func decodeSignature(_ text: String) -> Data? {
        if let hex = Data(hexString: text), hex.count == 64 { return hex }
        if let base64 = Data(base64Encoded: text), base64.count == 64 {
            return base64
        }
        return nil
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
    }

    private static func sameLayout(_ first: [String: Any],
                                   _ second: [String: Any]) -> Bool {
        guard let a = canonicalJSON(first), let b = canonicalJSON(second) else {
            return false
        }
        return a == b
    }

    /// Converts the signed profile's terminus_port.kernel_layout names to the
    /// exact keys Terminus uses in its slide-cache kernel_layout record.
    private static func layoutRecord(
        from layout: [String: Any]) -> [String: NSNumber]? {
        let mapping: [(record: String, profile: String)] = [
            ("static_kernel_base", "static_kernel_base"),
            ("image_size", "image_size"),
            ("trace_ring_base", "trace_ring_base"),
            ("trace_ring_counter", "trace_ring_counter"),
            ("scratch_base", "scratch_base"),
            ("scratch_size", "scratch_size"),
            ("host_control", "host_vm_info64_control_base"),
            ("host_data", "host_vm_info64_data_base"),
            ("host_size", "host_vm_info64_size"),
            ("socket_pid_hash", "socket_pid_hash_descriptor"),
            ("socket_aperture_count", "socket_aperture_count_pointer"),
            ("socket_aperture_table", "socket_aperture_table_pointer"),
            ("socket_debug", "socket_debug"),
            ("remotecall_lock_return", "remote_call_tro_lock_return"),
            ("remotecall_spill_from_fp", "remote_call_tro_spill_from_fp"),
            ("remotecall_thread_mutex", "remote_call_thread_mutex_offset"),
            ("remotecall_thread_ctid", "remote_call_thread_ctid_offset"),
            ("remotecall_thread_ipc_active", "remote_call_thread_ipc_active_offset"),
            ("remotecall_thread_ast", "remote_call_thread_ast_offset"),
            ("remotecall_task_exc_guard", "remote_call_task_exc_guard_offset"),
            ("remotecall_exception_action_size", "remote_call_exception_action_size"),
            ("bulk_control", "bulk_read_control_base"),
            ("bulk_data", "bulk_read_data_base"),
            ("ack_control", "bulk_read_ack_control_base"),
            ("ack_data", "bulk_read_ack_data_base"),
            ("ane_generation", "ane_generation"),
            ("read_post_link", "read_post_object_link_offset"),
            ("read_low_plane", "read_sink_low_plane"),
            ("read_high_plane", "read_sink_high_plane"),
            ("write_low_plane", "write_low_plane"),
            ("write_high_plane", "write_high_plane"),
        ]
        var record: [String: NSNumber] = [:]
        for pair in mapping {
            guard let value = layout[pair.profile] else { return nil }
            if pair.record == "ane_generation" {
                guard let text = value as? String,
                      let generation = Int(text.replacingOccurrences(of: "H", with: "")) else {
                    return nil
                }
                record[pair.record] = NSNumber(value: generation)
                continue
            }
            guard let number = value as? NSNumber else { return nil }
            if pair.record == "remotecall_spill_from_fp" {
                record[pair.record] = NSNumber(
                    value: UInt32(truncatingIfNeeded: number.int64Value))
                continue
            }
            record[pair.record] = number
        }
        return record
    }

    /// Canonical JSON exactly as lara-f2's verifier serializes the signed
    /// profile: sorted keys, no whitespace, raw UTF-8, and NSNumber type-aware
    /// integers (profiles contain unsigned 64-bit kernel addresses).
    private static func canonicalJSON(_ value: Any) -> Data? {
        var output = Data()
        guard appendCanonical(value, to: &output) else { return nil }
        return output
    }

    private static func appendCanonical(_ value: Any, to output: inout Data) -> Bool {
        if let dictionary = value as? [String: Any] {
            output.append(0x7b)
            let keys = dictionary.keys.sorted { $0.compare($1) == .orderedAscending }
            for (index, key) in keys.enumerated() {
                if index > 0 { output.append(0x2c) }
                appendEscaped(key, to: &output)
                output.append(0x3a)
                guard let child = dictionary[key],
                      appendCanonical(child, to: &output) else {
                    return false
                }
            }
            output.append(0x7d)
            return true
        }
        if let array = value as? [Any] {
            output.append(0x5b)
            for (index, element) in array.enumerated() {
                if index > 0 { output.append(0x2c) }
                guard appendCanonical(element, to: &output) else { return false }
            }
            output.append(0x5d)
            return true
        }
        if let string = value as? String {
            appendEscaped(string, to: &output)
            return true
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() {
                output.append(contentsOf: number.boolValue ? "true".utf8 : "false".utf8)
                return true
            }
            let type = String(cString: number.objCType)
            let first = type.first ?? " "
            let text: String
            switch first {
            case "Q", "L", "I", "S", "C":
                text = String(number.uint64Value)
            case "q", "l", "i", "s":
                text = String(number.int64Value)
            default:
                let doubleValue = number.doubleValue
                let longLongValue = number.int64Value
                if doubleValue == Double(longLongValue) {
                    text = String(longLongValue)
                } else {
                    text = String(format: "%.17g", doubleValue)
                }
            }
            output.append(contentsOf: text.utf8)
            return true
        }
        if value is NSNull {
            output.append(contentsOf: "null".utf8)
            return true
        }
        return false
    }

    private static func appendEscaped(_ string: String, to output: inout Data) {
        output.append(0x22)
        for byte in string.utf8 {
            switch byte {
            case 0x22: output.append(contentsOf: [0x5c, 0x22])
            case 0x5c: output.append(contentsOf: [0x5c, 0x5c])
            case 0x0a: output.append(contentsOf: [0x5c, 0x6e])
            case 0x0d: output.append(contentsOf: [0x5c, 0x72])
            case 0x09: output.append(contentsOf: [0x5c, 0x74])
            case 0x08: output.append(contentsOf: [0x5c, 0x62])
            case 0x0c: output.append(contentsOf: [0x5c, 0x66])
            default:
                if byte < 0x20 {
                    output.append(contentsOf: String(format: "\\u%04x", Int(byte)).utf8)
                } else {
                    output.append(byte)
                }
            }
        }
        output.append(0x22)
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else {
            return ""
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        return String(cString: buffer)
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = next
        }
        self = bytes
    }
}
