// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CodeCatch",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "CodeCatch", path: "Sources/CodeCatch",
                                linkerSettings: [.linkedLibrary("sqlite3")])]
)
