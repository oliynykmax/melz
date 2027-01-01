package main

import "core:strings"
import "core:testing"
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
