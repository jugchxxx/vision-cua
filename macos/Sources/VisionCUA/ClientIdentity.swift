import Foundation

/// Human-readable name of the MCP host client shown in the HUD
/// ("<Client> is using <App>" / "✦ <Client> · clicking").
///
/// Resolved from the standard MCP `initialize.params.clientInfo.name`, with an
/// optional `VISION_CUA_CLIENT_NAME` environment override. Falls back to "AGY"
/// when the host does not identify itself.
enum ClientIdentity {
    private static let lock = NSLock()
    private static var _displayName: String = {
        let env = (ProcessInfo.processInfo.environment["VISION_CUA_CLIENT_NAME"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalize(env.isEmpty ? nil : env)
    }()

    static var displayName: String {
        lock.lock()
        defer { lock.unlock() }
        return _displayName
    }

    static func configure(clientInfoName: String?) {
        let env = (ProcessInfo.processInfo.environment["VISION_CUA_CLIENT_NAME"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = env.isEmpty ? clientInfoName : env
        let label = normalize(raw)
        lock.lock()
        _displayName = label
        lock.unlock()
    }

    static func normalize(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "AGY" }
        let key = trimmed.lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch key {
        case "antigravity", "agy", "gemini", "gemini-cli", "gemini-cli-mcp":
            return "AGY"
        case "opencode", "opencode-cli", "opencode-desktop", "rune", "rune-opencode":
            return "OpenCode"
        case "claude-code", "claude", "claude-cli":
            return "Claude Code"
        case "cursor", "cursor-agent", "cursor-cli":
            return "Cursor"
        case "codex", "codex-cli", "openai-codex", "openai-codex-cli":
            return "Codex"
        default:
            return String(trimmed.prefix(20))
        }
    }
}
