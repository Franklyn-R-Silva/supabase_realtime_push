// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "supabase_realtime_push",
  platforms: [
    .iOS("13.0")
  ],
  products: [
    .library(name: "supabase-realtime-push", targets: ["supabase_realtime_push"])
  ],
  dependencies: [
    // Flutter puts it next to the plugin when it builds the app.
    .package(name: "FlutterFramework", path: "../FlutterFramework")
  ],
  targets: [
    .target(
      name: "supabase_realtime_push",
      dependencies: [
        .product(name: "FlutterFramework", package: "FlutterFramework")
      ],
      resources: [
        .process("PrivacyInfo.xcprivacy")
      ]
    )
  ]
)
