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
    private static var _prefersInlineImages: Bool = resolveInlinePreference(clientInfoName: nil)

    static var displayName: String {
        lock.lock()
        defer { lock.unlock() }
        return _displayName
    }

    /// True for hosts known to forward MCP ImageContent natively to the model, or when
    /// `VISION_CUA_INLINE_IMAGES=1` is set. Used as the default for `look` only (never `act`).
    static var prefersInlineImages: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _prefersInlineImages
    }

    private static func resolveInlinePreference(clientInfoName: String?) -> Bool {
        let env = (ProcessInfo.processInfo.environment["VISION_CUA_INLINE_IMAGES"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["1", "true", "yes", "on"].contains(env) { return true }
        if ["0", "false", "no", "off"].contains(env) { return false }
        let key = (clientInfoName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        return [
            "opencode", "opencode-cli", "opencode-desktop", "rune", "rune-opencode",
            "claude-code", "claude", "claude-cli",
            "cursor", "cursor-agent", "cursor-cli",
            "codex", "codex-cli", "openai-codex", "openai-codex-cli"
        ].contains(key)
    }

    static func configure(clientInfoName: String?) {
        let env = (ProcessInfo.processInfo.environment["VISION_CUA_CLIENT_NAME"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = env.isEmpty ? clientInfoName : env
        let label = normalize(raw)
        let inlinePref = resolveInlinePreference(clientInfoName: clientInfoName)
        lock.lock()
        _displayName = label
        _prefersInlineImages = inlinePref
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
