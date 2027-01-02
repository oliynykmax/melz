package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

Slash_Cmd_Def :: struct {
	name:     string,
	args:     string,
	desc:     string,
	has_args: bool,
}

SLASH_COMMANDS := [?]Slash_Cmd_Def{
	{"/help",     "",                  "Show commands and keybindings",                false},
	{"/compact",  "[focus]",           "Summarize conversation into handoff",          true},
	{"/usage",    "",                  "Show token and context usage",                 false},
	{"/expand",   "[n|all|off]",       "Expand collapsed tool output",                 true},
	{"/undo",     "",                  "Revert last turn & git file edits",            false},
	{"/diff",     "",                  "Show git diff --stat",                         false},
	{"/copy",     "",                  "Copy last response to clipboard",              false},
	{"/steer",    "<msg>",             "Steer the agent mid-turn",                     true},
	{"/queue",    "[clear]",           "Show or clear queued prompts",                 true},
	{"/subagent", "<task>",            "Run an isolated subagent",                     true},
	{"/skills",   "",                  "List discovered SKILL.md skills",              false},
	{"/mcp",      "[tools <server>]",  "List configured MCP servers",                  true},
	{"/resume",   "[id]",              "Resume latest or matching session",            true},
	{"/projects", "",                  "Open project tile launcher (Ctrl+P)",          false},
	{"/peers",    "",                  "List active background daemon sessions",       false},
	{"/effort",   "[none|low|med|hi]", "Cycle or set reasoning effort (Shift+Tab)",       true},
	{"/model",    "<name>",            "Switch active model",                          true},
	{"/doctor",   "",                  "Run environment & MCP health check",           false},
	{"/thinking", "",                  "Toggle displaying model thinking",             false},
	{"/config",   "",                  "Print active configuration",                   false},
	{"/clear",    "",                  "Start a fresh session",                        false},
	{"/exit",     "",                  "Save session and quit",                        false},
}

// match_slash_commands returns matching commands when `input` is an active slash prefix (no space/newline yet).
match_slash_commands :: proc(input: string, allocator := context.temp_allocator) -> []Slash_Cmd_Def {
	if len(input) == 0 || input[0] != '/' do return nil
	if strings.index_any(input, " \t\n") >= 0 do return nil

	matches := make([dynamic]Slash_Cmd_Def, 0, 8, allocator)
	lower_in := strings.to_lower(input, context.temp_allocator)
	for cmd in SLASH_COMMANDS {
		if strings.has_prefix(cmd.name, lower_in) {
			append(&matches, cmd)
		}
	}
	return matches[:]
}

format_help :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%sCommands:%s\n", C_BOLD, C_RESET)
	for cmd in SLASH_COMMANDS {
		sig := len(cmd.args) > 0 ? fmt.tprintf("%s %s", cmd.name, cmd.args) : cmd.name
		fmt.sbprintf(&b, "  %-28s %s\n", sig, cmd.desc)
	}
	strings.write_string(&b, "  !<command>                   Run a bash command directly (shell mode)\n")
	fmt.sbprintf(&b, "%sKeys:%s Tab autocomplete · Shift+Tab effort · ↑/↓ history · Ctrl+←/→ word · Shift+←/→ copy-select · Ctrl+J newline · 2×Ctrl+C exit", C_DIM, C_RESET)
	return strings.to_string(b)
}

normalize_effort :: proc(arg: string) -> (string, bool) {
	switch strings.to_lower(strings.trim_space(arg), context.temp_allocator) {
	case "none", "off":   return "none", true
	case "low":           return "low", true
	case "med", "medium": return "medium", true
	case "hi", "high":    return "high", true
	}
	return "", false
}

cycle_effort :: proc(cur: string) -> string {
	switch strings.to_lower(cur, context.temp_allocator) {
	case "none", "off":   return "low"
	case "low":           return "medium"
	case "med", "medium": return "high"
	}
	return "none"
}

format_usage :: proc(sess: ^Session, cfg: Config) -> string {
	pct := context_pct(sess, cfg)
	sess_cost := session_cost_usd(sess^)
	all := aggregate_all_sessions_usage(cfg)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%sUsage Summary (session %s · %s):%s\n", C_BOLD, sess.id, sess.model, C_RESET)
	fmt.sbprintf(&b, "  Session API spend:  %s%s%s", C_GREEN, format_usd(sess_cost), C_RESET)
	if all.sessions > 0 {
		fmt.sbprintf(&b, "  %s(all-time across %d sessions: %s)%s", C_DIM, all.sessions, format_usd(all.cost_usd), C_RESET)
	}
	strings.write_byte(&b, '\n')
	fmt.sbprintf(&b, "  Context window:     %s / %s tokens (%d%%, auto-compact at %d%%)\n",
		fmt_commas(sess.usage.last_prompt_tokens), fmt_commas(cfg.max_context_tokens), pct, cfg.compact_threshold_pct)
	fmt.sbprintf(&b, "  Total prompt:       %s tokens", fmt_commas(sess.usage.total_prompt_tokens))
	if sess.usage.total_cache_hit_tokens > 0 || sess.usage.total_cache_miss_tokens > 0 {
		fmt.sbprintf(&b, "  %s(%s cache hit · %s miss)%s", C_DIM, fmt_commas(sess.usage.total_cache_hit_tokens), fmt_commas(sess.usage.total_cache_miss_tokens), C_RESET)
	}
	strings.write_byte(&b, '\n')
	fmt.sbprintf(&b, "  Total completion:   %s tokens\n", fmt_commas(sess.usage.total_completion_tokens))
	fmt.sbprintf(&b, "  Total combined:     %s tokens\n", fmt_commas(sess.usage.total_tokens))
	fmt.sbprintf(&b, "  API calls:          %d\n", sess.usage.api_calls)
	fmt.sbprintf(&b, "  Tool calls:         %d\n", sess.usage.tool_calls)
	fmt.sbprintf(&b, "  Compactions:        %d\n", sess.usage.compactions)
	fmt.sbprintf(&b, "  Active messages:    %d", len(sess.messages))
	return strings.to_string(b)
}

// run_user_shell_cmd runs !<cmd> directly via execute_bash (no JSON round-trip, zero API tokens).
run_user_shell_cmd :: proc(app: ^Tui_App, cmd: string) {
	iq_set_busy(app.iq, true)
	set_turn_cancelled(false)
	app_set_status(app, fmt.tprintf("running !%s (Ctrl+C cancel)", cmd))
	defer {
		iq_set_busy(app.iq, false)
		set_turn_cancelled(false)
		app_clear_stream(app)
		tui_refresh_git(app)
	}

	out := execute_bash(cmd, DEFAULT_BASH_TIMEOUT)

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s$ %s%s\n", C_YELLOW, cmd, C_RESET)
	lines := strings.split_lines(strings.trim_space(out), context.temp_allocator)
	max_preview := 20
	for i := 0; i < len(lines) && i < max_preview; i += 1 {
		fmt.sbprintf(&b, "%s  %s%s\n", C_DIM, lines[i], C_RESET)
	}
	if len(lines) > max_preview {
		fmt.sbprintf(&b, "%s  ... (%d more lines; use /expand %d)%s\n", C_DIM, len(lines) - max_preview, len(app.tool_log) + 1, C_RESET)
	}
	renderer_commit(&app.renderer, strings.trim_right(strings.to_string(b), "\n"))

	id := len(app.tool_log) + 1
	append(&app.tool_log, Tool_Record{
		id      = id,
		name    = strings.clone("bash"),
		label   = strings.clone(cmd),
		output  = strings.clone(out),
		lines   = len(lines),
		bytes   = len(out),
		exit_ok = strings.has_prefix(out, "exit_code: 0"),
	})

	append(&app.sess.messages, Message{
		role    = strings.clone("user"),
		content = fmt.aprintf("[User ran shell command `$ %s`]\n%s", cmd, out),
	})
	app.sess.usage.last_prompt_tokens = estimate_session_tokens(app.sess)
	save_session(app.sess, app.cfg^)
}

handle_slash_command :: proc(line: string, app: ^Tui_App, api_key: string) -> bool {
	sess := app.sess
	cfg := app.cfg
	iq := app.iq

	parts := strings.split_n(line, " ", 2, context.temp_allocator)
	cmd := parts[0]
	arg := ""
	if len(parts) > 1 do arg = strings.trim_space(parts[1])

	switch cmd {
	case "/exit", "/quit":
		save_session(sess, cfg^)
		renderer_finish(&app.renderer, fmt.tprintf("%sSaved session %s. Bye!%s", C_DIM, sess.id, C_RESET))
		return true

	case "/help":
		renderer_commit(&app.renderer, format_help())

	case "/undo":
		if app.last_snapshot.msg_count <= 0 || app.last_snapshot.msg_count >= len(sess.messages) {
			renderer_commit(&app.renderer, "Nothing to undo.")
		} else {
			resize(&sess.messages, app.last_snapshot.msg_count)
			msg, ok := git_restore_snapshot(app.last_snapshot)
			app.last_snapshot = {}
			save_session(sess, cfg^)
			tui_refresh_git(app)
			col := ok ? C_GREEN : C_YELLOW
			renderer_commit(&app.renderer, fmt.tprintf("%s[undo]%s %s", col, C_RESET, msg))
		}

	case "/diff":
		renderer_commit(&app.renderer, git_diff_stat(context.temp_allocator))

	case "/copy":
		if len(app.last_assistant) == 0 {
			renderer_commit(&app.renderer, "No assistant response to copy yet.")
		} else {
			copy_to_clipboard(app.last_assistant)
			renderer_commit(&app.renderer, fmt.tprintf("%s[copied]%s %d bytes to clipboard.", C_GREEN, C_RESET, len(app.last_assistant)))
		}

	case "/expand", "/tools":
		if arg == "all" {
			app.expand_all = true
			renderer_commit(&app.renderer, "Tool results set to always expanded.")
		} else if arg == "off" {
			app.expand_all = false
			renderer_commit(&app.renderer, "Tool results set to collapsed.")
		} else if len(app.tool_log) == 0 {
			renderer_commit(&app.renderer, "No tool results recorded yet.")
		} else if len(arg) == 0 {
			renderer_commit(&app.renderer, format_expanded_tool(app.tool_log[len(app.tool_log) - 1]))
		} else if n, ok := strconv.parse_int(arg); ok && n >= 1 && n <= len(app.tool_log) {
			renderer_commit(&app.renderer, format_expanded_tool(app.tool_log[n - 1]))
		} else {
			renderer_commit(&app.renderer, fmt.tprintf("Usage: /expand [1..%d|all|off]", len(app.tool_log)))
		}

	case "/queue":
		sync.mutex_lock(&iq.mu)
		if arg == "clear" {
			clear(&iq.pending)
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, "Cleared pending queue.")
		} else if len(iq.pending) == 0 {
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, "Queue is empty.")
		} else {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "%sQueued prompts (%d):%s", C_BOLD, len(iq.pending), C_RESET)
			for q, i in iq.pending {
				fmt.sbprintf(&b, "\n  %d. %s", i + 1, q)
			}
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, strings.to_string(b))
		}

	case "/steer":
		if len(arg) == 0 {
			renderer_commit(&app.renderer, "Usage: /steer <msg> (or prefix with ><msg> while agent is working)")
		} else {
			tui_run_turn(app, api_key, arg)
		}

	case "/usage":
		renderer_commit(&app.renderer, format_usage(sess, cfg^))

	case "/mcp":
		if len(cfg.mcp_servers) == 0 {
			renderer_commit(&app.renderer, "No MCP servers configured. Add `mcp_servers` to ~/.config/melz/config.json.")
		} else {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "%sConfigured MCP Servers (%d):%s", C_BOLD, len(cfg.mcp_servers), C_RESET)
			for srv in cfg.mcp_servers {
				fmt.sbprintf(&b, "\n  %s%s%s — %s", C_CYAN, srv.name, C_RESET, strings.join(srv.command, " ", context.temp_allocator))
			}
			renderer_commit(&app.renderer, strings.to_string(b))
		}

	case "/skills":
		if len(app.skills) == 0 {
			renderer_commit(&app.renderer, "No skills found. Add SKILL.md under ~/.config/melz/skills/<name>/SKILL.md or .agents/skills/<name>/SKILL.md.")
		} else {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "%sLoaded Skills (%d):%s", C_BOLD, len(app.skills), C_RESET)
			for s in app.skills {
				fmt.sbprintf(&b, "\n  %s%s%s (%s) — %s", C_CYAN, s.name, C_RESET, s.path, s.description)
			}
			renderer_commit(&app.renderer, strings.to_string(b))
		}

	case "/compact":
		app_set_status(app, "compacting conversation…")
		cr: Compact_Result
		handled := false
		if len(app.daemon_sock) > 0 {
			cr, handled = daemon_compact(app.daemon_sock, sess, arg, context.temp_allocator)
		}
		if !handled {
			cr = compact_session(sess, api_key, cfg^, arg, context.temp_allocator)
		}
		app_clear_stream(app)
		if len(cr.err) > 0 {
			renderer_commit(&app.renderer, fmt.tprintf("%s[compact error]%s %s", C_RED, C_RESET, cr.err))
		} else {
			renderer_commit(&app.renderer, format_compact_banner(cr, renderer_term_width(), context.temp_allocator))
		}

	case "/subagent":
		if len(arg) == 0 {
			renderer_commit(&app.renderer, "Usage: /subagent <task description>")
		} else {
			iq_set_busy(app.iq, true)
			app_set_status(app, fmt.tprintf("running subagent: %s", arg))
			report, err := run_subagent(sess, api_key, cfg^, app.skills, arg, tui_log_cb, app)
			iq_set_busy(app.iq, false)
			app_clear_stream(app)
			tui_refresh_git(app)
			if len(err) > 0 {
				renderer_commit(&app.renderer, fmt.tprintf("%s[subagent error]%s %s", C_RED, C_RESET, err))
			} else {
				renderer_commit(&app.renderer, fmt.tprintf("%s[subagent report]%s\n%s",
					C_MAGENTA, C_RESET, strings.trim_right(render_markdown(report, context.temp_allocator), "\n")))
				append(&sess.messages, Message{
					role    = strings.clone("assistant"),
					content = fmt.aprintf("[Subagent result for '%s']\n%s", arg, report),
				})
				save_session(sess, cfg^)
			}
		}

	case "/resume":
		if len(arg) == 0 && app.renderer.is_tty {
			tui_open_resume_picker(app)
		} else {
			loaded, ok := load_session(cfg^, arg)
			if !ok {
				renderer_commit(&app.renderer, fmt.tprintf("%sCould not load session '%s'.%s", C_RED, arg, C_RESET))
			} else {
				sess^ = loaded
				tui_replay_session(app)
			}
		}

	case "/effort":
		if len(arg) == 0 {
			prev := sess.effort
			next := tui_cycle_effort(app)
			renderer_commit(&app.renderer, fmt.tprintf("Reasoning effort: %s → %s%s%s  %s(Shift+Tab to cycle)%s",
				prev, C_CYAN, next, C_RESET, C_DIM, C_RESET))
		} else if norm, ok := normalize_effort(arg); ok {
			sync.mutex_lock(&app.ui_mu)
			sess.effort = strings.clone(norm)
			cfg.effort = strings.clone(norm)
			sync.mutex_unlock(&app.ui_mu)
			save_session(sess, cfg^)
			renderer_commit(&app.renderer, fmt.tprintf("Reasoning effort set to %s%s%s.", C_CYAN, sess.effort, C_RESET))
		} else {
			renderer_commit(&app.renderer, fmt.tprintf("Current effort: %s. Usage: /effort [none|low|medium|high] (or Shift+Tab)", sess.effort))
		}

	case "/model":
		if len(arg) > 0 {
			sess.model = strings.clone(arg)
			renderer_commit(&app.renderer, fmt.tprintf("Model set to %s%s%s.", C_CYAN, sess.model, C_RESET))
		} else {
			renderer_commit(&app.renderer, fmt.tprintf("Current model: %s. Usage: /model <model-name>", sess.model))
		}

	case "/doctor":
		renderer_commit(&app.renderer, format_doctor_report(cfg^, context.temp_allocator))

	case "/thinking":
		cfg.show_thinking = !cfg.show_thinking
		renderer_commit(&app.renderer, fmt.tprintf("Show thinking: %v", cfg.show_thinking))

	case "/config":
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "%sActive Config:%s\n", C_BOLD, C_RESET)
		fmt.sbprintf(&b, "  model:                 %s\n", sess.model)
		fmt.sbprintf(&b, "  effort:                %s\n", sess.effort)
		fmt.sbprintf(&b, "  max_context_tokens:    %d\n", cfg.max_context_tokens)
		fmt.sbprintf(&b, "  compact_threshold_pct: %d%%\n", cfg.compact_threshold_pct)
		fmt.sbprintf(&b, "  show_thinking:         %v\n", cfg.show_thinking)
		fmt.sbprintf(&b, "  clear_on_start:        %v\n", cfg.clear_on_start)
		fmt.sbprintf(&b, "  sessions_dir:          %s\n", cfg.sessions_dir)
		fmt.sbprintf(&b, "  skills_dir:            %s\n", cfg.skills_dir)
		fmt.sbprintf(&b, "  subagents_dir:         %s\n", cfg.subagents_dir)
		fmt.sbprintf(&b, "  mcp_servers:           %d", len(cfg.mcp_servers))
		renderer_commit(&app.renderer, strings.to_string(b))

	case "/projects":
		save_session(sess, cfg^)
		app.want_projects = true
		return true

	case "/peers":
		if len(app.daemon_sock) == 0 {
			renderer_commit(&app.renderer, "Not connected to daemon (start with: melz service start).")
		} else if items, ok := daemon_list_active(app.daemon_sock, context.temp_allocator); !ok || len(items) == 0 {
			renderer_commit(&app.renderer, "No active sessions on daemon.")
		} else {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "%sActive Daemon Sessions (%d):%s", C_BOLD, len(items), C_RESET)
			for s in items {
				st := s.busy ? fmt.tprintf("%srunning%s", C_GREEN, C_RESET) : fmt.tprintf("%sidle%s", C_DIM, C_RESET)
				me := s.id == sess.id ? " (this)" : ""
				fmt.sbprintf(&b, "\n  %-18s %s%s  %s  (%d msgs)", s.id, me, len(s.project_path) > 0 ? fmt.tprintf(" [%s]", compact_home_path(s.project_path)) : "", st, s.msg_count)
			}
			renderer_commit(&app.renderer, strings.to_string(b))
		}

	case "/clear", "/new":
		sys_prompt := build_system_prompt(cfg^, app.skills)
		sess^ = new_session(cfg^, sys_prompt)
		clear(&app.tool_log)
		renderer_commit(&app.renderer, fmt.tprintf("%sStarted fresh session %s.%s", C_GREEN, sess.id, C_RESET))

	case:
		renderer_commit(&app.renderer, fmt.tprintf("Unknown command '%s'. Type /help for commands.", cmd))
	}
	return false
}
