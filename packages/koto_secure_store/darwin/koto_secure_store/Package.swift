// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "koto_secure_store",
    platforms: [.iOS("13.0"), .macOS("10.15")],
    products: [
        .library(name: "koto-secure-store", targets: ["koto_secure_store"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "koto_secure_store",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("LocalAuthentication"),
                             .linkedFramework("AVFoundation"), .linkedFramework("Vision")]
        )
    ]
)
