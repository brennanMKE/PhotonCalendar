// Follows PhotonMail's Sources/PhotonMailCommand/{CertificateFiles,TLSSupport,ConfiguredServer}.swift at 6f7f440. Security fixes go to both.

import ACME
import Foundation
import HTTPCore
import HTTPServer
import NetworkTransport
import PhotonCalendar

/// Answers other computers, over HTTPS only. If one exists, its certificate and key work, and nothing listens yet.
///
/// The key stays in memory: nothing here uses the Keychain. No message has anything that is in the files, or an error of a
/// library that may repeat it.
struct HTTPS: Sendable {
    #if canImport(Network) || OpenSSL
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    /// How often ``watch(clock:report:)`` looks at the files. A renewal comes weeks before the old certificate ends, so this only has
    /// to be soon enough for somebody who waits for it.
    static let interval = Duration.seconds(60)

    private struct Loaded: Sendable {
        let files: OwnFolder.HTTPSFiles
        let identity: TLSIdentity
        let end: Date
    }

    private let folder: OwnFolder
    private let place: Configuration.HTTPS
    private let port: UInt16
    private let now: @Sendable () -> Date
    private let first: Loaded
    private let store: TLSIdentityStore

    /// Nil if the configuration is for this computer only.
    init?(_ folder: OwnFolder, _ configuration: Configuration, now: @escaping @Sendable () -> Date = { Date() }) async throws {
        guard let place = configuration.https else { return nil }
        // Never without TLS instead.
        guard Self.isAvailable else { throw CommandProblem("This build has no HTTPS, so it can't answer other computers. Remove \"https\" from the configuration.") }
        // The reader of the configuration checked this. Once more, because it matters most.
        guard !place.names.isEmpty, configuration.agents.contains(where: { !$0.keys.isEmpty }) else {
            throw CommandProblem("Other computers aren't answered without a name and a key that works.")
        }
        (self.folder, self.place, port, self.now) = (folder, place, configuration.port, now)
        do { first = try await blocking { try Self.load(folder, place.names, now()) } } catch { throw CommandProblem("Other computers can't be answered: \(error).") }
        store = TLSIdentityStore(first.identity)
    }

    /// When the certificate ends that was there at the start.
    var end: Date { first.end }

    func listener() -> ServerListener {
        // Agents send their keys here. With reuse, macOS lets this start on a port that another program has at a wider or narrower
        // address, and that program could get them. So the port can stay taken for about 30 seconds after a stop.
        let tcp = TCPConfiguration(allowLocalEndpointReuse: false)
        #if canImport(Network)
        return .byteStream(name: "https") { bind in
            try TCPListener(
                configuration: .init(host: place.address, port: port, tcp: tcp), tls: TLSConfiguration(identityStore: store, alpn: bind.alpnTokens))
        }
        #elseif OpenSSL
        return .byteStream(name: "https") { bind in
            try TLSSocketListener(
                configuration: .init(host: place.address, port: port, tcp: tcp), tls: TLSConfiguration(identityStore: store, alpn: bind.alpnTokens))
        }
        #else
        // Not reached, because `init` throws first.
        return .byteStream(name: "https") { _ -> BSDSocketListener in throw CommandProblem("This build has no HTTPS.") }
        #endif
    }

    /// Looks at the files again and again until it is cancelled. New connections use a new certificate, and open ones go on. If the
    /// files can't be used, the old one stays, and `report` is told once. The two files aren't replaced in the same moment, so this
    /// can pass.
    func watch<C: Clock>(clock: C, report: @Sendable (String) -> Void) async where C.Duration == Duration {
        var inUse = first.files, reported = ""
        while (try? await clock.sleep(for: Self.interval)) != nil {
            do {
                let new = try await blocking { [inUse] () throws -> Loaded? in
                    // Nil if nothing has changed.
                    try folder.httpsFiles() == inUse ? nil : Self.load(folder, place.names, now())
                }
                reported = ""
                guard let new else { continue }
                store.replace(with: new.identity)
                inUse = new.files
                report("New connections use the new certificate, valid until \(new.end).")
            } catch {
                let problem = "\(error)"
                if problem != reported { report("The old certificate stays in use, because the new files can't be used: \(problem).") }
                reported = problem
            }
        }
    }

    // MARK: Reading the files. This blocks.

    private static func load(_ folder: OwnFolder, _ names: [String], _ now: Date) throws(CommandProblem) -> Loaded {
        func wrong(_ words: String) -> CommandProblem { CommandProblem("\(OwnFolder.certificateName): \(words)") }
        func wrongKey(_ words: String) -> CommandProblem { CommandProblem("\(OwnFolder.privateKeyName): \(words)") }
        let files = try folder.httpsFiles()
        guard let blocks = try? PEM.decodeAll(String(decoding: files.certificate, as: UTF8.self)) else {
            throw wrong("there is no certificate in PEM form in it, or it is damaged")
        }
        guard !blocks.contains(where: { $0.label.hasSuffix("PRIVATE KEY") }) else { throw wrong("it has a private key in it too; keep that only in \(OwnFolder.privateKeyName)") }
        let chain = blocks.filter { $0.label == "CERTIFICATE" }.map(\.der)
        guard let leaf = chain.first, let info = try? CertificateInfo(der: leaf) else { throw wrong("there is no certificate in PEM form in it, or it is damaged") }
        let crypto = ACMECrypto.platform
        guard let key = try? crypto.importKey(pem: String(decoding: files.privateKey, as: UTF8.self)) else {
            throw wrongKey("it must be one private key in PEM form, without a password: EC P-256, or RSA with 2048 bits")
        }
        guard key.subjectPublicKeyInfo == info.subjectPublicKeyInfo else { throw wrongKey("it doesn't belong to the first certificate in \(OwnFolder.certificateName)") }
        guard info.notBefore <= now else { throw wrong("it is valid only from \(info.notBefore)") }
        guard now < info.notAfter else { throw wrong("it was valid until \(info.notAfter)") }
        // The names are only letters, digits, "-" and ".".
        if let name = names.first(where: { !isCovered($0, by: info.names) }) { throw wrong("it isn't for the name \"\(name)\" in the configuration") }
        guard let identity = try? crypto.makeTLSIdentity(key: key, chain: chain) else { throw wrong("the system can't use it") }
        return Loaded(files: files, identity: identity, end: info.notAfter)
    }

    /// `*` stands for exactly one part, the first (RFC 9525 section 6.3).
    static func isCovered(_ name: String, by certificateNames: [String]) -> Bool {
        let parent = name.firstIndex(of: ".").map { name[$0...] }
        return certificateNames.contains { other in
            let other = other.lowercased()
            return other == name || (other.hasPrefix("*.") && other.dropFirst() == parent)
        }
    }
}
