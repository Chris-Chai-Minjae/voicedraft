import CryptoKit
import Foundation

public enum LiveKitHostPolicy {
    public static let productionGatewayHost = "agent-gateway.livekit.cloud"
    public static let stagingGatewayHost = "agent-gateway.staging.livekit.cloud"
    public static let allowedGatewayHosts: Set<String> = [productionGatewayHost, stagingGatewayHost]

    public static func gatewayHost(from livekitURL: String?) throws -> String {
        guard let raw = livekitURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return productionGatewayHost
        }
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            throw STTProviderError.invalidHost
        }
        if allowedGatewayHosts.contains(host) {
            return host
        }
        if host.hasSuffix(".staging.livekit.cloud") {
            return stagingGatewayHost
        }
        if host.hasSuffix(".livekit.cloud") && !host.hasSuffix(".staging.livekit.cloud") {
            return productionGatewayHost
        }
        throw STTProviderError.invalidHost
    }

    public static func validateGatewayURL(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              let host = components.host?.lowercased(),
              allowedGatewayHosts.contains(host) else {
            throw STTProviderError.invalidHost
        }
    }
}

public struct LiveKitInferenceGrant: Codable, Equatable, Sendable {
    public let perform: Bool

    public init(perform: Bool = true) {
        self.perform = perform
    }
}

public struct LiveKitJWTClaims: Codable, Equatable, Sendable {
    public let iss: String
    public let sub: String
    public let jti: String
    public let iat: Int
    public let nbf: Int
    public let exp: Int
    public let inference: LiveKitInferenceGrant

    public init(
        iss: String,
        sub: String = "agent",
        jti: String = UUID().uuidString.lowercased(),
        iat: Int,
        nbf: Int,
        exp: Int,
        inference: LiveKitInferenceGrant = LiveKitInferenceGrant(perform: true)
    ) {
        self.iss = iss
        self.sub = sub
        self.jti = jti
        self.iat = iat
        self.nbf = nbf
        self.exp = exp
        self.inference = inference
    }
}

public enum LiveKitJWT {
    public static let defaultTTLSeconds = 60

    public static func sign(
        apiKey: String,
        apiSecret: String,
        ttl: Int = defaultTTLSeconds,
        now: Date = Date(),
        jti: String = UUID().uuidString.lowercased()
    ) throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedJTI = jti.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedSecret.isEmpty, !trimmedJTI.isEmpty, (1...600).contains(ttl) else {
            throw STTProviderError.missingCredentials
        }

        let issuedAt = Int(now.timeIntervalSince1970.rounded(.down))
        let claims = LiveKitJWTClaims(
            iss: trimmedKey,
            sub: "agent",
            jti: trimmedJTI,
            iat: issuedAt,
            nbf: issuedAt,
            exp: issuedAt + ttl,
            inference: LiveKitInferenceGrant(perform: true)
        )

        struct Header: Encodable {
            let alg = "HS256"
            let typ = "JWT"
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let headerData = try encoder.encode(Header())
        let payloadData = try encoder.encode(claims)

        let headerSegment = base64URLEncode(headerData)
        let payloadSegment = base64URLEncode(payloadData)
        let signingInput = "\(headerSegment).\(payloadSegment)"
        let key = SymmetricKey(data: Data(trimmedSecret.utf8))
        let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: key)
        let signatureSegment = base64URLEncode(Data(signature))
        return "\(signingInput).\(signatureSegment)"
    }

    public static func verifyAndDecode(_ token: String, apiSecret: String) throws -> LiveKitJWTClaims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw STTProviderError.protocolError(code: nil, message: "Invalid JWT format")
        }
        let signingInput = "\(parts[0]).\(parts[1])"
        let key = SymmetricKey(data: Data(apiSecret.utf8))
        let expectedSig = Data(HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: key))
        guard let providedSig = base64URLDecode(String(parts[2])),
              providedSig == expectedSig else {
            throw STTProviderError.httpStatus(401)
        }
        guard let payloadData = base64URLDecode(String(parts[1])) else {
            throw STTProviderError.protocolError(code: nil, message: "Invalid JWT payload")
        }
        return try JSONDecoder().decode(LiveKitJWTClaims.self, from: payloadData)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ segment: String) -> Data? {
        var base64 = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}
