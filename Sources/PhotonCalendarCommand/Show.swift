#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Prints at once, also into a pipe, where somebody may wait for the address.
///
/// `fflush(nil)` means all output. With Glibc, Swift 6 doesn't allow the variable `stdout`.
func show(_ words: String = "", terminator: String = "\n") {
    print(words, terminator: terminator)
    fflush(nil)
}
