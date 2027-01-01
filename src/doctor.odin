package main

import "core:fmt"
import "core:os"
import "core:strings"

@(private = "file")
check_bin :: proc(name: string) -> (version: string, ok: bool) {
	st, out, _, err := os.process_exec(
		os.Process_Desc{command = {name, "--version"}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return "", false
	}
	lines := strings.split_lines(strings.trim_space(string(out)), context.temp_allocator)
	if len(lines) == 0 do return "ok", true
	return clamp_plain(strings.trim_space(lines[0]), 48), true
}

format_doctor_report :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%smelz doctor%s\n", C_BOLD, C_RESET)

	// 1. Provider & secret
	fmt.sbprintf(&b, "  provider:     %s (%s)\n", cfg.provider, cfg.api_url)
	fmt.sbprintf(&b, "  model:        %s (effort: %s)\n", cfg.model, cfg.effort)
	if !provider_requires_key(cfg) {
		fmt.sbprintf(&b, "  api key:      %sok%s (not required for %s)\n", C_GREEN, C_RESET, cfg.provider)
	} else if sec, ok := load_api_key(context.temp_allocator); ok {
		key_tmp := sec.key
		wipe_secret(&key_tmp, context.temp_allocator)
		fmt.sbprintf(&b, "  api key:      %sok%s (%s)\n", C_GREEN, C_RESET, secret_source_label(sec.source))
	} else {
		fmt.sbprintf(&b, "  api key:      %smissing%s (configure keyctl, fnox, or ~/.config/melz/deepseek.key)\n", C_RED, C_RESET)
	}

	// 2. Runtime binaries
	bins := [?]string{"bash", "node", "git", "keyctl"}
	for bin in bins {
		if ver, ok := check_bin(bin); ok {
			fmt.sbprintf(&b, "  %-12s  %sok%s (%s)\n", fmt.tprintf("%s:", bin), C_GREEN, C_RESET, ver)
		} else {
			col := bin == "keyctl" ? C_YELLOW : C_RED
			fmt.sbprintf(&b, "  %-12s  %smissing%s\n", fmt.tprintf("%s:", bin), col, C_RESET)
		}
	}

	// 3. Project instructions & skills
	docs := discover_project_instructions(context.temp_allocator)
	fmt.sbprintf(&b, "  instructions: %d file(s)\n", len(docs))
	for d in docs {
		fmt.sbprintf(&b, "    • %s\n", d.path)
	}

	skills := discover_skills(cfg, context.temp_allocator)
	fmt.sbprintf(&b, "  skills:       %d loaded\n", len(skills))

	// 4. Live MCP server handshakes
	fmt.sbprintf(&b, "  mcp servers:  %d configured\n", len(cfg.mcp_servers))
	for srv in cfg.mcp_servers {
		_, merr := mcp_rpc(srv, "tools/list", "{}", context.temp_allocator)
		if len(merr) == 0 {
			fmt.sbprintf(&b, "    • %s: %sok%s\n", srv.name, C_GREEN, C_RESET)
		} else {
			fmt.sbprintf(&b, "    • %s: %sfailed%s (%s)\n", srv.name, C_RED, C_RESET, clamp_plain(merr, 60))
		}
	}

	return strings.trim_right(strings.to_string(b), "\n")
}

cmd_doctor :: proc(cfg: Config) {
	fmt.println(format_doctor_report(cfg, context.temp_allocator))
}

cmd_status :: proc(cfg: Config, json_out: bool) {
	sec_label := "none"
	if !provider_requires_key(cfg) {
		sec_label = "not-required"
	} else if sec, ok := load_api_key(context.temp_allocator); ok {
		key_tmp := sec.key
		wipe_secret(&key_tmp, context.temp_allocator)
		sec_label = secret_source_label(sec.source)
	}

	skills := discover_skills(cfg, context.temp_allocator)
	docs := discover_project_instructions(context.temp_allocator)
	sessions := list_sessions(cfg, context.temp_allocator)
	git_s := git_status_summary(context.temp_allocator)

	if !json_out {
		fmt.printf("provider:     %s (%s)\n", cfg.provider, cfg.api_url)
		fmt.printf("model:        %s (%s)\n", cfg.model, cfg.effort)
		fmt.printf("secret:       %s\n", sec_label)
		fmt.printf("sessions_dir: %s (%d saved)\n", cfg.sessions_dir, len(sessions))
		fmt.printf("skills:       %d\n", len(skills))
		fmt.printf("instructions: %d\n", len(docs))
		fmt.printf("mcp_servers:  %d\n", len(cfg.mcp_servers))
		if len(git_s) > 0 do fmt.printf("git:          %s\n", git_s)
		return
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"provider":`)
	write_json_string(&b, cfg.provider)
	strings.write_string(&b, `,"api_url":`)
	write_json_string(&b, cfg.api_url)
	strings.write_string(&b, `,"model":`)
	write_json_string(&b, cfg.model)
	strings.write_string(&b, `,"effort":`)
	write_json_string(&b, cfg.effort)
	strings.write_string(&b, `,"secret_source":`)
	write_json_string(&b, sec_label)
	strings.write_string(&b, `,"sessions_dir":`)
	write_json_string(&b, cfg.sessions_dir)
	fmt.sbprintf(&b, `,"sessions_count":%d,"skills_count":%d,"instructions_count":%d,"mcp_servers_count":%d,"git":`,
		len(sessions), len(skills), len(docs), len(cfg.mcp_servers))
	write_json_string(&b, git_s)
	strings.write_byte(&b, '}')
	fmt.println(strings.to_string(b))
}
