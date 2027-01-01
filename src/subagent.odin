package main

import "core:fmt"
import "core:os"
import "core:strings"

@(private = "file")
subagent_cfg :: proc(cfg: Config) -> Config {
	sc := cfg
	sc.sessions_dir = len(cfg.subagents_dir) > 0 ? cfg.subagents_dir : melz_path("subagents", context.temp_allocator)
	return sc
}

@(private = "file")
Subagent_Hook_Ctx :: struct {
	on_log: Log_Proc,
	ud:     rawptr,
}

@(private = "file")
subagent_tool_start :: proc(tc: Tool_Call, ud: rawptr) {
	ctx := cast(^Subagent_Hook_Ctx)ud
	if ctx != nil && ctx.on_log != nil {
		ctx.on_log(fmt.tprintf("%s[subagent:%s]%s %s", C_MAGENTA, tc.name, C_RESET, extract_tool_label(tc)), ctx.ud)
	}
}

@(private = "file")
subagent_log_forward :: proc(msg: string, ud: rawptr) {
	ctx := cast(^Subagent_Hook_Ctx)ud
	if ctx != nil && ctx.on_log != nil {
		ctx.on_log(msg, ctx.ud)
	}
}

// run_subagent delegates to the single canonical run_agent_turn loop (inheriting retries,
// Ctrl+C cancel, and auto-compaction) and merges token/tool usage back into parent_sess.
run_subagent :: proc(
	parent_sess: ^Session,
	api_key: string,
	cfg: Config,
	skills: []Skill,
	task: string,
	on_log: Log_Proc = nil,
	log_ud: rawptr = nil,
	allocator := context.allocator,
) -> (result: string, err_msg: string) {
	sub_sys := fmt.tprintf(
		"%s\n\nYou are an isolated subagent delegated a focused task. " +
		"Work autonomously using `bash` or `codemode`, verify your findings, and return a concise final report.",
		build_system_prompt(cfg, skills, context.temp_allocator),
	)

	sub := new_session(cfg, sub_sys, context.temp_allocator)
	sub.model = parent_sess.model
	sub.effort = parent_sess.effort

	if on_log != nil {
		on_log(fmt.tprintf("%s[subagent]%s Starting isolated task: %s", C_MAGENTA, C_RESET, task), log_ud)
	}

	hctx := Subagent_Hook_Ctx{on_log = on_log, ud = log_ud}
	res := run_agent_turn(&sub, api_key, cfg, task, false, Turn_Hooks{
		userdata      = &hctx,
		on_log        = subagent_log_forward,
		on_tool_start = subagent_tool_start,
	})

	// Merge subagent totals into parent session without inflating parent context window
	parent_sess.usage.api_calls += sub.usage.api_calls
	parent_sess.usage.tool_calls += sub.usage.tool_calls
	parent_sess.usage.total_prompt_tokens += sub.usage.total_prompt_tokens
	parent_sess.usage.total_completion_tokens += sub.usage.total_completion_tokens
	parent_sess.usage.total_tokens += sub.usage.total_tokens

	if !res.ok {
		return "", strings.clone(res.err, allocator)
	}
	if on_log != nil {
		on_log(fmt.tprintf("%s[subagent]%s Done (+%d tokens).", C_MAGENTA, C_RESET, sub.usage.total_tokens), log_ud)
	}
	return strings.clone(res.content, allocator), ""
}

// cmd_subagent handles persistent multi-turn subagents for both bash and codemode:
//   melz subagent spawn <name> <task>
//   melz subagent send <name> <message>
//   melz subagent list
//   melz subagent kill <name>
cmd_subagent :: proc(cfg: Config, args: []string) {
	sc := subagent_cfg(cfg)

	if len(args) == 0 || args[0] == "list" {
		ids := list_sessions(sc, context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for id, idx in ids {
			if idx > 0 do strings.write_byte(&b, ',')
			write_json_string(&b, id)
		}
		strings.write_byte(&b, ']')
		fmt.println(strings.to_string(b))
		return
	}

	sub_cmd := args[0]
	switch sub_cmd {
	case "kill":
		if len(args) < 2 {
			fmt.eprintln("Usage: melz subagent kill <name>")
			os.exit(1)
		}
		path := session_file_path(sc, args[1], context.temp_allocator)
		if err := os.remove(path); err != nil {
			fmt.eprintf("Error removing subagent '%s': %v\n", args[1], err)
			os.exit(1)
		}
		fmt.printf("Killed subagent '%s'\n", args[1])

	case "spawn", "send":
		if len(args) < 3 {
			fmt.eprintf("Usage: melz subagent %s <name> <message>\n", sub_cmd)
			os.exit(1)
		}
		name := args[1]
		prompt := strings.join(args[2:], " ", context.temp_allocator)

		sec, ok_key := load_api_key()
		if !ok_key {
			print_secret_setup_help()
			os.exit(1)
		}
		defer wipe_secret(&sec.key)

		http_init()
		defer http_shutdown()

		skills := discover_skills(cfg)
		sess: Session

		if sub_cmd == "spawn" {
			sub_sys := fmt.tprintf(
				"%s\n\nYou are persistent subagent '%s'. Work autonomously using `bash` or `codemode` and reply concisely to the parent agent.",
				build_system_prompt(cfg, skills, context.temp_allocator),
				name,
			)
			sess = new_session(sc, sub_sys)
			sess.id = strings.clone(name)
		} else {
			loaded, ok_load := load_session(sc, name)
			if !ok_load {
				fmt.eprintf("Error: subagent '%s' not found (spawn it first)\n", name)
				os.exit(1)
			}
			sess = loaded
		}

		res := run_agent_turn(&sess, sec.key, sc, prompt, true, Turn_Hooks{
			on_log           = stderr_log_proc,
			on_assistant_msg = headless_assistant_proc,
		})
		if !res.ok {
			os.exit(1)
		}

	case:
		fmt.eprintln("Usage: melz subagent <spawn|send|list|kill> ...")
		os.exit(1)
	}
}
