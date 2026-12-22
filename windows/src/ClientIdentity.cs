using System;
using System.Threading;

namespace VisionCUA
{
    /// <summary>
    /// Human-readable name of the MCP host client shown in the HUD.
    /// Resolved from MCP initialize.params.clientInfo.name with optional
    /// VISION_CUA_CLIENT_NAME override; falls back to "AGY".
    /// </summary>
    internal static class ClientIdentity
    {
        private static readonly object _lock = new object();
        private static string _displayName = ResolveInitial();

        public static string DisplayName
        {
            get { lock (_lock) { return _displayName; } }
        }

        private static string ResolveInitial()
        {
            string? env = Environment.GetEnvironmentVariable("VISION_CUA_CLIENT_NAME")?.Trim();
            return Normalize(string.IsNullOrEmpty(env) ? null : env);
        }

        public static void Configure(string? clientInfoName)
        {
            string? env = Environment.GetEnvironmentVariable("VISION_CUA_CLIENT_NAME")?.Trim();
            string raw = !string.IsNullOrEmpty(env) ? env! : (clientInfoName ?? "");
            string label = Normalize(raw);
            lock (_lock) { _displayName = label; }
        }

        public static string Normalize(string? raw)
        {
            string trimmed = (raw ?? "").Trim();
            if (trimmed.Length == 0) return "AGY";
            string key = trimmed.ToLowerInvariant().Replace('_', '-').Replace(' ', '-');
            switch (key)
            {
                case "antigravity":
                case "agy":
                case "gemini":
                case "gemini-cli":
                case "gemini-cli-mcp":
                    return "AGY";
                case "opencode":
                case "opencode-cli":
                case "opencode-desktop":
                case "rune":
                case "rune-opencode":
                    return "OpenCode";
                case "claude-code":
                case "claude":
                case "claude-cli":
                    return "Claude Code";
                case "cursor":
                case "cursor-agent":
                case "cursor-cli":
                    return "Cursor";
                case "codex":
                case "codex-cli":
                case "openai-codex":
                case "openai-codex-cli":
                    return "Codex";
                default:
                    return trimmed.Length > 20 ? trimmed.Substring(0, 20) : trimmed;
            }
        }
    }
}
