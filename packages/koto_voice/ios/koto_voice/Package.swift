// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "koto_voice",
    platforms: [.iOS("13.0")],
    products: [
        .library(name: "koto-voice", targets: ["koto_voice"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "koto_voice",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            linkerSettings: [.linkedFramework("AVFoundation")]
        )
    ]
)
