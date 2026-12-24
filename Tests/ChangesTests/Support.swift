import AuditLog
import CalendarCore
import Foundation
import Synchronization

@testable import Changes

/// A private folder in `$TMPDIR`, deleted with its value.
final class TestFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/changes-\(UUID().uuidString)"

    init() throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    var file: String { path + "/" + ChangeLedger.name }
    func read() throws -> [UInt8] { Array(try Data(contentsOf: URL(fileURLWithPath: file))) }
    func write(_ bytes: [UInt8]) throws {
        try Data(bytes).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
    }
}

/// Real calls, which fail when asked to.
final class FailingCalls: FileCalls {
    private let isFull = Atomic(false)
    private let system = SystemFileCalls()

    func setFull(_ value: Bool) { isFull.store(value, ordering: .sequentiallyConsistent) }

    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        if isFull.load(ordering: .sequentiallyConsistent) { throw SystemError(code: 28) }
        return try system.write(bytes, to: file)
    }
    func truncate(_ file: Int32, to size: Int64) throws(SystemError) { try system.truncate(file, to: size) }
    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) { try system.rename(name, to: newName, in: folder) }
    /// Not really, because it takes long and no test cuts the power. `PrivateFileTests` use the real one.
    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) {}
}

/// A machine's clock that only moves when told to.
final class TestClock: Sendable {
    private let reading = Mutex(LedgerClock.Reading(boot: [1], elapsed: 1000, wall: 1_811_900_000))

    var clock: LedgerClock { LedgerClock { self.reading.withLock { $0 } } }
    func pass(minutes: Int) { reading.withLock { $0.elapsed += Int64(minutes) * 60_000; $0.wall += Int64(minutes) * 60 } }
    /// The date is set, by hand or from outside.
    func setDate(byHours hours: Int) { reading.withLock { $0.wall += Int64(hours) * 3600 } }
    func restart(offFor minutes: Int) {
        reading.withLock { $0 = .init(boot: [$0.boot[0] &+ 1], elapsed: 500, wall: $0.wall + Int64(minutes) * 60) }
    }
}
