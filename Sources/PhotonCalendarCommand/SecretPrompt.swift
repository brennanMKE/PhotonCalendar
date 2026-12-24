#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Asks for a secret in the terminal, without showing what is typed. From a pipe it reads one line. It blocks.
enum SecretPrompt {
    static func ask(_ words: String) -> String? {
        var old = termios()
        // Not a terminal, so nothing is shown anyway.
        guard tcgetattr(STDIN_FILENO, &old) == 0 else { return readLine() }
        print(words, terminator: " ")
        fflush(stdout)
        var hidden = old
        hidden.c_lflag &= ~tcflag_t(ECHO)
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &hidden) == 0 else { return nil }
        defer {
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &old)
            print()
        }
        return readLine()
    }
}
