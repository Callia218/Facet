import CryptoKit
import Darwin
import Foundation

// Mirrors the canonical-JSON and Ed25519 verification in
// Sources/App/TerminusController.swift so CI can check it against the live
// lara-f2 profile service on a real macOS Swift toolchain.

private let bases = [
    "https://lara-f2-profiles.pages.dev/v1",
    "https://lara-f2.pages.dev/v1",
]
private let publicKey = Data([
    0x1b, 0x8f, 0x2c, 0xc3, 0xa0, 0xcb, 0x59, 0x26,
    0x6f, 0xd9, 0x0c, 0x27, 0x9c, 0x05, 0x4e, 0x6a,
    0x23, 0x6b, 0x19, 0xf8, 0xab, 0x40, 0xc3, 0x6c,
    0x2e, 0x5f, 0xd1, 0x32, 0x1c, 0xd4, 0x76, 0xf5,
])
private let terminusRef = "ab98ffe"

private let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 30
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
}()

private func fetch(_ url: URL) throws -> Data {
    let semaphore = DispatchSemaphore(value: 0)
    var resultData: Data?
    var resultError: Error?
    let task = session.dataTask(with: url) { data, response, error in
        if let error = error {
            resultError = error
        } else if let http = response as? HTTPURLResponse,
                  !(200...299).contains(http.statusCode) {
            resultError = NSError(domain: "verify", code: http.statusCode)
        } else {
            resultData = data
        }
        semaphore.signal()
    }
    task.resume()
    _ = semaphore.wait(timeout: .now() + 35)
    if let error = resultError { throw error }
    guard let data = resultData else {
        throw NSError(domain: "verify", code: 1)
    }
    return data
}

private func appendEscaped(_ string: String, to output: inout Data) {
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

private func appendCanonical(_ value: Any, to output: inout Data) -> Bool {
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

private func canonicalJSON(_ value: Any) -> Data? {
    var output = Data()
    guard appendCanonical(value, to: &output) else { return nil }
    return output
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

private func verifyProfile(machine: String, build: String) throws -> [String: Any] {
    var lastError: Error = NSError(domain: "verify", code: 2)
    for base in bases {
        let url = URL(string: "\(base)/profile/\(machine)/\(build).json")!
        do {
            let data = try fetch(url)
            let parsed = try JSONSerialization.jsonObject(with: data)
            guard let envelope = parsed as? [String: Any],
                  let profile = envelope["profile"] as? [String: Any],
                  let canonical = canonicalJSON(profile),
                  let expected = (envelope["sha256"] as? String)?.lowercased(),
                  let signatureText = envelope["signature_ed25519"] as? String,
                  let signature = Data(hexString: signatureText),
                  signature.count == 64,
                  let key = try? Curve25519.Signing.PublicKey(
                      rawRepresentation: publicKey),
                  key.isValidSignature(signature, for: canonical) else {
                throw NSError(domain: "verify", code: 3)
            }
            let digest = SHA256.hash(data: canonical)
                .map { String(format: "%02x", Int($0)) }.joined()
            guard digest == expected else {
                throw NSError(domain: "verify", code: 4)
            }
            print("verified \(machine)/\(build) sha256=\(digest.prefix(16)) signature=ok")
            return envelope
        } catch {
            lastError = error
        }
    }
    throw lastError
}

do {
    let machine = "iPhone19,7"
    let build = "24A8428"
    let target = try verifyProfile(machine: machine, build: build)
    let targetProfile = target["profile"] as! [String: Any]
    let targetPort = targetProfile["terminus_port"] as! [String: Any]
    let targetLayout = targetPort["kernel_layout"] as! [String: Any]
    print("target kernel_sha256=\(targetProfile["kernel_sha256"] ?? "")")
    print("target kernel_uuid='\(targetProfile["kernel_uuid"] ?? "")'")
    print("target terminus_ref=\(targetPort["terminus_ref"] ?? "")")

    let indexData = try fetch(URL(string: "\(bases[0])/index.json")!)
    let root = try JSONSerialization.jsonObject(with: indexData) as! [String: Any]
    let builds = root["builds"] as! [[String: Any]]
    let kernelSHA = targetProfile["kernel_sha256"] as! String
    let candidates = builds.filter {
        ($0["machine"] as? String) == machine &&
        ($0["build"] as? String) != build &&
        ($0["kernel_sha256"] as? String) == kernelSHA
    }
    print("index candidates: \(candidates.compactMap { $0["build"] as? String })")
    var selected: String?
    for candidate in candidates {
        let aliasBuild = candidate["build"] as! String
        let alias = try verifyProfile(machine: machine, build: aliasBuild)
        let aliasProfile = alias["profile"] as! [String: Any]
        let aliasPort = aliasProfile["terminus_port"] as? [String: Any]
        let aliasLayout = aliasPort?["kernel_layout"] as? [String: Any]
        let uuid = aliasProfile["kernel_uuid"] as? String ?? ""
        let sha = aliasProfile["kernel_sha256"] as? String ?? ""
        let sameLayout = aliasLayout.flatMap { canonicalJSON($0) } == canonicalJSON(targetLayout)
        print("candidate \(aliasBuild): uuid=\(uuid) shaMatch=\(sha == kernelSHA) layoutMatch=\(sameLayout)")
        if !uuid.isEmpty && sha == kernelSHA && sameLayout
            && (aliasPort?["terminus_ref"] as? String) == terminusRef {
            selected = aliasBuild
            break
        }
    }
    guard selected == "24A437" else {
        print("FAILED: selected \(selected ?? "nil")")
        exit(1)
    }
    print("PASS: alias selected = \(selected!)")
} catch {
    print("FAILED: \(error)")
    exit(1)
}
