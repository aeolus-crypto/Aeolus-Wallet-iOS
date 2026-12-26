// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AeolusNative",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "AeolusNative", targets: ["AeolusNative"])
    ],
    dependencies: [
        .package(url: "https://github.com/ionic-team/capacitor-swift-pm.git", from: "8.0.0")
    ],
    targets: [
        // Tor
        .binaryTarget(name: "ZephyrIOS", path: "ios/Frameworks/ZephyrIOS.xcframework"),
        // Wallet engine: unpacked by zephyr-wallet-ffi/install.py
        .binaryTarget(name: "ZephyrWalletFFI", path: "ios/Frameworks/ZephyrWalletFFI.xcframework"),
        .target(name: "CZephyrWallet", dependencies: ["ZephyrWalletFFI"], path: "ios/Sources/CZephyrWallet"),
        .target(
            name: "AeolusNative",
            dependencies: [
                .product(name: "Capacitor", package: "capacitor-swift-pm"),
                .product(name: "Cordova", package: "capacitor-swift-pm"),
                "ZephyrIOS",
                "CZephyrWallet"
            ],
            path: "ios/Sources/AeolusNative",
            resources: [.copy("Resources/cacert.pem")],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedLibrary("z"),
                .linkedFramework("Security"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("MessageUI"),
                .linkedFramework("AVFoundation")
            ]
        )
    ]
)
