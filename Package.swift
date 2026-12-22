// swift-tools-version:5.9
import PackageDescription

// Native libraries built by Scripts/build-deps.sh, all kept inside the project.
let freerdpRoot = "Vendor/_install/universal"

let commonSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-module-cache-path", "\(Context.packageDirectory)/.build/ModuleCache"]),
]

let package = Package(
    name: "DeckShell",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DeckShell", targets: ["DeckShell"])
    ],
    dependencies: [
        .package(name: "SwiftTerm", path: "Vendor/SwiftTerm"),
        .package(name: "Citadel", path: "Vendor/Citadel"),
        // Transitive dependency of Citadel, pinned: releases from 1.2 on declare their language
        // mode in a form SwiftPM's multi-architecture (`--arch`) build rejects on Swift 6.0.
        .package(url: "https://github.com/apple/swift-collections.git", "1.1.0"..<"1.2.0"),
    ],
    targets: [
        // libcurl (the library itself is the one shipped with macOS).
        .target(
            name: "CCurl",
            path: "Sources/CCurl",
            cSettings: [.headerSearchPath(".")],
            linkerSettings: [.linkedLibrary("curl")]
        ),

        // Pure Swift modules.
        .target(name: "DeckShellCore", swiftSettings: commonSwiftSettings),
        .target(
            name: "DeckShellSSH",
            dependencies: [
                "DeckShellCore",
                .product(name: "Citadel", package: "Citadel"),
            ],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "DeckShellFileTransfer",
            dependencies: [
                "DeckShellCore",
                "DeckShellSSH",
                "CCurl",
                .product(name: "Citadel", package: "Citadel"),
            ],
            swiftSettings: commonSwiftSettings
        ),

        // FreeRDP bridge: Objective-C object wrapper over the native client library.
        .target(
            name: "CRDPBridge",
            path: "Sources/CRDPBridge",
            cSettings: [
                .headerSearchPath("../../\(freerdpRoot)/include/freerdp3"),
                .headerSearchPath("../../\(freerdpRoot)/include/winpr3"),
                .unsafeFlags(["-fmodules-cache-path=\(Context.packageDirectory)/.build/ModuleCache"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/\(freerdpRoot)/lib"]),
                .linkedLibrary("freerdp3.3"),
                .linkedLibrary("winpr3.3"),
                .linkedLibrary("freerdp-client3.3"),
            ]
        ),
        .target(
            name: "DeckShellRDP",
            dependencies: ["CRDPBridge", "DeckShellCore"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "DeckShellTerminal",
            dependencies: [
                "DeckShellCore",
                "DeckShellSSH",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "DeckShellUI",
            dependencies: [
                "DeckShellCore",
                "DeckShellSSH",
                "DeckShellFileTransfer",
                "DeckShellRDP",
                "DeckShellTerminal",
            ],
            swiftSettings: commonSwiftSettings
        ),

        // The application.
        .executableTarget(
            name: "DeckShell",
            dependencies: [
                "DeckShellUI",
                "DeckShellCore",
                "DeckShellSSH",
                "DeckShellFileTransfer",
                "DeckShellRDP",
                "DeckShellTerminal",
                "CRDPBridge",
            ],
            swiftSettings: commonSwiftSettings,
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/\(freerdpRoot)/lib"]),
                .linkedLibrary("freerdp3.3"),
                .linkedLibrary("winpr3.3"),
                .linkedLibrary("freerdp-client3.3"),
                .unsafeFlags([
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                ]),
            ]
        ),
    ]
)
