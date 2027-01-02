package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ANSI color helpers
C_RESET   :: "\x1b[0m"
C_BOLD    :: "\x1b[1m"
C_DIM     :: "\x1b[2m"
C_CYAN    :: "\x1b[36m"
C_GREEN   :: "\x1b[32m"
C_YELLOW  :: "\x1b[33m"
C_RED     :: "\x1b[31m"
C_MAGENTA :: "\x1b[35m"
C_BLUE    :: "\x1b[34m"

Tool_Record :: struct {
	id:      int,
	name:    string,
	label:   string,
	output:  string,
	lines:   int,
	bytes:   int,
	exit_ok: bool,
}

// Tui_App is the single view-model rendered by Renderer.
Tool_Streak :: struct {
	count:      int,
	first_id:   int,
	last_id:    int,
	errors:     int,
	last_lines: int,
	last_name:  string,
	last_label: string,
}

streak_push :: proc(s: ^Tool_Streak, rec: Tool_Record) {
	if s.count == 0 do s.first_id = rec.id
	s.count += 1
	s.last_id = rec.id
	if !rec.exit_ok do s.errors += 1
	s.last_lines = rec.lines
	s.last_name = rec.name
	s.last_label = rec.label
}

format_tool_streak :: proc(s: Tool_Streak) -> string {
	if s.count <= 0 do return ""
	icon := s.errors == 0 ? fmt.tprintf("%s▸%s", C_GREEN, C_RESET) : fmt.tprintf("%s▸%s", C_RED, C_RESET)
	if s.count == 1 {
		name_col := s.last_name == "codemode" ? C_BLUE : C_CYAN
		return fmt.tprintf("  %s %s%s%s  %s  %s(%dL · #%d)%s",
			icon, name_col, s.last_name, C_RESET, s.last_label, C_DIM, s.last_lines, s.last_id, C_RESET)
	}
	err_part := s.errors > 0 ? fmt.tprintf(" · %s%d err%s", C_RED, s.errors, C_DIM) : ""
	return fmt.tprintf("  %s %s%d tools%s  %s(#%d–#%d%s · latest: %s · /expand)%s",
		icon, C_CYAN, s.count, C_RESET, C_DIM, s.first_id, s.last_id, err_part, clamp_plain(s.last_label, 38), C_RESET)
}

streak_flush :: proc(s: ^Tool_Streak) -> string {
	if s.count == 0 do return ""
	line := format_tool_streak(s^)
	s^ = {}
	return line
}

Tui_App :: struct {
	renderer:        Renderer,
	ui_mu:           sync.Mutex,

	sess:            ^Session,
	cfg:             ^Config,
	skills:          []Skill,
	sec_src:         Secret_Source,
	daemon_sock:     string,
	project_path:    string,
	want_projects:   bool,
	iq:              ^Input_Queue,

	tool_log:          [dynamic]Tool_Record,
	expand_all:        bool,
	last_snapshot:     Git_Snapshot,
	last_assistant:    string,

	// Consecutive tool-call streak folding (prevents 100-line tool walls in scrollback)
	tool_streak:       Tool_Streak,

	// Live region state (protected by ui_mu)
	ed_text:            string,
	ed_cursor:          int,
	ed_sel_anchor:      int,
	ed_ac_idx:          int,
	ctrl_c_armed:       bool,
	picker_open:        bool,
	picker_items:       [dynamic]Session_Summary,
	picker_idx:         int,
	settings_open:      bool,
	settings_idx:       int,
	status_text:        string,
	git_summary:     string, // cached; never spawns git inside tui_rerender!
	live_thinking:      strings.Builder,
	live_content:       strings.Builder,
	stream_table_lines: [dynamic]string,
	stream_in_code:     bool,
	stream_committed:   bool,
	spinner_tick:     int,
	busy_started_at:  time.Time,
	last_stream_draw: time.Time,
	stop_threads:     bool,
	git_refreshing:   bool,
}

@(private = "file")
SPINNER_FRAMES := [?]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

@(private = "file")
write_repeat :: proc(b: ^strings.Builder, s: string, count: int) {
	for _ in 0 ..< count {
		strings.write_string(b, s)
	}
}

@(private = "file")
fmt_k :: proc(n: int) -> string {
	if n >= 1000 {
		return fmt.tprintf("%.1fk", f64(n) / 1000.0)
	}
	return fmt.tprintf("%d", n)
}

@(private = "file")
git_refresh_worker :: proc(app: ^Tui_App) {
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store(&app.git_refreshing, false)
	}
	summary := git_status_summary()
	sync.mutex_lock(&app.ui_mu)
	delete(app.git_summary)
	app.git_summary = summary
	sync.mutex_unlock(&app.ui_mu)
	if !sync.atomic_load(&app.stop_threads) {
		tui_rerender(app)
	}
}

// tui_refresh_git refreshes git branch/diff status asynchronously without blocking the UI.
tui_refresh_git :: proc(app: ^Tui_App) {
	if app == nil do return
	if _, ok := sync.atomic_compare_exchange_strong(&app.git_refreshing, false, true); !ok {
		return // already refreshing
	}
	_ = thread.create_and_start_with_poly_data(app, git_refresh_worker, self_cleanup = true)
}

// tui_ticker_proc drives the live spinner + elapsed timer at ~100ms while busy (zero CPU when idle).
@(private = "file")
tui_ticker_proc :: proc(app: ^Tui_App) {
	for !sync.atomic_load(&app.stop_threads) {
		defer free_all(context.temp_allocator)
		time.sleep(100 * time.Millisecond)
		if sync.atomic_load(&app.stop_threads) do return
		_, _, busy := iq_counts(app.iq)
		if !busy do continue

		sync.mutex_lock(&app.ui_mu)
		app.spinner_tick += 1
		sync.mutex_unlock(&app.ui_mu)
		tui_rerender(app)
	}
}

// tui_rerender builds the entire bottom live region and hands it to Renderer as one atomic frame.
tui_rerender :: proc(app: ^Tui_App) {
	if app == nil do return

	w := renderer_term_width()
	inner := w - 2
	if inner < 36 do inner = 36

	lines := make([dynamic]string, 0, 16, context.temp_allocator)
	pending_n, steer_n, busy := iq_counts(app.iq)

	sync.mutex_lock(&app.ui_mu)
	ed_text := strings.clone(app.ed_text, context.temp_allocator)
	ed_cursor := app.ed_cursor
	ed_sel := app.ed_sel_anchor
	ed_ac_idx := app.ed_ac_idx
	ctrl_c_armed := app.ctrl_c_armed
	picker_open := app.picker_open
	picker_idx := app.picker_idx
	settings_open := app.settings_open
	settings_idx := app.settings_idx
	picker_items := make([]Session_Summary, len(app.picker_items), context.temp_allocator)
	for item, pi in app.picker_items do picker_items[pi] = item
	status_text := strings.clone(app.status_text, context.temp_allocator)
	git_s := strings.clone(app.git_summary, context.temp_allocator)
	effort_s := strings.clone(app.sess.effort, context.temp_allocator)
	content_s := strings.clone(strings.to_string(app.live_content), context.temp_allocator)
	spin_idx := app.spinner_tick % len(SPINNER_FRAMES)
	elapsed_secs := 0
	if busy && app.busy_started_at._nsec > 0 {
		elapsed_secs = int(time.duration_seconds(time.since(app.busy_started_at)))
	}
	sync.mutex_unlock(&app.ui_mu)

	// 1. Live activity (calm single-line partial stream + quiet spinner — completed lines already committed)
	if busy {
		if len(content_s) > 0 {
			// Render the current in-progress partial line with live Markdown!
			pb := strings.builder_make(context.temp_allocator)
			tmp_code := app.stream_in_code
			render_markdown_line(&pb, content_s, &tmp_code)
			append(&lines, strings.to_string(pb))
		}
		if len(status_text) > 0 {
			with_time := elapsed_secs > 0 ? fmt.tprintf("%s · %ds", status_text, elapsed_secs) : status_text
			append(&lines, fmt.tprintf("%s%s %s%s", C_DIM, SPINNER_FRAMES[spin_idx], clamp_plain(with_time, w - 4), C_RESET))
		}
	}

	// Breathing room above prompt box
	append(&lines, "")

	// 2. Prompt outline box (subtle gray normally, yellow in `!` shell mode)
	is_shell_mode := strings.has_prefix(ed_text, "!")
	box_color := is_shell_mode ? C_YELLOW : C_BORDER

	top_b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&top_b, "%s╭", box_color)
	write_repeat(&top_b, "─", inner)
	fmt.sbprintf(&top_b, "╮%s", C_RESET)
	append(&lines, strings.to_string(top_b))

	ed_lines := strings.split(ed_text, "\n", context.temp_allocator)
	if len(ed_lines) == 0 do ed_lines = []string{""}

	cur_ed_line := 0
	cur_ed_col := 0
	byte_pos := 0
	for li := 0; li < len(ed_lines); li += 1 {
		llen := len(ed_lines[li])
		if ed_cursor >= byte_pos && ed_cursor <= byte_pos + llen {
			cur_ed_line = li
			cur_ed_col = ed_cursor - byte_pos
			break
		}
		byte_pos += llen + 1
	}

	text_cap := inner - 2
	if text_cap < 10 do text_cap = 10

	cursor_row := len(lines) + cur_ed_line
	cursor_col := 3

	sel_lo := -1
	sel_hi := -1
	if ed_sel >= 0 && ed_sel != ed_cursor {
		sel_lo = min(ed_sel, ed_cursor)
		sel_hi = max(ed_sel, ed_cursor)
	}

	line_start_off := 0
	for el, li in ed_lines {
		// Compute rune-accurate display column for cursor on this line
		view_start := 0
		if li == cur_ed_line && visible_len(el[:cur_ed_col]) > text_cap {
			// Trim from left until cursor fits within text_cap
			for view_start < cur_ed_col && visible_len(el[view_start:cur_ed_col]) > text_cap {
				view_start = next_rune_end(transmute([]byte)el, view_start)
			}
		}
		view_end := view_start
		for view_end < len(el) && visible_len(el[view_start:view_end]) < text_cap {
			next_e := next_rune_end(transmute([]byte)el, view_end)
			if visible_len(el[view_start:next_e]) > text_cap do break
			view_end = next_e
		}
		visible_slice := el[view_start:view_end]
		if li == cur_ed_line {
			cursor_col = 3 + visible_len(el[view_start:min(cur_ed_col, len(el))])
		}

		rb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&rb, "%s│%s ", box_color, C_RESET)

		l_lo := sel_lo - (line_start_off + view_start)
		l_hi := sel_hi - (line_start_off + view_start)
		if sel_lo >= 0 && l_hi > 0 && l_lo < len(visible_slice) {
			cl_lo := clamp(l_lo, 0, len(visible_slice))
			cl_hi := clamp(l_hi, 0, len(visible_slice))
			fmt.sbprintf(&rb, "%s\x1b[7m%s\x1b[27m%s",
				visible_slice[:cl_lo], visible_slice[cl_lo:cl_hi], visible_slice[cl_hi:])
		} else {
			strings.write_string(&rb, visible_slice)
		}

		pad := text_cap - visible_len(visible_slice)
		if pad > 0 do write_repeat(&rb, " ", pad)
		fmt.sbprintf(&rb, " %s│%s", box_color, C_RESET)
		append(&lines, strings.to_string(rb))

		line_start_off += len(el) + 1
	}

	bot_b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&bot_b, "%s╰", box_color)
	write_repeat(&bot_b, "─", inner)
	fmt.sbprintf(&bot_b, "╯%s", C_RESET)
	append(&lines, strings.to_string(bot_b))

	// 3. Visual session picker OR slash-command autocomplete popup
	max_cols := w - 3
	if max_cols < 36 do max_cols = 36

	if settings_open {
		render_settings_menu_lines(app.cfg^, app.sess, settings_idx, max_cols, &lines)
	} else if picker_open {
		filtered := filter_picker_sessions(picker_items, ed_text, context.temp_allocator)
		if len(filtered) == 0 {
			append(&lines, fmt.tprintf("  %sNo matching sessions (Esc to cancel)%s", C_DIM, C_RESET))
		} else {
			sel := clamp(picker_idx, 0, len(filtered) - 1)
			max_vis := 8
			win_start := sel >= max_vis ? sel - max_vis + 1 : 0
			win_end := min(len(filtered), win_start + max_vis)

			for i := win_start; i < win_end; i += 1 {
				s := filtered[i]
				cur_mark := s.id == app.sess.id ? "* " : "  "
				row_plain: string
				if len(s.title) > 0 {
					row_plain = fmt.tprintf("%s%-18s (%d msgs · %s tok)  %s", cur_mark, s.id, s.msg_count, fmt_k(s.total_tokens), s.title)
				} else {
					row_plain = fmt.tprintf("%s%-18s (%d msgs · %s tok)", cur_mark, s.id, s.msg_count, fmt_k(s.total_tokens))
				}
				clamped := clamp_plain(row_plain, max_cols - 4)
				if i == sel {
					append(&lines, fmt.tprintf("  %s%s▸ %s%s", C_BOLD, C_CYAN, clamped, C_RESET))
				} else {
					append(&lines, fmt.tprintf("    %s%s%s", C_DIM, clamped, C_RESET))
				}
			}
			append(&lines, fmt.tprintf("  %s  (%d/%d · ↑/↓ select · type to filter · Enter resume · Esc cancel)%s",
				C_DIM, sel + 1, len(filtered), C_RESET))
		}
	} else if ac_matches := match_slash_commands(ed_text, context.temp_allocator, app.skills); len(ac_matches) > 0 {
		sel := clamp(ed_ac_idx, 0, len(ac_matches) - 1)
		max_vis := 6
		win_start := 0
		if sel >= max_vis {
			win_start = sel - max_vis + 1
		}
		win_end := min(len(ac_matches), win_start + max_vis)

		for i := win_start; i < win_end; i += 1 {
			m := ac_matches[i]
			sig := len(m.args) > 0 ? fmt.tprintf("%s %s", m.name, m.args) : m.name
			row_plain := clamp_plain(fmt.tprintf("%-22s  %s", sig, m.desc), max_cols - 2)
			if i == sel {
				append(&lines, fmt.tprintf("  %s%s▸ %s%s", C_BOLD, C_CYAN, row_plain, C_RESET))
			} else {
				append(&lines, fmt.tprintf("    %s%s%s", C_DIM, row_plain, C_RESET))
			}
		}
		if len(ac_matches) > max_vis {
			append(&lines, fmt.tprintf("  %s  (%d/%d · ↑/↓ select · Tab complete)%s", C_DIM, sel + 1, len(ac_matches), C_RESET))
		}
	}

	// 4. Single calm status line strictly BELOW the prompt box / autocomplete

	pct := context_pct(app.sess, app.cfg^)
	status_b := strings.builder_make(context.temp_allocator)
	status_color := C_DIM

	if ctrl_c_armed {
		status_color = C_YELLOW
		strings.write_string(&status_b, "Press Ctrl+C again to exit")
	} else if is_shell_mode {
		status_color = C_YELLOW
		strings.write_string(&status_b, "shell mode · runs directly in bash")
	} else {
		fmt.sbprintf(&status_b, "%s (%s) · ctx %d%%", app.sess.model, effort_s, pct)
		if cost := session_cost_usd(app.sess^); cost > 0 {
			fmt.sbprintf(&status_b, " · %s", format_usd(cost))
		}
		if len(git_s) > 0 {
			fmt.sbprintf(&status_b, " · %s", git_s)
		}
		if len(app.daemon_sock) > 0 {
			strings.write_string(&status_b, " · daemon · Ctrl+P projects")
		}
		if pending_n > 0 {
			fmt.sbprintf(&status_b, " · queued %d", pending_n)
		}
		if steer_n > 0 {
			fmt.sbprintf(&status_b, " · steer %d", steer_n)
		}
		if pct >= 80 {
			status_color = C_RED
		} else if pct >= 55 {
			status_color = C_YELLOW
		}
	}
	append(&lines, fmt.tprintf("  %s%s%s", status_color, clamp_plain(strings.to_string(status_b), max_cols), C_RESET))

	renderer_render(&app.renderer, lines[:], cursor_row, cursor_col)
}

tui_toggle_thinking :: proc(app: ^Tui_App) {
	if app == nil do return
	sync.mutex_lock(&app.ui_mu)
	app.cfg.show_thinking = !app.cfg.show_thinking
	val := app.cfg.show_thinking
	sync.mutex_unlock(&app.ui_mu)
	_ = save_config(app.cfg^, melz_path("config.json", context.temp_allocator))
	renderer_commit(&app.renderer, fmt.tprintf("Show thinking: %s%s%s %s(Ctrl+O)%s",
		C_CYAN, val ? "on" : "off", C_RESET, C_DIM, C_RESET))
	tui_rerender(app)
}

tui_cycle_effort :: proc(app: ^Tui_App) -> string {
	if app == nil do return ""
	sync.mutex_lock(&app.ui_mu)
	next := cycle_effort(app.sess.effort)
	app.sess.effort = strings.clone(next)
	app.cfg.effort = strings.clone(next)
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
	return next
}

app_set_status :: proc(app: ^Tui_App, msg: string) {
	if app == nil do return
	sync.mutex_lock(&app.ui_mu)
	delete(app.status_text)
	app.status_text = strings.clone(msg)
	app.spinner_tick += 1
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
}

app_clear_stream :: proc(app: ^Tui_App) {
	if app == nil do return
	sync.mutex_lock(&app.ui_mu)
	strings.builder_reset(&app.live_thinking)
	strings.builder_reset(&app.live_content)
	for tl in app.stream_table_lines do delete(tl)
	clear(&app.stream_table_lines)
	app.stream_in_code = false
	app.stream_committed = false
	delete(app.status_text)
	app.status_text = ""
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
}

// --- Turn_Hooks callbacks for TUI mode ---

tui_log_cb :: proc(msg: string, ud: rawptr) {
	app := cast(^Tui_App)ud
	if app != nil do renderer_commit(&app.renderer, msg)
}

@(private = "file")
tui_status_cb :: proc(msg: string, ud: rawptr) {
	app_set_status(cast(^Tui_App)ud, msg)
}

@(private = "file")
tui_clear_stream_cb :: proc(ud: rawptr) {
	app_clear_stream(cast(^Tui_App)ud)
}

@(private = "file")
flush_stream_table_unlocked :: proc(app: ^Tui_App, out: ^[dynamic]string) {
	if len(app.stream_table_lines) == 0 do return
	tb := strings.builder_make(context.temp_allocator)
	render_table_block(&tb, app.stream_table_lines[:])
	append(out, strings.trim_right(strings.to_string(tb), "\n"))
	for tl in app.stream_table_lines do delete(tl)
	clear(&app.stream_table_lines)
}

@(private = "file")
tui_delta_cb :: proc(kind: Stream_Delta_Kind, text: string, ud: rawptr) {
	app := cast(^Tui_App)ud
	if app == nil do return

	now := time.now()
	should_draw := false
	completed_lines := make([dynamic]string, 0, 4, context.temp_allocator)

	sync.mutex_lock(&app.ui_mu)
	switch kind {
	case .Reasoning:
		strings.write_string(&app.live_thinking, text)
		if app.status_text != "thinking…" {
			delete(app.status_text)
			app.status_text = strings.clone("thinking…")
		}
	case .Content:
		if app.tool_streak.count > 0 {
			sync.mutex_unlock(&app.ui_mu)
			tui_flush_tool_streak(app)
			sync.mutex_lock(&app.ui_mu)
		}
		if app.status_text != "writing…" {
			delete(app.status_text)
			app.status_text = strings.clone("writing…")
		}
		// Progressive live Markdown: buffer table blocks so columns align cleanly,
		// commit all other lines immediately on '\n'.
		for i := 0; i < len(text); i += 1 {
			ch := text[i]
			if ch == '\n' {
				raw_line := strings.to_string(app.live_content)
				if !app.stream_in_code && is_table_line(raw_line) {
					append(&app.stream_table_lines, strings.clone(raw_line))
				} else {
					flush_stream_table_unlocked(app, &completed_lines)
					rb := strings.builder_make(context.temp_allocator)
					render_markdown_line(&rb, raw_line, &app.stream_in_code)
					append(&completed_lines, strings.to_string(rb))
				}
				strings.builder_reset(&app.live_content)
				app.stream_committed = true
			} else if ch != '\r' {
				strings.write_byte(&app.live_content, ch)
			}
		}
	}
	if len(completed_lines) > 0 || time.duration_milliseconds(time.diff(app.last_stream_draw, now)) >= 33 {
		app.last_stream_draw = now
		app.spinner_tick += 1
		should_draw = true
	}
	sync.mutex_unlock(&app.ui_mu)

	for cl in completed_lines {
		renderer_commit(&app.renderer, cl)
	}
	if should_draw {
		tui_rerender(app)
	}
}

@(private = "file")
append_tool_record :: proc(app: ^Tui_App, tc: Tool_Call, out: string) -> Tool_Record {
	label := extract_tool_label(tc)
	trimmed := strings.trim_space(out)
	line_count := len(trimmed) == 0 ? 0 : len(strings.split_lines(trimmed, context.temp_allocator))
	rec := Tool_Record{
		id      = len(app.tool_log) + 1,
		name    = strings.clone(tc.name),
		label   = strings.clone(label),
		output  = strings.clone(out),
		lines   = line_count,
		bytes   = len(out),
		exit_ok = !strings.has_prefix(out, "exit_code:") || strings.has_prefix(out, "exit_code: 0"),
	}
	append(&app.tool_log, rec)
	return rec
}

@(private = "file")
tui_flush_tool_streak :: proc(app: ^Tui_App) {
	if app == nil do return
	if line := streak_flush(&app.tool_streak); len(line) > 0 {
		renderer_commit(&app.renderer, line)
	}
}

@(private = "file")
tui_assistant_cb :: proc(msg: Message, ud: rawptr) {
	app := cast(^Tui_App)ud
	if app == nil do return

	if len(msg.content) > 0 || (app.cfg.show_thinking && len(msg.reasoning_content) > 0) {
		tui_flush_tool_streak(app)
	}

	if app.cfg.show_thinking && len(msg.reasoning_content) > 0 {
		tb := strings.builder_make(context.temp_allocator)
		for line in strings.split_lines(strings.trim_space(msg.reasoning_content), context.temp_allocator) {
			fmt.sbprintf(&tb, "%s  │ %s%s\n", C_DIM, line, C_RESET)
		}
		renderer_commit(&app.renderer, strings.trim_right(strings.to_string(tb), "\n"))
	}

	if len(msg.content) > 0 {
		app.last_assistant = msg.content
	}

	// Flush any buffered table + trailing partial line from progressive streaming
	pending_out := make([dynamic]string, 0, 4, context.temp_allocator)
	sync.mutex_lock(&app.ui_mu)
	tail := strings.clone(strings.to_string(app.live_content), context.temp_allocator)
	was_streamed := app.stream_committed
	in_code := app.stream_in_code
	strings.builder_reset(&app.live_content)
	if len(tail) > 0 && !in_code && is_table_line(tail) {
		append(&app.stream_table_lines, strings.clone(tail))
		tail = ""
	}
	flush_stream_table_unlocked(app, &pending_out)
	app.stream_in_code = false
	app.stream_committed = false
	sync.mutex_unlock(&app.ui_mu)

	for po in pending_out {
		renderer_commit(&app.renderer, po)
	}
	if len(tail) > 0 {
		rb := strings.builder_make(context.temp_allocator)
		render_markdown_line(&rb, tail, &in_code)
		renderer_commit(&app.renderer, strings.to_string(rb))
	} else if !was_streamed && len(pending_out) == 0 && len(msg.content) > 0 {
		rendered := render_markdown(msg.content, context.temp_allocator)
		renderer_commit(&app.renderer, strings.trim_right(rendered, "\n"))
	}
	if in_code {
		renderer_commit(&app.renderer, fmt.tprintf("%s╰───────%s", C_DIM, C_RESET))
	}
}

@(private = "file")
tui_tool_start_cb :: proc(tc: Tool_Call, ud: rawptr) {
	app := cast(^Tui_App)ud
	if app == nil do return
	if app.tool_streak.count > 0 {
		app_set_status(app, fmt.tprintf("%d tools · %s: %s", app.tool_streak.count + 1, tc.name, extract_tool_label(tc)))
	} else {
		app_set_status(app, fmt.tprintf("%s: %s", tc.name, extract_tool_label(tc)))
	}
}

@(private = "file")
tui_tool_end_cb :: proc(tc: Tool_Call, out: string, ud: rawptr) {
	app := cast(^Tui_App)ud
	if app == nil do return

	rec := append_tool_record(app, tc, out)
	if app.expand_all {
		single := Tool_Streak{}
		streak_push(&single, rec)
		renderer_commit(&app.renderer, format_tool_streak(single))
		renderer_commit(&app.renderer, format_expanded_tool(rec))
		return
	}

	streak_push(&app.tool_streak, rec)
	app_set_status(app, fmt.tprintf("%d tool(s) · latest: %s", app.tool_streak.count, rec.label))
}

@(private = "file")
tui_drain_steer_cb :: proc(ud: rawptr) -> []string {
	app := cast(^Tui_App)ud
	if app == nil do return nil
	return iq_drain_steer(app.iq, context.temp_allocator)
}

tui_run_turn :: proc(app: ^Tui_App, api_key: string, user_input: string, images: []Image_Attachment = nil) {
	app.last_snapshot = git_capture_snapshot(len(app.sess.messages))
	sync.mutex_lock(&app.ui_mu)
	app.busy_started_at = time.now()
	sync.mutex_unlock(&app.ui_mu)
	iq_set_busy(app.iq, true)
	defer {
		tui_flush_tool_streak(app)
		iq_set_busy(app.iq, false)
		tui_refresh_git(app)
		tui_rerender(app)
	}

	hooks := Turn_Hooks{
		userdata         = app,
		on_delta         = tui_delta_cb,
		on_status        = tui_status_cb,
		on_clear_stream  = tui_clear_stream_cb,
		on_log           = tui_log_cb,
		on_assistant_msg = tui_assistant_cb,
		on_tool_start    = tui_tool_start_cb,
		on_tool_end      = tui_tool_end_cb,
		drain_steer      = tui_drain_steer_cb,
	}
	handled := false
	if len(app.daemon_sock) > 0 {
		_, handled = daemon_run_turn(app.daemon_sock, app.sess, app.cfg^, user_input, true, hooks, app.project_path, images)
	}
	if !handled {
		_ = run_agent_turn(app.sess, api_key, app.cfg^, user_input, true, hooks, images)
	}
}

tui_attach_turn :: proc(app: ^Tui_App) {
	if len(app.daemon_sock) == 0 do return
	sync.mutex_lock(&app.ui_mu)
	app.busy_started_at = time.now()
	sync.mutex_unlock(&app.ui_mu)
	iq_set_busy(app.iq, true)
	defer {
		tui_flush_tool_streak(app)
		iq_set_busy(app.iq, false)
		tui_refresh_git(app)
		tui_rerender(app)
	}

	_ = daemon_attach(app.daemon_sock, app.sess, Turn_Hooks{
		userdata         = app,
		on_delta         = tui_delta_cb,
		on_status        = tui_status_cb,
		on_clear_stream  = tui_clear_stream_cb,
		on_log           = tui_log_cb,
		on_assistant_msg = tui_assistant_cb,
		on_tool_start    = tui_tool_start_cb,
		on_tool_end      = tui_tool_end_cb,
		drain_steer      = tui_drain_steer_cb,
	})
}

extract_tool_label :: proc(tc: Tool_Call) -> string {
	if tc.name == "codemode" {
		if parsed, err := json.parse(transmute([]byte)tc.arguments, .JSON, false, context.temp_allocator); err == .None {
			if obj, ok := parsed.(json.Object); ok {
				if c, ok_c := json_str(obj, "code"); ok_c {
					lines := strings.split_lines(strings.trim_space(c), context.temp_allocator)
					first := len(lines) > 0 ? strings.trim_space(lines[0]) : ""
					if len(first) > 48 do first = fmt.tprintf("%s…", first[:48])
					return fmt.tprintf("%s (%dL)", first, len(lines))
				}
			}
		}
		return "script"
	}

	if parsed, err := json.parse(transmute([]byte)tc.arguments, .JSON, false, context.temp_allocator); err == .None {
		if obj, ok := parsed.(json.Object); ok {
			if c, ok_c := json_str(obj, "command"); ok_c {
				one := strings.trim_space(c)
				if nl := strings.index_byte(one, '\n'); nl >= 0 do one = fmt.tprintf("%s…", one[:nl])
				if len(one) > 56 do one = fmt.tprintf("%s…", one[:56])
				return one
			}
		}
	}
	return tc.arguments
}

format_expanded_tool :: proc(rec: Tool_Record, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s╭─ #%d %s: %s ─%s\n", C_DIM, rec.id, rec.name, rec.label, C_RESET)
	for line in strings.split_lines(strings.trim_space(rec.output), context.temp_allocator) {
		fmt.sbprintf(&b, "%s│%s %s\n", C_DIM, C_RESET, line)
	}
	fmt.sbprintf(&b, "%s╰────────────────────%s", C_DIM, C_RESET)
	return strings.to_string(b)
}

filter_picker_sessions :: proc(items: []Session_Summary, query: string, allocator := context.temp_allocator) -> []Session_Summary {
	q := strings.to_lower(strings.trim_space(query), context.temp_allocator)
	if len(q) == 0 do return items
	out := make([dynamic]Session_Summary, 0, len(items), allocator)
	for s in items {
		id_l := strings.to_lower(s.id, context.temp_allocator)
		title_l := strings.to_lower(s.title, context.temp_allocator)
		if strings.contains(id_l, q) || strings.contains(title_l, q) {
			append(&out, s)
		}
	}
	return out[:]
}

tui_open_resume_picker :: proc(app: ^Tui_App) {
	sums := list_session_summaries(app.cfg^)
	if len(sums) == 0 {
		renderer_commit(&app.renderer, "No saved sessions to resume.")
		return
	}
	sync.mutex_lock(&app.ui_mu)
	for old in app.picker_items {
		delete(old.id)
		delete(old.title)
	}
	clear(&app.picker_items)
	for s in sums do append(&app.picker_items, s)
	app.picker_idx = 0
	app.picker_open = true
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
}

tui_close_resume_picker :: proc(app: ^Tui_App) {
	sync.mutex_lock(&app.ui_mu)
	app.picker_open = false
	app.picker_idx = 0
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
}

// tui_replay_session clears the screen and renders the entire loaded session history into scrollback,
// rebuilding tool_log so /expand works on resumed sessions too.
tui_replay_session :: proc(app: ^Tui_App) {
	if app == nil do return
	clear(&app.tool_log)
	app.last_assistant = ""

	renderer_clear_screen(&app.renderer)

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s─── Resumed session %s (%d messages · %s tok) ───%s\n",
		C_DIM, app.sess.id, len(app.sess.messages), fmt_k(app.sess.usage.total_tokens), C_RESET)

	// Map tool_call_id -> tool output for pairing assistant tool calls with their outputs
	tool_outputs := make(map[string]string, 16, context.temp_allocator)
	for m in app.sess.messages {
		if m.role == "tool" && len(m.tool_call_id) > 0 {
			tool_outputs[m.tool_call_id] = m.content
		}
	}

	replay_streak := Tool_Streak{}

	for m in app.sess.messages {
		switch m.role {
		case "system":
			continue
		case "user":
			if s := streak_flush(&replay_streak); len(s) > 0 do fmt.sbprintf(&b, "%s\n", s)
			if strings.has_prefix(m.content, "[Context Handoff") {
				fmt.sbprintf(&b, "\n%s%s%s\n", C_DIM, strings.trim_right(render_markdown(m.content, context.temp_allocator), "\n"), C_RESET)
			} else {
				fmt.sbprintf(&b, "\n%s%s>%s %s\n", C_BOLD, C_GREEN, C_RESET, m.content)
				for img in m.images {
					fmt.sbprintf(&b, "%s  [Image: %s]%s\n", C_DIM, img.label, C_RESET)
				}
			}
		case "assistant":
			if len(m.content) > 0 || (app.cfg.show_thinking && len(m.reasoning_content) > 0) {
				if s := streak_flush(&replay_streak); len(s) > 0 do fmt.sbprintf(&b, "%s\n", s)
			}
			if app.cfg.show_thinking && len(m.reasoning_content) > 0 {
				for tl in strings.split_lines(strings.trim_space(m.reasoning_content), context.temp_allocator) {
					fmt.sbprintf(&b, "%s  │ %s%s\n", C_DIM, tl, C_RESET)
				}
			}
			if len(m.content) > 0 {
				app.last_assistant = m.content
				rendered := render_markdown(m.content, context.temp_allocator)
				fmt.sbprintf(&b, "\n%s\n", strings.trim_right(rendered, "\n"))
			}
			for tc in m.tool_calls {
				rec := append_tool_record(app, tc, tool_outputs[tc.id])
				streak_push(&replay_streak, rec)
			}
		case "tool":
			continue
		}
	}
	if s := streak_flush(&replay_streak); len(s) > 0 do fmt.sbprintf(&b, "%s\n", s)

	renderer_commit(&app.renderer, strings.trim_right(strings.to_string(b), "\n"))
	tui_rerender(app)
}

run_tui :: proc(
	sess: ^Session,
	api_key: string,
	cfg: ^Config,
	skills: []Skill,
	sec_src: Secret_Source,
	resumed: bool = false,
	daemon_sock: string = "",
	project_path: string = "",
) -> (want_projects: bool) {
	raw_st := term_enable_raw()
	defer term_disable_raw(&raw_st)

	iq := new(Input_Queue)
	iq.pending = make([dynamic]Queued_Prompt, 0, 8)
	iq.steer   = make([dynamic]string, 0, 4)

	app := new(Tui_App)
	renderer_init(&app.renderer, cfg.clear_on_start)
	app.sess          = sess
	app.cfg           = cfg
	app.skills        = skills
	app.sec_src       = sec_src
	app.daemon_sock   = daemon_sock
	app.project_path  = project_path
	app.iq            = iq
	app.tool_log      = make([dynamic]Tool_Record, 0, 32)
	app.ed_sel_anchor = -1
	app.live_thinking      = strings.builder_make()
	app.live_content       = strings.builder_make()
	app.stream_table_lines = make([dynamic]string, 0, 8)
	app.picker_items       = make([dynamic]Session_Summary, 0, 16)

	tui_refresh_git(app)
	tui_rerender(app)
	if resumed {
		tui_replay_session(app)
	}

	// The TTY reader is joined on exit (it polls stop_threads) so no stale reader survives into the
	// project launcher; the piped reader just runs to EOF and cleans itself up.
	stdin_t: ^thread.Thread
	ticker := thread.create_and_start_with_poly_data(app, tui_ticker_proc)
	defer {
		sync.atomic_store(&app.stop_threads, true)
		thread.join(ticker)
		thread.destroy(ticker)
		if stdin_t != nil {
			thread.join(stdin_t)
			thread.destroy(stdin_t)
		}
	}

	if app.renderer.is_tty {
		stdin_t = thread.create_and_start_with_poly_data(app, raw_stdin_reader_proc)
	} else {
		_ = thread.create_and_start_with_poly_data(app, piped_stdin_reader_proc, self_cleanup = true)
	}

	// If re-entering a session that is actively running in the background daemon, attach to its live stream!
	if len(app.daemon_sock) > 0 {
		if active, ok_a := daemon_list_active(app.daemon_sock, context.temp_allocator); ok_a {
			for a in active {
				if a.id == app.sess.id && a.busy {
					renderer_commit(&app.renderer, fmt.tprintf("%s[attached]%s Live background turn in progress (Ctrl+P to detach)…", C_CYAN, C_RESET))
					tui_attach_turn(app)
					if app.want_projects {
						set_turn_detached(false)
						return true
					}
					break
				}
			}
		}
	}

	for {
		free_all(context.temp_allocator)

		prompt, from_queue, ok := iq_pop_next(iq)
		if !ok {
			save_session(sess, cfg^)
			if app.want_projects do return true
			renderer_finish(&app.renderer, fmt.tprintf("%sSaved session %s. Bye!%s", C_DIM, sess.id, C_RESET))
			return false
		}
		defer {
			delete(prompt.display)
			delete(prompt.text)
			if len(prompt.images) > 0 do delete_image_attachments(prompt.images)
		}

		if from_queue {
			renderer_commit(&app.renderer, fmt.tprintf("\n%s[dequeued]%s %s>%s %s", C_YELLOW, C_RESET, C_GREEN, C_RESET, prompt.display))
		} else {
			renderer_commit(&app.renderer, fmt.tprintf("\n%s%s>%s %s", C_BOLD, C_GREEN, C_RESET, prompt.display))
		}

		if strings.has_prefix(prompt.display, "!") {
			shell_cmd := strings.trim_space(prompt.display[1:])
			if len(shell_cmd) > 0 do run_user_shell_cmd(app, shell_cmd)
			tui_rerender(app)
			continue
		}

		if strings.has_prefix(prompt.display, "/") {
			// Human-invoked skill (`/skill-name [request]`): built-ins win, otherwise embed SKILL.md and run a turn.
			if expanded, skill_name, is_skill := expand_skill_invocation(app.skills, prompt.text, context.temp_allocator); is_skill {
				renderer_commit(&app.renderer, fmt.tprintf("%s[skill]%s %s", C_CYAN, C_RESET, skill_name))
				tui_run_turn(app, api_key, expanded, prompt.images)
				if app.want_projects {
					set_turn_detached(false)
					return true
				}
				continue
			}
			if handle_slash_command(prompt.display, app, api_key) do return app.want_projects
			tui_rerender(app)
			continue
		}

		tui_run_turn(app, api_key, prompt.text, prompt.images)
		if app.want_projects {
			set_turn_detached(false)
			return true
		}
	}
}
