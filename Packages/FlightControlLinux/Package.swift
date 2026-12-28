// swift-tools-version:5.10
import PackageDescription

// Flight Control's planning, swarm and landing on a Linux server: no Mac, no window.
//
// Nothing here is a port. `IntakeKit` and `FleetKit` are the app's own folders, and `FlightDeck`
// is the app's own swarm, lane, lock and landing files, all through symlinks, so a fix on the Mac
// is a fix here. It is named `FlightDeck` so the app's own tests (`@testable import FlightDeck`)
// compile against it unchanged. Standalone like Packages/HostDaemonLinux: never in the Xcode
// project, so Xcode never sees the stand-in modules below.
//
// The stand-ins are small modules with an Apple module's name. They keep `import CryptoKit` and
// the like working, so the shared files need no `#if` for them. `Darwin` is the exception: a
// module of that name would make `canImport(Darwin)` true inside swift-crypto. So it has a name of
// its own here, and only these targets see it under the name `Darwin`.
let darwin: [SwiftSetting] = [.unsafeFlags(["-module-alias", "Darwin=DarwinStandIn"])]
let standIns: [Target.Dependency] = ["Combine", "CoreGraphics", "CryptoKit", "DarwinStandIn", "OSLog", "SQLite3", "os"]

let package = Package(
    name: "FlightControlLinux",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
    ],
    targets: [
        .target(name: "DarwinStandIn", path: "StandIns/DarwinStandIn"),
        .target(name: "Combine", path: "StandIns/CombineStandIn"),
        .target(name: "CoreGraphics", path: "StandIns/CoreGraphicsStandIn"),
        .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")], path: "StandIns/CryptoKitStandIn"),
        .target(name: "os", path: "StandIns/osStandIn"),
        .target(name: "OSLog", dependencies: ["os"], path: "StandIns/OSLogStandIn"),
        .target(name: "SQLite3", path: "StandIns/SQLite3StandIn"),
        .target(name: "IntakeKit", dependencies: standIns, path: "Sources/IntakeKit",
                exclude: ["Shared/AgentContainer/AgentLoginProxy.swift", "Shared/AgentContainer/AgentMicroVM.swift"],
                swiftSettings: darwin),
        .target(name: "FleetKit", dependencies: standIns, path: "Sources/FleetKit",
                // The sockets, pairing and image half: Network, Security and ImageIO. A server has no phone.
                exclude: ["FleetClient", "FleetConnector", "FleetLineFramer", "FleetSocket", "FleetSocketServer", "FleetTLS",
                          "HostTransport", "PairedMacStore", "PairingCode", "PromptImages", "Search/SearchSnippet", "Search/SearchRanker"].map { "Shared/\($0).swift" } + ["Shared/Pairing", "Shared/SPAKE2"],
                swiftSettings: darwin),
        .target(name: "FlightDeck", dependencies: standIns + ["IntakeKit", "FleetKit"], path: "Sources/FlightDeck",
                // Views, and the parts that are about tabs.
                exclude: ["Swarm/LaunchSheet", "Swarm/SwarmAnnotations", "Swarm/AgentProcessWatch", "Swarm/FlightControlFixtureBackend",
                          "Swarm/LaunchOverrideMapping",
                          "Swarm/FlightControlDisable", "Swarm/SwarmWire", "Swarm/SwarmWireStart",
                          "Lanes/LaneSettingsSection", "Lanes/LaneDesk", "Lanes/LaneCard", "Lanes/LaneSetupModel", "Landing/LandingWiring"].map { "Shared/\($0).swift" },
                // Swift 6.3.3's optimizer crashes on SwarmService.chooseLane (CopyPropagation). This code waits
                // for processes and files, so it loses nothing by being built without.
                swiftSettings: darwin + [.unsafeFlags(["-Onone"], .when(configuration: .release))]),
        .executableTarget(name: "fd-factory", dependencies: ["FlightDeck"], path: "Sources/fd-factory"),
    ]
)
