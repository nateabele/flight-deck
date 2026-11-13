import CryptoKit
import Foundation
import X509

/// The guest's TLS listener for CLIs that speak only HTTPS to the proxy (codex): a CA made in
/// this process's memory for this turn, which signs one certificate for `fd-proxy` and is then
/// dropped. The guest gets the CA's certificate (for its bundle) and the listener's certificate
/// and key, through the setup's environment; the CA's key never leaves this process, and nothing
/// is written on the Mac.
enum TurnTLS {
    struct Minted { let ca: String; let certificate: String; let key: String }

    static func mint(now: Date = Date()) throws -> Minted {
        let caKey = P256.Signing.PrivateKey()
        let caName = try DistinguishedName { CommonName("Flight Deck agent proxy (one turn)") }
        let ca = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(caKey.publicKey),
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(2 * 86_400),
            issuer: caName, subject: caName, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true))
            },
            issuerPrivateKey: .init(caKey))
        let key = P256.Signing.PrivateKey()
        let leaf = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(key.publicKey),
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(2 * 86_400),
            issuer: caName, subject: try DistinguishedName { CommonName("fd-proxy") }, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([.dnsName("fd-proxy")])
            },
            issuerPrivateKey: .init(caKey))
        return Minted(ca: try ca.serializeAsPEM().pemString, certificate: try leaf.serializeAsPEM().pemString, key: key.pemRepresentation)
    }
}
