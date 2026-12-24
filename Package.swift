// swift-tools-version:5.9
// Runs the script follower on Linux or macOS without Xcode: `swift run -c release followbench`.
// The app itself is built from project.yml (XcodeGen).
import PackageDescription

let package = Package(
    name: "PrompterFollow",
    targets: [
        .target(name: "Follow", path: "Prompter/Follow", exclude: ["pinyin.txt"]),
        .executableTarget(name: "followbench", dependencies: ["Follow"], path: "bench/Sources"),
        .testTarget(name: "FollowTests", dependencies: ["Follow"], path: "PrompterTests", sources: ["FollowerTests.swift"]),
    ]
)
