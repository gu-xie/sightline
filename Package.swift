// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
    .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
    .target(name: "SightlineCore", dependencies: ["CSQLite"]),
    .testTarget(name: "SightlineCoreTests", dependencies: ["SightlineCore"])
]
var products: [Product] = [.library(name: "SightlineCore", targets: ["SightlineCore"])]
#if os(macOS)
// The checksum is pinned to the official Sparkle 2.11.2 SwiftPM distribution.
targets.append(.binaryTarget(name: "Sparkle",
    url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.2/Sparkle-for-Swift-Package-Manager.zip",
    checksum: "0510ce38ba0f7404ea1898c90eb6126990f995fca74e6d0e6145651e5896fa68"))
for name in ["MediaKit", "LiveTransport", "T3Kit"] {
    targets.append(.target(name: name))
    targets.append(.testTarget(name: name + "Tests", dependencies: [.byName(name: name)]))
}
targets.append(.executableTarget(name: "Sightline",
    dependencies: ["SightlineCore", "MediaKit", "LiveTransport", "T3Kit", "Sparkle"],
    linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]))
targets.append(.testTarget(name: "SightlineTests", dependencies: ["Sightline"]))
products.append(.executable(name: "Sightline", targets: ["Sightline"]))
#endif

let package = Package(
    name: "Sightline", platforms: [.macOS("14.2")], products: products,
    targets: targets, swiftLanguageModes: [.v5]
)
