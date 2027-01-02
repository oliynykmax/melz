package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
history_file_path :: proc() -> string {
	return melz_path("history", context.temp_allocator)
}

Input_Queue :: struct {
	mu:      sync.Mutex,
	cond:    sync.Cond,
	pending: [dynamic]Queued_Prompt,
	steer:   [dynamic]string,
	busy:    bool,
	eof:     bool,
}

iq_set_busy :: proc(iq: ^Input_Queue, busy: bool) {
	if iq == nil do return
	sync.mutex_lock(&iq.mu)
	iq.busy = busy
	sync.mutex_unlock(&iq.mu)
}

iq_counts :: proc(iq: ^Input_Queue) -> (pending: int, steer: int, busy: bool) {
	if iq == nil do return 0, 0, false
	sync.mutex_lock(&iq.mu)
	defer sync.mutex_unlock(&iq.mu)
	return len(iq.pending), len(iq.steer), iq.busy
}

iq_pop_next :: proc(iq: ^Input_Queue) -> (prompt: Queued_Prompt, from_queue: bool, ok: bool) {
	sync.mutex_lock(&iq.mu)
	defer sync.mutex_unlock(&iq.mu)

	if len(iq.pending) > 0 {
		msg := iq.pending[0]
		ordered_remove(&iq.pending, 0)
		return msg, true, true
	}

	for len(iq.pending) == 0 && !iq.eof {
		sync.cond_wait(&iq.cond, &iq.mu)
	}
	if len(iq.pending) == 0 {
		return {}, false, false
	}
	msg := iq.pending[0]
	ordered_remove(&iq.pending, 0)
	return msg, false, true
}

iq_drain_steer :: proc(iq: ^Input_Queue, allocator := context.allocator) -> []string {
	if iq == nil do return nil
	sync.mutex_lock(&iq.mu)
	defer sync.mutex_unlock(&iq.mu)
	if len(iq.steer) == 0 do return nil

	out := make([]string, len(iq.steer), allocator)
	for s, i in iq.steer {
		out[i] = s
	}
	clear(&iq.steer)
	return out
}

Term_Raw_State :: struct {
	active: bool,
	orig:   posix.termios,
}

@(private = "file")
g_saved_termios: posix.termios
@(private = "file")
g_saved_termios_active: bool

@(private = "file")
on_term_signal :: proc "c" (sig: posix.Signal) {
	if g_saved_termios_active {
		_ = posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &g_saved_termios)
		g_saved_termios_active = false
	}
	posix._exit(128 + i32(sig))
}

term_enable_raw :: proc() -> Term_Raw_State {
	if !os.is_tty(os.stdin) {
		return {}
	}
	orig: posix.termios
	if posix.tcgetattr(posix.STDIN_FILENO, &orig) != .OK {
		return {}
	}
	raw := orig
	raw.c_iflag -= {.ICRNL, .IXON, .BRKINT, .INPCK, .ISTRIP}
	raw.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0

	if posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &raw) != .OK {
		return {}
	}
	g_saved_termios = orig
	g_saved_termios_active = true
	_ = posix.signal(.SIGTERM, on_term_signal)
	_ = posix.signal(.SIGHUP, on_term_signal)

	// Enable bracketed paste (keep mouse capture OFF so native terminal drag-select works!)
	_, _ = os.write(os.stdout, transmute([]byte)string("\x1b[?2004h"))
	return Term_Raw_State{active = true, orig = orig}
}

term_disable_raw :: proc(st: ^Term_Raw_State) {
	if !st.active do return
	_, _ = os.write(os.stdout, transmute([]byte)string("\x1b[?2004l"))
	_ = posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &st.orig)
	g_saved_termios_active = false
	st.active = false
}

load_history :: proc(allocator := context.allocator) -> [dynamic]string {
	hist := make([dynamic]string, 0, 64, allocator)
	data, err := os.read_entire_file(history_file_path(), context.temp_allocator)
	if err != nil do return hist
	for line in strings.split_lines(string(data), context.temp_allocator) {
		t := strings.trim_space(line)
		if len(t) > 0 {
			unesc, _ := strings.replace_all(t, "\\n", "\n", allocator)
			append(&hist, unesc)
		}
	}
	return hist
}

append_history :: proc(hist: ^[dynamic]string, line: string) {
	if len(line) == 0 do return
	if len(hist^) > 0 && hist^[len(hist^) - 1] == line do return
	append(hist, strings.clone(line))
	os.make_directory_all(melz_home_dir(context.temp_allocator))
	escaped, _ := strings.replace_all(line, "\n", "\\n", context.temp_allocator)
	if f, err := os.open(history_file_path(), {.Write, .Create, .Append}, os.Permissions_Read_All + {.Write_User}); err == nil {
		defer os.close(f)
		_, _ = os.write(f, transmute([]byte)escaped)
		_, _ = os.write(f, []byte{'\n'})
	}
}

@(private = "file")
Editor :: struct {
	buf:          [dynamic]byte,
	cursor:       int, // always aligned on a UTF-8 rune boundary
	sel_anchor:   int, // -1 when no selection
	in_paste:     bool,
	paste_buf:    [dynamic]byte,
	pastes:       [dynamic]Paste_Blob,
	paste_seq:    int,
	images:       [dynamic]Image_Attachment,
	image_tokens: [dynamic]string,
	image_seq:    int,
	hist:         [dynamic]string,
	hist_idx:     int,
	ac_idx:       int, // selected index in slash autocomplete popup
	ctrl_c_armed: bool,
	last_ctrl_c:  time.Time,
}

prev_rune_start :: proc(buf: []byte, pos: int) -> int {
	if pos <= 0 do return 0
	p := pos - 1
	// Walk back over UTF-8 continuation bytes (10xxxxxx)
	for p > 0 && (buf[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

next_rune_end :: proc(buf: []byte, pos: int) -> int {
	if pos >= len(buf) do return len(buf)
	_, sz := utf8.decode_rune_in_bytes(buf[pos:])
	if sz <= 0 do sz = 1
	return min(len(buf), pos + sz)
}

@(private = "file")
editor_clear_sel :: proc(ed: ^Editor) {
	ed.sel_anchor = -1
}

@(private = "file")
editor_copy_selection :: proc(ed: ^Editor) {
	if ed.sel_anchor < 0 || ed.sel_anchor == ed.cursor do return
	lo := min(ed.sel_anchor, ed.cursor)
	hi := max(ed.sel_anchor, ed.cursor)
	if lo >= 0 && hi <= len(ed.buf) && hi > lo {
		copy_to_clipboard(string(ed.buf[lo:hi]))
	}
}

@(private = "file")
editor_insert_byte :: proc(ed: ^Editor, b: byte) {
	editor_clear_sel(ed)
	if ed.cursor >= len(ed.buf) {
		append(&ed.buf, b)
		ed.cursor = len(ed.buf)
	} else {
		inject_at(&ed.buf, ed.cursor, b)
		ed.cursor += 1
	}
}

@(private = "file")
editor_insert_string :: proc(ed: ^Editor, s: string) {
	editor_clear_sel(ed)
	for i := 0; i < len(s); i += 1 {
		editor_insert_byte(ed, s[i])
	}
}

@(private = "file")
editor_clear_attachments :: proc(ed: ^Editor) {
	for p in ed.pastes {
		delete(p.token)
		delete(p.raw)
	}
	clear(&ed.pastes)
	ed.paste_seq = 0

	for img in ed.images {
		delete(img.path)
		delete(img.mime_type)
		delete(img.label)
	}
	clear(&ed.images)

	for tok in ed.image_tokens {
		delete(tok)
	}
	clear(&ed.image_tokens)
	ed.image_seq = 0
}

@(private = "file")
editor_attach_image :: proc(ed: ^Editor, att: Image_Attachment) {
	ed.image_seq += 1
	token := fmt.aprintf("[Image #%d · %s]", ed.image_seq, att.label)
	append(&ed.images, att)
	append(&ed.image_tokens, token)
	if ed.cursor > 0 && ed.buf[ed.cursor - 1] != ' ' && ed.buf[ed.cursor - 1] != '\n' {
		editor_insert_byte(ed, ' ')
	}
	editor_insert_string(ed, token)
	editor_insert_byte(ed, ' ')
}

@(private = "file")
editor_finish_paste :: proc(ed: ^Editor, app: ^Tui_App) {
	// Terminals send pasted newlines as \r (sometimes \r\n); normalize to \n.
	crlf_fixed, _ := strings.replace_all(string(ed.paste_buf[:]), "\r\n", "\n", context.temp_allocator)
	raw, _ := strings.replace_all(crlf_fixed, "\r", "\n", context.temp_allocator)
	clear(&ed.paste_buf)
	if len(raw) == 0 do return

	// If the pasted payload is a single local image file path (e.g. drag-and-drop), attach it directly.
	cleaned := clean_pasted_path(raw, context.temp_allocator)
	if len(cleaned) > 0 {
		if _, ok_m := image_mime_for_path(cleaned); ok_m && os.exists(cleaned) {
			att, err := load_image_attachment(cleaned, context.allocator)
			if len(err) == 0 {
				editor_attach_image(ed, att)
				return
			}
			renderer_commit(&app.renderer, fmt.tprintf("%s[image]%s %s", C_YELLOW, C_RESET, err))
			delete(err)
			return
		}
	}

	if collapse, tok := should_collapse_paste(raw, ed.paste_seq + 1, context.temp_allocator); collapse {
		ed.paste_seq += 1
		append(&ed.pastes, Paste_Blob{
			token = strings.clone(tok),
			raw   = strings.clone(raw),
		})
		editor_insert_string(ed, tok)
		return
	}

	editor_insert_string(ed, raw)
}

@(private = "file")
editor_try_atomic_backspace :: proc(ed: ^Editor) -> bool {
	if ed.cursor <= 0 do return false
	prefix := string(ed.buf[:ed.cursor])
	for p in ed.pastes {
		if len(p.token) > 0 && strings.has_suffix(prefix, p.token) {
			editor_delete_range(ed, ed.cursor - len(p.token), ed.cursor)
			return true
		}
	}
	for tok in ed.image_tokens {
		if len(tok) > 0 && strings.has_suffix(prefix, tok) {
			editor_delete_range(ed, ed.cursor - len(tok), ed.cursor)
			return true
		}
	}
	return false
}

@(private = "file")
editor_delete_range :: proc(ed: ^Editor, lo, hi: int) {
	if lo < 0 || hi <= lo || hi > len(ed.buf) do return
	remove_range(&ed.buf, lo, hi)
	ed.cursor = lo
}

@(private = "file")
editor_word_left :: proc(ed: ^Editor) {
	for ed.cursor > 0 && ed.buf[ed.cursor - 1] == ' ' do ed.cursor -= 1
	for ed.cursor > 0 && ed.buf[ed.cursor - 1] != ' ' {
		ed.cursor = prev_rune_start(ed.buf[:], ed.cursor)
	}
}

@(private = "file")
editor_word_right :: proc(ed: ^Editor) {
	for ed.cursor < len(ed.buf) && ed.buf[ed.cursor] != ' ' {
		ed.cursor = next_rune_end(ed.buf[:], ed.cursor)
	}
	for ed.cursor < len(ed.buf) && ed.buf[ed.cursor] == ' ' do ed.cursor += 1
}

@(private = "file")
editor_sync_to_app :: proc(app: ^Tui_App, ed: ^Editor) {
	// Keep ac_idx clamped to active slash matches
	matches := match_slash_commands(string(ed.buf[:]), context.temp_allocator, app.skills)
	if len(matches) == 0 {
		ed.ac_idx = 0
	} else if ed.ac_idx >= len(matches) {
		ed.ac_idx = len(matches) - 1
	} else if ed.ac_idx < 0 {
		ed.ac_idx = 0
	}

	sync.mutex_lock(&app.ui_mu)
	delete(app.ed_text)
	app.ed_text = strings.clone(string(ed.buf[:]))
	app.ed_cursor = ed.cursor
	app.ed_sel_anchor = ed.sel_anchor
	app.ed_ac_idx = ed.ac_idx
	app.ctrl_c_armed = ed.ctrl_c_armed
	sync.mutex_unlock(&app.ui_mu)
	tui_rerender(app)
}

// raw_stdin_reader_proc runs in the dedicated input thread when stdin is a TTY.
raw_stdin_reader_proc :: proc(app: ^Tui_App) {
	iq := app.iq
	ed := Editor{
		buf          = make([dynamic]byte, 0, 256),
		paste_buf    = make([dynamic]byte, 0, 1024),
		pastes       = make([dynamic]Paste_Blob, 0, 8),
		images       = make([dynamic]Image_Attachment, 0, 4),
		image_tokens = make([dynamic]string, 0, 4),
		sel_anchor   = -1,
		hist         = load_history(),
	}
	ed.hist_idx = len(ed.hist)

	chunk: [4096]byte
	for {
		defer free_all(context.temp_allocator)

		// Wake every 50ms so /projects, /exit and Ctrl+P can stop this thread instead of leaking it
		// (a leaked reader would keep stealing keystrokes from the project launcher).
		ready := false
		for !ready {
			if sync.atomic_load(&app.stop_threads) do return
			fds := [1]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}}
			rc := posix.poll(raw_data(fds[:]), 1, 50)
			if rc > 0 do ready = true
			if rc < 0 && posix.errno() != .EINTR do return
		}

		n, err := os.read(os.stdin, chunk[:])
		if n <= 0 || err != nil {
			sync.mutex_lock(&iq.mu)
			iq.eof = true
			sync.cond_signal(&iq.cond)
			sync.mutex_unlock(&iq.mu)
			return
		}

		clear_screen := false
		i := 0
		for i < n {
			b := chunk[i]
			i += 1

			// Bracketed-paste body: consume raw bytes verbatim until the terminator. This must run before any
			// escape handling so ESC sequences inside pasted text are never executed and a terminator split
			// across read() chunks is still found via the buffer suffix.
			if ed.in_paste {
				append(&ed.paste_buf, b)
				if strings.has_suffix(string(ed.paste_buf[:]), "\x1b[201~") {
					resize(&ed.paste_buf, len(ed.paste_buf) - len("\x1b[201~"))
					ed.in_paste = false
					editor_finish_paste(&ed, app)
				}
				continue
			}

			if b == 0x1b {
				if i >= n {
					// Bare Esc: close settings/session picker if open, otherwise clear selection
					sync.mutex_lock(&app.ui_mu)
					was_settings := app.settings_open
					was_picker := app.picker_open
					if was_settings do app.settings_open = false
					sync.mutex_unlock(&app.ui_mu)
					if was_settings {
						clear(&ed.buf)
						ed.cursor = 0
					} else if was_picker {
						clear(&ed.buf)
						ed.cursor = 0
						tui_close_resume_picker(app)
					} else {
						editor_clear_sel(&ed)
					}
					continue
				}
				next := chunk[i]
				i += 1

				if next == '\r' || next == '\n' {
					editor_insert_byte(&ed, '\n')
					continue
				}
				if next == 'b' || next == 'B' {
					editor_clear_sel(&ed)
					editor_word_left(&ed)
					continue
				}
				if next == 'f' || next == 'F' {
					editor_clear_sel(&ed)
					editor_word_right(&ed)
					continue
				}

				if next == '[' {
					seq_start := i
					for i < n && !((chunk[i] >= 'A' && chunk[i] <= 'Z') || (chunk[i] >= 'a' && chunk[i] <= 'z') || chunk[i] == '~') {
						i += 1
					}
					if i < n {
						term_ch := chunk[i]
						seq := string(chunk[seq_start:i])
						i += 1

						if term_ch == '~' && seq == "200" {
							ed.in_paste = true
							clear(&ed.paste_buf)
							continue
						}

						switch term_ch {
						case 'A': // Up arrow -> settings prev, picker prev, autocomplete prev, or history prev
							editor_clear_sel(&ed)
							sync.mutex_lock(&app.ui_mu)
							if app.settings_open {
								app.settings_idx = (app.settings_idx - 1 + SETTINGS_COUNT) % SETTINGS_COUNT
								sync.mutex_unlock(&app.ui_mu)
							} else if app.picker_open {
								filtered := filter_picker_sessions(app.picker_items[:], string(ed.buf[:]), context.temp_allocator)
								if len(filtered) > 0 {
									app.picker_idx = (app.picker_idx - 1 + len(filtered)) % len(filtered)
								}
								sync.mutex_unlock(&app.ui_mu)
							} else {
								sync.mutex_unlock(&app.ui_mu)
								matches := match_slash_commands(string(ed.buf[:]), context.temp_allocator, app.skills)
								if len(matches) > 0 {
									ed.ac_idx = (ed.ac_idx - 1 + len(matches)) % len(matches)
								} else if ed.hist_idx > 0 {
									ed.hist_idx -= 1
									clear(&ed.buf)
									append(&ed.buf, ..transmute([]byte)ed.hist[ed.hist_idx])
									ed.cursor = len(ed.buf)
								}
							}
						case 'B': // Down arrow -> settings next, picker next, autocomplete next, or history next
							editor_clear_sel(&ed)
							sync.mutex_lock(&app.ui_mu)
							if app.settings_open {
								app.settings_idx = (app.settings_idx + 1) % SETTINGS_COUNT
								sync.mutex_unlock(&app.ui_mu)
							} else if app.picker_open {
								filtered := filter_picker_sessions(app.picker_items[:], string(ed.buf[:]), context.temp_allocator)
								if len(filtered) > 0 {
									app.picker_idx = (app.picker_idx + 1) % len(filtered)
								}
								sync.mutex_unlock(&app.ui_mu)
							} else {
								sync.mutex_unlock(&app.ui_mu)
								matches := match_slash_commands(string(ed.buf[:]), context.temp_allocator, app.skills)
								if len(matches) > 0 {
									ed.ac_idx = (ed.ac_idx + 1) % len(matches)
								} else if ed.hist_idx < len(ed.hist) - 1 {
									ed.hist_idx += 1
									clear(&ed.buf)
									append(&ed.buf, ..transmute([]byte)ed.hist[ed.hist_idx])
									ed.cursor = len(ed.buf)
								} else {
									ed.hist_idx = len(ed.hist)
									clear(&ed.buf)
									ed.cursor = 0
								}
							}
						case 'D':
							sync.mutex_lock(&app.ui_mu)
							in_settings := app.settings_open
							s_idx := app.settings_idx
							sync.mutex_unlock(&app.ui_mu)
							if in_settings {
								settings_apply_step(app, s_idx, -1)
							} else if seq == "1;2" {
								if ed.sel_anchor < 0 do ed.sel_anchor = ed.cursor
								ed.cursor = prev_rune_start(ed.buf[:], ed.cursor)
								editor_copy_selection(&ed)
							} else if seq == "1;5" {
								editor_clear_sel(&ed)
								editor_word_left(&ed)
							} else {
								editor_clear_sel(&ed)
								ed.cursor = prev_rune_start(ed.buf[:], ed.cursor)
							}
						case 'C':
							sync.mutex_lock(&app.ui_mu)
							in_settings := app.settings_open
							s_idx := app.settings_idx
							sync.mutex_unlock(&app.ui_mu)
							if in_settings {
								settings_apply_step(app, s_idx, 1)
							} else if seq == "1;2" {
								if ed.sel_anchor < 0 do ed.sel_anchor = ed.cursor
								ed.cursor = next_rune_end(ed.buf[:], ed.cursor)
								editor_copy_selection(&ed)
							} else if seq == "1;5" {
								editor_clear_sel(&ed)
								editor_word_right(&ed)
							} else {
								editor_clear_sel(&ed)
								ed.cursor = next_rune_end(ed.buf[:], ed.cursor)
							}
						case 'Z': // Shift+Tab -> cycle reasoning effort (none -> low -> medium -> high)
							_ = tui_cycle_effort(app)
						case 'H':
							editor_clear_sel(&ed)
							ed.cursor = 0
						case 'F':
							editor_clear_sel(&ed)
							ed.cursor = len(ed.buf)
						case '~':
							if seq == "3" && ed.cursor < len(ed.buf) {
								editor_clear_sel(&ed)
								end := next_rune_end(ed.buf[:], ed.cursor)
								editor_delete_range(&ed, ed.cursor, end)
							} else if seq == "1" || seq == "7" {
								editor_clear_sel(&ed)
								ed.cursor = 0
							} else if seq == "4" || seq == "8" {
								editor_clear_sel(&ed)
								ed.cursor = len(ed.buf)
							}
						}
					}
				}
				continue
			}

			if b != 0x03 {
				ed.ctrl_c_armed = false
			}

			switch b {
			case 0x03: // Ctrl+C
				sync.mutex_lock(&app.ui_mu)
				was_settings := app.settings_open
				was_picker := app.picker_open
				if was_settings do app.settings_open = false
				sync.mutex_unlock(&app.ui_mu)
				if was_settings {
					clear(&ed.buf)
					ed.cursor = 0
					continue
				}
				if was_picker {
					clear(&ed.buf)
					ed.cursor = 0
					tui_close_resume_picker(app)
					continue
				}
				sync.mutex_lock(&iq.mu)
				busy := iq.busy
				sync.mutex_unlock(&iq.mu)
				if busy {
					ed.ctrl_c_armed = false
					set_turn_cancelled(true)
					renderer_commit(&app.renderer, fmt.tprintf("%s[interrupting turn (Ctrl+C)...]%s", C_YELLOW, C_RESET))
				} else if len(ed.buf) > 0 {
					ed.ctrl_c_armed = false
					clear(&ed.buf)
					ed.cursor = 0
					editor_clear_sel(&ed)
					editor_clear_attachments(&ed)
				} else {
					now := time.now()
					if ed.ctrl_c_armed && time.duration_seconds(time.diff(ed.last_ctrl_c, now)) <= 2.0 {
						sync.mutex_lock(&iq.mu)
						iq.eof = true
						sync.cond_signal(&iq.cond)
						sync.mutex_unlock(&iq.mu)
						return
					}
					ed.ctrl_c_armed = true
					ed.last_ctrl_c = now
				}

			case 0x04: // Ctrl+D
				sync.mutex_lock(&iq.mu)
				busy := iq.busy
				if !busy && len(ed.buf) == 0 {
					iq.eof = true
					sync.cond_signal(&iq.cond)
					sync.mutex_unlock(&iq.mu)
					return
				}
				sync.mutex_unlock(&iq.mu)

			case 0x01:
				editor_clear_sel(&ed)
				ed.cursor = 0

			case 0x05:
				editor_clear_sel(&ed)
				ed.cursor = len(ed.buf)

			case 0x0b:
				editor_clear_sel(&ed)
				if ed.cursor < len(ed.buf) do resize(&ed.buf, ed.cursor)

			case 0x15:
				editor_clear_sel(&ed)
				editor_delete_range(&ed, 0, ed.cursor)

			case 0x17:
				editor_clear_sel(&ed)
				old_c := ed.cursor
				editor_word_left(&ed)
				editor_delete_range(&ed, ed.cursor, old_c)

			case 0x0c:
				clear_screen = true

			case 0x0f: // Ctrl+O -> toggle displaying model thinking
				tui_toggle_thinking(app)

			case 0x16: // Ctrl+V -> paste image from clipboard (wl-paste / xclip)
				att, err := read_clipboard_image(context.allocator)
				if len(err) > 0 {
					renderer_commit(&app.renderer, fmt.tprintf("%s[paste image]%s %s", C_DIM, C_RESET, err))
					delete(err)
				} else {
					editor_attach_image(&ed, att)
				}

			case 0x10: // Ctrl+P -> detach to project launcher (keeps daemon turn running!)
				sync.mutex_lock(&iq.mu)
				busy := iq.busy
				sync.mutex_unlock(&iq.mu)
				if busy {
					if len(app.daemon_sock) > 0 {
						app.want_projects = true
						set_turn_detached(true)
						return
					}
					renderer_commit(&app.renderer, fmt.tprintf("%s[detach]%s Start the background daemon (%smelz service start%s) to switch projects while a turn is running.",
						C_YELLOW, C_RESET, C_CYAN, C_RESET))
				} else {
					app.want_projects = true
					sync.mutex_lock(&iq.mu)
					iq.eof = true
					sync.cond_signal(&iq.cond)
					sync.mutex_unlock(&iq.mu)
					return
				}

			case 0x09: // Tab -> complete highlighted slash command
				matches := match_slash_commands(string(ed.buf[:]), context.temp_allocator, app.skills)
				if len(matches) > 0 {
					idx := clamp(ed.ac_idx, 0, len(matches) - 1)
					chosen := matches[idx]
					clear(&ed.buf)
					append(&ed.buf, ..transmute([]byte)chosen.name)
					if chosen.has_args {
						append(&ed.buf, ' ')
					}
					ed.cursor = len(ed.buf)
					ed.ac_idx = 0
					editor_clear_sel(&ed)
				}

			case 0x0a:
				editor_insert_byte(&ed, '\n')

			case 0x7f, 0x08: // UTF-8 safe Backspace (deletes collapsed paste/image chips atomically)
				editor_clear_sel(&ed)
				if !editor_try_atomic_backspace(&ed) && ed.cursor > 0 {
					start := prev_rune_start(ed.buf[:], ed.cursor)
					editor_delete_range(&ed, start, ed.cursor)
				}

			case '\r':
				// If interactive /settings menu is open, toggle/cycle the highlighted setting!
				sync.mutex_lock(&app.ui_mu)
				if app.settings_open {
					s_idx := app.settings_idx
					sync.mutex_unlock(&app.ui_mu)
					settings_apply_step(app, s_idx, 1)
					continue
				}
				// If visual session picker is open, select the highlighted session and resume it!
				if app.picker_open {
					filtered := filter_picker_sessions(app.picker_items[:], string(ed.buf[:]), context.temp_allocator)
					chosen_id := ""
					if len(filtered) > 0 {
						sel := clamp(app.picker_idx, 0, len(filtered) - 1)
						chosen_id = strings.clone(filtered[sel].id, context.temp_allocator)
					}
					app.picker_open = false
					app.picker_idx = 0
					sync.mutex_unlock(&app.ui_mu)
					clear(&ed.buf)
					ed.cursor = 0
					editor_clear_sel(&ed)
					if len(chosen_id) > 0 {
						iq_submit_line(app, fmt.tprintf("/resume %s", chosen_id))
					}
					continue
				}
				sync.mutex_unlock(&app.ui_mu)

				display := strings.trim_space(string(ed.buf[:]))
				// If user hit Enter on a partial slash command (e.g. "/comp"), resolve to highlighted match
				if len(ed.pastes) == 0 && len(ed.images) == 0 {
					if matches := match_slash_commands(display, context.temp_allocator, app.skills); len(matches) > 0 {
						idx := clamp(ed.ac_idx, 0, len(matches) - 1)
						if matches[idx].name != display {
							display = matches[idx].name
						}
					}
				}
				display_copy := strings.clone(display, context.temp_allocator)
				expanded := expand_paste_tokens(display_copy, ed.pastes[:], context.temp_allocator)
				active_imgs := make([dynamic]Image_Attachment, 0, len(ed.images), context.temp_allocator)
				for tok, k in ed.image_tokens {
					if len(tok) > 0 && strings.contains(display_copy, tok) {
						append(&active_imgs, ed.images[k])
					}
				}
				final_imgs := extract_inline_images(expanded, active_imgs[:], context.temp_allocator)

				clear(&ed.buf)
				ed.cursor = 0
				ed.ac_idx = 0
				editor_clear_sel(&ed)
				editor_clear_attachments(&ed)
				if len(display_copy) == 0 do continue
				append_history(&ed.hist, display_copy)
				ed.hist_idx = len(ed.hist)
				iq_submit_prompt(app, Queued_Prompt{
					display = display_copy,
					text    = expanded,
					images  = final_imgs,
				})

			case:
				if b >= 0x20 {
					editor_insert_byte(&ed, b)
				}
			}
		}

		editor_sync_to_app(app, &ed)
		if clear_screen {
			renderer_clear_screen(&app.renderer)
		}
	}
}

// piped_stdin_reader_proc reads 4KB chunks when stdin is not a TTY.
piped_stdin_reader_proc :: proc(app: ^Tui_App) {
	iq := app.iq
	line_buf := make([dynamic]byte, 0, 1024)
	chunk: [4096]byte
	for {
		defer free_all(context.temp_allocator)

		// Wake every 50ms so /projects, /exit and Ctrl+P can stop this thread instead of leaking it
		// (a leaked reader would keep stealing keystrokes from the project launcher).
		ready := false
		for !ready {
			if sync.atomic_load(&app.stop_threads) do return
			fds := [1]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}}
			rc := posix.poll(raw_data(fds[:]), 1, 50)
			if rc > 0 do ready = true
			if rc < 0 && posix.errno() != .EINTR do return
		}

		n, err := os.read(os.stdin, chunk[:])
		if n > 0 {
			for b in chunk[:n] {
				if b == '\n' {
					line := strings.trim_space(string(line_buf[:]))
					clear(&line_buf)
					if len(line) > 0 do iq_submit_line(app, line)
				} else if b != '\r' {
					append(&line_buf, b)
				}
			}
		}
		if n <= 0 || err != nil {
			if len(line_buf) > 0 {
				line := strings.trim_space(string(line_buf[:]))
				if len(line) > 0 do iq_submit_line(app, line)
			}
			sync.mutex_lock(&iq.mu)
			iq.eof = true
			sync.cond_signal(&iq.cond)
			sync.mutex_unlock(&iq.mu)
			return
		}
	}
}

iq_submit_line :: proc(app: ^Tui_App, line: string) {
	iq_submit_prompt(app, Queued_Prompt{display = line, text = line})
}

iq_submit_prompt :: proc(app: ^Tui_App, prompt: Queued_Prompt) {
	iq := app.iq
	sync.mutex_lock(&iq.mu)
	if iq.busy {
		if strings.has_prefix(prompt.text, ">") && len(prompt.text) > 1 {
			msg := strings.clone(strings.trim_space(prompt.text[1:]))
			append(&iq.steer, msg)
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, fmt.tprintf("%s[steer queued]%s %s", C_MAGENTA, C_RESET, msg))
			tui_rerender(app)
			return
		} else if strings.has_prefix(prompt.text, "/steer ") && len(prompt.text) > 7 {
			msg := strings.clone(strings.trim_space(prompt.text[7:]))
			append(&iq.steer, msg)
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, fmt.tprintf("%s[steer queued]%s %s", C_MAGENTA, C_RESET, msg))
			tui_rerender(app)
			return
		} else {
			qp := Queued_Prompt{
				display = strings.clone(prompt.display),
				text    = strings.clone(prompt.text),
				images  = clone_image_attachments(prompt.images),
			}
			append(&iq.pending, qp)
			qlen := len(iq.pending)
			sync.mutex_unlock(&iq.mu)
			renderer_commit(&app.renderer, fmt.tprintf("%s[queued #%d]%s %s", C_YELLOW, qlen, C_RESET, qp.display))
			tui_rerender(app)
			return
		}
	} else {
		append(&iq.pending, Queued_Prompt{
			display = strings.clone(prompt.display),
			text    = strings.clone(prompt.text),
			images  = clone_image_attachments(prompt.images),
		})
		sync.cond_signal(&iq.cond)
	}
	sync.mutex_unlock(&iq.mu)
}
