package main

import "core:fmt"
import "core:os"
import "core:strings"

print_cli_help :: proc() {
	fmt.println("melz — Odin AI Harness (deepseek-flash, bash + codemode, MCP, subagents, ACP)")
	fmt.println("")
	fmt.println("Usage:")
	fmt.println("  melz                              Open project launcher & start interactive TUI")
	fmt.println("  melz --here                       Skip project launcher, start in current directory")
	fmt.println("  melz resume [id-or-prefix]        Resume latest or matching saved session")
	fmt.println("  melz usage [--json] [id]          Show API token usage & estimated USD spend")
	fmt.println("  melz doctor                       Run environment, key, skills, and MCP diagnostics")
	fmt.println("  melz status [--json]              Show active configuration and runtime status")
	fmt.println("  melz acp                          Start Agent Client Protocol (ACP) stdio server")
	fmt.println("  melz serve [--socket <path>]      Run persistent background daemon (Unix socket)")
	fmt.println("  melz service <install|uninstall|start|stop|restart|status>")
	fmt.println("                                    Manage melz user service & background daemon")
	fmt.println("  melz peer <list|send>             List or message other running daemon sessions")
	fmt.println("  melz mcp <list|tools|call|...>    Query configured stdio MCP servers")
	fmt.println("  melz subagent <spawn|send|...>    Manage persistent multi-turn subagents")
	fmt.println("  melz -p [prompt] [--json]         Headless single-shot (also reads piped stdin)")
	fmt.println("")
	fmt.println("Flags:")
	fmt.println("  -c, --continue                    Resume the latest session")
	fmt.println("  -p, --prompt [text]               Run single-shot headless prompt (combines with piped stdin)")
	fmt.println("  --standalone                      Run in-process instead of attaching to background daemon")
	fmt.println("  --socket <path>                   Connect to a specific daemon Unix socket")
	fmt.println("  --json                            Emit structured JSON output in -p / status mode")
	fmt.println("  --save                            Also persist session in -p mode")
	fmt.println("  --model <name>                    Override model (default: deepseek-flash)")
	fmt.println("  --effort <level>                  Override reasoning effort (none|low|medium|high)")
	fmt.println("  -i, --image <path>                Attach image file in -p mode (repeatable)")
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
		case "-h", "--help", "help":
			print_cli_help()
			return
		case "doctor":
			cfg := load_config()
			cmd_doctor(cfg)
			return
		case "usage":
			cfg := load_config()
			cmd_usage(cfg, args[1:])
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
		case "serve":
			cfg := load_config()
			cmd_serve(cfg, args[1:])
			return
		case "service":
			cmd_service(args[1:])
			return
		case "peer":
			cmd_peer(args[1:])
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
	standalone := false
	here_mode := false
	socket_override := ""
	model_override := ""
	effort_override := ""
	cli_images := make([dynamic]Image_Attachment, 0, 4, context.temp_allocator)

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
		case "--standalone":
			standalone = true
		case "--here":
			here_mode = true
		case "--socket":
			if i + 1 < len(args) {
				i += 1
				socket_override = args[i]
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
		case "-i", "--image":
			if i + 1 < len(args) {
				i += 1
				att, ierr := load_image_attachment(args[i], context.temp_allocator)
				if len(ierr) > 0 {
					fmt.eprintf("Error: %s\n", ierr)
					os.exit(1)
				}
				append(&cli_images, att)
			}
		case:
			fmt.eprintf("Unknown argument: %s\n", a)
			print_cli_help()
			os.exit(1)
		}
	}

	if len(model_override) > 0 do cfg.model = model_override
	if len(effort_override) > 0 do cfg.effort = effort_override

	// Attach to local background daemon if running (unless --standalone was requested)
	daemon_sock := ""
	if !standalone {
		cand := len(socket_override) > 0 ? socket_override : daemon_socket_path(context.temp_allocator)
		if _, alive := daemon_ping(cand); alive {
			daemon_sock = strings.clone(cand)
		}
	}

	sec := Secret_Result{}
	if len(daemon_sock) == 0 {
		ok_key: bool
		sec, ok_key = load_api_key()
		if !ok_key {
			print_secret_setup_help()
			os.exit(1)
		}
	}
	defer if len(sec.key) > 0 do wipe_secret(&sec.key)

	if len(daemon_sock) == 0 {
		http_init()
	}
	defer if len(daemon_sock) == 0 do http_shutdown()

	if headless_mode {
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
		if expanded, _, is_skill := expand_skill_invocation(skills, final_prompt, context.temp_allocator); is_skill {
			final_prompt = expanded
		}

		should_save := do_resume || save_headless
		hooks := Turn_Hooks{}
		if !json_mode {
			hooks.on_log = stderr_log_proc
			hooks.on_assistant_msg = headless_assistant_proc
		}
		final_imgs := extract_inline_images(final_prompt, cli_images[:], context.temp_allocator)
		res: Turn_Result
		handled := false
		if len(daemon_sock) > 0 {
			res, handled = daemon_run_turn(daemon_sock, &sess, cfg, final_prompt, should_save, hooks, "", final_imgs)
		}
		if !handled {
			if len(sec.key) == 0 {
				fmt.eprintln("Error: lost connection to melz daemon and no local key loaded")
				os.exit(1)
			}
			res = run_agent_turn(&sess, sec.key, cfg, final_prompt, should_save, hooks, final_imgs)
		}
		if json_mode {
			b := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&b, "{{\"ok\":%v,\"content\":", res.ok)
			write_json_string(&b, res.content)
			if len(res.err) > 0 {
				strings.write_string(&b, `,"error":`)
				write_json_string(&b, res.err)
			}
			fmt.sbprintf(&b, ",\"usage\":{{\"prompt_tokens\":%d,\"completion_tokens\":%d,\"total_tokens\":%d,\"cost_usd\":%.6f}}}}",
				res.usage.prompt_tokens, res.usage.completion_tokens, res.usage.total_tokens, res.usage.cost_usd)
			fmt.println(strings.to_string(b))
		}
		if !res.ok {
			os.exit(1)
		}
		return
	}

	// Interactive loop: show the project tile launcher on startup (unless -c/resume/--here/non-TTY),
	// and re-open it whenever the user runs /projects inside the TUI.
	show_launcher := !do_resume && !here_mode && os.is_tty(os.stdin) && os.is_tty(os.stdout)
	for {
		active_project_path := ""
		resumed_sess := do_resume
		sess: Session
		skills: []Skill

		if show_launcher {
			choice := run_project_launcher(cfg)
			if choice.kind == .Quit do return
			if len(choice.dir) > 0 {
				_ = os.set_working_directory(choice.dir)
			}
			skills = discover_skills(cfg)
			if choice.kind == .Open_Project {
				active_project_path = choice.dir
				loaded_ok := false
				if !choice.force_new_session && len(choice.project.last_session_id) > 0 {
					loaded, ok_l := load_session(cfg, choice.project.last_session_id)
					if ok_l {
						sess = loaded
						if len(model_override) > 0 do sess.model = model_override
						if len(effort_override) > 0 do sess.effort = effort_override
						resumed_sess = true
						loaded_ok = true
					}
				}
				if !loaded_ok {
					sys_prompt := build_system_prompt(cfg, skills)
					sess = new_session(cfg, sys_prompt)
					resumed_sess = false
				}
				update_project_last_session(active_project_path, sess.id)
			} else {
				sys_prompt := build_system_prompt(cfg, skills)
				sess = new_session(cfg, sys_prompt)
				resumed_sess = false
			}
		} else {
			skills = discover_skills(cfg)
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
		}

		want_projects := run_tui(&sess, sec.key, &cfg, skills, sec.source, resumed_sess, daemon_sock, active_project_path)
		if len(active_project_path) > 0 {
			update_project_last_session(active_project_path, sess.id)
		}
		if !want_projects do break
		show_launcher = true
		do_resume = false
		resume_id = ""
	}
}
