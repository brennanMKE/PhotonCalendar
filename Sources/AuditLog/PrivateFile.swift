// Follows PhotonMail's Sources/PhotonMail/Configuration/PasswordFile.swift at 6f7f440. Security fixes go to both.

import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package enum PrivateFileError: Error, Sendable, Hashable, CustomStringConvertible {
    package enum Step: Sendable, Hashable { case openFolder, open, inspect, lock, remove, create, read, write, forceToDisk, rename }

    case folderNotPrivate
    case fileNotPrivate
    case tooLarge(limit: Int)
    /// Another process is changing it.
    case inUse
    case system(Step, code: Int32)
    /// The new file is in place, but may not be on the disk.
    case uncertain(code: Int32)

    package var description: String {
        switch self {
        case .folderNotPrivate:
            "its folder must be a real folder of the user that runs PhotonCalendar, without access for others; try chmod 700, and chmod -N on macOS"
        case .fileNotPrivate:
            "it must be an ordinary file of the user that runs PhotonCalendar, without access for others; try chmod 600, and chmod -N on macOS"
        case .tooLarge(let limit): "it is larger than \(limit) bytes"
        case .inUse: "another command is changing it; try again"
        case .system(let step, let code): "\(String(cString: strerror(code))) (\(step))"
        case .uncertain(let code): "it was changed, but may not be on the disk yet: \(String(cString: strerror(code)))"
        }
    }
}

/// An error that may only mean that another process is changing a file in the same folder.
package protocol PrivateFileUserError: Error {
    var isInUse: Bool { get }
}

/// Runs `change`, which blocks and changes a ``PrivateFile``. If another process does the same just now, it tries again for half a second.
/// Nothing was read or written then.
package func whenFree<Value: Sendable, Failure: PrivateFileUserError>(
    _ change: @escaping @Sendable () throws(Failure) -> Value
) async throws(Failure) -> Value {
    var attempts = 0
    while true {
        do throws(Failure) { return try await blocking(change) } catch {
            attempts += 1
            guard error.isInUse, attempts < 20 else { throw error }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// A small file that only this user can read, such as the one with the login. Every call blocks.
///
/// It is always replaced as a whole and in one step, so a crash leaves the old one or the new one. If the file or its
/// folder isn't private, it isn't used at all. No error has anything that is in the file.
package struct PrivateFile: Sendable {
    package let folder: String
    package let name: String
    private let limit: Int
    private let calls: any FileCalls

    /// Becomes ``name`` once it is complete. What a crash leaves of it is removed by the next change.
    private var newName: String { name + ".new" }

    /// - Parameter limit: most bytes.
    package init(folder: String, name: String, limit: Int, calls: any FileCalls = SystemFileCalls()) {
        self.folder = folder
        self.name = name
        self.limit = limit
        self.calls = calls
    }

    /// Nil if there is no such file.
    package func read() throws(PrivateFileError) -> [UInt8]? { try read(in: openFolder()) }

    /// Changes the file, while no other process can.
    /// - Parameter edit: gets what is in the file, and returns what is to be in it, or `nil` to leave it as it is.
    package func change<Failure: Error>(
        _ edit: ([UInt8]?) throws(Failure) -> [UInt8]?
    ) throws(PrivateFileError) -> Result<Void, Failure> {
        let folder = try openFolder()
        // Never waits. Only changes of files here lock the folder.
        guard flock(folder.raw, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            throw code == EWOULDBLOCK ? .inUse : .system(.lock, code: code)
        }
        // Closing the folder isn't enough: a program that starts meanwhile has it open for a moment too, and would keep the lock.
        defer { _ = flock(folder.raw, LOCK_UN) }
        try removeNew(in: folder)
        let old = try read(in: folder), new: [UInt8]?
        do throws(Failure) { new = try edit(old) } catch { return .failure(error) }
        guard let new else { return .success(()) }
        guard new.count <= limit else { throw .tooLarge(limit: limit) }
        do throws(PrivateFileError) {
            try write(new, in: folder)
        } catch {
            if case .uncertain = error { throw error }
            try? removeNew(in: folder)
            throw error
        }
        return .success(())
    }

    /// Puts `bytes` in place of whatever is there.
    package func replace(with bytes: [UInt8]) throws(PrivateFileError) {
        _ = try change { (_) throws(Never) in bytes }
    }

    // MARK: Steps

    private func openFolder() throws(PrivateFileError) -> Descriptor {
        do {
            return try Descriptor(privateFolder: folder, forbidden: 0o077)
        } catch {
            switch error {
            case .notPrivate: throw .folderNotPrivate
            case .cannotOpen(let code): throw .system(.openFolder, code: code)
            case .cannotInspect(let code): throw .system(.inspect, code: code)
            }
        }
    }

    private func read(in folder: borrowing Descriptor) throws(PrivateFileError) -> [UInt8]? {
        // Without waiting, or opening a named pipe would hang.
        let raw = openat(folder.raw, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard raw >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw code == ELOOP ? .fileNotPrivate : .system(.open, code: code)
        }
        let file = Descriptor(raw: raw)
        guard file.isPrivateFile(try status(of: file)) else { throw .fileNotPrivate }
        // One more than allowed, to see whether there is more.
        var bytes: [UInt8] = [], piece = [UInt8](repeating: 0, count: 16 * 1024)
        while bytes.count <= limit {
            let count = pread(file.raw, &piece, piece.count, off_t(bytes.count))
            if count == 0 { return bytes }
            if count > 0 { bytes += piece[..<count] } else if errno != EINTR { throw .system(.read, code: errno) }
        }
        throw .tooLarge(limit: limit)
    }

    private func write(_ bytes: [UInt8], in folder: borrowing Descriptor) throws(PrivateFileError) {
        let raw = openat(folder.raw, newName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard raw >= 0 else { throw .system(.create, code: errno) }
        let file = Descriptor(raw: raw)
        // Before there is anything secret in it. The umask may have taken away too much.
        guard fchmod(file.raw, 0o600) == 0 else { throw .system(.create, code: errno) }
        guard file.isPrivateFile(try status(of: file)) else { throw .fileNotPrivate }
        var count = 0
        while count < bytes.count {
            let more = try step(.write) { () throws(SystemError) in try calls.write(bytes[count...], to: file.raw) }
            guard more > 0 else { throw .system(.write, code: EIO) }
            count += more
        }
        try step(.forceToDisk) { () throws(SystemError) in try calls.forceToDisk(file.raw, in: folder.raw) }
        try step(.rename) { () throws(SystemError) in try calls.rename(newName, to: name, in: folder.raw) }
        do throws(SystemError) { try calls.forceToDisk(file.raw, in: folder.raw) } catch { throw .uncertain(code: error.code) }
    }

    /// Part of a new file that a crash left. It may have a secret in it.
    private func removeNew(in folder: borrowing Descriptor) throws(PrivateFileError) {
        if unlinkat(folder.raw, newName, 0) != 0, errno != ENOENT { throw .system(.remove, code: errno) }
    }

    private func status(of file: borrowing Descriptor) throws(PrivateFileError) -> stat {
        do { return try file.status() } catch { throw .system(.inspect, code: error.code) }
    }

    private func step<T>(_ step: PrivateFileError.Step, _ body: () throws(SystemError) -> T) throws(PrivateFileError) -> T {
        do { return try body() } catch { throw .system(step, code: error.code) }
    }
}
