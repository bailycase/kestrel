// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kestrel",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "AgentTools", targets: ["AgentTools"]),
        .library(name: "KestrelRPC", targets: ["KestrelRPC"]),
        .executable(name: "kestrel", targets: ["harness"]),
        // The original product name, kept for existing scripts.
        .executable(name: "harness", targets: ["harness"]),
        .executable(name: "harness-rpc", targets: ["harness-rpc"]),
    ],
    targets: [
        .target(name: "AgentCore"),
        .target(name: "AgentTools", dependencies: ["AgentCore"]),
        .executableTarget(name: "harness", dependencies: ["AgentCore", "AgentTools"]),
        .target(name: "KestrelRPC", dependencies: ["AgentCore", "AgentTools"]),
        .executableTarget(name: "harness-rpc", dependencies: ["KestrelRPC"]),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore", "AgentTools"], exclude: ["Fixtures"]),
        .testTarget(name: "KestrelRPCTests", dependencies: ["KestrelRPC", "AgentTools"]),
    ]
)
