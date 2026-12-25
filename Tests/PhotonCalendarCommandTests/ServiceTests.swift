import AuditLog
import CalendarCore
import Foundation
import HTTPTestSupport
import Testing

@testable import CalDAV
@testable import PhotonCalendar
@testable import PhotonCalendarCommand

/// The program that this build made: beside the test bundle, or in it on Linux, where the bundle is the folder of all products.
private var program: URL {
    get throws {
        var folder = Bundle(for: Marker.self).bundleURL
        while folder.path() != "/" {
            let program = folder.appending(path: "photoncalendar")
            if FileManager.default.isExecutableFile(atPath: program.path()) { return program }
            folder.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }
}
private final class Marker {}

/// What a service needs, with the real program in a private folder.
@Suite(.timeLimit(.minutes(1))) struct ServiceTests {
    private func run(_ body: (String) async throws -> Void) async throws {
        let path = FileManager.default.temporaryDirectory.path + "/service-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await body(path)
    }

    /// `install.sh` writes the first configuration in this way.
    @Test func theFirstConfiguration() async throws {
        try await run { path in
            let first = try await ChildProcess.run(program, ["create-configuration", path])
            #expect(first.status == 0, "\(first.stderr)")
            let file = path + "/photoncalendar.json", text = try String(contentsOfFile: file, encoding: .utf8)
            #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
            let check = try await ChildProcess.run(program, ["check", path])
            #expect(check.status == 0 && check.stdout.contains("There are no agents"), "\(check.stdout)")
            // Never a second time.
            let second = try await ChildProcess.run(program, ["create-configuration", path])
            #expect(second.status == 1 && second.stderr.contains("already"))
            #expect(try String(contentsOfFile: file, encoding: .utf8) == text)
            try FileManager.default.removeItem(atPath: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: path)
            let open = try await ChildProcess.run(program, ["create-configuration", path])
            #expect(open.status == 1 && !FileManager.default.fileExists(atPath: file))
        }
    }

    @Test func aServiceSaysEverythingInItsLog() async throws {
        try await run { path in
            func log() -> String { (try? String(contentsOfFile: path + "/service.log", encoding: .utf8)) ?? "" }
            func write(_ text: String) throws {
                try Data(text.utf8).write(to: URL(filePath: path + "/photoncalendar.json"))
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path + "/photoncalendar.json")
            }
            try write("{")
            let wrong = try await ChildProcess.run(program, ["serve", path, "--log"])
            #expect(wrong.status == 1 && wrong.stdout.isEmpty && wrong.stderr.isEmpty && log().contains("+00:00 photoncalendar.json has mistakes"), "\(log())")

            // No agent, so nothing ever asks this server.
            try write("""
                {"version": 1, "port": 0, "timeZone": "Europe/Berlin", "calendars": {}, "knownPeople": [], "roles": {}, "agents": {},
                 "caldav": {"account": "alex@example.com", "server": "https://dav.example.com/", "user": "alex", "othersWrite": []}}
                """)
            guard case .calDAV(let owner)? = try OwnFolder(path).check().configuration?.provider else { Issue.record("No account"); return }
            try OwnFolder(path).password.store(password: "secret", for: owner)
            #if canImport(Network)
            let child = try ChildProcess(executable: program, arguments: ["serve", path, "--log"])
            defer { child.kill() }
            while !log().contains("+00:00 listening on 127.0.0.1:") { try await Task.sleep(for: .milliseconds(5)) }
            child.signal(SIGTERM)
            // The system starts it again only after an error.
            #expect(try await child.waitForExit(timeout: .seconds(10)) == 0)
            #expect(child.stdout.isEmpty && child.stderr.isEmpty)
            #endif
            #expect(!log().contains("secret"))

            // Without its log it doesn't start, and the reason is on the terminal.
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path + "/service.log")
            let nowhere = try await ChildProcess.run(program, ["serve", path, "--log"])
            #expect(nowhere.status == 1 && nowhere.stderr.contains("The log can't be written"))
        }
    }

    /// Changes this test program, but only to more.
    @Test func moreFilesMayBeOpen() {
        func limit() -> rlimit {
            var limit = rlimit()
            getrlimit(PhotonCalendarCommand.openFiles, &limit)
            return limit
        }
        let before = limit()
        PhotonCalendarCommand.raiseFileLimit(to: before.rlim_cur + 1)
        #expect(limit().rlim_cur == min(before.rlim_cur + 1, before.rlim_max))
        PhotonCalendarCommand.raiseFileLimit(to: 1)
        #expect(limit().rlim_cur >= before.rlim_cur)
    }
}
