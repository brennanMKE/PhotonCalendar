// Follows PhotonMail's Sources/PhotonMailCommand/PhotonMailCommand.swift at 6f7f440.

import AgentInterface
import CalendarCore
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import PhotonCalendar

/// The `photoncalendar` command.
@main
struct PhotonCalendarCommand {
    enum Command: Equatable {
        case version
        case serve(port: UInt16)
        case check(folder: String)
        case key

        /// Nil for arguments that aren't a command.
        init?(_ arguments: [String]) {
            if arguments == ["--version"] {
                self = .version
            } else if arguments == ["key"] {
                self = .key
            } else if arguments.count == 2, arguments[0] == "check", !arguments[1].hasPrefix("-") {
                self = .check(folder: arguments[1])
            } else if arguments.count == 3, arguments[0] == "serve", arguments[1] == "--port", let port = UInt16(arguments[2]) {
                self = .serve(port: port)
            } else {
                return nil
            }
        }
    }

    static let usage = """
        usage: photoncalendar serve --port <port>   try it on 127.0.0.1 with an invented calendar; 0 picks a free port
               photoncalendar check <folder>        explain the photoncalendar.json in that folder; changes nothing
               photoncalendar key                   make a key for an agent
               photoncalendar --version

        serve prints a key that works until it stops. Send it with every request: Authorization: Bearer <key>
        There is no real calendar yet. See docs/CONFIGURATION.md and docs/PLAN.md.
        """

    static func main() async {
        // The output may be a pipe, and whoever reads it waits for the address.
        setvbuf(stdout, nil, _IOLBF, 0)
        switch Command(Array(CommandLine.arguments.dropFirst())) {
        case nil:
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(2)
        case .version:
            print("photoncalendar \(PhotonCalendar.version)")
        case .check(let folder):
            do {
                let report = try await blocking { try OwnFolder(folder).report() }
                print(report.text, terminator: "")
                exit(report.isUsable ? 0 : 1)
            } catch {
                FileHandle.standardError.write(Data("photoncalendar: The folder can't be used: \(error)\n".utf8))
                exit(1)
            }
        case .key:
            let key = AgentToken.random()
            print("""
                Give this key to one agent, and to nobody else. It is shown only now:

                \(key.reveal())

                Add this to the agent's "keys" in photoncalendar.json, with an id of your choice:

                {"id": "laptop", "sha256": "\(key.hash)"}
                """)
        case .serve(let port):
            do {
                try await tryOut(on: .byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: port)))) { print($0) }
            } catch {
                FileHandle.standardError.write(Data("photoncalendar: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    /// Serves an invented calendar, and nothing else, until SIGINT or SIGTERM.
    /// - Parameter say: shows one line.
    static func tryOut(on listener: ServerListener, say: @escaping @Sendable (String) -> Void) async throws {
        let zone = Zone(TimeZone.current.identifier) ?? .utc
        let trial = try Trial(zone: zone) { say("audit: \($0)") }
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            trial.calendar
            NotFoundHandler()
        }
        let signals = try StopSignals()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signals.stop() }
                try await server.run()
            }
            group.addTask { if await signals.wait() != nil { server.requestShutdown() } }
            group.addTask { [key = trial.key] in
                // If the server can't start, `run` throws the reason.
                guard let addresses = try? await server.waitUntilRunning() else { return }
                // The only place that shows a key. It is in no file, and useless after this run.
                say("key for this run: \(key.reveal())")
                for address in addresses { say("listening on \(address), for MCP at /calendar/mcp") }
            }
            try await group.waitForAll()
        }
    }
}
