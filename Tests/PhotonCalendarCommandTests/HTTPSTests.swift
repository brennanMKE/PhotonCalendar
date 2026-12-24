// Follows PhotonMail's Tests/PhotonMailCommandTests/ConfiguredServerTests.swift at 6f7f440.

import ACME
import AgentInterface
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import ProviderHTTP
import Synchronization
import Testing

@testable import CalDAV
@testable import PhotonCalendar
@testable import PhotonCalendarCommand

private let name = "calendar.example.com"

/// A certificate that nothing trusts, and its key. Both are only in memory and in a folder of the test.
private struct TestCertificate: Sendable {
    let der: [UInt8]
    let pem: String
    let key: String

    init(_ names: [String] = [name], from start: Date = Date() - 3600, to end: Date = Date() + 86_400) throws {
        let key = try ACMECrypto.platform.generateKey(.p256)
        der = try CertificateBuilder.make(
            subjectPublicKeyInfo: key.subjectPublicKeyInfo, names: names.map { SubjectAlternativeName($0) }, notBefore: start, notAfter: end, issuerKey: key)
        pem = PEM.encode(label: "CERTIFICATE", der: der)
        self.key = key.pemRepresentation
    }
}

private final class ServerFolder: Sendable {
    let folder = OwnFolder(FileManager.default.temporaryDirectory.path + "/https-\(UUID().uuidString)")
    let key = AgentToken.random()
    let revoked = AgentToken.random()

    init() throws {
        try FileManager.default.createDirectory(atPath: folder.path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(atPath: folder.path) }

    func write(_ text: String, to name: String, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: URL(filePath: folder.path + "/" + name))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path + "/" + name)
    }

    func write(_ certificate: TestCertificate) throws {
        try write(certificate.pem, to: "certificate.pem")
        try write(certificate.key, to: "private-key.pem")
    }

    /// On 127.0.0.1 only, although it is for other computers.
    func configuration(_ https: String = #""address": "127.0.0.1", "names": ["calendar.example.com"]"#) throws -> Configuration {
        let check = Configuration.check(Array("""
            {"version": 1, "port": 0, "timeZone": "Europe/Berlin", "https": {\(https)},
             "caldav": {"account": "alex@example.com", "server": "https://dav.example.com/", "user": "alex", "othersWrite": []},
             "calendars": {"personal": "home"}, "knownPeople": [],
             "roles": {"reader": {"actions": ["availability"], "calendars": ["personal"], "daysBack": 7, "daysAhead": 60}},
             "agents": {"helper": {"role": "reader", "keys": [{"id": "a", "sha256": "\(key.hash)"}, {"id": "b", "sha256": "\(revoked.hash)", "revoked": true}]}}}
            """.utf8))
        return try #require(check.configuration, "\(check.problems)")
    }

    func problem(now: Date = Date()) async throws -> String {
        let configuration = try configuration()
        do { _ = try await HTTPS(folder, configuration, now: { now }) } catch { return "\(error)" }
        return ""
    }
}

// The tests that need this aren't built on Linux, because PhotonHTTP has a TLS client only where Network.framework is.
#if canImport(Network)
/// A connection with TLS over loopback. It accepts exactly one certificate, without asking the system.
private struct TLSClient {
    let transport: TCPTransport

    init(port: UInt16, expecting certificate: TestCertificate) async throws {
        transport = try await TCPTransport.connect(
            host: "127.0.0.1", port: port, tls: TLSClientConfiguration(pinnedCertificate: certificate.der, serverName: name))
    }

    /// The status of one request. The connection stays open.
    func status(host: String = name, key: AgentToken?) async throws -> String {
        let authorization = key.map { "Authorization: Bearer \($0.reveal())\r\n" } ?? ""
        try await transport.send(ByteBuffer(bytes: "GET /calendar/status HTTP/1.1\r\nHost: \(host)\r\n\(authorization)\r\n".utf8), endOfStream: false)
        var bytes = ByteBuffer()
        // The whole body too, or its rest would be in front of the next response.
        while true {
            let parts = bytes.readableView.string(in: bytes).components(separatedBy: "\r\n\r\n")
            let length = parts[0].lowercased().components(separatedBy: "\r\n").first { $0.hasPrefix("content-length: ") }.flatMap { Int($0.dropFirst(16)) } ?? 0
            if parts.count > 1, parts[1].utf8.count >= length { return String(parts[0].dropFirst(9).prefix(3)) }
            let count = try await transport.receive(into: &bytes, maxLength: 4096)
            try #require(count > 0, "the connection ended")
        }
    }

    /// The same on a connection of its own.
    static func status(port: UInt16, expecting certificate: TestCertificate, host: String = name, key: AgentToken?) async throws -> String {
        let client = try await TLSClient(port: port, expecting: certificate)
        let status = try await client.status(host: host, key: key)
        await client.transport.close(.normal)
        return status
    }
}

private final class Reports: Sendable {
    private let texts = Mutex<[String]>([])
    func add(_ text: String) { texts.withLock { $0.append(text) } }
    func take() -> [String] {
        texts.withLock { texts in
            defer { texts = [] }
            return texts
        }
    }
}
#endif

@Suite(.timeLimit(.minutes(1))) struct HTTPSTests {
    @Test func whatItNeeds() async throws {
        let files = try ServerFolder(), good = try TestCertificate(), other = try TestCertificate()
        #expect(try await files.problem().contains("there is no certificate.pem in the folder"))
        try files.write(good.pem, to: "certificate.pem")
        #expect(try await files.problem().contains("there is no private-key.pem in the folder"))
        try files.write(good)
        #expect(try await files.problem() == "")
        for mode in [0o640, 0o604] {
            try files.write(good.key, to: "private-key.pem", mode: mode)
            #expect(try await files.problem().contains("private-key.pem: it must be an ordinary file"))
        }
        let label = "PRIVATE KEY", secret = "-----BEGIN \(label)-----\nhunter2\n-----END \(label)-----\n"
        for (certificate, key, message) in [
            (good.pem, other.key, "private-key.pem: it doesn't belong to the first certificate"), (good.pem, secret, "one private key in PEM form"), (good.pem, "", "one private key"),
            ("", good.key, "certificate.pem: there is no certificate in PEM form"), (secret, good.key, "there is no certificate in PEM form"),
            (good.pem + good.key, good.key, "it has a private key in it too"), (other.pem + good.pem, good.key, "doesn't belong to the first"),
        ] {
            try files.write(certificate, to: "certificate.pem")
            try files.write(key, to: "private-key.pem")
            let problem = try await files.problem()
            #expect(problem.contains(message) && !problem.contains("hunter2"), "\(problem)")
        }
        try files.write(good)
        #expect(try await files.problem(now: Date() - 7200).contains("it is valid only from"))
        #expect(try await files.problem(now: Date() + 100_000).contains("it was valid until"))
        try files.write(try TestCertificate(["other.example.com"]))
        #expect(try await files.problem().contains(#"it isn't for the name "calendar.example.com""#))
        try files.write(try TestCertificate(["*.example.com"]))
        #expect(try await files.problem() == "")
    }

    @Test func namesWithAStar() {
        for (name, other, isCovered) in [
            ("a.example.com", "A.example.com", true), ("a.example.com", "*.example.com", true), ("a.b.example.com", "*.example.com", false),
            ("example.com", "*.example.com", false), ("a.example.com", "*", false), ("a.example.com", "example.com", false),
        ] { #expect(HTTPS.isCovered(name, by: [other]) == isCovered, "\(name) \(other)") }
    }

    #if canImport(Network)
    /// Over a real port: who gets an answer, and a certificate that is renewed while a connection stays open.
    @Test func overHTTPS() async throws {
        let (old, new) = (try TestCertificate(), try TestCertificate())
        let files = try ServerFolder(), folder = files.folder, configuration = try files.configuration()
        try files.write(old)
        guard case .calDAV(let owner) = configuration.provider else { return }
        try folder.password.store(password: "secret", for: owner)
        let https = try #require(try await HTTPS(folder, configuration))
        // No request goes to a calendar here.
        let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: 9) }
        let serving = try await Serving(Account(folder: folder, configuration: configuration, client: client, now: { Instant(secondsSince1970: 1_811_900_000) })) { _ in }
        let server = Server(listeners: [https.listener()], protocols: [HTTP1()]) {
            serving.calendar
            NotFoundHandler()
        }
        let clock = ManualClock(), reports = Reports()
        /// Lets the files be looked at once, and gives what was reported.
        func look() async -> [String] {
            await clock.waitForSleeper(within: HTTPS.interval)
            clock.advance(by: HTTPS.interval)
            await clock.waitForSleeper(within: HTTPS.interval)
            return reports.take()
        }
        try await serving.whileRecording {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await server.run() }
                group.addTask { await https.watch(clock: clock) { reports.add($0) } }
                defer { group.cancelAll() }
                let port = try #require(try await server.waitUntilRunning().first?.port)
                func status(_ certificate: TestCertificate, host: String = name, _ key: AgentToken?) async throws -> String {
                    try await TLSClient.status(port: port, expecting: certificate, host: host, key: key)
                }
                // The calendar starts a moment after the server.
                while try await status(old, files.key) == "503" { await Task.yield() }
                for (host, key, expected) in [
                    ("\(name):\(port)", files.key, "200"), (name, nil, "401"), (name, .random(), "401"), (name, files.revoked, "401"),
                    ("other.example.com", files.key, "403"), ("192.0.2.1", files.key, "403"),
                ] as [(String, AgentToken?, String)] {
                    let status = try await status(old, host: host, key)
                    #expect(status == expected, "\(host)")
                }

                // Without TLS there is no answer at all.
                let plain = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
                try await plain.send(ByteBuffer(bytes: "GET /calendar/status HTTP/1.1\r\nHost: \(name)\r\n\r\n".utf8), endOfStream: false)
                var received = ByteBuffer()
                while let count = try? await plain.receive(into: &received, maxLength: 4096), count > 0 {}
                #expect(!received.readableView.string(in: received).contains("HTTP/1.1"))
                await plain.close(.abort)

                let open = try await TLSClient(port: port, expecting: old)
                #expect(try await open.status(key: files.key) == "200")
                #expect(await look() == [])
                // The certificate is replaced before its key: said once, and the old one stays.
                try files.write(new.pem, to: "certificate.pem")
                let problems = await look()
                #expect(problems.count == 1 && problems.first?.hasPrefix("The old certificate stays in use") == true, "\(problems)")
                #expect(await look() == [])
                #expect(try await status(old, files.key) == "200")
                try files.write(new.key, to: "private-key.pem")
                #expect(await look().first?.hasPrefix("New connections use the new certificate") == true)
                #expect(try await status(new, files.key) == "200")
                await #expect(throws: (any Error).self) { _ = try await TLSClient(port: port, expecting: old) }
                #expect(try await open.status(key: files.key) == "200")
                await open.transport.close(.normal)
                server.requestShutdown()
            }
        }
    }
    #endif
}
