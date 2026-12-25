import CalendarCore
import Foundation
import Synchronization
import Testing

@testable import AuditLog

@Suite(.timeLimit(.minutes(1))) struct PrivateFileTests {
    private let folder: TestFolder
    private let calls = FaultyCalls()
    private let file: PrivateFile

    init() throws {
        folder = try TestFolder()
        file = PrivateFile(folder: folder.path, name: "logins", limit: 40_000, calls: calls)
    }

    private func problem(_ body: () throws(PrivateFileError) -> Void) -> PrivateFileError? {
        do throws(PrivateFileError) {
            try body()
            return nil
        } catch {
            return error
        }
    }
    private func readProblem() -> PrivateFileError? { problem { () throws(PrivateFileError) in _ = try file.read() } }
    private func replace(_ text: String) -> PrivateFileError? { problem { () throws(PrivateFileError) in try file.replace(with: Array(text.utf8)) } }

    @Test func writingAndReading() throws {
        #expect(try file.read() == nil)
        let long = String(repeating: "x", count: 40_000)
        for text in ["one", long, ""] {
            #expect(replace(text) == nil)
            #expect(try file.read() == Array(text.utf8))
        }
        #expect(try folder.names == ["logins"])
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path("logins"))[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(replace(long + "x") == .tooLarge(limit: 40_000))
        try folder.write(long + "x", to: "logins")
        #expect(readProblem() == .tooLarge(limit: 40_000))
    }

    @Test func changing() throws {
        #expect(replace("one") == nil)
        _ = try file.change { (old) throws(Never) in old.map { $0 + Array(" two".utf8) } }
        #expect(try folder.text("logins") == "one two")
        // Leaving it, and a problem of the caller, change nothing.
        _ = try file.change { (_) throws(Never) in nil }
        let result = try file.change { (_) throws(CancellationError) in throw CancellationError() }
        if case .success = result { #expect(Bool(false)) }
        #expect(try folder.text("logins") == "one two")
    }

    /// Another process, here another open folder, changes something in it.
    private func lockingFolder() -> Descriptor {
        let other = Descriptor(raw: open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        #expect(flock(other.raw, LOCK_EX | LOCK_NB) == 0)
        return other
    }

    /// A program that starts during a change gets a copy of the open folder, and with it the lock.
    @Test func aCopyOfTheFolderDoesNotKeepTheLock() throws {
        var copy: Int32 = -1
        _ = try file.change { (_) throws(Never) in
            for number in Int32(3)..<256 {
                var one = stat(), two = stat()
                if fstat(number, &one) == 0, stat(folder.path, &two) == 0, one.st_ino == two.st_ino, one.st_dev == two.st_dev { copy = dup(number); break }
            }
            return Array("one".utf8)
        }
        #expect(copy >= 0)
        defer { close(copy) }
        #expect(replace("two") == nil)
    }

    @Test func waitingForAnotherProcess() async throws {
        do {
            let other = lockingFolder()
            #expect(replace("one") == .inUse)
            _ = consume other
        }
        let attempts = Mutex(0)
        let file = file
        let held = Mutex<Int32>(open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        #expect(held.withLock { flock($0, LOCK_EX | LOCK_NB) } == 0)
        try await whenFree { () throws(FileProblem) in
            // It is free from the third attempt on.
            if attempts.withLock({ $0 += 1; return $0 }) == 3 { held.withLock { _ = close($0) } }
            do throws(PrivateFileError) { try file.replace(with: Array("one".utf8)) } catch { throw FileProblem(file: error) }
        }
        #expect(attempts.withLock { $0 } == 3)
        #expect(try folder.text("logins") == "one")
    }

    private struct FileProblem: PrivateFileUserError {
        let file: PrivateFileError
        var isInUse: Bool { file == .inUse }
    }

    @Test func onlyAPrivateFileInAPrivateFolder() throws {
        #expect(replace("secret") == nil)
        for mode in [0o640, 0o604, 0o620] {
            try folder.setMode(mode, of: folder.path("logins"))
            #expect(readProblem() == .fileNotPrivate && replace("new") == .fileNotPrivate)
        }
        try folder.setMode(0o600, of: folder.path("logins"))
        for mode in [0o750, 0o701, 0o711] {
            try folder.setMode(mode, of: folder.path)
            #expect(readProblem() == .folderNotPrivate && replace("new") == .folderNotPrivate)
        }
        try folder.setMode(0o700, of: folder.path)
        #expect(try folder.text("logins") == "secret")

        try FileManager.default.linkItem(atPath: folder.path("logins"), toPath: folder.path("second"))
        #expect(readProblem() == .fileNotPrivate)
        try FileManager.default.removeItem(atPath: folder.path("second"))
        try FileManager.default.moveItem(atPath: folder.path("logins"), toPath: folder.path("real"))
        try FileManager.default.createSymbolicLink(atPath: folder.path("logins"), withDestinationPath: folder.path("real"))
        #expect(readProblem() == .fileNotPrivate)
        try FileManager.default.removeItem(atPath: folder.path("logins"))
        try FileManager.default.createDirectory(atPath: folder.path("logins"), withIntermediateDirectories: false)
        #expect(readProblem() == .fileNotPrivate)
    }

    #if canImport(Darwin)
    @Test func accessListsCount() throws {
        #expect(replace("secret") == nil)
        try setAccessList("allow:read", of: folder.path("logins"))
        #expect(readProblem() == .fileNotPrivate)
        try setAccessList(nil, of: folder.path("logins"))
        #expect(readProblem() == nil)
        try setAccessList("allow:read", of: folder.path)
        #expect(readProblem() == .folderNotPrivate)
        try setAccessList(nil, of: folder.path)
    }
    #endif

    /// Whatever goes wrong, there is the old file or the new one, and nothing else.
    @Test func aFailureLeavesTheOldFile() throws {
        #expect(replace("old") == nil)
        for change: (inout FaultyCalls.Faults) -> Void in [{ $0.room = 2 }, { $0.syncFails = true }, { $0.renamesLeft = 0 }] {
            calls.set(change)
            #expect(replace("new text") != nil)
            #expect(try folder.text("logins") == "old" && folder.names == ["logins"])
            calls.set { $0 = .init() }
        }
        // What a crash left is removed.
        try folder.write("half", to: "logins.new")
        calls.set { $0.longestWrite = 3 }
        #expect(replace("new text") == nil)
        #expect(try folder.text("logins") == "new text" && folder.names == ["logins"])
    }
}

@Suite struct OutputLogTests {
    /// Two files at most, each below the limit, and no line that breaks another.
    @Test func neverOverTheLimit() throws {
        let folder = try TestFolder()
        let log = OutputLog(folder: folder.path, sizeLimit: 1000, now: { Instant(secondsSince1970: 1_811_900_000) })
        for number in 0..<60 { log.write("line \(number)\n" + String(repeating: "x", count: number * 10)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(files == ["service.log", "service.log.1"])
        for file in files { #expect(try Data(contentsOf: URL(filePath: folder.path(file))).count < 1000) }
        let lines = try folder.text("service.log").split(separator: "\n")
        #expect(lines.last?.hasPrefix("2027-06-02T") == true && lines.last?.contains("+00:00 line 59 xxx") == true, "\(lines)")
    }
}
