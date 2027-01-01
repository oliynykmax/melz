package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

foreign import libc "system:c"

@(private = "file")
Winsize :: struct {
	ws_row:    u16,
	ws_col:    u16,
	ws_xpixel: u16,
	ws_ypixel: u16,
}

@(default_calling_convention = "c")
foreign libc {
	ioctl :: proc(fd: c.int, req: c.ulong, #c_vararg args: ..any) -> c.int ---
}

@(private = "file")
TIOCGWINSZ :: c.ulong(0x5413)

// Renderer owns stdout for the inline TUI.
// Architecture:
//   - Finalized transcript blocks are committed above the live region via `renderer_commit`,
//     preserving native terminal scrollback and mouse selection.
//   - Dynamic UI (streaming status/preview, queued badges, boxed prompt editor, bottom status lines)
//     is rendered atomically via `renderer_render` using DEC Synchronized Output (?2026h/?2026l).
//   - Only Renderer ever emits cursor movement, so cursor/line math can never desync.
Renderer :: struct {
	mu:              sync.Mutex,
	is_tty:          bool,
	clear_on_start:  bool,
	prev_rows:       int, // total visual lines currently drawn in the live region
	prev_cursor_row: int, // 0-indexed row inside the live region where cursor currently rests
	last_lines:      [dynamic]string,
	last_cur_row:    int,
	last_cur_col:    int, // 1-indexed terminal column
}

renderer_init :: proc(r: ^Renderer, clear_on_start := true) {
	r.is_tty = os.is_tty(os.stdout) && os.is_tty(os.stdin)
	r.clear_on_start = clear_on_start
	r.last_lines = make([dynamic]string, 0, 16)
	if r.is_tty && r.clear_on_start {
		_, _ = os.write(os.stdout, transmute([]byte)string("\x1b[2J\x1b[H"))
	}
}

renderer_real_cols :: proc() -> int {
	ws: Winsize
	if ioctl(1, TIOCGWINSZ, &ws) == 0 && ws.ws_col >= 20 {
		return int(ws.ws_col)
	}
	if cols_s := os.get_env("COLUMNS", context.temp_allocator); len(cols_s) > 0 {
		if n, ok := strconv.parse_int(cols_s); ok && n >= 20 {
			return n
		}
	}
	return 80
}

renderer_term_width :: proc() -> int {
	w := renderer_real_cols()
	if w < 40 do w = 40
	return w
}

@(private = "file")
line_visual_rows :: proc(line: string, real_cols: int) -> int {
	if real_cols <= 0 do return 1
	vlen := visible_len(line)
	if vlen <= 0 do return 1
	return (vlen + real_cols - 1) / real_cols
}

// visible_len returns the display column width of a string, ignoring ANSI CSI escape sequences.
visible_len :: proc(s: string) -> int {
	cols := 0
	i := 0
	n := len(s)
	for i < n {
		if s[i] == 0x1b && i + 1 < n && s[i + 1] == '[' {
			i += 2
			for i < n && !((s[i] >= '@' && s[i] <= '~')) {
				i += 1
			}
			if i < n do i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(s[i:])
		if sz <= 0 do sz = 1
		cols += 1
		i += sz
	}
	return cols
}

// clamp_plain truncates a plain (non-ANSI) UTF-8 string to at most `max_cols` runes.
clamp_plain :: proc(s: string, max_cols: int, allocator := context.temp_allocator) -> string {
	if max_cols <= 1 do return ""
	count := 0
	for _, idx in s {
		if count >= max_cols - 1 {
			return fmt.aprintf("%s…", s[:idx], allocator = allocator)
		}
		count += 1
	}
	return s
}

// write_clear_live_unlocked emits escape sequences to move to row 0 of the live region and clear it.
@(private = "file")
write_clear_live_unlocked :: proc(r: ^Renderer, b: ^strings.Builder) {
	if !r.is_tty || r.prev_rows == 0 do return
	if r.prev_cursor_row > 0 {
		fmt.sbprintf(b, "\x1b[%dA", r.prev_cursor_row)
	}
	strings.write_string(b, "\r\x1b[J")
	r.prev_rows = 0
	r.prev_cursor_row = 0
}

// write_live_unlocked emits the live lines and positions the cursor at (cur_row, cur_col),
// accounting for exact terminal line wrapping so prev_rows / prev_cursor_row can NEVER desync.
@(private = "file")
write_live_unlocked :: proc(r: ^Renderer, b: ^strings.Builder, lines: []string, cur_row: int, cur_col: int) {
	if len(lines) == 0 do return
	real_cols := renderer_real_cols()

	target_logical := clamp(cur_row, 0, len(lines) - 1)
	total_vrows := 0
	target_vrow := 0

	for line, i in lines {
		if i > 0 do strings.write_byte(b, '\n')
		if i == target_logical {
			target_vrow = total_vrows
		}
		strings.write_string(b, line)
		total_vrows += line_visual_rows(line, real_cols)
	}

	// After printing all lines with no trailing \n, cursor is on visual row `total_vrows - 1`.
	up := (total_vrows - 1) - target_vrow
	if up > 0 {
		fmt.sbprintf(b, "\x1b[%dA", up)
	}
	if cur_col > 0 {
		fmt.sbprintf(b, "\x1b[%dG", cur_col)
	} else {
		strings.write_byte(b, '\r')
	}
	r.prev_rows = total_vrows
	r.prev_cursor_row = target_vrow
}

@(private = "file")
save_last_frame_unlocked :: proc(r: ^Renderer, lines: []string, cur_row: int, cur_col: int) {
	for s in r.last_lines do delete(s)
	clear(&r.last_lines)
	for s in lines {
		append(&r.last_lines, strings.clone(s))
	}
	r.last_cur_row = cur_row
	r.last_cur_col = cur_col
}

// renderer_render atomically replaces the bottom live region with `lines` and places the cursor.
renderer_render :: proc(r: ^Renderer, lines: []string, cur_row: int, cur_col: int) {
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	save_last_frame_unlocked(r, lines, cur_row, cur_col)

	if !r.is_tty do return

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[?2026h") // begin synchronized update
	write_clear_live_unlocked(r, &b)
	write_live_unlocked(r, &b, lines, cur_row, cur_col)
	strings.write_string(&b, "\x1b[?2026l") // end synchronized update

	out := strings.to_string(b)
	_, _ = os.write(os.stdout, transmute([]byte)out)
}

// renderer_commit writes finalized text into normal scrollback ABOVE the live region,
// then immediately re-renders the current live region underneath in one atomic write.
renderer_commit :: proc(r: ^Renderer, text: string) {
	if len(text) == 0 do return
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	if !r.is_tty {
		_, _ = os.write(os.stdout, transmute([]byte)text)
		if text[len(text) - 1] != '\n' {
			_, _ = os.write(os.stdout, []byte{'\n'})
		}
		return
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[?2026h")
	write_clear_live_unlocked(r, &b)
	strings.write_string(&b, text)
	if text[len(text) - 1] != '\n' {
		strings.write_byte(&b, '\n')
	}
	if len(r.last_lines) > 0 {
		write_live_unlocked(r, &b, r.last_lines[:], r.last_cur_row, r.last_cur_col)
	}
	strings.write_string(&b, "\x1b[?2026l")

	out := strings.to_string(b)
	_, _ = os.write(os.stdout, transmute([]byte)out)
}

// renderer_clear_screen clears the terminal and redraws the live region cleanly at top.
renderer_clear_screen :: proc(r: ^Renderer) {
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)
	if !r.is_tty do return

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[?2026h\x1b[2J\x1b[H")
	r.prev_rows = 0
	r.prev_cursor_row = 0
	if len(r.last_lines) > 0 {
		write_live_unlocked(r, &b, r.last_lines[:], r.last_cur_row, r.last_cur_col)
	}
	strings.write_string(&b, "\x1b[?2026l")
	out := strings.to_string(b)
	_, _ = os.write(os.stdout, transmute([]byte)out)
}

// renderer_finish clears the live region (or moves cleanly below it) on exit.
renderer_finish :: proc(r: ^Renderer, final_msg: string) {
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	if !r.is_tty {
		if len(final_msg) > 0 {
			_, _ = os.write(os.stdout, transmute([]byte)final_msg)
			if final_msg[len(final_msg) - 1] != '\n' {
				_, _ = os.write(os.stdout, []byte{'\n'})
			}
		}
		return
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[?2026h")
	write_clear_live_unlocked(r, &b)
	if len(final_msg) > 0 {
		strings.write_string(&b, final_msg)
		if final_msg[len(final_msg) - 1] != '\n' {
			strings.write_byte(&b, '\n')
		}
	}
	strings.write_string(&b, "\x1b[?2026l")
	out := strings.to_string(b)
	_, _ = os.write(os.stdout, transmute([]byte)out)
}
