// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "e1-probe",
    platforms: [
        .macOS("15.0")
    ],
    products: [
        .executable(name: "e1-probe", targets: ["e1-probe"]),
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "e1-probe",
            dependencies: []
        ),
    ]
)
