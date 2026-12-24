// swift-tools-version: 6.4
// Targets follow docs/PLAN.md section 3. The edges between them are part of the security design:
// change the plan before changing them.

import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]

func photon(_ product: String) -> Target.Dependency {
    .product(name: product, package: "PhotonHTTP")
}

func library(_ name: String, _ dependencies: [Target.Dependency] = []) -> Target {
    .target(name: name, dependencies: dependencies, swiftSettings: swiftSettings)
}

func tests(_ name: String, _ dependencies: [Target.Dependency] = [], fixtures: Bool = false) -> Target {
    .testTarget(
        name: "\(name)Tests", dependencies: [.target(name: name)] + dependencies,
        // Read from the source folder, so they needn't be copied.
        exclude: fixtures ? ["Fixtures"] : [], swiftSettings: swiftSettings)
}

let package = Package(
    name: "PhotonCalendar",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PhotonCalendar", targets: ["PhotonCalendar"]),
        .executable(name: "photoncalendar", targets: ["PhotonCalendarCommand"]),
    ],
    traits: [
        .trait(name: "OpenSSL", description: "TLS on Linux with the OpenSSL of the system. Off for static builds. Does nothing on macOS."),
        .default(enabledTraits: ["OpenSSL"]),
    ],
    dependencies: [
        // HTTP/1.1 only.
        .package(url: "https://github.com/brennanMKE/PhotonHTTP.git", exact: "0.1.2", traits: [
            .trait(name: "OpenSSL", condition: .when(traits: ["OpenSSL"])),
        ]),
    ],
    targets: [
        library("CalendarCore"),
        library("JSON", [photon("HTTPCore")]),
        library("Policy", ["CalendarCore"]),
        library("AuditLog", ["CalendarCore", photon("HTTPCore")]),
        library("Changes", ["CalendarCore", "JSON", "Policy", "AuditLog", photon("HTTPCore")]),
        // Imports Changes, never the reverse: Changes alone can create an approved change.
        library("GoogleCalendar", ["CalendarCore", "AuditLog", "Changes", "JSON", "ProviderHTTP", photon("HTTPCore")]),
        library("CalDAV", ["CalendarCore", "AuditLog", "Changes", "JSON", "ProviderHTTP", photon("HTTPCore")]),
        // The connections of both providers. It knows nothing of calendars.
        library("ProviderHTTP", ["CalendarCore", photon("HTTPCore"), photon("HTTPClient"), photon("NetworkTransport")]),
        // No Changes and no provider here, so agent code can't reach approvals or a calendar.
        library("AgentInterface", ["CalendarCore", "Policy", "JSON", photon("HTTPCore")]),
        // The only target that connects the parts.
        library("PhotonCalendar", [
            "CalendarCore", "JSON", "Policy", "AuditLog", "Changes", "GoogleCalendar", "CalDAV", "ProviderHTTP", "AgentInterface", photon("HTTPCore"),
        ]),
        // Not named "photoncalendar": it would collide with PhotonCalendar on a case-insensitive disk.
        .executableTarget(name: "PhotonCalendarCommand", dependencies: [
            "PhotonCalendar", "CalendarCore", "Policy", "AuditLog", "AgentInterface", "CalendarTestSupport",
            photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("NetworkTransport"),
            // Reads certificates and keys. No certificate is asked for.
            photon("ACME"),
        ], swiftSettings: swiftSettings),
        // Benchmarks, for development only: not a product. See docs/benchmarks/README.md.
        .executableTarget(name: "CalendarBench", dependencies: ["CalendarCore", "GoogleCalendar", "PhotonCalendar", photon("HTTPCore")], swiftSettings: swiftSettings),
        library("CalendarTestSupport", ["CalendarCore", "JSON", photon("HTTPCore")]),

        tests("CalendarCore", fixtures: true),
        tests("JSON", [photon("HTTPCore")]),
        tests("Policy"),
        tests("AuditLog"),
        tests("Changes", ["AuditLog", "CalendarCore", "Policy"]),
        tests("GoogleCalendar", [
            "AuditLog", "CalendarTestSupport", "Changes", "JSON", "ProviderHTTP", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("HTTPClient"),
            photon("HTTPTestSupport"), photon("NetworkTransport"),
        ]),
        tests("CalDAV", [
            "AuditLog", "CalendarCore", "CalendarTestSupport", "Changes", "Policy", "ProviderHTTP", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"),
            photon("NetworkTransport"),
        ]),
        tests("ProviderHTTP", [
            "CalendarTestSupport", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("HTTPClient"), photon("HTTPTestSupport"), photon("NetworkTransport"),
        ]),
        tests("AgentInterface"),
        tests("PhotonCalendar", ["CalendarTestSupport", "CalDAV", "Changes", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("HTTPTestSupport")]),
        tests("PhotonCalendarCommand", [
            "PhotonCalendar", "GoogleCalendar", "CalDAV", "ProviderHTTP", "AgentInterface", "CalendarCore", "CalendarTestSupport", "JSON", "Changes", "Policy", "AuditLog", photon("HTTPCore"), photon("HTTP1"),
            photon("HTTPServer"), photon("HTTPClient"), photon("HTTPTestSupport"), photon("NetworkTransport"), photon("ACME"),
        ]),
        tests("CalendarTestSupport"),
    ],
    swiftLanguageModes: [.v6]
)
