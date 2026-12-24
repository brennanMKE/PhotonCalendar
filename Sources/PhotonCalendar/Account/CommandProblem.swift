/// Why a command didn't do what it should, in words for the owner. Never has a secret in it.
package struct CommandProblem: Error, Equatable, CustomStringConvertible {
    package let description: String
    package init(_ words: String) { description = words }
}
