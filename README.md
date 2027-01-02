# melz

A native AI coding agent in [Odin](https://odin-lang.org/), backed by DeepSeek (`deepseek-flash`).

- **Two tools:** direct `bash` (no permission prompts, 120s timeout, head+tail truncation with log spill) and sandboxed JS `codemode` for orchestrating MCP servers, subagents, and shell calls without bloating context.
- **No env vars or key files:** reads the API key from the Linux kernel keyring (`keyctl`) or `fnox`, then wipes it from memory on exit.
- **Clean TUI:** flicker-free inline renderer, live Markdown, folded tool streaks, `!` shell mode, `Shift+Tab` effort switch, queuing/steering, visual `/resume` picker, and `/undo`.
- **Zero repo clutter:** all state lives in `~/.config/melz/`. Auto-loads `AGENTS.md`, `CLAUDE.md`, and `SKILL.md`.

## Build

Requires Odin (`dev-2026-12+`), Git, and `libcurl`. The build initializes the pinned [odin-js](https://github.com/oliynykmax/odin-js) submodule if needed. The codemode integration tests also use Python 3.10+.

```bash
odin run build.odin -file -- install   # build & install to ~/.local/bin/melz
odin run build.odin -file -- test      # run unit tests
odin run build.odin -file -- vet       # static checks
```

## API Key

Checked in order (never env vars or plaintext files):

1. **Linux kernel keyring (`keyctl`):**
   ```bash
   keyctl session - bash -c 'keyctl link @u @s && read -rs KEY && KID=$(printf "%s" "$KEY" | keyctl padd user melz_deepseek_key @u) && keyctl setperm "$KID" 0x3f3f0000'
   ```
2. **`fnox`:** `fnox set DEEPSEEK_API_KEY`

## Usage

```bash
melz                          # interactive TUI
melz resume [id-or-prefix]    # resume a session (or `melz -c` for latest)
melz usage [--json] [id]      # token usage & estimated USD spend
melz doctor                   # check key, tools, skills, and MCP servers
melz status [--json]          # active config & git status
melz acp                      # ACP JSON-RPC stdio server
melz -p "Summarize git log"   # single-shot headless mode (also reads stdin; --json)
melz mcp <list|tools|call>    # query stdio MCP servers
melz subagent <spawn|send|list|kill>
```

**Keys:** `Shift+Tab` cycle effort · `/` slash autocomplete · `!<cmd>` run bash directly · `><msg>` steer mid-turn · `Ctrl+C` cancel (2× to exit) · `Shift+←/→` select & copy · `Ctrl+J` newline.

## Config (`~/.config/melz/config.json`)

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
