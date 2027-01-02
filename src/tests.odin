package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_visible_len_ignores_ansi :: proc(t: ^testing.T) {
	s := "\x1b[1m\x1b[36mhello\x1b[0m world"
	testing.expect_value(t, visible_len(s), 11)
	testing.expect_value(t, visible_len("café"), 4)
	testing.expect_value(t, visible_len(""), 0)
}

@(test)
test_clamp_plain :: proc(t: ^testing.T) {
	testing.expect_value(t, clamp_plain("hello", 10, context.temp_allocator), "hello")
	testing.expect_value(t, clamp_plain("hello world", 6, context.temp_allocator), "hello…")
}

@(test)
test_utf8_rune_navigation :: proc(t: ^testing.T) {
	buf := transmute([]byte)string("café!")
	// 'c'(0) 'a'(1) 'f'(2) 'é'(3,4) '!'(5)
	testing.expect_value(t, next_rune_end(buf, 0), 1)
	testing.expect_value(t, next_rune_end(buf, 3), 5)
	testing.expect_value(t, prev_rune_start(buf, 5), 3)
	testing.expect_value(t, prev_rune_start(buf, 6), 5)
}

@(test)
test_markdown_full_constructs :: proc(t: ^testing.T) {
	md :=
		"#### H4 Heading\n" +
		"1. First ***both*** and ~~old~~\n" +
		"- [x] Done with _italic_ and snake_case_var\n" +
		"- [ ] Todo with ``code `tick` `` and \\*literal\\*\n" +
		"| Col A | Col B |\n" +
		"| --- | --- |\n" +
		"| **val** | <https://odin-lang.org> |\n" +
		"~~~odin\n" +
		"x := 1\n" +
		"~~~"

	out := render_markdown(md, context.temp_allocator)
	testing.expect(t, !strings.contains(out, "#### "), "H4 markers stripped")
	testing.expect(t, !strings.contains(out, "***"), "bold+italic markers stripped")
	testing.expect(t, !strings.contains(out, "~~"), "strikethrough markers stripped")
	testing.expect(t, strings.contains(out, "☑"), "checked task box rendered")
	testing.expect(t, strings.contains(out, "☐"), "unchecked task box rendered")
	testing.expect(t, strings.contains(out, "snake_case_var"), "snake_case preserved untouched")
	testing.expect(t, strings.contains(out, "*literal*"), "escaped asterisks preserved")
	testing.expect(t, strings.contains(out, "code `tick`"), "double-backtick inline code rendered")
	testing.expect(t, strings.contains(out, "┌"), "table top border rendered")
	testing.expect(t, strings.contains(out, "├"), "table header divider rendered")
	testing.expect(t, strings.contains(out, "└"), "table bottom border rendered")
	testing.expect(t, strings.contains(out, "╭─ odin ─"), "tilde code fence rendered")
}

@(test)
test_markdown_table_column_alignment :: proc(t: ^testing.T) {
	md :=
		"| Name | Count |\n" +
		"| :--- | ---: |\n" +
		"| **melz** | 42 |\n" +
		"| a | 1000 |"
	out := render_markdown(md, context.temp_allocator)
	lines := strings.split_lines(strings.trim_space(out), context.temp_allocator)
	testing.expect_value(t, len(lines), 6)
	// Every row of the aligned table must have identical visible column width!
	w0 := visible_len(lines[0])
	for l in lines {
		testing.expect_value(t, visible_len(l), w0)
	}
}

@(test)
test_write_messages_json_strips_reasoning_in_api_mode :: proc(t: ^testing.T) {
	msgs := []Message{
		{role = "user", content = "hi"},
		{role = "assistant", content = "hello", reasoning_content = "secret thoughts"},
	}

	api_b := strings.builder_make(context.temp_allocator)
	write_messages_json(&api_b, msgs, true)
	api_json := strings.to_string(api_b)
	testing.expect(t, !strings.contains(api_json, "reasoning_content"), "API payload must strip reasoning_content")

	sess_b := strings.builder_make(context.temp_allocator)
	write_messages_json(&sess_b, msgs, false)
	sess_json := strings.to_string(sess_b)
	testing.expect(t, strings.contains(sess_json, "reasoning_content"), "Session payload must preserve reasoning_content")
}

@(test)
test_match_slash_commands :: proc(t: ^testing.T) {
	m := match_slash_commands("/comp", context.temp_allocator)
	testing.expect_value(t, len(m), 1)
	testing.expect_value(t, m[0].name, "/compact")

	// Space closes autocomplete
	testing.expect_value(t, len(match_slash_commands("/compact foo", context.temp_allocator)), 0)
	// Non-slash returns nil
	testing.expect_value(t, len(match_slash_commands("hello", context.temp_allocator)), 0)
}

@(test)
test_format_compact_banner :: proc(t: ^testing.T) {
	testing.expect_value(t, fmt_tokens_compact(618, context.temp_allocator), "618")
	testing.expect_value(t, fmt_tokens_compact(2700, context.temp_allocator), "2.7k")
	testing.expect_value(t, fmt_tokens_compact(207700, context.temp_allocator), "207.7k")
	testing.expect_value(t, fmt_tokens_compact(1_250_000, context.temp_allocator), "1.2M")

	testing.expect_value(t, fmt_compact_duration(450 * time.Millisecond, context.temp_allocator), "0.5s")
	testing.expect_value(t, fmt_compact_duration(22 * time.Second, context.temp_allocator), "22s")
	testing.expect_value(t, fmt_compact_duration(125 * time.Second, context.temp_allocator), "2m05s")

	banner := format_compact_banner(Compact_Result{
		steps          = 276,
		before_tokens  = 207700,
		after_tokens   = 32900,
		summary_tokens = 2700,
		elapsed        = 22 * time.Second,
		checkpoint     = 1,
	}, 120, context.temp_allocator)
	lines := strings.split_lines(banner, context.temp_allocator)
	testing.expect_value(t, len(lines), 2)
	testing.expect_value(t, visible_len(lines[0]), 120)
	testing.expect(t, strings.contains(lines[0], " Conversation compacted "), "header title present")
	testing.expect(t, strings.contains(lines[1], "276 steps summarized · context 207.7k → ~32.9k (2.7k summary) · took 22s"), "detail summary present")
}

@(test)
test_generate_session_id_unique :: proc(t: ^testing.T) {
	a := generate_session_id(context.temp_allocator)
	b := generate_session_id(context.temp_allocator)
	testing.expect(t, len(a) > 8, "session id should be non-trivial")
	testing.expect(t, a != b, "two generated session IDs should differ")
	testing.expect_value(t, strings.count(a, "-"), 2)
}

@(test)
test_parallel_tool_calls_run_concurrently_in_order :: proc(t: ^testing.T) {
	calls := []Tool_Call{
		{id = "1", name = "bash", arguments = `{"command":"sleep 0.25 && echo ONE"}`},
		{id = "2", name = "bash", arguments = `{"command":"sleep 0.25 && echo TWO"}`},
		{id = "3", name = "bash", arguments = `{"command":"sleep 0.25 && echo THREE"}`},
	}
	start := time.now()
	outs := run_tool_calls_parallel(calls, Turn_Hooks{}, context.allocator)
	defer {
		for o in outs do delete(o)
		delete(outs)
	}
	elapsed := time.duration_seconds(time.since(start))

	testing.expect_value(t, len(outs), 3)
	testing.expect(t, strings.contains(outs[0], "ONE"), "slot 0 should contain ONE")
	testing.expect(t, strings.contains(outs[1], "TWO"), "slot 1 should contain TWO")
	testing.expect(t, strings.contains(outs[2], "THREE"), "slot 2 should contain THREE")
	testing.expect(t, elapsed < 0.65, "3 parallel 0.25s commands should finish well under 0.75s")
}

@(test)
test_tool_streak_folding :: proc(t: ^testing.T) {
	s := Tool_Streak{}
	streak_push(&s, Tool_Record{id = 3, name = "bash", label = "ls -la", lines = 12, exit_ok = true})
	single := streak_flush(&s)
	testing.expect(t, strings.contains(single, "bash"), "single tool shows tool name")
	testing.expect(t, strings.contains(single, "#3"), "single tool shows id")
	testing.expect_value(t, s.count, 0)

	for i := 1; i <= 5; i += 1 {
		streak_push(&s, Tool_Record{id = i, name = "bash", label = "git status", lines = 20, exit_ok = i != 2 && i != 4})
	}
	multi := streak_flush(&s)
	testing.expect(t, strings.contains(multi, "5 tools"), "multi-tool streak shows count")
	testing.expect(t, strings.contains(multi, "#1–#5"), "multi-tool streak shows id range")
	testing.expect(t, strings.contains(multi, "2 err"), "error count shown when non-zero")
	testing.expect(t, strings.contains(multi, "/expand"), "multi-tool streak hints /expand")
	testing.expect_value(t, s.count, 0)
}

@(test)
test_effort_cycle_and_normalize :: proc(t: ^testing.T) {
	testing.expect_value(t, cycle_effort("none"), "low")
	testing.expect_value(t, cycle_effort("low"), "medium")
	testing.expect_value(t, cycle_effort("medium"), "high")
	testing.expect_value(t, cycle_effort("high"), "none")

	n1, ok1 := normalize_effort("off")
	testing.expect(t, ok1 && n1 == "none", "off normalizes to none")
	n2, ok2 := normalize_effort("med")
	testing.expect(t, ok2 && n2 == "medium", "med normalizes to medium")
	n3, ok3 := normalize_effort("HI")
	testing.expect(t, ok3 && n3 == "high", "HI normalizes to high")
	_, ok4 := normalize_effort("ultra")
	testing.expect(t, !ok4, "unknown effort rejected")
}

@(test)
test_pricing_and_format_usd :: proc(t: ^testing.T) {
	// 2027-01-01 is a Friday. 12:00 UTC is off-peak; 02:00 UTC is peak (2x).
	off_peak, _ := time.components_to_time(2027, 1, 1, 12, 0, 0)
	peak, _ := time.components_to_time(2027, 1, 1, 2, 0, 0)
	testing.expect(t, !is_peak_utc(off_peak), "12:00 UTC Fri should be off-peak")
	testing.expect(t, is_peak_utc(peak), "02:00 UTC Fri should be peak")

	u := Usage{
		prompt_tokens            = 1_000_000,
		prompt_cache_hit_tokens  = 800_000,
		prompt_cache_miss_tokens = 200_000,
		completion_tokens        = 100_000,
	}
	// Off-peak deepseek-flash: 0.8 * 0.003 + 0.2 * 0.15 + 0.1 * 0.60 = 0.0024 + 0.03 + 0.06 = 0.0924
	c_off := calculate_usage_cost_usd("deepseek-flash", u, off_peak)
	c_peak := calculate_usage_cost_usd("deepseek-flash", u, peak)
	testing.expect(t, c_off > 0.0923 && c_off < 0.0925, "off-peak cost should be ~$0.0924")
	testing.expect(t, c_peak > 0.1847 && c_peak < 0.1849, "peak cost should be 2x off-peak")

	testing.expect_value(t, format_usd(0), "$0.00")
	testing.expect_value(t, format_usd(0.0014), "$0.0014")
	testing.expect_value(t, format_usd(0.125), "$0.125")
	testing.expect_value(t, format_usd(2.5), "$2.50")

	testing.expect_value(t, fmt_commas(0), "0")
	testing.expect_value(t, fmt_commas(999), "999")
	testing.expect_value(t, fmt_commas(1_000), "1,000")
	testing.expect_value(t, fmt_commas(9_450_305), "9,450,305")
	testing.expect_value(t, fmt_date_utc(time.to_unix_seconds(off_peak)), "2027-01-01")
}

@(test)
test_codemode_quickjs_sandbox :: proc(t: ^testing.T) {
	// 1. Async/await, console.log, return value, and sandbox isolation (no Node globals)
	out := execute_codemode(`
		console.log("isolated:", typeof require, typeof process);
		const x = await Promise.resolve(21);
		return x * 2;
	`, context.temp_allocator)
	testing.expect(t, strings.has_prefix(out, "exit_code: 0"), "codemode should exit 0")
	testing.expect(t, strings.contains(out, "isolated: undefined undefined"), "sandbox must not expose Node globals")
	testing.expect(t, strings.contains(out, "42"), "return value should be printed")

	// 2. Host sh() bridge
	sh_out := execute_codemode(`return sh("echo QJS_BRIDGE_OK").trim();`, context.temp_allocator)
	testing.expect(t, strings.has_prefix(sh_out, "exit_code: 0"), "sh bridge should exit 0")
	testing.expect(t, strings.contains(sh_out, "QJS_BRIDGE_OK"), "sh bridge should return bash output")

	// 3. Runtime exception surfaces with exit_code 1
	err_out := execute_codemode(`throw new Error("boom_qjs");`, context.temp_allocator)
	testing.expect(t, strings.has_prefix(err_out, "exit_code: 1"), "thrown error should exit 1")
	testing.expect(t, strings.contains(err_out, "boom_qjs"), "error message should be included")
}

@(test)
test_build_systemd_unit :: proc(t: ^testing.T) {
	unit := build_systemd_unit("/home/dev/.local/bin/melz", context.temp_allocator)
	testing.expect(t, strings.contains(unit, "[Unit]"), "unit header present")
	testing.expect(t, strings.contains(unit, "ExecStart=/home/dev/.local/bin/melz serve"), "ExecStart points to melz serve")
	testing.expect(t, strings.contains(unit, "Restart=on-failure"), "Restart policy present")
	testing.expect(t, strings.contains(unit, "WantedBy=default.target"), "Install target present")
}

@(test)
test_daemon_unix_socket_roundtrip :: proc(t: ^testing.T) {
	sock := fmt.tprintf("/tmp/melz-test-%d.sock", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove(sock)

	lfd, ok_l := daemon_start_listener(sock)
	testing.expect(t, ok_l, "daemon listener should bind temp socket")
	if !ok_l do return

	d := Daemon_State{
		cfg        = default_config(context.temp_allocator),
		sock_path  = sock,
		listen_fd  = lfd,
		started_at = time.now(),
		sessions   = make(map[string]^Daemon_Session, 4, context.temp_allocator),
	}
	srv := thread.create_and_start_with_poly_data(&d, daemon_serve_loop)
	defer {
		_ = daemon_shutdown(sock)
		if srv != nil {
			thread.join(srv)
			thread.destroy(srv)
		}
	}

	info, ok_p := daemon_ping(sock, context.temp_allocator)
	testing.expect(t, ok_p, "daemon_ping should succeed")
	testing.expect(t, info.pid > 0, "daemon pid should be > 0")
	testing.expect_value(t, info.model, "deepseek-flash")
	testing.expect_value(t, info.sessions, 0)

	testing.expect(t, daemon_shutdown(sock), "daemon_shutdown should succeed")
}

@(test)
test_project_launcher_render_and_helpers :: proc(t: ^testing.T) {
	testing.expect_value(t, fmt_relative_time(1000, 1020, context.temp_allocator), "just now")
	testing.expect_value(t, fmt_relative_time(1000, 1300, context.temp_allocator), "5m ago")
	testing.expect_value(t, fmt_relative_time(1000, 8200, context.temp_allocator), "2h ago")
	testing.expect_value(t, fmt_relative_time(1000, 173800, context.temp_allocator), "2d ago")

	cols, tile_w := launcher_grid_cols(100)
	testing.expect_value(t, cols, 3)
	testing.expect(t, tile_w >= 28 && tile_w <= 36, "tile width should be balanced")

	projs := []Project{
		{name = "melz", path = "/home/dev/work/melz", last_session_id = "rust-cliff-42c7", last_opened = 1000, git_badge = "main · clean"},
		{name = "odin-js", path = "/home/dev/work/odin-js", last_opened = 900, git_badge = "main · 2 chg"},
	}

	screen := render_project_screen(projs, 0, 100, "deepseek-flash", false, "", "", 1120, context.temp_allocator)
	testing.expect(t, strings.contains(screen, "melz"), "project name tile rendered")
	testing.expect(t, strings.contains(screen, "odin-js"), "second project tile rendered")
	testing.expect(t, strings.contains(screen, "+ New project"), "new project tile rendered")
	testing.expect(t, strings.contains(screen, "◌ No project"), "no project tile rendered")
	testing.expect(t, strings.contains(screen, "╭"), "tiles use rounded borders")
	testing.expect(t, strings.contains(screen, C_BOLD + C_CYAN + "╭"), "selected tile uses bold accent rounded border")

	add_screen := render_project_screen(projs, 2, 100, "deepseek-flash", true, "~/work/new-app", "", 1120, context.temp_allocator)
	testing.expect(t, strings.contains(add_screen, "New project path"), "inline path modal rendered")
	testing.expect(t, strings.contains(add_screen, "~/work/new-app"), "typed path shown in modal")

	running_projs := []Project{
		{name = "melz", path = "/home/dev/work/melz", last_session_id = "rust-cliff-42c7", running = true, run_status = "bash: odin test"},
	}
	rscreen := render_project_screen(running_projs, 0, 100, "deepseek-flash", false, "", "", 1120, context.temp_allocator)
	testing.expect(t, strings.contains(rscreen, "melz · running"), "running project badge rendered")
	testing.expect(t, strings.contains(rscreen, "Enter to attach"), "attach hint rendered")
}

@(test)
test_daemon_peer_send_and_list_active :: proc(t: ^testing.T) {
	sock := fmt.tprintf("/tmp/melz-peer-%d.sock", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove(sock)

	lfd, ok_l := daemon_start_listener(sock)
	testing.expect(t, ok_l, "listener should bind")
	if !ok_l do return

	ds := new(Daemon_Session)
	ds.sess = Session{id = "alpha-wolf-0101", model = "deepseek-flash", effort = "medium"}
	ds.project_path = "/home/dev/work/alpha"
	ds.busy = true
	ds.status_text = "bash: cargo test"
	ds.steer_queue = make([dynamic]string)
	ds.subscribers = make([dynamic]c.int)
	defer {
		delete(ds.steer_queue)
		delete(ds.subscribers)
		free(ds)
	}

	d := Daemon_State{
		cfg        = default_config(context.temp_allocator),
		sock_path  = sock,
		listen_fd  = lfd,
		started_at = time.now(),
		sessions   = make(map[string]^Daemon_Session, 4, context.temp_allocator),
	}
	d.sessions[ds.sess.id] = ds

	srv := thread.create_and_start_with_poly_data(&d, daemon_serve_loop)
	defer {
		_ = daemon_shutdown(sock)
		if srv != nil {
			thread.join(srv)
			thread.destroy(srv)
		}
	}

	active, ok_list := daemon_list_active(sock, context.temp_allocator)
	testing.expect(t, ok_list, "list_active should succeed")
	testing.expect_value(t, len(active), 1)
	testing.expect_value(t, active[0].id, "alpha-wolf-0101")
	testing.expect(t, active[0].busy, "session should report busy")

	delivered, tid, err := daemon_peer_send(sock, "beta-fox-0202", "alpha", "hello from beta", context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, delivered, "steered")
	testing.expect_value(t, tid, "alpha-wolf-0101")
	testing.expect_value(t, len(ds.steer_queue), 1)
	testing.expect(t, strings.contains(ds.steer_queue[0], "hello from beta"), "peer message should be queued as steer")
}

@(test)
test_skill_invocation_and_autocomplete :: proc(t: ^testing.T) {
	skill_path := fmt.tprintf("/tmp/melz-skill-%d.md", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove(skill_path)
	_ = os.write_entire_file(skill_path, transmute([]byte)string("---\nname: review\ndescription: Review code\n---\nCheck for bugs."))

	skills := []Skill{
		{name = "review", description = "Review code", path = skill_path},
		{name = "help", description = "collides with built-in", path = skill_path},
	}

	// Autocomplete includes the skill, tagged as [skill]
	m := match_slash_commands("/rev", context.temp_allocator, skills)
	testing.expect_value(t, len(m), 1)
	testing.expect_value(t, m[0].name, "/review")
	testing.expect(t, strings.has_prefix(m[0].desc, "[skill]"), "skill autocomplete desc is tagged")

	// A skill named like a built-in never shadows it
	mh := match_slash_commands("/help", context.temp_allocator, skills)
	testing.expect_value(t, len(mh), 1)
	testing.expect(t, !strings.has_prefix(mh[0].desc, "[skill]"), "built-in wins over skill")

	// Invocation embeds SKILL.md and the user's request
	exp, name, ok := expand_skill_invocation(skills, "/review check auth", context.temp_allocator)
	testing.expect(t, ok, "skill invocation should expand")
	testing.expect_value(t, name, "review")
	testing.expect(t, strings.contains(exp, "Check for bugs."), "skill body embedded")
	testing.expect(t, strings.has_suffix(exp, "check auth"), "user request appended")

	// No argument falls back to the default request
	exp2, _, ok2 := expand_skill_invocation(skills, "/review", context.temp_allocator)
	testing.expect(t, ok2 && strings.contains(exp2, "Apply this skill"), "default request used")

	// Built-ins and unknown names are not treated as skills
	_, _, ok3 := expand_skill_invocation(skills, "/help", context.temp_allocator)
	testing.expect(t, !ok3, "built-in is not a skill invocation")
	_, _, ok4 := expand_skill_invocation(skills, "/nope", context.temp_allocator)
	testing.expect(t, !ok4, "unknown name is not a skill invocation")
}

@(test)
test_settings_menu_and_trimmed_slash_commands :: proc(t: ^testing.T) {
	testing.expect_value(t, len(match_slash_commands("/settings", context.temp_allocator)), 1)
	testing.expect_value(t, len(match_slash_commands("/mcp", context.temp_allocator)), 1)
	// Removed commands should not match
	testing.expect_value(t, len(match_slash_commands("/diff", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/steer", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/queue", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/subagent", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/skills", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/doctor", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/thinking", context.temp_allocator)), 0)
	testing.expect_value(t, len(match_slash_commands("/config", context.temp_allocator)), 0)

	cfg := default_config(context.temp_allocator)
	sess := Session{model = "deepseek-flash", effort = "medium"}
	lines := make([dynamic]string, 0, 12, context.temp_allocator)
	render_settings_menu_lines(cfg, &sess, 2, 80, &lines)
	testing.expect_value(t, len(lines), SETTINGS_COUNT + 2)
	testing.expect(t, strings.contains(lines[3], "Show thinking (Ctrl+O)"), "thinking row should advertise Ctrl+O")
}

@(test)
test_paste_collapse_and_expand :: proc(t: ^testing.T) {
	// Small paste does not collapse
	c0, _ := should_collapse_paste("line 1\nline 2", 1, context.temp_allocator)
	testing.expect(t, !c0, "2-line short paste should not collapse")

	// 4+ line paste collapses with line count
	multi := "l1\nl2\nl3\nl4\nl5"
	c1, tok1 := should_collapse_paste(multi, 1, context.temp_allocator)
	testing.expect(t, c1, "5-line paste should collapse")
	testing.expect_value(t, tok1, "[Pasted text #1 · 5 lines]")

	// 300+ char single-line paste collapses with char count
	long_line := strings.repeat("a", 320, context.temp_allocator)
	c2, tok2 := should_collapse_paste(long_line, 2, context.temp_allocator)
	testing.expect(t, c2, "320-char single line should collapse")
	testing.expect_value(t, tok2, "[Pasted text #2 · 320 chars]")

	blobs := []Paste_Blob{
		{token = tok1, raw = multi},
		{token = tok2, raw = long_line},
	}
	display := fmt.tprintf("check %s and %s please", tok1, tok2)
	expanded := expand_paste_tokens(display, blobs, context.temp_allocator)
	testing.expect_value(t, expanded, fmt.tprintf("check %s and %s please", multi, long_line))
}

@(test)
test_image_attachment_and_multimodal_json :: proc(t: ^testing.T) {
	img_path := fmt.tprintf("/tmp/melz test %d.png", time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove(img_path)

	// Minimal valid PNG header bytes
	png_bytes := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52}
	err_w := os.write_entire_file(img_path, png_bytes)
	testing.expect(t, err_w == nil, "should write temp PNG")

	escaped, _ := strings.replace_all(img_path, " ", "\\ ", context.temp_allocator)
	testing.expect_value(t, clean_pasted_path(fmt.tprintf("'%s'", img_path), context.temp_allocator), img_path)
	testing.expect_value(t, clean_pasted_path(fmt.tprintf("file://%s", img_path), context.temp_allocator), img_path)
	testing.expect_value(t, clean_pasted_path(escaped, context.temp_allocator), img_path)

	att, err_l := load_image_attachment(img_path, context.temp_allocator)
	testing.expect_value(t, err_l, "")
	testing.expect_value(t, att.mime_type, "image/png")

	msgs := []Message{
		{role = "user", content = "what is this?", images = []Image_Attachment{att}},
	}

	api_b := strings.builder_make(context.temp_allocator)
	write_messages_json(&api_b, msgs, true)
	api_json := strings.to_string(api_b)
	testing.expect(t, strings.contains(api_json, `"type":"image_url"`), "API payload must include image_url content block")
	testing.expect(t, strings.contains(api_json, `"data:image/png;base64,`), "API payload must include base64 data URL")

	sess_b := strings.builder_make(context.temp_allocator)
	write_messages_json(&sess_b, msgs, false)
	sess_json := strings.to_string(sess_b)
	testing.expect(t, strings.contains(sess_json, `"images":[`), "Session JSON must persist image metadata")
	testing.expect(t, !strings.contains(sess_json, "data:image/png;base64,"), "Session JSON must not embed base64 image data")
}

@(test)
test_init_agents_md :: proc(t: ^testing.T) {
	backing := make([]byte, 1 << 20)
	defer delete(backing)
	arena: mem.Arena
	mem.arena_init(&arena, backing)
	al := mem.arena_allocator(&arena)
	defer free_all(context.temp_allocator)

	root := fmt.tprintf("/tmp/melz-init-test-%d", time.to_unix_nanoseconds(time.now()))
	testing.expect(t, os.make_directory_all(root) == nil, "should create temp project")
	defer _ = os.remove_all(root)

	_ = os.write_entire_file(fmt.tprintf("%s/README.md", root), "# Sample App\n\nA tiny demo service that serves widgets.\n")
	_ = os.make_directory(fmt.tprintf("%s/src", root))
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.ts", root), "export const a = 1;\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.ts", root), "export const b = 2;\n")
	_ = os.write_entire_file(fmt.tprintf("%s/package.json", root), "{\n  \"name\": \"sample\",\n  \"scripts\": {\n    \"build\": \"tsc\",\n    \"test\": \"vitest run\"\n  }\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/Makefile", root), "build:\n\techo build\n\ntest:\n\techo test\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.editorconfig", root), "root = true\n\n[*]\nindent_style = space\nindent_size = 2\n")

	path, wrote, msg := init_scaffold(root, false, "", al)
	testing.expect(t, wrote, "should write AGENTS.md")
	testing.expect(t, strings.contains(msg, "AGENTS.md"), "message should mention the file")

	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil, "AGENTS.md should exist")
	md := string(data)
	testing.expect(t, strings.contains(md, "# AGENTS.md"), "has heading")
	testing.expect(t, strings.contains(md, "Sample App"), "uses README title")
	testing.expect(t, strings.contains(md, "tiny demo service"), "uses README summary")
	testing.expect(t, strings.contains(md, "TypeScript (2 files)"), "detects primary language")
	testing.expect(t, strings.contains(md, "`npm run build`"), "detects npm script")
	testing.expect(t, strings.contains(md, "`make test`"), "detects make target")
	testing.expect(t, strings.contains(md, "`space` (size 2)"), "reads .editorconfig")
	testing.expect(t, strings.contains(md, "`src/` (2 files)"), "lists layout")

	// Never clobbers an existing AGENTS.md unless forced
	_, wrote2, msg2 := init_scaffold(root, false, "", al)
	testing.expect(t, !wrote2, "should not overwrite existing AGENTS.md")
	testing.expect(t, strings.contains(msg2, "--force"), "should point at --force")

	_, wrote3, _ := init_scaffold(root, true, "Extra context here.", al)
	testing.expect(t, wrote3, "force should overwrite")
	forced, ferr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, ferr == nil, "forced AGENTS.md should exist")
	testing.expect(t, strings.contains(string(forced), "## Notes"), "notes arg becomes a Notes section")
	testing.expect(t, strings.contains(string(forced), "Extra context here."), "notes arg is preserved")
}
