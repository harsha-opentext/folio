// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacRenderer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "folio-renderer", targets: ["folio-renderer"])
    ],
    dependencies: [
        // Same package and exact version as the Folio iOS app.
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "1.13.5")
    ],
    targets: [
        .executableTarget(
            name: "folio-renderer",
            dependencies: [
                .product(name: "sherpa-onnx", package: "sherpa-onnx")
            ],
            path: "Sources/folio-renderer"
        )
    ]
)
