// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import _ACPProtocolGeneratorCore

@main
struct ACPProtocolGeneratorTool {
  private static let usage = """
    Usage: acp-protocol-generator generate --schema-root <path> --output-root <path>
      --output-kind <protocol|client-bindings|agent-bindings|all> [--inventory-out <path>] [--quiet]
    """

  static func main() {
    do {
      try run(Array(CommandLine.arguments.dropFirst()))
    } catch {
      FileHandle.standardError.write(Data("error: \(error)\n".utf8))
      Foundation.exit(1)
    }
  }

  private static func run(_ arguments: [String]) throws {
    if arguments == ["--help"] || arguments == ["generate", "--help"] {
      print(usage)
      return
    }
    guard arguments.first == "generate" else { throw GeneratorError(usage) }
    var options: [String: String] = [:]
    var quiet = false
    var remainder = arguments.dropFirst()
    while let option = remainder.popFirst() {
      if option == "--quiet", !quiet {
        quiet = true
        continue
      }
      guard
        ["--schema-root", "--output-root", "--output-kind", "--inventory-out"].contains(option),
        options[option] == nil, let value = remainder.popFirst(), !value.hasPrefix("--")
      else { throw GeneratorError("Invalid option '\(option)'\n\(usage)") }
      options[option] = value
    }
    guard let schema = options["--schema-root"], let output = options["--output-root"],
      let kind = options["--output-kind"].flatMap(
        ACPProtocolSourceGenerator.OutputKind.init(rawValue:))
    else { throw GeneratorError(usage) }
    let inventory = options["--inventory-out"].map { URL(fileURLWithPath: $0) }
    let written = try ACPProtocolSourceGenerator.generate(
      schemaRoot: URL(fileURLWithPath: schema), outputRoot: URL(fileURLWithPath: output),
      kind: kind, inventoryURL: inventory)
    if !quiet { print("Generated \(written.count) ACP output files.") }
  }
}
