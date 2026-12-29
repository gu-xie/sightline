// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
    .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
    .target(name: "SightlineCore", dependencies: ["CSQLite"]),
    .testTarget(name: "SightlineCoreTests", dependencies: ["SightlineCore"])
]
var products: [Product] = [.library(name: "SightlineCore", targets: ["SightlineCore"])]
#if os(macOS)
for name in ["MediaKit", "LiveTransport", "T3Kit"] {
    targets.append(.target(name: name))
    targets.append(.testTarget(name: name + "Tests", dependencies: [.byName(name: name)]))
}
targets.append(.executableTarget(name: "Sightline",
    dependencies: ["SightlineCore", "MediaKit", "LiveTransport", "T3Kit"]))
targets.append(.testTarget(name: "SightlineTests", dependencies: ["Sightline"]))
products.append(.executable(name: "Sightline", targets: ["Sightline"]))
#endif

let package = Package(
    name: "Sightline", platforms: [.macOS("14.2")], products: products,
    targets: targets, swiftLanguageModes: [.v5]
)
