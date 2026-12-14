// swift-tools-version: 5.10
import PackageDescription

// AlphaDCP — DCP authoring, packaging and QC.
//
// Everything this app shares with AlphaSUB lives in AlphaShared and is pulled
// in from its public repository. Note what is NOT here: MLX, WhisperKit,
// FluidAudio, swift-transformers. The DCP half was deliberately kept clear of
// all of them, which is why it builds on a stock toolchain with no credentials
// of any kind — and that property only survives if this manifest stays free
// of everything but the shared package. Adding a dependency here is a
// decision, not a detail.
let package = Package(
    name: "AlphaDCP",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AlphaDCP", targets: ["AlphaDCPApp"]),
        .library(name: "AlphaDCPKit", targets: ["AlphaDCPKit"]),
        .library(name: "AlphaDCPValidation", targets: ["AlphaDCPValidation"]),
    ],
    dependencies: [
        // A tagged version, not a branch: a branch dependency has no resolved
        // version, so Package.resolved pins a commit that anyone else's
        // `swift package update` silently moves.
        //
        // upToNextMinor rather than `from:`: `from: "1.7.7"` would mean
        // anything below 2.0, and this line takes 1.7.x and nothing else, so
        // moving to a new minor of AlphaShared is always an explicit bump here.
        //
        // The public repository needs no credentials. It carries no
        // Blackmagic DeckLink SDK headers: without them AlphaShared's
        // DeckLinkBridge compiles a stub with no SDI output (see README.md).
        .package(url: "https://github.com/cobaltfilms/AlphaShared.git", .upToNextMinor(from: "1.7.7")),
    ],
    targets: [
        .target(
            name: "AlphaDCPKit",
            dependencies: [.product(name: "AlphaSubCore", package: "AlphaShared"), .product(name: "AlphaSubFormats", package: "AlphaShared"), .product(name: "AlphaSubDCPNaming", package: "AlphaShared"),
                           .product(name: "AlphaSubDCPRead", package: "AlphaShared"), .product(name: "AlphaSubDCPWrite", package: "AlphaShared"), .product(name: "AlphaSubColor", package: "AlphaShared"),
                           // Monitoring settings hand the picture path a
                           // DCPFrameSource.ColorTreatment directly, so the
                           // colour choice cannot be assembled two different
                           // ways in two different places.
                           .product(name: "AlphaSubDCPPlayback", package: "AlphaShared")],
            path: "Sources/AlphaDCP/Kit"
        ),

        // libxml2's C14N, for verifying the XML signatures of CPLs and PKLs.
        // Canonical XML is easy to get almost right; this is the
        // implementation xmlsec1 verifies with.
        .target(
            name: "AlphaDCPXMLDSigC",
            path: "Sources/AlphaDCP/XMLDSigC",
            linkerSettings: [.linkedLibrary("xml2")]
        ),

        .target(
            name: "AlphaDCPValidation",
            dependencies: ["AlphaDCPXMLDSigC",
                           .product(name: "AlphaSubCore", package: "AlphaShared"), .product(name: "AlphaSubDCPNaming", package: "AlphaShared"), .product(name: "AlphaSubDCPRead", package: "AlphaShared"),
                           // MXFPictureReader: the J2C codestream checks read picture frames.
                           .product(name: "AlphaSubDCPPlayback", package: "AlphaShared")],
            path: "Sources/AlphaDCP/Validation",
            linkerSettings: [
                .linkedFramework("CryptoKit"),
            ]
        ),

        .executableTarget(
            name: "AlphaDCPApp",
            dependencies: ["AlphaDCPKit", "AlphaDCPValidation", .product(name: "AlphaSubCore", package: "AlphaShared"), .product(name: "AlphaSubDCPRead", package: "AlphaShared"),
                           .product(name: "AlphaSubDCPWrite", package: "AlphaShared"), .product(name: "AlphaSubDCPNaming", package: "AlphaShared"),
                           .product(name: "AlphaSubDCPPlayback", package: "AlphaShared"), .product(name: "AlphaSubFormats", package: "AlphaShared"),
                           .product(name: "AlphaSubLanguage", package: "AlphaShared"),
                           .product(name: "AlphaSubProjectIO", package: "AlphaShared"),
                           .product(name: "AlphaSubUI", package: "AlphaShared"), .product(name: "AlphaSubVideo", package: "AlphaShared"), .product(name: "AlphaSubWaveform", package: "AlphaShared"),
                           .product(name: "AlphaSubRender", package: "AlphaShared"), .product(name: "AlphaSubDCPExport", package: "AlphaShared"),
                           .product(name: "AlphaSubVideoExport", package: "AlphaShared"), .product(name: "AlphaSubToolBinaries", package: "AlphaShared")],
            path: "Sources/AlphaDCP/App",
            resources: [
                // Offline User Guide (HTML) shown via Help ▸ AlphaDCP User Guide.
                .copy("Resources/UserGuide"),
                // Localized strings — same compiled catalog as AlphaSubApp
                // (see its comment), emitted here by scripts/build-localizations.sh.
                .process("Resources/fr.lproj"),
                .process("Resources/de.lproj"),
                .process("Resources/nl.lproj"),
                .process("Resources/es.lproj"),
                .process("Resources/pt.lproj"),
                .process("Resources/it.lproj"),
            ]
        ),

        .testTarget(
            name: "AlphaDCPKitTests",
            // AlphaSubProjectIO: SubtitleHandoffTests reach ProjectArchive.
            // Without it the default build system links the bundle before
            // that module and the link fails (2026-10-04).
            dependencies: ["AlphaDCPKit", .product(name: "AlphaSubCore", package: "AlphaShared"), .product(name: "AlphaSubFormats", package: "AlphaShared"), .product(name: "AlphaSubDCPNaming", package: "AlphaShared"), .product(name: "AlphaSubProjectIO", package: "AlphaShared"), .product(name: "AlphaSubDCPWrite", package: "AlphaShared")],
            path: "Tests/AlphaDCPKitTests"
        ),

        .testTarget(
            name: "AlphaDCPValidationTests",
            dependencies: [.product(name: "ASDCPBridge", package: "AlphaShared"), "AlphaDCPValidation", .product(name: "AlphaSubCore", package: "AlphaShared"), .product(name: "AlphaSubFormats", package: "AlphaShared"),
                           .product(name: "AlphaSubDCPNaming", package: "AlphaShared"), .product(name: "AlphaSubDCPRead", package: "AlphaShared"), .product(name: "AlphaSubDCPWrite", package: "AlphaShared")],
            path: "Tests/AlphaDCPValidationTests"
        ),

        .testTarget(
            name: "AlphaDCPAppTests",
            dependencies: ["AlphaDCPApp", "AlphaDCPKit", .product(name: "AlphaSubCore", package: "AlphaShared"),
                           .product(name: "AlphaSubDCPRead", package: "AlphaShared"), .product(name: "AlphaSubDCPNaming", package: "AlphaShared")],
            path: "Tests/AlphaDCPAppTests"
        )
    ]
)
