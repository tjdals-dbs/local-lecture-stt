// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "FluidDiarization", platforms: [.macOS(.v15)],
    products: [.library(name: "FluidAudio", targets: ["FluidAudio"])],
    targets: [.target(name: "FastClusterWrapper", exclude: ["README.md"], publicHeadersPath: "include"),
              .target(name: "FluidAudio", dependencies: ["FastClusterWrapper"], swiftSettings: [.define("Diarizer")]),
              .testTarget(name: "OfflineSourceTests", dependencies: ["FluidAudio"])],
    cxxLanguageStandard: .cxx17)
