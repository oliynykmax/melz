package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Mcp_Server_Config :: struct {
	name:    string,
	command: []string,
}

Config :: struct {
	model:                 string,
	effort:                string, // "none", "low", "medium", "high"
	max_context_tokens:    int,
	compact_threshold_pct: int,    // auto-compact when prompt_tokens >= pct% of max_context_tokens (0 = off)
	show_thinking:         bool,
	clear_on_start:        bool,
	max_tool_steps:        int,
	system_prompt:         string,
	sessions_dir:          string,
	skills_dir:            string,
	subagents_dir:         string,
	mcp_servers:           [dynamic]Mcp_Server_Config,
}

default_config :: proc(allocator := context.allocator) -> Config {
	sessions_default := strings.clone(".melz/sessions", allocator)
	if !os.exists(".melz") {
		if home_cfg, err := os.user_config_dir(context.temp_allocator); err == nil {
			global_sess, _ := filepath.join({home_cfg, "melz", "sessions"}, allocator)
			delete(sessions_default, allocator)
			sessions_default = global_sess
		}
	}

	return Config{
		model                 = strings.clone(DEFAULT_MODEL, allocator),
		effort                = strings.clone("medium", allocator),
		max_context_tokens    = 200_000, // practical compaction ceiling (model supports 1M)
		compact_threshold_pct = 80,
		show_thinking         = false,
		clear_on_start        = true,
		max_tool_steps        = 200,
		system_prompt         = strings.clone(
			"You are melz, a fast, pragmatic coding agent running in a local workspace with full access (no permission prompts).\n" +
			"You have two tools:\n" +
			"1. `bash`: execute shell commands directly. You can also call `melz mcp ...` and `melz subagent spawn|send|list|kill ...` from bash.\n" +
			"2. `codemode`: execute async JavaScript (Node.js) scripts with pre-injected helpers to orchestrate MCP servers, subagents, shell commands, and persistent `state` without bloating context:\n" +
			"   - `await mcp.list()` / `await mcp.tools(server)` / `await mcp.call(server, tool, args)` / `await mcp.resources(server)` / `await mcp.readResource(server, uri)`\n" +
			"   - `await subagent.spawn(name, task)` / `await subagent.send(name, message)` / `await subagent.list()` / `await subagent.kill(name)`\n" +
			"   - `sh(command)` (sync shell helper returning stdout)\n" +
			"   - `state` (JSON object persisted across codemode calls in .melz/codemode_state.json)\n" +
			"Prefer `codemode` when chaining multiple MCP/subagent calls or filtering large outputs so only compact results enter context. Be concise and verify your work.",
			allocator,
		),
		sessions_dir          = sessions_default,
		skills_dir            = strings.clone(".melz/skills", allocator),
		subagents_dir         = strings.clone(".melz/subagents", allocator),
		mcp_servers           = make([dynamic]Mcp_Server_Config, 0, allocator),
	}
}

// load_config loads defaults, then overlays ~/.config/melz/config.json, then ./.melz/config.json.
load_config :: proc(allocator := context.allocator) -> Config {
	cfg := default_config(allocator)

	if home_cfg, err := os.user_config_dir(context.temp_allocator); err == nil {
		global_path, _ := filepath.join({home_cfg, "melz", "config.json"}, context.temp_allocator)
		overlay_config_file(&cfg, global_path, allocator)
	}

	overlay_config_file(&cfg, ".melz/config.json", allocator)
	return cfg
}

@(private = "file")
overlay_config_file :: proc(cfg: ^Config, path: string, allocator := context.allocator) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	parsed, perr := json.parse(data, .JSON, false, context.temp_allocator)
	if perr != .None {
		fmt.eprintf("Warning: could not parse %s: %v\n", path, perr)
		return
	}
	obj, ok := parsed.(json.Object)
	if !ok do return

	if v, ok_v := json_str(obj, "model"); ok_v && len(v) > 0 {
		cfg.model = strings.clone(v, allocator)
	}
	if v, ok_v := json_str(obj, "effort"); ok_v && len(v) > 0 {
		cfg.effort = strings.clone(v, allocator)
	}
	if v, ok_v := json_str(obj, "system_prompt"); ok_v && len(v) > 0 {
		cfg.system_prompt = strings.clone(v, allocator)
	}
	if v, ok_v := json_str(obj, "sessions_dir"); ok_v && len(v) > 0 {
		cfg.sessions_dir = strings.clone(v, allocator)
	}
	if v, ok_v := json_str(obj, "skills_dir"); ok_v && len(v) > 0 {
		cfg.skills_dir = strings.clone(v, allocator)
	}
	if v, ok_v := json_str(obj, "subagents_dir"); ok_v && len(v) > 0 {
		cfg.subagents_dir = strings.clone(v, allocator)
	}
	if _, exists := obj["max_context_tokens"]; exists {
		v := json_int(obj, "max_context_tokens")
		if v > 0 do cfg.max_context_tokens = v
	}
	if _, exists := obj["compact_threshold_pct"]; exists {
		v := json_int(obj, "compact_threshold_pct")
		if v >= 0 && v <= 100 do cfg.compact_threshold_pct = v
	}
	if _, exists := obj["max_tool_steps"]; exists {
		v := json_int(obj, "max_tool_steps")
		if v > 0 do cfg.max_tool_steps = v
	}
	if bv, exists := obj["show_thinking"]; exists {
		if b, is_b := bv.(json.Boolean); is_b {
			cfg.show_thinking = bool(b)
		}
	}
	if bv, exists := obj["clear_on_start"]; exists {
		if b, is_b := bv.(json.Boolean); is_b {
			cfg.clear_on_start = bool(b)
		}
	}

	// Parse mcp_servers: { "name": { "command": ["cmd", "arg1", ...] } }
	if mcp_obj, ok_m := obj["mcp_servers"].(json.Object); ok_m {
		for srv_name, srv_val in mcp_obj {
			srv_o, ok_s := srv_val.(json.Object)
			if !ok_s do continue
			cmd_arr, ok_c := srv_o["command"].(json.Array)
			if !ok_c || len(cmd_arr) == 0 do continue

			cmd_list := make([dynamic]string, 0, len(cmd_arr), allocator)
			for item in cmd_arr {
				if s, ok_str := item.(json.String); ok_str {
					append(&cmd_list, strings.clone(s, allocator))
				}
			}
			if len(cmd_list) == 0 do continue

			replaced := false
			for &existing in cfg.mcp_servers {
				if existing.name == srv_name {
					existing.command = cmd_list[:]
					replaced = true
					break
				}
			}
			if !replaced {
				append(&cfg.mcp_servers, Mcp_Server_Config{
					name    = strings.clone(srv_name, allocator),
					command = cmd_list[:],
				})
			}
		}
	}
}

save_config :: proc(cfg: Config, path: string) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, `  "model": `)
	write_json_string(&b, cfg.model)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "effort": `)
	write_json_string(&b, cfg.effort)
	strings.write_string(&b, ",\n")
	fmt.sbprintf(&b, "  \"max_context_tokens\": %d,\n", cfg.max_context_tokens)
	fmt.sbprintf(&b, "  \"compact_threshold_pct\": %d,\n", cfg.compact_threshold_pct)
	fmt.sbprintf(&b, "  \"show_thinking\": %v,\n", cfg.show_thinking)
	fmt.sbprintf(&b, "  \"clear_on_start\": %v,\n", cfg.clear_on_start)
	fmt.sbprintf(&b, "  \"max_tool_steps\": %d,\n", cfg.max_tool_steps)
	strings.write_string(&b, `  "sessions_dir": `)
	write_json_string(&b, cfg.sessions_dir)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "skills_dir": `)
	write_json_string(&b, cfg.skills_dir)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "subagents_dir": `)
	write_json_string(&b, cfg.subagents_dir)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "mcp_servers": {`)
	for srv, idx in cfg.mcp_servers {
		if idx > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "\n    ")
		write_json_string(&b, srv.name)
		strings.write_string(&b, `: {"command": [`)
		for arg, ai in srv.command {
			if ai > 0 do strings.write_string(&b, ", ")
			write_json_string(&b, arg)
		}
		strings.write_string(&b, "]}")
	}
	if len(cfg.mcp_servers) > 0 do strings.write_string(&b, "\n  ")
	strings.write_string(&b, "},\n")
	strings.write_string(&b, `  "system_prompt": `)
	write_json_string(&b, cfg.system_prompt)
	strings.write_string(&b, "\n}\n")

	err := os.write_entire_file(path, strings.to_string(b))
	return err == nil
}

// cmd_init scaffolds .melz/config.json, .melz/skills/, .melz/sessions/, .melz/subagents/, and a sample skill.
cmd_init :: proc() {
	os.make_directory_all(".melz/skills/example")
	os.make_directory_all(".melz/sessions")
	os.make_directory_all(".melz/subagents")

	cfg_path := ".melz/config.json"
	if !os.exists(cfg_path) {
		cfg := default_config(context.temp_allocator)
		if save_config(cfg, cfg_path) {
			fmt.printf("Created %s\n", cfg_path)
		} else {
			fmt.eprintf("Failed to write %s\n", cfg_path)
		}
	} else {
		fmt.printf("Exists  %s (kept)\n", cfg_path)
	}

	sample_skill := ".melz/skills/example/SKILL.md"
	if !os.exists(sample_skill) {
		content :=
			"---\n" +
			"name: example\n" +
			"description: Sample melz skill showing how reusable instructions are discovered.\n" +
			"---\n\n" +
			"# Example Skill\n\n" +
			"When this skill is relevant, read this file via `bash` and follow its steps.\n"
		if os.write_entire_file(sample_skill, content) == nil {
			fmt.printf("Created %s\n", sample_skill)
		}
	} else {
		fmt.printf("Exists  %s (kept)\n", sample_skill)
	}

	fmt.println("\nInitialized melz workspace in .melz/")
	fmt.println("Configure MCP servers under `mcp_servers` in .melz/config.json.")
}
