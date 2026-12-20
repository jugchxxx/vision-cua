# VisionCUA

**Fast, native, background-first multimodal Computer Use MCP plugin for Google Antigravity (macOS & Windows).**

Built for vision agents (**Google Antigravity**, Claude Code, Cursor, Codex, Gemini) that see the screen directly instead of wading through 50KB accessibility dumps — with **zero cursor hijacking**, **zero focus stealing**, **strictly inner-window Google 4-color volumetric HUD**, and **only 3 crisp MCP tools** (`windows`, `look`, `act`).

---

## Why VisionCUA?

| Feature | macOS (`macos/`, Swift) | Windows (`windows/`, C# .NET 8) |
|---|---|---|
| **Background capture (even occluded windows)** | Stateless 35–60ms `SCScreenshotManager` GPU app-composite (`include_panels: true` captures main window + floating `NSPanel`s/`QMenu`s without Antigravity, works on negative-Y multi-monitor, 0% idle CPU) | `PrintWindow(PW_RENDERFULLCONTENT)` + shadowless `DWMWA_EXTENDED_FRAME_BOUNDS` |
| **Background input (no cursor hijack)** | Tier 1: `AXUIElement` (window-guarded) · Tier 2: window-bound `NSEvent` + SkyLight `ownerCid` + same-PID child/popup auto-routing + RU/non-Latin TIS layout-proof hotkeys + `ax_guard` on `replace: true` | Tier 1: COM `IUIAutomation` · Tier 2: window-bound `PostMessageW` · Tier 3: `SendInput` fallback |
| **3D / Creative apps (Blender, Figma, etc.)** | Left/Middle/Right `drag`, `modifiers`, `move`+`key`, `numpad0..9`, Continuous Grab warp guard | Left/Middle/Right `drag`, `modifiers`, `scroll` + modifiers, `numpad0..9`, PerMonitorV2 DPI |
| **Native Menu Bar invocation (`op: "menu"`)** | Background `AXMenuBar` traversal | Background COM `IUIAutomation` `MenuBar`/`MenuItem` traversal |
| **Smart visual settle** | Live 32×20 perceptual frame-diff (~315ms click + settle) | Live 32×20 perceptual frame-diff (`105ms` stable window) |
| **Precision targeting** | Normalized `0..1000`, edge-only `ruler`, 1:1 Retina `zoom` + sticky `keep_zoom` | Normalized `0..1000`, edge-only `ruler`, 1:1 native `zoom` + sticky `keep_zoom` |
| **Micro-video (`.mp4`)** | Hardware H.264 `VideoToolbox` / `AVAssetWriter` (+ optional app/system audio) | Native Windows Media Foundation `IMFSinkWriter` H.264 (zero FFmpeg required) |
| **Live Session HUD** | Strictly inner-window 4-color volumetric glow + 2-mode unobstructed/occlusion Z-order (never sinks behind app, zero bleed) + crisp vector SVG dart `AGY` cursor (`sharingType = .none`) | Strictly inner-window 4-color volumetric glow + Z-order occlusion cutout + vector dart `AGY` cursor (`WDA_EXCLUDEFROMCAPTURE`) |
| **Safety & Kill-switches** | Global `Esc×2` + foreground physical mouse-move takeover (`CGEventTap`) + hot-reloaded `policy.json` (`allow_apps`, `deny_apps`, `readonly_apps`) | Global `Esc×2` (`WH_KEYBOARD_LL`) |
| **Fast Flash Subagent** | Bundled Antigravity `desktop-cua` subagent (`Model: "flash"` default, just like `browser`) | Bundled Antigravity `desktop-cua` subagent (`Model: "flash"` default) |
| **Packaging** | Single native Swift binary (~6s compile, zero external deps) | Single self-contained `vision-cua.exe` (pure Win32 + COM, zero WinForms/WPF bloat) |

---

## The 3 MCP Tools

1. **`windows`** — List visible windows (sorted frontmost & largest first, `include_hidden: true` optional), or `launch` (in background), `focus`, or `move_resize` in `0..1000` screen coordinates.
2. **`look`** — Capture a window (by `window_id` or `app`, even when covered) or full `screen`. Supports:
   - `ruler: true` — subtle edge-only `0..1000` coordinate ticks (zero clutter over center UI)
   - `zoom: [x1, y1, x2, y2]` — 1:1 native-resolution crop with stateful `frame_id`
   - `ax_hints: true` — compact interactive control centers
   - `watch_seconds` (+ `audio: true` on macOS) — hardware H.264 `.mp4` clip
3. **`act`** — Execute an ordered batch of actions in a single call, wait for visual settle, and return `changed`, `changed_pct`, `changed_bbox`, `image_path` (with click crosshairs), and optional `video_path` (`record: true`):
   - Ops: `click`, `move`, `drag` (`button: left|middle|right`, `modifiers`), `scroll` (`dx, dy, modifiers`), `type`, `paste` (Unicode/Cyrillic-safe clipboard restore), `key` (`cmd+k`, `ctrl+v`, `numpad0`, `Return`, `Escape`), `menu` (`path: ["File", "Export", ...]`), `wait`, `focus`
   - `keep_zoom: true` — preserves zoomed crop across chained clicks inside small toolbars
   - `done: true` — smoothly fades out the continuous `thinking…` session HUD immediately when finished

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
├── macos/                  # Native Swift 5.10+ / macOS 14+ implementation
├── windows/                # Native C# .NET 8 / Win32 + COM UIA + Media Foundation implementation
├── assets/cursor.svg       # Canonical vector AGY dart cursor
├── plugin/                 # Antigravity plugin metadata, MCP template, and AGENTS.md guide
├── scripts/                # One-command macOS (install.sh) and Windows (install.ps1) installers
└── .github/workflows/      # Cross-platform CI & GitHub Release pipeline (macOS + Windows)
```

## License

MIT
