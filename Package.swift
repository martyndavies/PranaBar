// swift-tools-version:5.9
import PackageDescription

// Complete data-race checking, as warnings. Swift 6 mode would make them errors.
let strict: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
    name: "PranaBar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PranaBar", targets: ["PranaBar"]),
        .library(name: "PranaKit", targets: ["PranaKit"]),
    ],
    targets: [
        // Foundation-only client and models for the Prana local HTTP API.
        .target(name: "PranaKit", swiftSettings: strict),

        // SwiftUI menu bar app.
        .executableTarget(
            name: "PranaBar",
            dependencies: ["PranaKit"],
            swiftSettings: strict,
            linkerSettings: [
                // Embed Info.plist so `swift run` gets ATS local networking and LSUIElement.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    // Absolute, so it's found whatever directory the build runs from.
                    "-Xlinker", Context.packageDirectory + "/Support/Info.plist",
                ]),
            ]
        ),

        .testTarget(name: "PranaKitTests", dependencies: ["PranaKit"]),
        // The store, the client over HTTP and saved-unit loading, against a fake
        // unit inside the test process.
        .testTarget(name: "PranaBarTests", dependencies: ["PranaBar", "PranaKit"]),
    ]
)
