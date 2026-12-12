import CryptoKit
import Darwin
import Foundation
@preconcurrency import Network
import os

public enum LANShareError: Error, LocalizedError, Equatable, Sendable {
    case disabledByDefault
    case confidentialBlocked
    case tlsIdentityRequired
    case tlsSetupFailed
    case pinExpired
    case pinLockedOut
    case pinAlreadyUsed

    public var errorDescription: String? {
        switch self {
        case .disabledByDefault:
            return "로컬 네트워크(LAN) 공유가 꺼져 있습니다. 설정에서 일회성 PIN 공유를 허용한 뒤 사용해 주세요."
        case .confidentialBlocked:
            return "로컬 전용 문서 또는 로컬 전용 모드에서는 LAN 공유를 시작할 수 없습니다."
        case .tlsIdentityRequired:
            return "LAN 공유에 필요한 임시 TLS 인증서를 준비하지 못했습니다."
        case .tlsSetupFailed:
            return "LAN 공유 TLS 서버를 시작하지 못했습니다."
        case .pinExpired:
            return "일회성 공유 PIN이 만료되었습니다."
        case .pinLockedOut:
            return "잘못된 PIN 입력이 반복되어 공유가 일시 잠금되었습니다."
        case .pinAlreadyUsed:
            return "일회성 공유 PIN이 이미 사용되었습니다."
        }
    }
}

public enum LANSharePINVerificationResult: Equatable, Sendable {
    case authorized
    case missing
    case invalid(remainingAttempts: Int)
    case lockedOut(retryAfterSeconds: Int)
    case expired
    case alreadyUsed
}

public final class LANSharePINAuthenticator: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private struct State: Sendable {
        var hmacKey: SymmetricKey
        var expectedDigest: Data
        var expiresAt: Date
        var maxFailedAttempts: Int
        var lockoutDuration: TimeInterval
        var failedAttempts: Int = 0
        var lockedUntil: Date? = nil
        var consumed: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    private init(state: State) {
        self.stateLock = OSAllocatedUnfairLock(initialState: state)
    }

    public static func make(
        pinLifetime: TimeInterval = 180,
        maxFailedAttempts: Int = 5,
        lockoutDuration: TimeInterval = 300,
        now: Date = Date()
    ) -> (authenticator: LANSharePINAuthenticator, oneTimePIN: String) {
        var rng = SystemRandomNumberGenerator()
        let number = UInt32.random(in: 0..<1_000_000, using: &rng)
        let pin = String(format: "%06u", number)
        let auth = makeWithPIN(
            pin,
            pinLifetime: pinLifetime,
            maxFailedAttempts: maxFailedAttempts,
            lockoutDuration: lockoutDuration,
            now: now
        )
        return (auth, pin)
    }

    static func makeWithPIN(
        _ pin: String,
        pinLifetime: TimeInterval = 180,
        maxFailedAttempts: Int = 5,
        lockoutDuration: TimeInterval = 300,
        now: Date = Date()
    ) -> LANSharePINAuthenticator {
        let hmacKey = SymmetricKey(size: .bits256)
        let digest = Data(HMAC<SHA256>.authenticationCode(for: Data(pin.utf8), using: hmacKey))
        let state = State(
            hmacKey: hmacKey,
            expectedDigest: digest,
            expiresAt: now.addingTimeInterval(max(1, pinLifetime)),
            maxFailedAttempts: max(1, maxFailedAttempts),
            lockoutDuration: max(1, lockoutDuration)
        )
        return LANSharePINAuthenticator(state: state)
    }

    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        let maxLen = max(lhs.count, rhs.count)
        guard maxLen > 0 else { return lhs.count == rhs.count }
        var diff: UInt8 = lhs.count == rhs.count ? 0 : 1
        let lhsBytes = [UInt8](lhs)
        let rhsBytes = [UInt8](rhs)
        for idx in 0..<maxLen {
            let a = idx < lhsBytes.count ? lhsBytes[idx] : 0
            let b = idx < rhsBytes.count ? rhsBytes[idx] : 0
            diff |= a ^ b
        }
        return diff == 0
    }

    public func verify(candidate: String?, now: Date = Date()) -> LANSharePINVerificationResult {
        stateLock.withLock { state in
            if state.consumed {
                return .alreadyUsed
            }
            if now >= state.expiresAt {
                return .expired
            }
            if let lockedUntil = state.lockedUntil, now < lockedUntil {
                let remaining = max(1, Int(ceil(lockedUntil.timeIntervalSince(now))))
                return .lockedOut(retryAfterSeconds: remaining)
            }
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return .missing
            }
            let candidateDigest = Data(HMAC<SHA256>.authenticationCode(for: Data(trimmed.utf8), using: state.hmacKey))
            if Self.constantTimeEqual(candidateDigest, state.expectedDigest) {
                state.consumed = true
                if !state.expectedDigest.isEmpty {
                    state.expectedDigest.resetBytes(in: 0..<state.expectedDigest.count)
                    state.expectedDigest.removeAll(keepingCapacity: false)
                }
                return .authorized
            }
            state.failedAttempts += 1
            if state.failedAttempts >= state.maxFailedAttempts {
                state.lockedUntil = now.addingTimeInterval(state.lockoutDuration)
                return .lockedOut(retryAfterSeconds: max(1, Int(ceil(state.lockoutDuration))))
            }
            return .invalid(remainingAttempts: state.maxFailedAttempts - state.failedAttempts)
        }
    }

    public func invalidate() {
        stateLock.withLock { state in
            state.consumed = true
            if !state.expectedDigest.isEmpty {
                state.expectedDigest.resetBytes(in: 0..<state.expectedDigest.count)
                state.expectedDigest.removeAll(keepingCapacity: false)
            }
        }
    }

    public var isConsumed: Bool {
        stateLock.withLock { $0.consumed }
    }

    public var description: String {
        "LANSharePINAuthenticator(consumed:\(isConsumed))"
    }

    public var debugDescription: String { description }
}

public struct EphemeralX509Material: Sendable {
    public let x963PrivateKeyData: Data
    public let certificateDER: Data
    public let sha256Fingerprint: String
}

public enum EphemeralX509CertificateBuilder {
    public static func generate(
        commonName: String = "localhost",
        additionalIPv4Addresses: [String] = [],
        lifetime: TimeInterval = 600,
        now: Date = Date()
    ) throws -> EphemeralX509Material {
        let key = P256.Signing.PrivateKey()
        let algID = derSequence([derOID([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])]) // ecdsa-with-SHA256
        let ecPubKeyAlg = derSequence([
            derOID([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]), // ecPublicKey
            derOID([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]) // prime256v1
        ])
        let cnAttr = derSequence([
            derOID([0x55, 0x04, 0x03]), // CN
            derTLV(0x0C, Data(commonName.utf8))
        ])
        let name = derSequence([derSet([cnAttr])])
        let validity = derSequence([
            derUTCTime(now.addingTimeInterval(-60)),
            derUTCTime(now.addingTimeInterval(max(60, lifetime)))
        ])
        let spki = derSequence([ecPubKeyAlg, derBitString(key.publicKey.x963Representation)])

        var sanEntries: [Data] = [
            derTLV(0x82, Data("localhost".utf8)),
            derTLV(0x87, Data([127, 0, 0, 1]))
        ]
        for ip in additionalIPv4Addresses {
            let octets = ip.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 && ip != "127.0.0.1" {
                sanEntries.append(derTLV(0x87, Data(octets)))
            }
        }

        let basicConstraints = derSequence([
            derOID([0x55, 0x1D, 0x13]), // 2.5.29.19
            derTLV(0x01, Data([0xFF])), // critical = TRUE
            derTLV(0x04, derSequence([])) // cA = FALSE
        ])
        let keyUsage = derSequence([
            derOID([0x55, 0x1D, 0x0F]), // 2.5.29.15
            derTLV(0x01, Data([0xFF])), // critical = TRUE
            derTLV(0x04, derTLV(0x03, Data([0x07, 0x80]))) // digitalSignature
        ])
        let extendedKeyUsage = derSequence([
            derOID([0x55, 0x1D, 0x25]), // 2.5.29.37
            derTLV(0x04, derSequence([derOID([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])])) // serverAuth
        ])
        let sanExtension = derSequence([
            derOID([0x55, 0x1D, 0x11]), // 2.5.29.17
            derTLV(0x04, derSequence(sanEntries))
        ])
        let extensions = derTLV(0xA3, derSequence([basicConstraints, keyUsage, extendedKeyUsage, sanExtension]))

        var rng = SystemRandomNumberGenerator()
        var serialBytes = [UInt8](repeating: 0, count: 16)
        for i in serialBytes.indices {
            serialBytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01
        let version = derTLV(0xA0, derInteger(Data([0x02])))
        let tbs = derSequence([version, derInteger(Data(serialBytes)), algID, name, validity, name, spki, extensions])

        let signatureDER = try key.signature(for: tbs).derRepresentation
        let certDER = derSequence([tbs, algID, derBitString(signatureDER)])
        let digest = SHA256.hash(data: certDER)
        let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
        return EphemeralX509Material(
            x963PrivateKeyData: key.x963Representation,
            certificateDER: certDER,
            sha256Fingerprint: fingerprint
        )
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var n = count
        while n > 0 {
            bytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derTLV(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + derLength(content.count) + content
    }

    private static func derSequence(_ items: [Data]) -> Data {
        derTLV(0x30, items.reduce(Data(), +))
    }

    private static func derSet(_ items: [Data]) -> Data {
        derTLV(0x31, items.reduce(Data(), +))
    }

    private static func derInteger(_ bytes: Data) -> Data {
        var value = bytes
        while value.count > 1 && value.first == 0 { value.removeFirst() }
        if let first = value.first, first & 0x80 != 0 {
            value.insert(0x00, at: 0)
        }
        return derTLV(0x02, value)
    }

    private static func derOID(_ bytes: [UInt8]) -> Data {
        derTLV(0x06, Data(bytes))
    }

    private static func derBitString(_ bytes: Data) -> Data {
        derTLV(0x03, Data([0x00]) + bytes)
    }

    private static func derUTCTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return derTLV(0x17, Data(formatter.string(from: date).utf8))
    }
}

public enum LANShareTLSMode: @unchecked Sendable {
    case ephemeralIdentity(NWProtocolTLS.Options)
    case ephemeralPSK(psk: Data, identity: Data)
}

public enum ShareHTTP {
    public static let plaintextWarning = "로컬 네트워크 공유는 암호화되지 않은 HTTP 연결을 사용합니다. 기밀 문서는 공유하지 마세요."
    public static let tlsShareNotice = "로컬 네트워크(LAN) 공유는 일회성 PIN과 임시 TLS 인증서로 보호됩니다. 기밀 문서는 공유하지 마세요."

    public static func response(
        request: Data,
        path: String,
        body: Data,
        expired: Bool,
        privatePeer: Bool,
        expectedHosts: Set<String>? = nil,
        pinAuthenticator: LANSharePINAuthenticator? = nil,
        now: Date = Date()
    ) -> Data {
        let headerBoundary = Data("\r\n\r\n".utf8)
        let headerData: Data
        let bodyData: Data
        if let range = request.range(of: headerBoundary) {
            headerData = request[..<range.lowerBound]
            bodyData = request[range.upperBound...]
        } else {
            headerData = request.prefix(8192)
            bodyData = Data()
        }

        let headerTextRaw = String(decoding: headerData.prefix(8192), as: UTF8.self)
        let lines = headerTextRaw.components(separatedBy: "\r\n")
        let line = lines.first ?? ""
        let fields = line.split(separator: " ")
        let hostHeader = extractHeader(named: "host", from: lines.dropFirst())?.lowercased()
        let hostAllowed = isAllowedHostHeader(hostHeader, expectedHosts: expectedHosts)

        let rawMethod = fields.first.map(String.init) ?? ""
        let rawTarget = fields.count > 1 ? String(fields[1]) : ""
        let targetParts = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let requestPath = targetParts.first.map(String.init) ?? ""
        let queryPart = targetParts.count > 1 ? String(targetParts[1]).lowercased() : ""
        let hasQueryPINLeak = queryPart.contains("pin=")

        var status: String
        var payload: Data
        var extraHeaders: [String] = []

        if !privatePeer || !hostAllowed {
            status = "403 Forbidden"
            payload = Data()
        } else if expired {
            status = "410 Gone"
            payload = Data("공유가 만료되었습니다.".utf8)
        } else if fields.count != 3 || (rawMethod != "GET" && rawMethod != "POST") || requestPath != path {
            status = "404 Not Found"
            payload = Data()
        } else if hasQueryPINLeak {
            status = "400 Bad Request"
            payload = htmlNotice("URL에 PIN을 직접 포함할 수 없습니다. 인증 폼 또는 X-VoiceDraft-PIN 헤더를 사용해 주세요.")
        } else if let pinAuthenticator {
            let headerPIN = extractHeader(named: "x-voicedraft-pin", from: lines.dropFirst())
            let bodyPIN = rawMethod == "POST" ? extractFormPIN(from: bodyData) : nil
            let candidate = headerPIN ?? bodyPIN

            switch pinAuthenticator.verify(candidate: candidate, now: now) {
            case .authorized:
                status = "200 OK"
                payload = body
            case .missing:
                status = "401 Unauthorized"
                payload = rawMethod == "GET" ? pinPromptHTML(actionPath: path, message: nil) : htmlNotice("일회성 PIN이 필요합니다.")
            case .invalid(let remainingAttempts):
                status = "401 Unauthorized"
                let message = "일회성 PIN이 올바르지 않습니다. 남은 시도: \(remainingAttempts)회"
                payload = rawMethod == "GET" ? pinPromptHTML(actionPath: path, message: message) : htmlNotice(message)
            case .lockedOut(let retryAfter):
                status = "429 Too Many Requests"
                extraHeaders.append("Retry-After: \(retryAfter)")
                payload = htmlNotice("PIN 입력 시도 횟수를 초과했습니다. \(retryAfter)초 후 다시 시도해 주세요.")
            case .expired, .alreadyUsed:
                status = "410 Gone"
                payload = htmlNotice("일회성 공유 PIN이 만료되었거나 이미 사용되었습니다.")
            }
        } else if rawMethod != "GET" {
            status = "404 Not Found"
            payload = Data()
        } else {
            status = "200 OK"
            payload = body
        }

        var responseHeaders = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(payload.count)",
            "Connection: close",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'",
            "X-Content-Type-Options: nosniff"
        ]
        responseHeaders.append(contentsOf: extraHeaders)
        responseHeaders.append(contentsOf: ["", ""])

        var response = Data(responseHeaders.joined(separator: "\r\n").utf8)
        response.append(payload)
        return response
    }

    static func extractHeader<S: Sequence>(named targetName: String, from headerLines: S) -> String? where S.Element == String {
        let lowerTarget = targetName.lowercased()
        for line in headerLines {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == lowerTarget {
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func extractContentLength<S: Sequence>(from headerLines: S) -> Int where S.Element == String {
        guard let raw = extractHeader(named: "content-length", from: headerLines),
              let parsed = Int(raw), parsed >= 0 else {
            return 0
        }
        return min(parsed, 1024)
    }

    private static func extractFormPIN(from bodyData: Data) -> String? {
        let bodyString = String(decoding: bodyData.prefix(1024), as: UTF8.self)
        for pair in bodyString.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            if key == "pin" {
                let rawVal = String(parts[1]).replacingOccurrences(of: "+", with: " ")
                return rawVal.removingPercentEncoding ?? rawVal
            }
        }
        return nil
    }

    private static func pinPromptHTML(actionPath: String, message: String?) -> Data {
        let escapedAction = escapeHTML(actionPath)
        let messageHTML = message.map { "<p role=\"alert\" style=\"color:#a51e24\">\(escapeHTML($0))</p>" } ?? ""
        return Data("<!doctype html><html lang=\"ko\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>VoiceDraft 공유 인증</title><style>body{max-width:480px;margin:48px auto;padding:24px;font:16px/1.6 system-ui;color:#17243b}h1{font-size:22px}input{font:18px/1.4 monospace;padding:8px 12px;width:180px}button{font:15px/1.4 system-ui;padding:8px 16px;margin-left:8px}</style><body><h1>VoiceDraft 공유 문서</h1><p>화면의 6자리 일회성 PIN을 입력하세요.</p>\(messageHTML)<form method=\"POST\" action=\"\(escapedAction)\"><input type=\"password\" name=\"pin\" inputmode=\"numeric\" autocomplete=\"one-time-code\" maxlength=\"12\" required><button type=\"submit\">열기</button></form></body></html>".utf8)
    }

    private static func htmlNotice(_ text: String) -> Data {
        Data("<!doctype html><html lang=\"ko\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>VoiceDraft</title><style>body{max-width:600px;margin:48px auto;padding:24px;font:16px/1.6 system-ui;color:#17243b}</style><body><p>\(escapeHTML(text))</p></body></html>".utf8)
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func isAllowedHostHeader(_ hostHeader: String?, expectedHosts: Set<String>?) -> Bool {
        if let expectedHosts {
            guard let hostHeader, !hostHeader.isEmpty else { return false }
            return expectedHosts.contains(hostHeader)
        }
        guard let hostHeader else { return true }
        guard !hostHeader.isEmpty else { return false }
        let hostOnly = stripPort(fromHostHeader: hostHeader)
        return hostOnly == "localhost" || isPrivateAddress(hostOnly)
    }

    private static func stripPort(fromHostHeader raw: String) -> String {
        if raw.hasPrefix("[") {
            if let end = raw.firstIndex(of: "]") {
                return String(raw[raw.index(after: raw.startIndex)..<end])
            }
            return raw
        }
        let colons = raw.filter { $0 == ":" }.count
        if colons == 1, let idx = raw.firstIndex(of: ":") {
            return String(raw[..<idx])
        }
        return raw
    }

    public static func html(_ text: String) -> Data {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return Data("<!doctype html><html lang=\"ko\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>VoiceDraft 공유</title><style>body{max-width:800px;margin:40px auto;padding:24px;font:17px/1.8 system-ui;white-space:pre-wrap;overflow-wrap:anywhere}h1{font-size:24px}</style><body><h1>VoiceDraft</h1>\(escaped)</body></html>".utf8)
    }

    public static func isPrivateAddress(_ host: String) -> Bool {
        let normalized = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if let address = IPv6Address(normalized) {
            let bytes = [UInt8](address.rawValue)
            return normalized == "::1" || bytes[0] & 0xfe == 0xfc || bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
        }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 127 || parts[0] == 10 || parts[0] == 192 && parts[1] == 168
            || parts[0] == 172 && (16...31).contains(parts[1]) || parts[0] == 169 && parts[1] == 254
    }
}

public final class LANShare: @unchecked Sendable {
    public static let maxConcurrentConnections = 8
    public static let defaultEnabled = false

    private let queue = DispatchQueue(label: "VoiceDraft.LANShare")
    private let listener: NWListener
    private let path = "/share/" + UUID().uuidString.lowercased()
    private let body: Data
    private let expires: Date
    private let loopbackOnly: Bool
    private let pinAuthenticator: LANSharePINAuthenticator?
    private let pinStateLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let clientPSKConfig: (psk: Data, identity: Data)?
    private var connections: [UUID: NWConnection] = [:]
    private var expiryTask: DispatchWorkItem?
    private var pendingStart: ShareStart?
    private var expectedHosts: Set<String>?
    private var stopped = false

    public var oneTimePIN: String? {
        pinStateLock.withLock { $0 }
    }

    public init(
        text: String,
        lifetime: TimeInterval = 600,
        pinLifetime: TimeInterval = 180,
        maxFailedPINAttempts: Int = 5,
        lockoutDuration: TimeInterval = 300,
        loopbackOnly: Bool = false,
        enabled: Bool = LANShare.defaultEnabled,
        requirePIN: Bool = true,
        tlsMode: LANShareTLSMode? = nil
    ) throws {
        guard enabled else {
            throw LANShareError.disabledByDefault
        }
        self.loopbackOnly = loopbackOnly

        let resolvedMode: LANShareTLSMode
        if let tlsMode {
            resolvedMode = tlsMode
        } else {
            let pskKey = SymmetricKey(size: .bits256)
            let pskData = pskKey.withUnsafeBytes { Data($0) }
            let idData = Data("voicedraft-psk-\(UUID().uuidString)".utf8)
            resolvedMode = .ephemeralPSK(psk: pskData, identity: idData)
        }

        let params: NWParameters
        switch resolvedMode {
        case .ephemeralIdentity(let tlsOptions):
            params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            self.clientPSKConfig = nil
        case .ephemeralPSK(let psk, let identity):
            let tlsOptions = Self.makePSKOptions(psk: psk, identity: identity)
            params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            self.clientPSKConfig = (psk, identity)
        }

        if loopbackOnly {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        }
        listener = try NWListener(using: params)
        body = ShareHTTP.html(text)
        expires = Date().addingTimeInterval(lifetime)

        if requirePIN {
            let generated = LANSharePINAuthenticator.make(
                pinLifetime: pinLifetime,
                maxFailedAttempts: maxFailedPINAttempts,
                lockoutDuration: lockoutDuration
            )
            self.pinAuthenticator = generated.authenticator
            self.pinStateLock.withLock { $0 = generated.oneTimePIN }
        } else {
            self.pinAuthenticator = nil
        }
    }

    deinit {
        pinStateLock.withLock { $0 = nil }
        pinAuthenticator?.invalidate()
        expiryTask?.cancel()
        listener.cancel()
    }

    public func makeClientTLSOptions() -> NWProtocolTLS.Options? {
        guard let config = clientPSKConfig else { return nil }
        return Self.makePSKOptions(psk: config.psk, identity: config.identity)
    }

    private static func makePSKOptions(psk: Data, identity: Data) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let sec = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        let pskDispatch = psk.withUnsafeBytes { DispatchData(bytes: $0) }
        let identityDispatch = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(sec, pskDispatch as __DispatchData, identityDispatch as __DispatchData)
        if let cipher = tls_ciphersuite_t(rawValue: 0x00A9) { // TLS_PSK_WITH_AES_256_GCM_SHA384
            sec_protocol_options_append_tls_ciphersuite(sec, cipher)
        }
        return options
    }

    public func start() async throws -> URL {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = ShareStart(continuation)
                queue.async { [self] in
                    guard !stopped else { state.finish(.failure(CancellationError())); return }
                    pendingStart = state
                    listener.stateUpdateHandler = { [self] value in
                        switch value {
                        case .ready:
                            guard let port = listener.port else {
                                state.finish(.failure(WorkspaceError.storageUnavailable))
                                return
                            }
                            let host = loopbackOnly ? "127.0.0.1" : Self.localAddress()
                            guard let url = URL(string: "https://\(host):\(port.rawValue)\(path)") else {
                                state.finish(.failure(WorkspaceError.storageUnavailable))
                                return
                            }
                            let baseHosts = [host, "127.0.0.1", "localhost", "::1", "[::1]"]
                            var allowed = Set<String>()
                            for item in baseHosts {
                                allowed.insert(item.lowercased())
                                allowed.insert("\(item.lowercased()):\(port.rawValue)")
                            }
                            expectedHosts = allowed
                            state.finish(.success(url))
                            pendingStart = nil
                        case .failed(let error):
                            state.finish(.failure(error))
                        case .cancelled:
                            state.finish(.failure(CancellationError()))
                        default:
                            break
                        }
                    }
                    listener.newConnectionHandler = { [self] connection in
                        guard connections.count < Self.maxConcurrentConnections else {
                            connection.cancel()
                            return
                        }
                        let id = UUID()
                        connections[id] = connection
                        connection.stateUpdateHandler = { [weak self] status in
                            switch status {
                            case .failed, .cancelled:
                                self?.connections.removeValue(forKey: id)
                            default:
                                break
                            }
                        }
                        connection.start(queue: queue)
                        receive(connection, id: id, collected: Data())
                        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                        state.finish(.failure(URLError(.timedOut)))
                        if self?.listener.state != .ready { self?.stop() }
                    }
                    let expiry = DispatchWorkItem { [weak self] in self?.stop() }
                    expiryTask = expiry
                    queue.asyncAfter(deadline: .now() + max(0, expires.timeIntervalSinceNow), execute: expiry)
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    private func receive(_ connection: NWConnection, id: UUID, collected: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, 8192 - collected.count)) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var request = collected
            request.append(data ?? Data())
            guard error == nil, request.count <= 8192 else { connection.cancel(); return }
            let boundary = Data("\r\n\r\n".utf8)
            if let range = request.range(of: boundary) {
                let headerLines = String(decoding: request[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let expectedBodyLen = ShareHTTP.extractContentLength(from: headerLines.dropFirst())
                let currentBodyLen = request.count - range.upperBound
                if currentBodyLen < expectedBodyLen && !complete && request.count < 8192 {
                    receive(connection, id: id, collected: request)
                    return
                }
                let peer: Bool
                if case .hostPort(let host, _) = connection.endpoint {
                    peer = ShareHTTP.isPrivateAddress(String(describing: host))
                } else {
                    peer = false
                }
                let response = ShareHTTP.response(
                    request: request,
                    path: path,
                    body: body,
                    expired: Date() >= expires,
                    privatePeer: peer,
                    expectedHosts: expectedHosts,
                    pinAuthenticator: pinAuthenticator
                )
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if !complete && request.count < 8192 {
                receive(connection, id: id, collected: request)
            } else {
                connection.cancel()
            }
        }
    }

    public func stop() {
        pinStateLock.withLock { $0 = nil }
        pinAuthenticator?.invalidate()
        queue.async { [self] in
            stopped = true
            pendingStart?.finish(.failure(CancellationError()))
            pendingStart = nil
            expiryTask?.cancel()
            expiryTask = nil
            listener.cancel()
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    public static func localIPv4Address() -> String? {
        let addr = localAddress()
        return addr == "127.0.0.1" ? nil : addr
    }

    private static func localAddress() -> String {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return "127.0.0.1" }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(decoding: host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !value.hasPrefix("127.") && ShareHTTP.isPrivateAddress(value) { return value }
            }
        }
        return "127.0.0.1"
    }
}

private final class ShareStart: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    init(_ continuation: CheckedContinuation<URL, any Error>) { self.continuation = continuation }
    func finish(_ result: Result<URL, any Error>) {
        lock.withLock { continuation?.resume(with: result); continuation = nil }
    }
}
