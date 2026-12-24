// Follows PhotonMail's Sources/PhotonMailCommand/PhotonMailCommand.swift at 6f7f440.

import AgentInterface
import AuditLog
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
        case tryOut(port: UInt16, showsStrangers: Bool)
        /// With `logs`, everything it says goes to the folder's `service.log`.
        case serve(folder: String, logs: Bool)
        case createConfiguration(folder: String)
        case signIn(folder: String)
        case signOut(folder: String)
        case createLedger(folder: String)
        case stop(folder: String)
        case check(folder: String)
        case key

        /// Nil for arguments that aren't a command.
        init?(_ arguments: [String]) {
            if arguments == ["--version"] {
                self = .version
            } else if arguments == ["key"] {
                self = .key
            } else if arguments.count == 2, !arguments[1].isEmpty, !arguments[1].hasPrefix("-") {
                switch arguments[0] {
                case "check": self = .check(folder: arguments[1])
                case "serve": self = .serve(folder: arguments[1], logs: false)
                case "create-configuration": self = .createConfiguration(folder: arguments[1])
                case "sign-in": self = .signIn(folder: arguments[1])
                case "sign-out": self = .signOut(folder: arguments[1])
                case "stop": self = .stop(folder: arguments[1])
                case "create-ledger": self = .createLedger(folder: arguments[1])
                default: return nil
                }
            } else if arguments.count == 3, arguments[0] == "serve", !arguments[1].isEmpty, !arguments[1].hasPrefix("-"), arguments[2] == "--log" {
                self = .serve(folder: arguments[1], logs: true)
            } else if arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--show-strangers"), arguments[0] == "serve",
                      arguments[1] == "--port", let port = UInt16(arguments[2]) {
                self = .tryOut(port: port, showsStrangers: arguments.count == 4)
            } else {
                return nil
            }
        }
    }

    static let usage = """
        usage: photoncalendar serve --port <port> [--show-strangers]
                                                    try it on 127.0.0.1 with an invented calendar; 0 picks a free port.
                                                    --show-strangers also shows an event with instructions for agents
               photoncalendar create-configuration <folder>
                                                    write a first photoncalendar.json there, without agents
               photoncalendar check <folder>        explain the photoncalendar.json in that folder; changes nothing
               photoncalendar key                   make a key for an agent
               photoncalendar sign-in <folder>      sign in at Google, or at your CalDAV server
               photoncalendar sign-out <folder>     end the login at Google, or forget the password
               photoncalendar create-ledger <folder>
                                                    make the ledger that counts changes, once, before agents may change events
               photoncalendar stop <folder>         stop all changes by agents, also while serve runs
               photoncalendar serve <folder> [--log]
                                                    let agents use your calendar; with --log, write to service.log in the
                                                    folder and not to the terminal
               photoncalendar --version

        With an invented calendar, serve prints a key that works until it stops.
        Agents send their key with every request: Authorization: Bearer <key>
        See docs/CONFIGURATION.md.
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
        case .tryOut(let port, let showsStrangers): await orExit { try await tryOut(on: listener(port), showsStrangers: showsStrangers) { print($0) } }
        case .createConfiguration(let folder):
            await orExit {
                do { try await blocking { try OwnFolder(folder).createConfiguration() } } catch { throw CommandProblem("No configuration was written: \(error)") }
                print("Change \(OwnFolder.configurationName) in the folder now. docs/CONFIGURATION.md describes it.")
            }
        case .serve(let folder, let logs):
            let log = logs ? OutputLog(folder: folder, now: now) : nil
            let say: @Sendable (String) -> Void = { if let log { log.write($0) } else { print($0) } }
            let complain: @Sendable (String) -> Void = { if let log { log.write($0) } else { Self.complain($0) } }
            do { try log?.check() } catch {
                Self.complain("The log can't be written: \(error)")
                exit(1)
            }
            raiseFileLimit()
            await orExit(complain) {
                let account = try await Account(folder: folder, now: now)
                let https = try await HTTPS(account.folder, account.configuration)
                let serving = try await Serving(account) { complain($0) }
                try await serving.whileRecording {
                    try await serve(serving.calendar, on: https?.listener() ?? listener(account.configuration.port), https: https, complain: complain) { addresses in
                        for address in addresses { say("listening on \(address)\(https == nil ? "" : " with HTTPS"), for MCP at /calendar/mcp") }
                        if let https { say("The certificate is valid until \(https.end).") }
                    }
                }
                await account.close()
            }
        case .signIn(let folder):
            await orExit {
                let account = try await Account(folder: folder, now: now)
                if case .calDAV = account.configuration.provider {
                    guard let password = await blocking({ SecretPrompt.ask("Password for this program at your CalDAV server (it isn't shown):") }) else {
                        throw CommandProblem("There was no password.")
                    }
                    let calendars = try await account.signIn(password: password)
                    print("You are signed in. The ids of your calendars, for \(OwnFolder.configurationName):\n")
                    for calendar in calendars { print("  \(calendar)") }
                    await account.close()
                    return
                }
                guard let secret = await blocking({ SecretPrompt.ask("Client secret of your app at Google (it isn't shown):") }) else {
                    throw CommandProblem("There was no client secret.")
                }
                try await signIn(to: account, secret: secret) { page in
                    print("Open this page in a browser on this computer, and sign in:\n\n\(page)\n")
                }
                print("You are signed in. Start it with: photoncalendar serve <folder>")
            }
        case .signOut(let folder):
            await orExit {
                try await Account(folder: folder, now: now).signOut()
                print("The login has ended.")
            }
        case .stop(let folder):
            await orExit {
                do { try await OwnFolder(folder).stopChanges() } catch { throw CommandProblem("Changes were NOT stopped: \(error). End photoncalendar serve instead.") }
                print("Agents can't change anything any more. They can still read.")
            }
        case .createLedger(let folder):
            await orExit {
                do { try await OwnFolder(folder).createLedger() } catch { throw CommandProblem("No ledger was made: \(error).") }
                print("The ledger is there, and has counted nothing yet.")
            }
        }
    }

    /// Shows Google's page, waits until the browser comes back, and stores the login.
    /// - Parameters:
    ///   - patience: how long the owner has for Google's page.
    ///   - show: gets the address of the page.
    static func signIn(
        to account: Account, secret: String, patience: Duration = .seconds(600), show: @escaping @Sendable (String) -> Void
    ) async throws {
        let attempt = try SignInAttempt(account, secret: secret)
        let server = Server(listeners: [try listener(0)], protocols: [HTTP1()], handler: attempt)
        let answer = try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            group.addTask {
                try await Task.sleep(for: patience)
                attempt.giveUp()
            }
            defer { group.cancelAll() }
            guard let port = try await server.waitUntilRunning().first?.port else { throw CommandProblem("No port is free on 127.0.0.1.") }
            show(attempt.start(port: port))
            let answer = try await attempt.answer()
            // So that the browser gets its page.
            await server.shutdown()
            return answer
        }
        try await answer.store()
    }

    private static let now: @Sendable () -> Instant = { Instant(secondsSince1970: Int(Date().timeIntervalSince1970.rounded(.down))) }

    private static func listener(_ port: UInt16) throws -> ServerListener {
        .byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: port)))
    }

    /// Many connections need more open files than the 256 that macOS gives a program.
    static func raiseFileLimit(to wanted: rlim_t = 4096) {
        var limit = rlimit()
        #if canImport(Glibc)
        let kind = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #else
        let kind = RLIMIT_NOFILE
        #endif
        guard getrlimit(kind, &limit) == 0, limit.rlim_cur < wanted else { return }
        limit.rlim_cur = min(wanted, limit.rlim_max)
        // If it can't be raised, the old one is used.
        setrlimit(kind, &limit)
    }

    private static func complain(_ words: String) { FileHandle.standardError.write(Data("photoncalendar: \(words)\n".utf8)) }

    private static func orExit(_ complain: (String) -> Void = complain, _ body: @Sendable () async throws -> Void) async {
        do { try await body() } catch {
            complain("\(error)")
            exit(1)
        }
    }

    /// Serves an invented calendar, and nothing else, until SIGINT or SIGTERM.
    /// - Parameter say: shows one line.
    static func tryOut(on listener: ServerListener, showsStrangers: Bool = false, say: @escaping @Sendable (String) -> Void) async throws {
        let trial = try Trial(zone: .current, showsStrangers: showsStrangers) { say("audit: \($0)") }
        try await serve(trial.calendar, on: listener) { addresses in
            // The only place that shows a key. It is in no file, and useless after this run.
            say("key for this run: \(trial.key.reveal())")
            for address in addresses { say("listening on \(address), for MCP at /calendar/mcp") }
        }
    }

    /// Answers until SIGINT or SIGTERM.
    /// - Parameters:
    ///   - https: made the listener. Its new certificates are used.
    ///   - complain: gets what goes wrong meanwhile.
    ///   - started: gets the addresses.
    static func serve(_ calendar: PhotonCalendar, on listener: ServerListener, https: HTTPS? = nil, complain: @escaping @Sendable (String) -> Void = complain, started: @escaping @Sendable ([TransportAddress]) -> Void) async throws {
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            calendar
            NotFoundHandler()
        }
        let signals = try StopSignals()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signals.stop() }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    if let https { group.addTask { await https.watch(clock: ContinuousClock()) { complain($0) } } }
                    defer { group.cancelAll() }
                    try await server.run()
                }
            }
            group.addTask { if await signals.wait() != nil { server.requestShutdown() } }
            group.addTask {
                // If the server can't start, `run` throws the reason.
                guard let addresses = try? await server.waitUntilRunning() else { return }
                started(addresses)
            }
            try await group.waitForAll()
        }
    }
}
