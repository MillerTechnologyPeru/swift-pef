// swift-tools-version: 6.4
import PackageDescription

// PEFKit includes fragment preparation, format parsers, relocation, and resource-fork readers.
// BlueBox maps prepared sections into its emulated guest address space and runs bounded calls.
// Its tested Toolbox dispatcher bridges supported InterfaceLib imports to per-run Graphite state.
// QuickDraw globals and the monochrome screen use guest-owned backing memory.
// The initial Window Manager port also exposes packed guest records and region handles.
// The headless Menu Manager draws its initial empty bar into the shared screen.
// TextEdit initialization owns a guest master pointer for its empty private scrap.
// Dialog defaults and substitution strings stay per-run, with checked guest reads.
// The bounded application heap backs tested guest pointer and handle allocations.
// Gestalt reports an explicit guest profile instead of the host environment.
// Application resource forks feed tested Graphite resource and string-list bridges.
// Tested Pascal/C conversion bridges operate on checked guest bytes, including overlapping buffers.
// Tested BlockMove bridges preserve overlapping data and validate complete guest ranges.
// Tested resource handles load application payloads into the guest heap and retain stable identity.
// Tested standard StopAlert resources can render into a captured headless framebuffer.
// Tested AppleEvent descriptors and bounded guest callbacks bridge the initial headless launch event.
// Mixed Mode routine descriptors wrap prepared guest PowerPC transition vectors.
// Tested File Manager calls expose explicitly mounted read-only fork snapshots.
// CFM initialization blocks precede main entry execution in the shared guest context.
// Tested synchronous parameter-block reads preserve packed IOParam fields and checked guest output.
// Tested CFM symbol lookup exposes the prepared application's relocated export metadata.
// The interpreted execution backend is excluded when targeting 32-bit PowerPC.
// Native section mapping tests cover writable preparation, alignment, and executable sealing.
// Native image preparation owns actual PPC32 mappings and relocated import vectors, with synthetic PEF tests.
// Native import dispatch requests a normal host return for unsupported calls.
// Native memory callbacks validate complete registered ranges and write permissions.
// Native launch owns CFM context storage; lifecycle tests verify initialization before main.
// Native and interpreted clock imports marshal to the same Graphite services (validated at 4a900c3).
// Native callbacks validate TVectors and supported Mixed Mode descriptors before entry.
// Native code/glue imports use sealed PPC32 forwarding stubs that preserve guest TOC state.
// PEFKit is Foundation-free. CResourceIO isolates platform xattr calls from the format parsers.
// Embedded Swift is not enabled or validated yet; it also needs BinaryParsingEmbedded.

let package = Package(
    name: "swift-pef",
    platforms: [.macOS(.v26)],
    products: [
        .library(
            name: "PEFKit",
            targets: ["PEFKit"]
        ),
        .library(
            name: "PPC32Core",
            targets: ["PPC32Core"]
        ),
        .executable(
            name: "bluebox",
            targets: ["BlueBox"]
        )
    ],
    traits: [
        // Serves the guest's menus to the desktop's menu bar over D-Bus (com.canonical.dbusmenu), on Linux.
        // Off by default: it links libdbus, which a PPC32 sysroot may not have.
        .trait(name: "DBusMenus", description: "Export the guest's menu bar over D-Bus."),
        // QuickDraw 3D for programs that import it, from swift-scene. It draws with OpenGL through SDL3.
        .trait(name: "QuickDraw3D", description: "Serve QuickDraw 3D with swift-scene.")
    ],
    dependencies: [
        // No traits: Graphite's default, FreeType, needs system headers a PPC32 sysroot may not have, and
        // BlueBox draws with the bitmap font.
        .package(url: "https://github.com/PureSwift/Graphite.git", branch: "master", traits: []),
        .package(url: "https://github.com/PureSwift/Cacao.git", branch: "develop"),
        .package(url: "https://github.com/PureSwift/swift-scene.git", branch: "master"),
        .package(url: "https://github.com/PureSwift/swift-binary-parsing.git", branch: "main"),
        // 1.8.2 and one fix: upstream does not compile for 32-bit PowerPC Linux.
        .package(url: "https://github.com/PureSwift/swift-argument-parser.git", branch: "feature/powerpc-window-size")
    ],
    targets: [
        .target(name: "CMORATestSupport", path: "Tests/CMORATestSupport", publicHeadersPath: "include"),
        .testTarget(name: "CMORATests", dependencies: ["CMORA", "CMORATestSupport"]),
        .target(
            name: "CMORA",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("pthread", .when(platforms: [.linux]))]
        ),
        .target(
            name: "CMusashi",
            publicHeadersPath: "include",
            cSettings: [
                .define("MUSASHI_CNF", to: "\"m68kconf.h\"")
            ]
        ),
        .target(
            name: "CResourceIO",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PEFKit",
            dependencies: [
                "CResourceIO",
                .product(name: "BinaryParsing", package: "swift-binary-parsing")
            ]
        ),
        // Clean-room user-mode PowerPC 32-bit interpreter. Standard library only (no Foundation).
        .target(
            name: "PPC32Core"
        ),
        .executableTarget(
            name: "BlueBox",
            dependencies: [
                "PEFKit",
                "PPC32Core",
                "CMORA",
                "CMusashi",
                .product(name: "Graphite", package: "Graphite"),
                .product(name: "GraphiteMemory", package: "Graphite"),
                .product(name: "GraphiteMixedMode", package: "Graphite"),
                .product(name: "GraphiteEvents", package: "Graphite"),
                .product(name: "GraphiteSound", package: "Graphite"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "SceneRAVE", package: "swift-scene"),
                .product(name: "QuickDraw3D", package: "swift-scene", condition: .when(traits: ["QuickDraw3D"])),
                .product(name: "CacaoDBusMenu", package: "Cacao", condition: .when(platforms: [.linux], traits: ["DBusMenus"])),
                .product(name: "CacaoWayland", package: "Cacao", condition: .when(platforms: [.linux], traits: ["DBusMenus"]))
            ]
        ),
        .testTarget(
            name: "PEFKitTests",
            dependencies: [
                "PEFKit",
                .product(name: "BinaryParsing", package: "swift-binary-parsing")
            ]
        ),
        .testTarget(
            name: "PPC32CoreTests",
            dependencies: ["PPC32Core"]
        ),
        .testTarget(
            name: "BlueBoxTests",
            dependencies: ["BlueBox", "CMORA"]
        )
    ]
)
