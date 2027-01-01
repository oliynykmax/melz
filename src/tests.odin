package main

import "core:strings"
import "core:testing"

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
test_markdown_strips_bold_and_renders_bullets :: proc(t: ^testing.T) {
	md := "## Title\n- **bold** and `code`"
	out := render_markdown(md, context.temp_allocator)
	testing.expect(t, !strings.contains(out, "**"), "rendered markdown should not contain raw **")
	testing.expect(t, !strings.contains(out, "## "), "rendered markdown should not contain raw ##")
	testing.expect(t, strings.contains(out, "•"), "unordered list should render bullet")
	testing.expect(t, strings.contains(out, "bold"), "bold text should be preserved")
	testing.expect(t, strings.contains(out, "code"), "inline code text should be preserved")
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
