# melz

A fast, minimal, native AI coding harness written in [Odin](https://odin-lang.org/), powered by DeepSeek (`deepseek-flash`).

## Design

- **Two tools, zero schema bloat**: direct `bash` execution (no permission prompts, 120s timeout, 1 MiB cap, head+tail truncation with `.melz/logs/` spill) and Node.js **`codemode`** (`pi-codemode-mcp` style async scripting with `mcp.*`, `subagent.*`, `sh()`, and persistent `state`).
- **No env vars, no plaintext key files**: loads the API key strictly from the Linux kernel keyring (`keyctl`) or `fnox` (piped directly into memory, wiping buffers on exit so child processes never inherit credentials).
- **Inline differential TUI**: flicker-free synchronized output (`?2026h/?2026l`), full-width prompt box, live slash autocomplete, `!` shell mode, queuing & mid-turn steering, ANSI Markdown rendering, collapsed tool output, and native terminal scrollback/selection.
- **Project-aware**: auto-discovers `AGENTS.md`, `CLAUDE.md`, `.melz/instructions.md`, and `*/SKILL.md` skills; shows git branch/diff in the status line and supports `/undo`.

## Requirements

- Odin (`dev-2026-12` or newer) + `clang` + `libcurl`
- Node.js (for `codemode`)
- `keyctl` (optional, recommended for Linux kernel keyring storage)

## Build & Install

```bash
odin run build.odin -file -- install   # release build -> ~/.local/bin/melz
odin run build.odin -file -- vet       # odin check src -vet -strict-style
odin run build.odin -file -- test      # run unit tests (odin test src)
odin run build.odin -file -- debug     # debug build
```

## API Key Setup (No Env Vars, No Plaintext Files)

`melz` checks secure secret backends in order:

1. **Linux kernel keyring (`keyctl`)** *(recommended)*:
   ```bash
   keyctl session - bash -c 'keyctl link @u @s && read -rs KEY && KID=$(printf "%s" "$KEY" | keyctl padd user melz_deepseek_key @u) && keyctl setperm "$KID" 0x3f3f0000'
   ```
2. **`fnox`**: `fnox set DEEPSEEK_API_KEY` (read via `fnox get` pipe)

## Usage

```bash
melz                          # start interactive TUI
melz init                     # scaffold .melz/config.json, skills/, sessions/
melz sessions                 # list saved sessions (newest first)
melz resume [id-or-prefix]    # resume latest or matching session (or `melz -c`)
melz usage [--json] [id]      # show API token usage & estimated USD spend
melz doctor                   # run environment, key, skills, and MCP diagnostics
melz status [--json]          # show active configuration and runtime status
melz acp                      # start Agent Client Protocol (ACP) stdio server
melz -p "Summarize git log"   # headless single-shot (also reads piped stdin; --json)
melz mcp <list|tools|call>    # query configured stdio MCP servers
melz subagent <spawn|send|list|kill>  # persistent multi-turn subagents
```

### Interactive Shortcuts & Commands

- **`Shift+Tab`** — cycle reasoning effort (`none → low → medium → high`)
- **`/`** — live slash-command autocomplete (`↑`/`↓` select, `Tab` complete)
- **`!<cmd>`** — shell mode (yellow box, executes directly in `bash`, zero API tokens)
- **While busy**: type normally to **queue** for next turn; prefix with **`><msg>`** or `/steer <msg>` to **steer** mid-turn; **`Ctrl+C`** cancels the active turn
- **Editing**: `↑`/`↓` history, `Ctrl+←/→` word nav, `Shift+←/→` select (auto-copies via OSC 52), `Ctrl+J` / `Alt+Enter` multiline, `2×Ctrl+C` or `Ctrl+D` to exit
- **Key commands**: `/compact [focus]`, `/usage`, `/expand [n|all|off]`, `/undo`, `/diff`, `/copy`, `/subagent <task>`, `/skills`, `/mcp`, `/sessions`, `/resume [prefix]`, `/effort`, `/model`

## Configuration (`.melz/config.json` & `~/.config/melz/config.json`)

```json
{
  "model": "deepseek-flash",
  "effort": "medium",
  "max_context_tokens": 200000,
  "compact_threshold_pct": 80,
  "show_thinking": false,
  "clear_on_start": true,
  "mcp_servers": {
    "example": { "command": ["npx", "-y", "@modelcontextprotocol/server-filesystem", "."] }
  }
}
```

## Architecture

| File | Responsibility |
| --- | --- |
| `src/main.odin` | CLI entry point, subcommands (`init`, `sessions`, `resume`, `mcp`, `subagent`, `-p --json`) |
| `src/agent.odin` | Canonical agent loop (`run_agent_turn`) + `Turn_Hooks` |
| `src/api.odin` | DeepSeek SSE streaming client, retries with jitter, `write_messages_json` |
| `src/curl.odin` | `libcurl` FFI, low-speed stall detection, Ctrl+C cancellation |
| `src/tools.odin` | `bash` (timeout, 1 MiB cap, head+tail truncation + log spill) & `codemode` dispatch |
| `src/codemode.odin` | Node.js async runtime (`mcp.*`, `subagent.*`, `sh`, `shAsync`, persistent `state`) |
| `src/mcp.odin` | Stdio JSON-RPC 2.0 MCP client |
| `src/subagent.odin` | Isolated & persistent multi-turn subagents |
| `src/session.odin` | CSPRNG session IDs, persistence, prefix resume, token accounting, user-role compaction |
| `src/skills.odin` | `SKILL.md` + `AGENTS.md` / `CLAUDE.md` discovery |
| `src/renderer.odin` | Inline differential terminal renderer (`?2026h/?2026l`, visual-row wrapping) |
| `src/editor.odin` | Raw-mode UTF-8 line editor, history, bracketed paste, `Input_Queue` |
| `src/tui.odin` | TUI view-model, layout, streaming throttle, `Turn_Hooks` wiring |
| `src/commands.odin` | Slash-command registry, autocomplete matcher, `!` shell mode |
| `src/markdown.odin` | ANSI Markdown renderer |
| `src/git.odin` | Git branch/diff status and `/undo` snapshots |
| `src/secrets.odin` | Keyring / `fnox` / file secret loader with memory wiping |
| `src/clipboard.odin` | OSC 52 + `wl-copy` / `xclip` / `xsel` clipboard integration |
