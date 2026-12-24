import PhotonCalendar
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

switch Array(CommandLine.arguments.dropFirst()) {
case ["--version"]:
    print("photoncalendar \(PhotonCalendar.version)")
default:
    print("usage: photoncalendar --version")
    print("Nothing else works yet. See docs/PLAN.md.")
    exit(2)
}
