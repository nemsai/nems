// swift-tools-version: 6.2
import PackageDescription

// NemsKit holds everything that does not need a UI: the wire protocol shared by
// the app and the background server, agent detection, and the server itself. Keeping it
// free of AppKit means the server can later ship as its own executable (and on Linux).
//
// The iPhone and iPad app (its own project) uses NemsProtocol, NemsAgents, NemsRemote
// and NemsPairing, which build for iOS too; NemsServer and NemsPowerHelper are Mac only.
let package = Package(
    name: "NemsKit",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "NemsProtocol", targets: ["NemsProtocol"]),
        .library(name: "NemsAgents", targets: ["NemsAgents"]),
        // What the phone and the Mac say to each other: pairing, encryption, messages.
        .library(name: "NemsRemote", targets: ["NemsRemote"]),
        // Pairing with a typed code; for the app and the server, not app extensions.
        .library(name: "NemsPairing", targets: ["NemsPairing"]),
        .library(name: "NemsServer", targets: ["NemsServer"]),
        .library(name: "NemsPowerHelper", targets: ["NemsPowerHelper"]),
    ],
    targets: [
        .target(name: "NemsProtocol"),
        // Agent identification and screen detection; manifests imported from herdr (Apache-2.0).
        .target(name: "NemsAgents", resources: [.copy("Resources/AgentManifests.json"), .copy("Resources/HERDR-LICENSE.txt")]),
        .target(name: "NemsRemote", dependencies: ["NemsProtocol"], exclude: ["README.md"]),
        // BoringSSL's SPAKE2, unmodified; see its README.
        .target(
            name: "CNemsSPAKE2",
            exclude: ["README.md", "boringssl/LICENSE", "boringssl/third_party/fiat/LICENSE"],
            sources: ["wrapper.cc", "support.cc", "boringssl/crypto/curve25519/spake25519.cc", "boringssl/crypto/curve25519/curve25519.cc"],
            publicHeadersPath: "include",
            cxxSettings: [
                .define("BORINGSSL_PREFIX", to: "NEMSBSSL"),
                .define("BORINGSSL_IMPLEMENTATION"),
                .define("OPENSSL_NO_ASM"),
                .define("OPENSSL_SMALL"),
                .headerSearchPath("boringssl/include"),
            ]
        ),
        // The licences travel with the code into both apps.
        .target(name: "NemsPairing", dependencies: ["NemsRemote", "CNemsSPAKE2"], resources: [.copy("Resources/BORINGSSL-LICENSE.txt"), .copy("Resources/FIAT-LICENSE.txt")]),
        .target(name: "NemsServer", dependencies: ["NemsProtocol", "NemsAgents", "NemsRemote", "NemsPairing", "NemsPowerHelper"]),
        // Root helper for keeping the Mac awake with the lid closed (`pmset disablesleep`).
        .target(name: "NemsPowerHelper"),
        .testTarget(
            name: "NemsKitTests",
            dependencies: ["NemsProtocol", "NemsAgents", "NemsRemote", "NemsPairing", "CNemsSPAKE2", "NemsServer"],
            // Messages of past releases, which must keep decoding (RemoteCompatibilityTests).
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx20
)
