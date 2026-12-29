// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Atelier",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "6.29.0"),
    ],
    targets: [
        .executableTarget(
            name: "Atelier",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Atelier",
            exclude: [
                "Info.plist",
            ],
            resources: [
                .process("Resources/logo.png"),
                .process("Resources/logo_trans.png"),
                // La carpeta entera: si se declara el .mlpackage, el build system
                // intenta generar código para él y falla.
                .copy("Resources/Models"),
            ],
            linkerSettings: [
                .linkedFramework("AVKit"),
            ]
        ),
        .testTarget(
            name: "AtelierTests",
            dependencies: ["Atelier"],
            path: "Tests/AtelierTests"
        ),
    ]
)
