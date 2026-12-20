# VisionCUA

**Fast, native, background-first multimodal Computer Use MCP plugin + Flash subagent for Google Antigravity (macOS & Windows).**

Built for vision agents (**Google Antigravity**, Claude Code, Cursor, Codex, Gemini) that see the screen directly instead of wading through 50KB accessibility dumps — with **35–60ms stateless GPU capture** (`0%` idle CPU), **zero cursor hijacking**, **zero focus stealing**, **same-PID floating panel & `QMenu`/`QComboBox` auto-routing**, **negative-Y multi-monitor support**, **2-mode non-flickering inner-window Google HUD**, **app scoping policy**, and a bundled **`desktop-cua` Flash subagent** (just like Antigravity's built-in `browser`).

---

## Why VisionCUA?

| Feature | macOS (`macos/`, Swift) | Windows (`windows/`, C# .NET 8) |
|---|---|---|
| **Background capture (even occluded windows)** | Stateless 35–60ms `SCScreenshotManager` GPU app-composite (`include_panels: true` captures main window + floating `NSPanel`s/`QMenu`s without Antigravity, works on negative-Y multi-monitor, 0% idle CPU) | Stateless `PrintWindow(PW_RENDERFULLCONTENT)` + shadowless `DWMWA_EXTENDED_FRAME_BOUNDS` + same-PID floating panel/popup composite (`include_panels: true`, multi-monitor negative-X/Y safe, 0% idle CPU) |
| **Background input (no cursor hijack)** | Tier 1: `AXUIElement` (window-guarded) · Tier 2: window-bound `NSEvent` + SkyLight `ownerCid` + same-PID child/popup auto-routing + RU/non-Latin TIS layout-proof hotkeys + `ax_guard` on `replace: true` | Tier 1: COM `IUIAutomation` (window-guarded, Qt CheckBox/ComboBox-safe) · Tier 2: window-bound `PostMessageW` + same-PID panel/popup auto-routing + `uia_guard` on `replace: true` · Tier 3: `SendInput` fallback |
| **3D / Creative apps (Blender, Figma, etc.)** | Left/Middle/Right `drag`, `modifiers`, `move`+`key`, `numpad0..9`, Continuous Grab warp guard | Left/Middle/Right `drag`, `modifiers`, `scroll` + modifiers, `numpad0..9`, PerMonitorV2 DPI |
| **Native Menu Bar invocation (`op: "menu"`)** | Background `AXMenuBar` traversal | Background COM `IUIAutomation` `MenuBar`/`MenuItem` traversal |
| **Smart visual settle** | Live 32×20 perceptual frame-diff (~315ms click + settle) | Live 32×20 perceptual frame-diff (`105ms` stable window) |
| **Precision targeting** | Normalized `0..1000`, edge-only `ruler`, 1:1 Retina `zoom` + sticky `keep_zoom` | Normalized `0..1000`, edge-only `ruler`, 1:1 native `zoom` + sticky `keep_zoom` |
| **Micro-video (`.mp4`)** | Hardware H.264 `VideoToolbox` / `AVAssetWriter` (+ optional app/system audio) | Native Windows Media Foundation `IMFSinkWriter` H.264 (zero FFmpeg required) |
| **Live Session HUD** | Strictly inner-window 4-color volumetric glow + 2-mode unobstructed/occlusion Z-order (never sinks behind app, zero bleed) + crisp vector SVG dart `AGY` cursor (`sharingType = .none`, 120s session hold) | Strictly inner-window 4-color volumetric glow + Z-order occlusion cutout (same-PID aware, zero batch flicker, 120s session hold) + vector dart `AGY` cursor (`WDA_EXCLUDEFROMCAPTURE`) |
| **Safety & Kill-switches** | Global `Esc×2` + foreground physical mouse-move takeover (`CGEventTap`) + hot-reloaded `policy.json` (`allow_apps`, `deny_apps`, `readonly_apps`) | Global `Esc×2` (`WH_KEYBOARD_LL`) + foreground physical mouse-move takeover (`WH_MOUSE_LL`) + hot-reloaded `policy.json` (`allow_apps`, `deny_apps`, `readonly_apps`) |
| **Fast Flash Subagent** | Bundled Antigravity `desktop-cua` subagent (`Model: "flash"` default, just like `browser`) | Bundled Antigravity `desktop-cua` subagent (`Model: "flash"` default) |
| **Packaging** | Single native Swift binary (~6s compile, zero external deps) | Single self-contained `vision-cua.exe` (pure Win32 + COM, zero WinForms/WPF bloat) |

---

## The 3 MCP Tools

1. **`windows`** — List visible windows & floating `NSPanel`s (sorted frontmost & largest first, enriched generic plugin panel titles, `include_hidden: true` optional), or `launch` (in background), `focus` (preserves floating panels without burying them behind the main window), or `move_resize` in `0..1000` screen coordinates.
2. **`look`** — Capture a window (by `window_id` or `app`, even when occluded or on a negative-Y secondary display) or full `screen` in **35–60ms** via stateless `SCScreenshotManager` (`0%` idle CPU). Supports:
   - `include_panels: true` (default) — GPU app-composite of the app's main window + floating `NSPanel`s, plugin UIs, and `QMenu`/`QComboBox` popups without overlapping Antigravity
   - `ruler: true` — subtle edge-only `0..1000` coordinate ticks (zero clutter over center UI)
   - `zoom: [x1, y1, x2, y2]` — 1:1 native-resolution crop with stateful `frame_id`
   - `ax_hints: true` — compact interactive control centers
   - `watch_seconds` (+ `audio: true` on macOS) — hardware H.264 `.mp4` clip
3. **`act`** — Execute an ordered batch of actions in a single call, wait for visual settle, and return `changed`, `changed_pct`, `changed_bbox`, `popup_open` / `popup_window_id`, `image_path` (with click crosshairs), and optional `video_path` (`record: true`):
   - Ops: `click` (auto-routes clicks into same-PID floating panels & transient popups, uses `nsevent_pid` for Qt `AXCheckBox`/`QComboBox`), `move`, `drag` (`button: left|middle|right`, `modifiers`), `scroll` (`dx, dy, modifiers`), `type` (`replace: true` guarded by `ax_guard` so non-editable Timeline/Media Pool widgets are never accidentally wiped; optional `force_replace: true`), `paste` (Unicode/Cyrillic-safe clipboard restore), `key` (Carbon TIS ASCII layout-proof hotkeys under Russian/non-Latin layouts + fast rapid key batching), `menu` (`path: ["File", "Export", ...]`), `wait`, `focus`
   - `frame_id` — accepts `frame_id` from zoomed OR `screen: true` captures combined with `window_id`/`app` (zero manual coordinate conversion)
   - `keep_focus: true` — keeps apps with `hidesOnDeactivate` panels (e.g. DaVinci Resolve Fairlight) active across calls
   - `keep_zoom: true` — preserves zoomed crop across chained clicks inside small toolbars
   - `done: true` — smoothly fades out the continuous `thinking…` session HUD immediately when finished

---

## Fast Flash Subagent (`desktop-cua`)

VisionCUA ships a native Antigravity subagent ([`plugin/agents/desktop-cua.md`](plugin/agents/desktop-cua.md)) modeled after Antigravity's built-in `browser` subagent:
- Multi-step native GUI loops (3+ interactions) automatically delegate to `desktop-cua` with **`Model: "flash"`** by default — keeping main chat context clean and running visual loops at 250–350 TPS.
- Minimal tool footprint (`read_file` + VisionCUA MCP) with inline tool signatures so the subagent acts on turn 1 with zero schema lookup overhead.

---

## Safety Guardrails & App Policy (`policy.json`)

- **Double-Esc (`Esc×2`)** immediately aborts any running batch or recording.
- **Foreground Mouse-Move Takeover:** moving your physical mouse (`≥ 48pt`) during a `background: false` batch immediately halts execution (`abort_reason: "mouse_move"`) without yanking the cursor back — while `background: true` leaves your physical mouse 100% free.
- **Optional App Scoping:** drop a `~/.gemini/config/plugins/vision-cua/policy.json` (see [`plugin/policy.example.json`](plugin/policy.example.json), hot-reloaded on save with no restart) or set `VISION_CUA_ALLOW_APPS`, `VISION_CUA_DENY_APPS`, `VISION_CUA_READONLY_APPS`:

```json
{
  "allow_apps": [],
  "deny_apps": ["1Password", "Keychain Access", "Passwords"],
  "readonly_apps": ["Terminal", "iTerm2"]
}
```

---

## Quick Install

### macOS (Apple Silicon / Intel, macOS 14+)

```bash
git clone https://github.com/jugchxxx/vision-cua.git
cd vision-cua
./scripts/install.sh
```

Grant **Accessibility** and **Screen Recording** permissions to your host app (e.g. Antigravity / Cursor / Terminal), then restart it.

### Windows (Windows 10 2004+ / Windows 11, x64 & ARM64)

```powershell
git clone https://github.com/jugchxxx/vision-cua.git
cd vision-cua
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

*(Or download a prebuilt standalone binary directly from [GitHub Releases](https://github.com/jugchxxx/vision-cua/releases/latest) — no .NET runtime or Swift toolchain required.)*

### Using with Any MCP Client (Claude Code, Cursor, Codex, Antigravity)

Add the binary to your client's `mcp_config.json`:

```json
{
  "mcpServers": {
    "vision-cua": {
      "command": "/path/to/vision-cua",
      "args": ["mcp"]
    }
  }
}
```

---

## CLI Utilities

```bash
# Check permissions / display / runtime status
vision-cua doctor

# List visible windows as JSON
vision-cua windows [app-filter]

# Preview the inner-window Google volumetric HUD & vector AGY cursor
vision-cua demo-hud [app-name]

# Run as MCP stdio server
vision-cua mcp
```

Set `VISION_CUA_NO_OVERLAY=1` in the environment to run completely headless without the visual HUD.

---

## Repository Layout

```text
vision-cua/
├── macos/                  # Native Swift 5.10+ / macOS 14+ implementation (0% idle CPU, PolicyGuard, 2-mode HUD)
├── windows/                # Native C# .NET 8 / Win32 + COM UIA + Media Foundation implementation
├── assets/cursor.svg       # Canonical vector AGY dart cursor
├── plugin/                 # Antigravity plugin bundle: plugin.json, AGENTS.md, desktop-cua.md, policy.example.json
├── scripts/                # One-command macOS (install.sh) and Windows (install.ps1) installers
└── .github/workflows/      # Cross-platform CI & GitHub Release pipeline (macOS + Windows)
```

## License

MIT
