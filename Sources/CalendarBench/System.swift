// From PhotonMail's Sources/MailBench/System.swift at 88f54cd, shortened.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// What the operating system says about this machine and process.
enum System {
    static var description: String {
        var name = utsname()
        uname(&name)
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return "\(processor), \(cores) cores, \(text(name.sysname)) \(text(name.release))"
    }

    static var cores: Int { Int(sysconf(Int32(_SC_NPROCESSORS_ONLN))) }

    private static var processor: String {
        #if canImport(Darwin)
        var bytes = [UInt8](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "unknown processor" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        #else
        return "unknown processor"
        #endif
    }

    /// Running programs, averaged over 1, 5 and 15 minutes.
    static var load: [Double] {
        var values = [0.0, 0, 0]
        getloadavg(&values, 3)
        return values
    }
}
