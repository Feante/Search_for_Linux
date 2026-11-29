// swift-tools-version: 6.0
// Search for Linux. A package of its own, beside upstream's, so upstream's
// Package.swift never changes: the files it shares with the Mac app are
// symlinks in Sources/SearchLinux/Core, pointing into ../Sources/Search.
import PackageDescription

let cef = "Linux/.cef"  // ./fetch-cef.sh puts CEF here, relative to the repo

let package = Package(
    name: "SearchLinux",
    products: [
        .executable(name: "search", targets: ["SearchLinux"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/OpenCombine/OpenCombine.git", from: "0.14.0"),
    ],
    targets: [
        // GTK 4 and what the window asks the desktop for (blur on Wayland
        // and X11), as C modules Swift can import.
        .systemLibrary(
            name: "CGtk",
            path: "Sources/CGtk",
            pkgConfig: "gtk4 gtk4-wayland gtk4-x11 wayland-client x11"
        ),
        .systemLibrary(name: "SQLite3", path: "Sources/SQLite3", pkgConfig: "sqlite3"),
        .systemLibrary(name: "CZlib", path: "Sources/CZlib", pkgConfig: "zlib"),
        .systemLibrary(name: "CSecret", path: "Sources/CSecret", pkgConfig: "libsecret-1"),

        // CEF behind a plain C interface, and the GTK widget that draws
        // CEF's frames and blurs them.
        .target(
            name: "CShell",
            dependencies: ["CGtk"],
            path: "Sources/CShell",
            cSettings: [
                .define("CEF_API_VERSION", to: "15800"),
                .unsafeFlags(["-I../\(cef)", "-Wno-unused-parameter"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L../\(cef)/Release", "-lcef",
                              "-Xlinker", "-rpath", "-Xlinker", "$ORIGIN"]),
            ]
        ),

        // Apple's module names, standing in for their Linux equivalents, so
        // upstream's files keep their imports and compile unchanged.
        .target(name: "CryptoKit",
                dependencies: [.product(name: "Crypto", package: "swift-crypto")],
                path: "Sources/Shims/CryptoKit"),
        .target(name: "Combine",
                dependencies: ["OpenCombine"],
                path: "Sources/Shims/Combine"),
        .target(name: "OSLog", path: "Sources/Shims/OSLog"),

        .executableTarget(
            name: "SearchLinux",
            dependencies: [
                "CShell", "CGtk",
                "CryptoKit", "Combine", "OSLog",
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                "SQLite3", "CZlib", "CSecret",
            ],
            path: "Sources/SearchLinux",
            // Core/ is upstream's own platform-neutral files, by symlink,
            // compiled into this target so their internal types are ours too.
            // UI/ is Search's interface, copied beside the binary by run.sh.
            exclude: ["UI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
