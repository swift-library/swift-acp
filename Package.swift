// swift-tools-version: 6.3
// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import PackageDescription

let package = Package(
  name: "swift-acp",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "ACPRuntime", targets: ["ACPRuntime"]),
    .library(name: "ACPProtocol", targets: ["ACPProtocol"]),
    .library(name: "ACPClient", targets: ["ACPClient"]),
    .library(name: "ACPAgent", targets: ["ACPAgent"]),
    .library(name: "ACPStdio", targets: ["ACPStdio"]),
    .library(name: "ACPTestingSupport", targets: ["ACPTestingSupport"]),
  ],
  dependencies: [
    .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.0")
  ],
  targets: [
    .plugin(
      name: "ACPProtocolGenerator",
      capability: .buildTool(),
      dependencies: ["acp-protocol-generator"]
    ),
    .plugin(
      name: "ACPProtocolGeneratorCommand",
      capability: .command(
        intent: .custom(
          verb: "acp-protocol-generator",
          description: "Generate ACP protocol inventory and diagnostics"
        ),
        permissions: [
          .writeToPackageDirectory(
            reason: "Write api-inventory.json and schema refresh diagnostics"
          )
        ]
      ),
      dependencies: ["acp-protocol-generator"]
    ),
    .target(
      name: "_ACPProtocolGeneratorCore",
      path: "Plugins/_ACPProtocolGeneratorCore"
    ),
    .executableTarget(
      name: "acp-protocol-generator",
      dependencies: ["_ACPProtocolGeneratorCore"],
      path: "Plugins/ACPProtocolGeneratorTool"
    ),
    .target(
      name: "ACPRuntime"
    ),
    .target(
      name: "ACPProtocol",
      dependencies: ["ACPRuntime"],
      plugins: ["ACPProtocolGenerator"]
    ),
    .target(
      name: "ACPClient",
      dependencies: ["ACPProtocol", "ACPRuntime"],
      plugins: ["ACPProtocolGenerator"]
    ),
    .target(
      name: "ACPAgent",
      dependencies: ["ACPProtocol", "ACPRuntime"],
      plugins: ["ACPProtocolGenerator"]
    ),
    .target(
      name: "_ACPProcess"
    ),
    .target(
      name: "ACPStdio",
      dependencies: ["ACPRuntime", "_ACPProcess"]
    ),
    .target(
      name: "ACPTestingSupport",
      dependencies: ["ACPProtocol", "ACPRuntime"]
    ),
    .testTarget(
      name: "ACPProtocolGeneratorTests",
      dependencies: ["_ACPProtocolGeneratorCore"]
    ),
    .testTarget(
      name: "ACPProtocolTests",
      dependencies: ["ACPProtocol", "ACPRuntime"]
    ),
    .testTarget(
      name: "ACPRuntimeTests",
      dependencies: ["ACPRuntime", "ACPProtocol", "ACPTestingSupport"]
    ),
    .testTarget(
      name: "ACPClientTests",
      dependencies: ["ACPClient", "ACPAgent", "ACPProtocol", "ACPRuntime", "ACPTestingSupport"]
    ),
    .testTarget(
      name: "ACPAgentTests",
      dependencies: ["ACPAgent", "ACPClient", "ACPProtocol", "ACPRuntime", "ACPTestingSupport"]
    ),
    .executableTarget(
      name: "_ACPStdioFixture",
      dependencies: ["ACPStdio", "ACPRuntime"],
      path: "Tests/ACPStdioFixture"
    ),
    .testTarget(
      name: "ACPStdioTests",
      dependencies: [
        "ACPStdio", "ACPClient", "ACPAgent", "ACPProtocol", "ACPRuntime", "_ACPProcess",
        "_ACPStdioFixture",
      ]
    ),
  ]
)
