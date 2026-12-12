import Foundation
import Network
import Security
import VoiceDraftCore

/// Pure in-memory TLS 1.2+ identity generator for ephemeral LANShare sessions.
/// Never touches any Login/System Keychain or prompts for Touch ID.
public final class EphemeralLANShareTLSIdentity: @unchecked Sendable {
    public let tlsOptions: NWProtocolTLS.Options
    public let certificateDER: Data
    public let sha256Fingerprint: String

    private init(tlsOptions: NWProtocolTLS.Options, certificateDER: Data, sha256Fingerprint: String) {
        self.tlsOptions = tlsOptions
        self.certificateDER = certificateDER
        self.sha256Fingerprint = sha256Fingerprint
    }

    public static func create(
        commonName: String = "localhost",
        additionalIPv4Addresses: [String] = [],
        lifetime: TimeInterval = 600
    ) throws -> EphemeralLANShareTLSIdentity {
        let material = try EphemeralX509CertificateBuilder.generate(
            commonName: commonName,
            additionalIPv4Addresses: additionalIPv4Addresses,
            lifetime: lifetime
        )

        var keyBytes = material.x963PrivateKeyData
        defer { BYOKCredentialsCodec.wipe(&keyBytes) }

        let keyAttributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateWithData(keyBytes as CFData, keyAttributes as CFDictionary, &cfError) else {
            throw LANShareError.tlsIdentityRequired
        }
        guard let certificate = SecCertificateCreateWithData(nil, material.certificateDER as CFData) else {
            throw LANShareError.tlsIdentityRequired
        }
        guard let secIdentity = SecIdentityCreate(nil, certificate, privateKey) else {
            throw LANShareError.tlsIdentityRequired
        }
        guard let protocolIdentity = sec_identity_create(secIdentity) else {
            throw LANShareError.tlsIdentityRequired
        }

        let options = NWProtocolTLS.Options()
        let securityOptions = options.securityProtocolOptions
        sec_protocol_options_set_local_identity(securityOptions, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv12)

        return EphemeralLANShareTLSIdentity(
            tlsOptions: options,
            certificateDER: material.certificateDER,
            sha256Fingerprint: material.sha256Fingerprint
        )
    }

    public func makePinnedURLSessionDelegate() -> URLSessionDelegate {
        PinnedCertificateURLSessionDelegate(expectedCertificateDER: certificateDER)
    }
}

private final class PinnedCertificateURLSessionDelegate: NSObject, URLSessionDelegate, Sendable {
    private let expectedCertificateDER: Data

    init(expectedCertificateDER: Data) {
        self.expectedCertificateDER = expectedCertificateDER
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let leafDER = SecCertificateCopyData(leaf) as Data
        if LANSharePINAuthenticator.constantTimeEqual(leafDER, expectedCertificateDER) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
