package import CalendarCore
import Synchronization

/// `service.log`: what a service has to say when nobody watches. It is in PhotonCalendar's folder and as private as everything there.
///
/// It is replaced when it is full, and one old file is kept. Every call blocks.
package final class OutputLog: Sendable {
    /// Of one file, in bytes.
    static let sizeLimit = 1024 * 1024

    private let file: Mutex<AuditFile>
    private let now: @Sendable () -> Instant

    package convenience init(folder: String, now: @escaping @Sendable () -> Instant) { self.init(folder: folder, sizeLimit: Self.sizeLimit, now: now) }

    init(folder: String, sizeLimit: Int, now: @escaping @Sendable () -> Instant) {
        file = Mutex(AuditFile(folder: folder, name: "service.log", sizeLimit: sizeLimit, filesKept: 1, calls: SystemFileCalls()))
        self.now = now
    }

    /// Fails if nothing could be written.
    package func check() throws(AuditLogError) { try file.withLock { file throws(AuditLogError) in try file.append([], forceToDisk: false) } }

    /// Adds a line with the date. If that fails, for example because the disk is full, the line is lost: nobody could be told.
    package func write(_ text: String) {
        // On one line, and not larger than the file.
        let words = text.utf8.prefix(16 * 1024).map { $0 < 0x20 ? 0x20 : $0 }
        let line = Array("\(InternetTime.text(now(), in: .utc) ?? "") ".utf8) + words + [0x0A]
        file.withLock { file in try? file.append(line, forceToDisk: false) }
    }
}
