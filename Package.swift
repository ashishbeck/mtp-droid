// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MTPdroid",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CLibUSB", pkgConfig: "libusb-1.0", providers: [.brew(["libusb"])]),
        .target(name: "MTPKit", dependencies: ["CLibUSB"]),
        .executableTarget(name: "mtpdroid", dependencies: ["MTPKit"]),
        .executableTarget(name: "MTPdroidApp", dependencies: ["MTPKit"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit"]),
    ]
)
