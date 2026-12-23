using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;

namespace VisionCUA
{
    /// <summary>
    /// Optional application scoping &amp; safety policy (1:1 parity with macOS VisionCUA v0.2.9).
    /// Zero-config by default (allows everything unless configured via
    /// `%USERPROFILE%\.gemini\config\plugins\vision-cua\policy.json` or environment variables
    /// `VISION_CUA_ALLOW_APPS`, `VISION_CUA_DENY_APPS`, `VISION_CUA_READONLY_APPS`).
    /// Hot-reloads `policy.json` automatically whenever its LastWriteTimeUtc changes.
    /// </summary>
    internal sealed class PolicyGuard
    {
        public static readonly PolicyGuard Shared = new PolicyGuard();

        private sealed class PolicyRules
        {
            public List<string> AllowApps { get; init; } = new List<string>();
            public List<string> DenyApps { get; init; } = new List<string>();
            public List<string> ReadonlyApps { get; init; } = new List<string>();
        }

        private readonly object _lock = new object();
        private readonly string _policyPath;
        private DateTime? _lastMtimeUtc;
        private PolicyRules _cachedFileRules = new PolicyRules();
        private readonly PolicyRules _envRules;

        private PolicyGuard()
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            _policyPath = Path.Combine(home, ".gemini", "config", "plugins", "vision-cua", "policy.json");
            _envRules = new PolicyRules
            {
                AllowApps = ParseEnvList("VISION_CUA_ALLOW_APPS"),
                DenyApps = ParseEnvList("VISION_CUA_DENY_APPS"),
                ReadonlyApps = ParseEnvList("VISION_CUA_READONLY_APPS")
            };
            ReloadIfNeededLocked();
        }

        private static List<string> ParseEnvList(string key)
        {
            string? raw = Environment.GetEnvironmentVariable(key);
            if (string.IsNullOrWhiteSpace(raw)) return new List<string>();
            return raw.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Where(s => s.Length > 0)
                .ToList();
        }

        private void ReloadIfNeededLocked()
        {
            if (!File.Exists(_policyPath))
            {
                if (_lastMtimeUtc.HasValue)
                {
                    _lastMtimeUtc = null;
                    _cachedFileRules = new PolicyRules();
                }
                return;
            }

            DateTime mtime;
            try { mtime = File.GetLastWriteTimeUtc(_policyPath); }
            catch { return; }

            if (_lastMtimeUtc.HasValue && _lastMtimeUtc.Value == mtime) return;
            _lastMtimeUtc = mtime;

            try
            {
                string raw = File.ReadAllText(_policyPath);
                if (JsonNode.Parse(raw) is not JsonObject obj) return;

                static List<string> ReadList(JsonObject o, string key)
                {
                    if (o[key] is not JsonArray arr) return new List<string>();
                    return arr
                        .Select(n => n?.GetValue<string>()?.Trim() ?? "")
                        .Where(s => s.Length > 0)
                        .ToList();
                }

                _cachedFileRules = new PolicyRules
                {
                    AllowApps = ReadList(obj, "allow_apps"),
                    DenyApps = ReadList(obj, "deny_apps"),
                    ReadonlyApps = ReadList(obj, "readonly_apps")
                };
            }
            catch { }
        }

        private PolicyRules EffectiveRules()
        {
            lock (_lock)
            {
                ReloadIfNeededLocked();
                return new PolicyRules
                {
                    AllowApps = _cachedFileRules.AllowApps.Concat(_envRules.AllowApps).ToList(),
                    DenyApps = _cachedFileRules.DenyApps.Concat(_envRules.DenyApps).ToList(),
                    ReadonlyApps = _cachedFileRules.ReadonlyApps.Concat(_envRules.ReadonlyApps).ToList()
                };
            }
        }

        private static bool Matches(string pattern, string appName, string processPath)
        {
            string p = pattern.Trim().ToLowerInvariant();
            if (p.Length == 0) return false;
            string name = appName.ToLowerInvariant();
            // Exact executable basename for "*.exe" patterns (e.g. "Code.exe"), never substring:
            // a plain Contains("code.exe") would also match "OpenCode.exe".
            if (p.EndsWith(".exe", StringComparison.Ordinal))
            {
                if (name == p) return true;
                if (string.IsNullOrEmpty(processPath)) return false;
                string baseName = Path.GetFileName(processPath).ToLowerInvariant();
                return baseName == p;
            }
            return name.Contains(p)
                || (!string.IsNullOrEmpty(processPath) && processPath.ToLowerInvariant().Contains(p));
        }

        /// <summary>
        /// Checks whether an operation (`isWrite == false` for `look`, `isWrite == true` for `act`/`launch`/`focus`/`move_resize`)
        /// is allowed against `(appName, processPath)`. Returns `null` when allowed, or a clear block message when denied.
        /// </summary>
        public string? Check(string appName, string processPath = "", bool isWrite = false)
        {
            var rules = EffectiveRules();
            if (rules.AllowApps.Count == 0 && rules.DenyApps.Count == 0 && rules.ReadonlyApps.Count == 0)
                return null;

            string? denied = rules.DenyApps.FirstOrDefault(p => Matches(p, appName, processPath));
            if (denied != null)
                return $"Blocked by VisionCUA policy: '{appName}' matches deny_apps ('{denied}'). Edit {_policyPath} to allow.";

            if (rules.AllowApps.Count > 0)
            {
                bool allowed = rules.AllowApps.Any(p => Matches(p, appName, processPath));
                if (!allowed)
                    return $"Blocked by VisionCUA policy: '{appName}' is not in allow_apps ({string.Join(", ", rules.AllowApps)}).";
            }

            if (isWrite)
            {
                string? ro = rules.ReadonlyApps.FirstOrDefault(p => Matches(p, appName, processPath));
                if (ro != null)
                    return $"Blocked by VisionCUA policy: '{appName}' is read-only (readonly_apps: '{ro}'). Visual `look` is allowed, `act` is blocked.";
            }

            return null;
        }

        public JsonObject SummaryJson()
        {
            var r = EffectiveRules();
            static JsonArray ToArr(List<string> items)
            {
                var a = new JsonArray();
                foreach (var s in items) a.Add(s);
                return a;
            }
            return new JsonObject
            {
                ["policy_file"] = _policyPath,
                ["file_exists"] = File.Exists(_policyPath),
                ["allow_apps"] = ToArr(r.AllowApps),
                ["deny_apps"] = ToArr(r.DenyApps),
                ["readonly_apps"] = ToArr(r.ReadonlyApps)
            };
        }
    }
}
