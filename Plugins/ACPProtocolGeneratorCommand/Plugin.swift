// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import PackagePlugin

@main
struct ACPProtocolGeneratorCommand: CommandPlugin {
  func performCommand(context: PluginContext, arguments: [String]) async throws {
    let schema = context.package.directoryURL.appending(path: "Vendor/ACPProtocolSchema")
    let process = Process()
    process.executableURL = try context.tool(named: "acp-protocol-generator").url
    process.arguments =
      arguments.isEmpty
      ? [
        "generate", "--schema-root", schema.path, "--output-root",
        context.pluginWorkDirectoryURL.path, "--output-kind", "all", "--inventory-out",
        schema.appending(path: "api-inventory.json").path,
      ]
      : arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationReason != .exit || process.terminationStatus != 0 {
      Diagnostics.error("ACP protocol generator exited with status \(process.terminationStatus)")
      throw GeneratorFailure.failed
    }
  }

  private enum GeneratorFailure: Error {
    case failed
  }
}
