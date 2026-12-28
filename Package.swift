// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "devflow-jump",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "devflow-jump", targets: ["DevflowJump"])
  ],
  targets: [
    .executableTarget(name: "DevflowJump"),
    .testTarget(name: "DevflowJumpTests", dependencies: ["DevflowJump"]),
  ]
)
