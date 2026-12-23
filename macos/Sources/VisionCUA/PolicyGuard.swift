import Foundation

/// Optional application scoping & safety policy (inspired by Claude Code / Codex guardrails).
/// Zero-config by default (allows everything unless configured via `~/.gemini/config/plugins/vision-cua/policy.json`
/// or environment variables `VISION_CUA_ALLOW_APPS`, `VISION_CUA_DENY_APPS`, `VISION_CUA_READONLY_APPS`).
/// Automatically hot-reloads `policy.json` whenever its modification date changes (no MCP restart required).
final class PolicyGuard {
    static let shared = PolicyGuard()

    private struct PolicyRules {
        var allowApps: [String] = []
        var denyApps: [String] = []
        var readonlyApps: [String] = []
    }

    private let lock = NSLock()
    private let policyPath: String
    private var lastMtime: Date? = nil
    private var cachedFileRules = PolicyRules()
    private let envRules: PolicyRules

    private init() {
        self.policyPath = NSString(string: "~/.gemini/config/plugins/vision-cua/policy.json").expandingTildeInPath
        self.envRules = PolicyRules(
            allowApps: Self.parseEnvList("VISION_CUA_ALLOW_APPS"),
            denyApps: Self.parseEnvList("VISION_CUA_DENY_APPS"),
            readonlyApps: Self.parseEnvList("VISION_CUA_READONLY_APPS")
        )
        reloadIfNeededLocked()
    }

    private static func parseEnvList(_ key: String) -> [String] {
        guard let raw = ProcessInfo.processInfo.environment[key], !raw.isEmpty else { return [] }
        return raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func reloadIfNeededLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: policyPath),
              let mtime = attrs[.modificationDate] as? Date else {
            if lastMtime != nil {
                lastMtime = nil
                cachedFileRules = PolicyRules()
            }
            return
        }
        if lastMtime == mtime { return }
        lastMtime = mtime

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: policyPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        func strList(_ key: String) -> [String] {
            (obj[key] as? [String])?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
        }
        cachedFileRules = PolicyRules(
            allowApps: strList("allow_apps"),
            denyApps: strList("deny_apps"),
            readonlyApps: strList("readonly_apps")
        )
    }

    private func effectiveRules() -> PolicyRules {
        lock.withLock {
            reloadIfNeededLocked()
            return PolicyRules(
                allowApps: cachedFileRules.allowApps + envRules.allowApps,
                denyApps: cachedFileRules.denyApps + envRules.denyApps,
                readonlyApps: cachedFileRules.readonlyApps + envRules.readonlyApps
            )
        }
    }

    private static func matches(_ pattern: String, appName: String, bundleID: String) -> Bool {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !p.isEmpty else { return false }
        let name = appName.lowercased()
        // Exact basename matching for Windows-style executable patterns (e.g. "Code.exe") so a bare
        // substring never catches unrelated apps like "OpenCode.exe".
        if p.hasSuffix(".exe") {
            return name == p
        }
        return name.contains(p) || (!bundleID.isEmpty && bundleID.lowercased().contains(p))
    }

    /// Checks whether an operation (`isWrite == false` for `look`, `isWrite == true` for `act`/`launch`/`focus`/`move_resize`)
    /// is allowed against `(appName, bundleID)`. Returns `nil` when allowed, or a clear block message when denied.
    func check(appName: String, bundleID: String = "", isWrite: Bool) -> String? {
        let rules = effectiveRules()
        if rules.allowApps.isEmpty && rules.denyApps.isEmpty && rules.readonlyApps.isEmpty {
            return nil
        }

        if let denied = rules.denyApps.first(where: { Self.matches($0, appName: appName, bundleID: bundleID) }) {
            return "Blocked by VisionCUA policy: '\(appName)' matches deny_apps ('\(denied)'). Edit \(policyPath) to allow."
        }
        if !rules.allowApps.isEmpty {
            let allowed = rules.allowApps.contains { Self.matches($0, appName: appName, bundleID: bundleID) }
            if !allowed {
                return "Blocked by VisionCUA policy: '\(appName)' is not in allow_apps (\(rules.allowApps.joined(separator: ", ")))."
            }
        }
        if isWrite, let ro = rules.readonlyApps.first(where: { Self.matches($0, appName: appName, bundleID: bundleID) }) {
            return "Blocked by VisionCUA policy: '\(appName)' is read-only (readonly_apps: '\(ro)'). Visual `look` is allowed, `act` is blocked."
        }
        return nil
    }

    func summaryJSON() -> JSONValue {
        let r = effectiveRules()
        return .object([
            "policy_file": .string(policyPath),
            "file_exists": .bool(FileManager.default.fileExists(atPath: policyPath)),
            "allow_apps": .array(r.allowApps.map { .string($0) }),
            "deny_apps": .array(r.denyApps.map { .string($0) }),
            "readonly_apps": .array(r.readonlyApps.map { .string($0) })
        ])
    }
}
