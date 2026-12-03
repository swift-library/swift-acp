// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

struct BindingEmitter {
  let module: String
  let operations: [Operation]

  private var isClient: Bool { module == "ACPClient" }
  private var header: String {
    SwiftSource.header + "\n\nimport ACPProtocol\nimport ACPRuntime\n\n"
  }
  private var generated: [Operation] { operations.filter { $0.binding == .generated } }

  func emit(into files: inout [String: String]) {
    files["\(module)+MethodPolicy.swift"] = header + policy()
    for surface in Surface.allCases {
      let operations = generated.filter { $0.surface == surface }
      var sections = [outbound(surface, operations: operations)]
      if isClient {
        sections.append(clientRegistrations(surface, operations: operations))
      } else {
        sections += [
          defaults(surface, operations: operations), registrations(surface, operations: operations),
        ]
      }
      files["\(module)+\(surface.namespace)Bindings.swift"] =
        header + sections.joined(separator: "\n\n")
    }
  }

  static func name(for operation: Operation) -> String {
    switch operation.method {
    case "auth/status": return "authStatus"
    case "auth/status_update": return "authStatusUpdate"
    case "providers/list": return "listProviders"
    case "providers/set": return "setProvider"
    case "providers/disable": return "disableProvider"
    case "session/prompt": return "prompt"
    case "session/options": return "sessionOptions"
    case "session/set_mode": return "setMode"
    case "session/set_config_option": return "setConfigOption"
    case "session/set_title": return "setTitle"
    case "session/request_permission": return "requestPermission"
    case "session/update": return "sessionUpdate"
    case "terminal/output": return "terminalOutput"
    case "terminal/wait_for_exit": return "waitForTerminalExit"
    default:
      let words = operation.method.split(separator: "/").map(String.init)
      if words.count == 2, ["session", "terminal", "elicitation", "mcp"].contains(words[0]) {
        return SwiftSource.camel(words[1] + "_" + words[0])
      }
      if words.count == 2 && words[0] == "fs" { return SwiftSource.camel(words[1]) }
      return SwiftSource.camel(operation.method)
    }
  }

  static func capabilities(for operation: Operation) -> [String] {
    switch operation.method {
    case "session/load": return ["loadSession"]
    case "session/list": return ["sessionCapabilities.list"]
    case "session/delete": return ["sessionCapabilities.delete"]
    case "session/resume": return ["sessionCapabilities.resume"]
    case "session/close": return ["sessionCapabilities.close"]
    case "session/fork": return ["sessionCapabilities.fork"]
    case "session/archive", "session/unarchive": return ["sessionCapabilities.archive"]
    case "session/status": return ["sessionCapabilities.status"]
    case "session/options": return ["sessionCapabilities.options"]
    case "session/set_title": return ["sessionCapabilities.title"]
    case "logout": return ["auth.logout"]
    case "auth/status": return ["auth.status"]
    case "providers/list", "providers/set", "providers/disable": return ["providers"]
    case "fs/read_text_file": return ["fs.readTextFile"]
    case "fs/write_text_file": return ["fs.writeTextFile"]
    case "elicitation/complete": return ["elicitation.url"]
    default: return operation.method.hasPrefix("terminal/") ? ["terminal"] : []
    }
  }

  private func policy() -> String {
    let rows = operations.map { operation in
      let side =
        operation.receivingSide == .protocol ? "protocolLevel" : operation.receivingSide.rawValue
      return "  .init(surface: .\(operation.surface.rawValue), side: .\(side), method: "
        + "\(SwiftSource.literal(operation.method)), kind: .\(operation.kind.rawValue), "
        + "binding: .\(operation.binding.rawValue), capabilities: "
        + "\(SwiftSource.literalList(Self.capabilities(for: operation)))),"
    }
    let table = """
      enum _\(module)MethodPolicy {
        enum Side: Sendable { case agent, client, protocolLevel, proxy }
        enum Kind: Sendable { case request, notification }
        enum Binding: Sendable { case generated, manual, excluded, runtime }

        struct Operation: Sendable {
          let surface: ACPSchemaSurface
          let side: Side
          let method: ACPMethod
          let kind: Kind
          let binding: Binding
          let capabilities: [String]
        }

        static let operations: [Operation] = [
      \(rows.joined(separator: "\n"))
        ]

        static func capabilities(
          _ surface: ACPSchemaSurface, _ side: Side, _ method: ACPMethod, _ kind: Kind
        ) -> [String] {
          operations.first {
            $0.surface == surface && $0.side == side && $0.method == method && $0.kind == kind
          }?.capabilities ?? []
        }
      }
      """
    guard !isClient else { return table }
    let requirements = generated.filter { $0.receivingSide == .agent }.map { operation in
      "/// Handles the \(operation.surface.rawValue) \(wireDoc(operation)) operation.\n"
        + signature(operation, context: true, isPublic: false)
    }
    return table + "\n\n" + """
      /// Receives typed operations for the configured agent schema.
      public protocol ACPAgentHandler: ACPAgentLifecycleHandler {
      \(SwiftSource.indent(requirements.joined(separator: "\n\n")))
      }
      """
  }

  private func outbound(_ surface: Surface, operations: [Operation]) -> String {
    let side: Operation.Side = isClient ? .agent : .client
    let target: String
    let owner: String
    if isClient {
      target = surface == .stable ? "ACPClientConnection" : "ACPExperimentalClientConnection"
      owner = surface == .stable ? "self" : "client"
    } else {
      target = surface == .stable ? "ACPAgentContext" : "ACPExperimentalAgentContext"
      owner = surface == .stable ? "self" : "context"
    }
    let methods = operations.filter { $0.receivingSide == side }.map { operation in
      let parameter = operation.kind == .request ? "request" : "notification"
      let timeout = operation.kind == .request ? ", timeout: timeout" : ""
      return """
        /// Sends the \(wireDoc(operation)) operation using the \(surface.rawValue) schema.
        \(signature(operation, context: false, isPublic: true)) {
          try await \(owner).send(\(parameter), surface: .\(surface.rawValue)\(timeout))
        }
        """
    }
    return "extension \(target) {\n" + SwiftSource.indent(methods.joined(separator: "\n\n")) + "\n}"
  }

  private func defaults(_ surface: Surface, operations: [Operation]) -> String {
    let methods = operations.filter {
      $0.receivingSide == .agent
        && (surface == .experimental || !["session/new", "session/prompt"].contains($0.method))
    }.map { operation in
      """
      /// Returns method not found unless the handler implements this operation.
      \(signature(operation, context: true, isPublic: true)) {
        throw ACPRPCError(code: .methodNotFound, message: "Method not found")
      }
      """
    }
    return "extension ACPAgentHandler {\n" + SwiftSource.indent(methods.joined(separator: "\n\n"))
      + "\n}"
  }

  private func clientRegistrations(_ surface: Surface, operations: [Operation]) -> String {
    let namespace = surface.namespace
    let handlers = surface == .stable ? "handlers" : "experimentalHandlers"
    let lines = operations.filter { $0.receivingSide == .client }.map { operation -> String in
      let type = "\(namespace).\(operation.requestType).self"
      switch operation.method {
      case "session/request_permission": return "await bind\(namespace)Permission()"
      case "session/update": return "await bind\(namespace)Updates()"
      case "elicitation/create": return "await bind\(namespace)Elicitation()"
      case "elicitation/complete", "fs/read_text_file", "fs/write_text_file", "mcp/message",
        "auth/status_update":
        let callback =
          operation.method == "elicitation/complete"
          ? "completeElicitation" : Self.name(for: operation)
        return "await route(\(type), \(handlers).\(callback)Handler)"
      default:
        if operation.method.hasPrefix("terminal/") { return "await bindTerminal(\(type))" }
        return "await routeFallback(\(type))"
      }
    }
    return """
      extension ACPClientConnection {
        func install\(namespace)Bindings() async {
      \(SwiftSource.indent(lines.joined(separator: "\n"), by: 4))
        }
      }
      """
  }

  private func registrations(_ surface: Surface, operations: [Operation]) -> String {
    let lines = operations.filter { $0.receivingSide == .agent }.map { operation in
      let function =
        operation.kind == .notification
        ? "bindNotification"
        : (operation.method == "session/prompt" ? "bindPrompt" : "bindRequest")
      let type = "\(surface.namespace).\(operation.requestType)"
      let method = Self.name(for: operation)
      let prompt =
        operation.method == "session/prompt"
        ? ", sessionID: { $0.sessionId }, cancelled: { .init(stopReason: .cancelled) }" : ""
      return "await \(function)(\(type).self\(prompt)) { try await $0.\(method)($1, context: $2) }"
    }
    return """
      extension ACPAgentServer {
        func bind\(surface.namespace)() async {
      \(SwiftSource.indent(lines.joined(separator: "\n"), by: 4))
        }
      }
      """
  }

  private func signature(_ operation: Operation, context: Bool, isPublic: Bool) -> String {
    let namespace = operation.surface.namespace
    let parameter = operation.kind == .request ? "request" : "notification"
    let extra =
      context
      ? ", context: ACPAgentContext"
      : (operation.kind == .request ? ", timeout: Duration? = nil" : "")
    let result = operation.responseType.map { " -> \(namespace).\($0)" } ?? ""
    return (isPublic ? "public " : "")
      + "func \(Self.name(for: operation))(_ \(parameter): \(namespace).\(operation.requestType)\(extra)) async throws\(result)"
  }

  private func wireDoc(_ operation: Operation) -> String { "`\(operation.method)`" }
}
