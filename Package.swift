// swift-tools-version: 6.0
import PackageDescription

// Core 和 Operator 不碰任何苹果专有的接口，在 Linux 上也能编译和测试。
var products: [Product] = []
var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "LimberCore", path: "Sources/Core"),
    .target(name: "LimberOperator", dependencies: ["LimberCore"], path: "Sources/Operator"),
    .testTarget(name: "CoreTests", dependencies: ["LimberCore"], path: "Tests/CoreTests"),
    .testTarget(name: "OperatorTests", dependencies: ["LimberCore", "LimberOperator"], path: "Tests/OperatorTests")
]

// 下面这些要真的 Mac。
#if os(macOS)
dependencies += [.package(url: "https://github.com/stasel/WebRTC", .upToNextMajor(from: "157.0.0"))]
targets += [
    .target(name: "LimberBody", dependencies: ["LimberCore", "LimberOperator"], path: "Sources/Body"),
    .testTarget(name: "BodyTests", dependencies: ["LimberCore", "LimberOperator", "LimberBody"], path: "Tests/BodyTests"),
    .target(name: "LimberShell", dependencies: ["LimberCore", "LimberOperator"], path: "Sources/Shell"),
    .testTarget(name: "ShellTests", dependencies: ["LimberCore", "LimberOperator", "LimberShell"], path: "Tests/ShellTests"),
    .target(name: "LimberPerception", dependencies: ["LimberCore", "LimberOperator"], path: "Sources/Perception"),
    .testTarget(name: "PerceptionTests", dependencies: ["LimberCore", "LimberOperator", "LimberPerception"], path: "Tests/PerceptionTests"),
    .target(name: "LimberVoice", dependencies: ["LimberCore", "LimberOperator", .product(name: "WebRTC", package: "WebRTC")], path: "Sources/Voice"),
    .testTarget(name: "VoiceTests", dependencies: ["LimberCore", "LimberOperator", "LimberVoice"], path: "Tests/VoiceTests"),
    // 应用本身。`scripts/pack.sh` 把它打成 .app。
    .executableTarget(name: "Limber", dependencies: ["LimberCore", "LimberOperator", "LimberBody", "LimberShell", "LimberPerception", "LimberVoice"], path: "Sources/App"),
    .testTarget(name: "AppTests", dependencies: ["Limber", "LimberCore", "LimberOperator", "LimberBody", "LimberShell", "LimberPerception", "LimberVoice"], path: "Tests/AppTests"),
    // 第 0 阶段的四个验证，不进应用。
    .executableTarget(name: "Spikes", dependencies: ["LimberCore", "LimberOperator", "LimberPerception"],
                      path: "Spikes", exclude: ["out"])
]
#endif

let package = Package(
    name: "Limber",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v5]
)
