// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import PackagePlugin

@main
struct ACPProtocolGenerator: BuildToolPlugin {
  func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
    let kind: String
    let paths: [String]
    switch target.name {
    case "ACPProtocol":
      kind = "protocol"
      paths =
        ["ACPProtocol+Generated.swift"]
        + ["Stable", "Experimental"].flatMap { surface in
          (1...4).map { "\(surface)/ACPProtocol+\(surface)Types\($0).swift" }
            + ["\(surface)/ACPProtocol+\(surface)Methods.swift"]
        }
    case "ACPClient", "ACPAgent":
      kind = target.name == "ACPClient" ? "client-bindings" : "agent-bindings"
      paths = ["MethodPolicy", "StableBindings", "ExperimentalBindings"].map {
        "\(target.name)+\($0).swift"
      }
    default:
      return []
    }
    let input = context.package.directoryURL.appending(path: "Vendor/ACPProtocolSchema")
    let output = context.pluginWorkDirectoryURL.appending(path: target.name)
    let inputs = [
      "upstream.lock.json", "method-adoption.json", "stable/schema.json", "stable/meta.json",
      "experimental/schema.unstable.json", "experimental/meta.unstable.json",
    ]
    return [
      .buildCommand(
        displayName: "Generate \(target.name) from the vendored ACP schemas",
        executable: try context.tool(named: "acp-protocol-generator").url,
        arguments: [
          "generate", "--schema-root", input.path, "--output-root", output.path,
          "--output-kind", kind, "--quiet",
        ],
        inputFiles: inputs.map { input.appending(path: $0) },
        outputFiles: paths.map { output.appending(path: $0) })
    ]
  }
}
