// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
    .target(name: "CPMDiveCore", path: "Sources/CPMDiveCore"),
    .target(name: "CPMDiveProviders", dependencies: ["CPMDiveCore"], path: "Sources/CPMDiveProviders"),
    .target(name: "CPMDivePlatform", dependencies: ["CPMDiveCore"], path: "Sources/CPMDivePlatform"),
    .target(
        name: "CPMDiveRuntime",
        dependencies: ["CPMDiveCore", "CPMDivePlatform", "CPMDiveProviders"],
        path: "Sources/CPMDiveRuntime"
    ),
    .target(
        name: "CPMDiveTestSupport",
        dependencies: ["CPMDiveCore", "CPMDiveProviders", "CPMDivePlatform"],
        path: "Sources/CPMDiveTestSupport"
    ),
    .executableTarget(name: "cpmdive-mcp", dependencies: ["CPMDiveCore", "CPMDiveProviders"], path: "Sources/cpmdive-mcp"),
    .testTarget(
        name: "CPMDiveCoreTests",
        dependencies: ["CPMDiveCore", "CPMDiveTestSupport"],
        path: "Tests/CPMDiveCoreTests"
    ),
    .testTarget(
        name: "CPMDiveProvidersTests",
        dependencies: ["CPMDiveProviders", "CPMDiveTestSupport"],
        path: "Tests/CPMDiveProvidersTests"
    ),
    .testTarget(
        name: "CPMDivePlatformTests",
        dependencies: ["CPMDivePlatform", "CPMDiveTestSupport"],
        path: "Tests/CPMDivePlatformTests"
    ),
    .testTarget(
        name: "CPMDiveRuntimeTests",
        dependencies: ["CPMDiveRuntime", "CPMDiveTestSupport"],
        path: "Tests/CPMDiveRuntimeTests"
    ),
]

#if os(macOS)
targets += [
    .target(name: "CPMDiveMac", dependencies: ["CPMDivePlatform", "CPMDiveCore", "CPMDiveProviders", "CPMDiveRuntime"], path: "Sources/CPMDiveMac", exclude: ["AppShell/Shaders/Mare.metal"]),
    .executableTarget(name: "CPMDiveApp", dependencies: ["CPMDiveMac", "CPMDiveProviders", "CPMDiveCore", "CPMDiveRuntime", "CPMDivePlatform"], path: "Sources/CPMDiveApp"),
    .testTarget(
        name: "CPMDiveMacTests",
        dependencies: ["CPMDiveMac", "CPMDiveTestSupport", "CPMDiveRuntime"],
        path: "Tests/CPMDiveMacTests"
    ),
]
#endif

let package = Package(
    name: "CPMDive",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "cpmdive-mcp", targets: ["cpmdive-mcp"]),
        .library(name: "CPMDiveCore", targets: ["CPMDiveCore"]),
        .library(name: "CPMDiveProviders", targets: ["CPMDiveProviders"]),
        .library(name: "CPMDivePlatform", targets: ["CPMDivePlatform"]),
        .library(name: "CPMDiveRuntime", targets: ["CPMDiveRuntime"]),
    ],
    targets: targets
)

#if os(macOS)
package.products += [
    .library(name: "CPMDiveMac", targets: ["CPMDiveMac"]),
    .executable(name: "CPMDiveApp", targets: ["CPMDiveApp"]),
]
#endif
