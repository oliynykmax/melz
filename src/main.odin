package main

import "core:fmt"
import "core:os"
import "core:strings"

print_cli_help :: proc() {
	fmt.println("melz — Odin AI Harness (multi-provider, bash + codemode, MCP, subagents, ACP)")
	fmt.println("")
	fmt.println("Usage:")
	fmt.println("  melz                              Start interactive TUI session")
	fmt.println("  melz init                         Scaffold .melz/config.json, skills/, sessions/")
	fmt.println("  melz resume [id-or-prefix]        Resume latest or matching saved session")
	fmt.println("  melz sessions                     List saved sessions")
	fmt.println("  melz doctor                       Run environment, key, skills, and MCP diagnostics")
	fmt.println("  melz status [--json]              Show active configuration and runtime status")
	fmt.println("  melz acp                          Start Agent Client Protocol (ACP) stdio server")
	fmt.println("  melz mcp <list|tools|call|...>    Query configured stdio MCP servers")
	fmt.println("  melz subagent <spawn|send|...>    Manage persistent multi-turn subagents")
	fmt.println("  melz -p [prompt] [--json]         Headless single-shot (also reads piped stdin)")
	fmt.println("")
	fmt.println("Flags:")
	fmt.println("  -c, --continue                    Resume the latest session")
	fmt.println("  -p, --prompt [text]               Run single-shot headless prompt (combines with piped stdin)")
	fmt.println("  --json                            Emit structured JSON output in -p / status mode")
	fmt.println("  --save                            Also persist session in -p mode")
	fmt.println("  --provider <name|url>             Override provider (deepseek, openrouter, openai, ollama, or URL)")
	fmt.println("  --api-url <url>                   Override OpenAI-compatible chat completions URL")
	fmt.println("  --model <name>                    Override model (default: deepseek-flash)")
	fmt.println("  --effort <level>                  Override reasoning effort (none|low|medium|high)")
	fmt.println("  -h, --help                        Show this help")
}

@(private = "file")
read_piped_stdin :: proc(allocator := context.allocator) -> string {
	if os.is_tty(os.stdin) do return ""
	data, err := os.read_entire_file(os.stdin, allocator)
	if err != nil do return ""
	return strings.trim_space(string(data))
}

main :: proc() {
	args := os.args[1:]

	// Handle subcommands that don't require the interactive loop
	if len(args) > 0 {
		switch args[0] {
		case "init":
			cmd_init()
			return
		case "-h", "--help", "help":
			print_cli_help()
			return
		case "doctor":
			cfg := load_config()
			cmd_doctor(cfg)
			return
		case "status":
			cfg := load_config()
			json_flag := len(args) > 1 && args[1] == "--json"
			cmd_status(cfg, json_flag)
			return
		case "acp":
			cfg := load_config()
			cmd_acp(cfg)
			return
		case "sessions":
			cfg := load_config()
			sums := list_session_summaries(cfg)
			if len(sums) == 0 {
				fmt.println("No saved sessions.")
			} else {
				for s in sums {
					if len(s.title) > 0 {
						fmt.printf("%-20s  (%d msgs · %d tok)  %s\n", s.id, s.msg_count, s.total_tokens, s.title)
					} else {
						fmt.printf("%-20s  (%d msgs · %d tok)\n", s.id, s.msg_count, s.total_tokens)
					}
				}
			}
			return
		case "mcp":
			cfg := load_config()
			cmd_mcp(cfg, args[1:])
			return
		case "subagent":
			cfg := load_config()
			cmd_subagent(cfg, args[1:])
			return
		}
	}

	cfg := load_config()

	do_resume := false
	resume_id := ""
	headless_mode := false
	headless_prompt := ""
	json_mode := false
	save_headless := false
	provider_override := ""
	api_url_override := ""
	model_override := ""
	effort_override := ""

	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "resume":
			do_resume = true
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				i += 1
				resume_id = args[i]
			}
		case "-c", "--continue":
			do_resume = true
		case "-p", "--prompt":
			headless_mode = true
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				i += 1
				headless_prompt = args[i]
			}
		case "--json":
			json_mode = true
		case "--save":
			save_headless = true
		case "--provider":
			if i + 1 < len(args) {
				i += 1
				provider_override = args[i]
			}
		case "--api-url":
			if i + 1 < len(args) {
				i += 1
				api_url_override = args[i]
			}
		case "--model":
			if i + 1 < len(args) {
				i += 1
				model_override = args[i]
			}
		case "--effort":
			if i + 1 < len(args) {
				i += 1
				effort_override = args[i]
			}
		case:
			fmt.eprintf("Unknown argument: %s\n", a)
			print_cli_help()
			os.exit(1)
		}
	}

	if len(provider_override) > 0 {
		if !apply_provider(&cfg, provider_override) {
			fmt.eprintf("Error: unknown provider '%s'\n", provider_override)
			os.exit(1)
		}
	}
	if len(api_url_override) > 0 do cfg.api_url = api_url_override
	if len(model_override) > 0 do cfg.model = model_override
	if len(effort_override) > 0 do cfg.effort = effort_override

	sec := Secret_Result{}
	if provider_requires_key(cfg) {
		loaded_sec, ok_key := load_api_key()
		if !ok_key {
			print_secret_setup_help()
			os.exit(1)
		}
		sec = loaded_sec
	}
	defer wipe_secret(&sec.key)

	http_init()
	defer http_shutdown()

	skills := discover_skills(cfg)

	sess: Session
	if do_resume {
		loaded, ok_load := load_session(cfg, resume_id)
		if !ok_load {
			fmt.eprintf("Error: could not resume session '%s'\n", resume_id)
			os.exit(1)
		}
		sess = loaded
		if len(model_override) > 0 do sess.model = model_override
		if len(effort_override) > 0 do sess.effort = effort_override
	} else {
		sys_prompt := build_system_prompt(cfg, skills)
		sess = new_session(cfg, sys_prompt)
	}

	if headless_mode {
		piped := read_piped_stdin(context.temp_allocator)
		final_prompt := headless_prompt
		if len(piped) > 0 && len(headless_prompt) > 0 {
			final_prompt = fmt.tprintf("%s\n\n%s", headless_prompt, piped)
		} else if len(piped) > 0 {
			final_prompt = piped
		}
		if len(final_prompt) == 0 {
			fmt.eprintln("Error: -p requires a prompt argument or piped stdin")
			os.exit(1)
		}

		should_save := do_resume || save_headless
		hooks := Turn_Hooks{}
		if !json_mode {
			hooks.on_log = stderr_log_proc
			hooks.on_assistant_msg = headless_assistant_proc
		}
		res := run_agent_turn(&sess, sec.key, cfg, final_prompt, should_save, hooks)
		if json_mode {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "{{\"ok\":%v,\"content\":", res.ok)
			write_json_string(&b, res.content)
			if len(res.err) > 0 {
				strings.write_string(&b, `,"error":`)
				write_json_string(&b, res.err)
			}
			fmt.sbprintf(&b, ",\"usage\":{{\"prompt_tokens\":%d,\"completion_tokens\":%d,\"total_tokens\":%d}}}}",
				res.usage.prompt_tokens, res.usage.completion_tokens, res.usage.total_tokens)
			fmt.println(strings.to_string(b))
		}
		if !res.ok {
			os.exit(1)
		}
		return
	}

	run_tui(&sess, sec.key, &cfg, skills, sec.source, do_resume)
}
