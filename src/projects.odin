package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

Project :: struct {
	name:            string,
	path:            string,
	last_session_id: string,
	last_opened:     i64,
	git_badge:       string, // transient display cache (not persisted)
	running:         bool,   // true when a background turn is active on daemon
	run_status:      string, // transient daemon status string
}

Project_Choice_Kind :: enum {
	Quit,
	Open_Project,
	No_Project,
}

Project_Choice :: struct {
	kind:              Project_Choice_Kind,
	project:           Project,
	dir:               string,
	force_new_session: bool,
}

projects_file_path :: proc(allocator := context.temp_allocator) -> string {
	return melz_path("projects.json", allocator)
}

scratch_dir_path :: proc(allocator := context.temp_allocator) -> string {
	if xdg := os.get_env("XDG_CACHE_HOME", context.temp_allocator); len(xdg) > 0 {
		p, _ := filepath.join({xdg, "melz", "scratch"}, allocator)
		return p
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do home = "/tmp"
	p, _ := filepath.join({home, ".cache", "melz", "scratch"}, allocator)
	return p
}

// expand_project_path expands leading "~/" and resolves relative paths against cwd.
expand_project_path :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	home := os.get_env("HOME", context.temp_allocator)
	if s == "~" && len(home) > 0 {
		s = home
	} else if strings.has_prefix(s, "~/") && len(home) > 0 {
		s, _ = filepath.join({home, s[2:]}, context.temp_allocator)
	} else if !filepath.is_abs(s) {
		if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
			s, _ = filepath.join({cwd, s}, context.temp_allocator)
		}
	}
	cleaned, err := filepath.clean(s, allocator)
	if err != nil do return strings.clone(s, allocator)
	return cleaned
}

compact_home_path :: proc(p: string, allocator := context.temp_allocator) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) > 0 && strings.has_prefix(p, home) {
		rest := p[len(home):]
		if len(rest) == 0 do return strings.clone("~", allocator)
		if rest[0] == '/' do return fmt.aprintf("~%s", rest, allocator = allocator)
	}
	return strings.clone(p, allocator)
}

fmt_relative_time :: proc(unix_s: i64, now_s: i64, allocator := context.temp_allocator) -> string {
	if unix_s <= 0 do return strings.clone("never", allocator)
	diff := now_s - unix_s
	if diff < 60 do return strings.clone("just now", allocator)
	if diff < 3600 do return fmt.aprintf("%dm ago", diff / 60, allocator = allocator)
	if diff < 86400 do return fmt.aprintf("%dh ago", diff / 3600, allocator = allocator)
	return fmt.aprintf("%dd ago", diff / 86400, allocator = allocator)
}

@(private = "file")
git_badge_for_dir :: proc(dir: string, allocator := context.temp_allocator) -> string {
	if !os.exists(dir) do return strings.clone("missing", allocator)
	state, stdout, _, err := os.process_exec({
		command = {"git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD"},
	}, context.temp_allocator)
	if err != nil || state.exit_code != 0 {
		return strings.clone("folder", allocator)
	}
	branch := strings.trim_space(string(stdout))
	if len(branch) == 0 do branch = "git"

	st2, out2, _, err2 := os.process_exec({
		command = {"git", "-C", dir, "status", "--porcelain"},
	}, context.temp_allocator)
	if err2 == nil && st2.exit_code == 0 {
		trimmed := strings.trim_space(string(out2))
		if len(trimmed) == 0 {
			return fmt.aprintf("%s · clean", branch, allocator = allocator)
		}
		dirty := len(strings.split_lines(trimmed, context.temp_allocator))
		return fmt.aprintf("%s · %d chg", branch, dirty, allocator = allocator)
	}
	return strings.clone(branch, allocator)
}

load_projects :: proc(allocator := context.allocator) -> [dynamic]Project {
	out := make([dynamic]Project, 0, 16, allocator)
	path := projects_file_path(context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		// Seed current working directory if it's a git repo so first launch has a real tile
		if cwd, cerr := os.get_working_directory(context.temp_allocator); cerr == nil {
			home := os.get_env("HOME", context.temp_allocator)
			git_dir, _ := filepath.join({cwd, ".git"}, context.temp_allocator)
			if cwd != home && cwd != "/" && os.exists(git_dir) {
				append(&out, Project{
					name        = strings.clone(filepath.base(cwd), allocator),
					path        = strings.clone(cwd, allocator),
					last_opened = time.to_unix_seconds(time.now()),
				})
				save_projects(out[:])
			}
		}
		return out
	}

	parsed, perr := json.parse(data, .JSON, false, context.temp_allocator)
	if perr != .None do return out
	arr, ok := parsed.(json.Array)
	if !ok do return out

	for item in arr {
		obj, ok_o := item.(json.Object)
		if !ok_o do continue
		p_path, ok_p := json_str(obj, "path")
		if !ok_p || len(p_path) == 0 do continue
		p_name, _ := json_str(obj, "name")
		if len(p_name) == 0 do p_name = filepath.base(p_path)
		sid, _ := json_str(obj, "last_session_id")
		append(&out, Project{
			name            = strings.clone(p_name, allocator),
			path            = strings.clone(p_path, allocator),
			last_session_id = strings.clone(sid, allocator),
			last_opened     = i64(json_int(obj, "last_opened")),
		})
	}

	slice.sort_by(out[:], proc(a, b: Project) -> bool {
		return a.last_opened > b.last_opened
	})
	return out
}

save_projects :: proc(projects: []Project) {
	os.make_directory_all(melz_home_dir(context.temp_allocator))
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[\n")
	for p, i in projects {
		if i > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, `  {"name":`)
		write_json_string(&b, p.name)
		strings.write_string(&b, `,"path":`)
		write_json_string(&b, p.path)
		strings.write_string(&b, `,"last_session_id":`)
		write_json_string(&b, p.last_session_id)
		fmt.sbprintf(&b, `,"last_opened":%d}}`, p.last_opened)
	}
	strings.write_string(&b, "\n]\n")
	_ = os.write_entire_file(projects_file_path(context.temp_allocator), transmute([]byte)strings.to_string(b))
}

upsert_project :: proc(projects: ^[dynamic]Project, path: string, session_id: string = "", allocator := context.allocator) -> int {
	now_s := time.to_unix_seconds(time.now())
	for &p, i in projects {
		if p.path == path {
			p.last_opened = now_s
			if len(session_id) > 0 {
				p.last_session_id = strings.clone(session_id, allocator)
			}
			save_projects(projects[:])
			return i
		}
	}
	name := filepath.base(path)
	if len(name) == 0 || name == "/" || name == "." do name = "project"
	append(projects, Project{
		name            = strings.clone(name, allocator),
		path            = strings.clone(path, allocator),
		last_session_id = strings.clone(session_id, allocator),
		last_opened     = now_s,
	})
	save_projects(projects[:])
	return len(projects) - 1
}

update_project_last_session :: proc(project_path: string, session_id: string) {
	if len(project_path) == 0 || len(session_id) == 0 do return
	projects := load_projects(context.temp_allocator)
	_ = upsert_project(&projects, project_path, session_id, context.temp_allocator)
}

remove_project_at :: proc(projects: ^[dynamic]Project, idx: int) {
	if idx < 0 || idx >= len(projects) do return
	ordered_remove(projects, idx)
	save_projects(projects[:])
}

@(private = "file")
Tile_Kind :: enum {
	Project,
	New_Project,
	No_Project,
}

@(private = "file")
Tile_Card :: struct {
	kind:     Tile_Kind,
	proj_idx: int,
	line1:    string,
	line2:    string,
	line3:    string,
	line4:    string,
	accent:   string,
}

@(private = "file")
build_tile_cards :: proc(projects: []Project, now_s: i64, allocator := context.temp_allocator) -> []Tile_Card {
	cards := make([dynamic]Tile_Card, 0, len(projects) + 2, allocator)
	for p, i in projects {
		dot := p.running ? "●" : (len(p.last_session_id) > 0 ? "●" : "○")
		l1 := p.running ? fmt.aprintf("%s %s · running", dot, p.name, allocator = allocator) : fmt.aprintf("%s %s", dot, p.name, allocator = allocator)
		l2 := compact_home_path(p.path, allocator)
		l3 := p.running && len(p.run_status) > 0 ? p.run_status : (len(p.git_badge) > 0 ? p.git_badge : "folder")
		l4: string
		if p.running {
			l4 = fmt.aprintf("live · Enter to attach", allocator = allocator)
		} else if len(p.last_session_id) > 0 {
			l4 = fmt.aprintf("%s · %s", p.last_session_id, fmt_relative_time(p.last_opened, now_s, context.temp_allocator), allocator = allocator)
		} else {
			l4 = fmt.aprintf("new · %s", fmt_relative_time(p.last_opened, now_s, context.temp_allocator), allocator = allocator)
		}
		append(&cards, Tile_Card{
			kind     = .Project,
			proj_idx = i,
			line1    = l1,
			line2    = l2,
			line3    = l3,
			line4    = l4,
			accent   = p.running ? C_GREEN : C_CYAN,
		})
	}

	append(&cards, Tile_Card{
		kind     = .New_Project,
		proj_idx = -1,
		line1    = "+ New project",
		line2    = "Open existing folder",
		line3    = "or create new path",
		line4    = "Enter or press +",
		accent   = C_GREEN,
	})

	append(&cards, Tile_Card{
		kind     = .No_Project,
		proj_idx = -1,
		line1    = "◌ No project",
		line2    = "Scratch workspace",
		line3    = compact_home_path(scratch_dir_path(context.temp_allocator), allocator),
		line4    = "Quick session",
		accent   = C_YELLOW,
	})

	return cards[:]
}

launcher_grid_cols :: proc(term_w: int) -> (cols: int, tile_w: int) {
	gap := 2
	usable := term_w - 4
	if usable < 26 do return 1, max(24, usable)
	cols = usable / 30
	if cols < 1 do cols = 1
	if cols > 4 do cols = 4
	tile_w = (usable - gap * (cols - 1)) / cols
	if tile_w > 36 do tile_w = 36
	if tile_w < 24 do tile_w = 24
	return cols, tile_w
}

@(private = "file")
write_tile_text_row :: proc(b: ^strings.Builder, border_col: string, text_col: string, text: string, inner_w: int) {
	clamped := clamp_plain(text, inner_w - 2, context.temp_allocator)
	vlen := visible_len(clamped)
	pad := (inner_w - 2) - vlen
	if pad < 0 do pad = 0
	fmt.sbprintf(b, "%s│%s %s%s%s", border_col, C_RESET, text_col, clamped, C_RESET)
	for _ in 0 ..< pad do strings.write_byte(b, ' ')
	fmt.sbprintf(b, " %s│%s", border_col, C_RESET)
}

render_project_screen :: proc(
	projects: []Project,
	selected: int,
	term_w: int,
	model: string,
	adding_mode: bool,
	add_input: string,
	notice: string,
	now_s: i64,
	allocator := context.temp_allocator,
) -> string {
	w := term_w
	if w < 44 do w = 44

	cards := build_tile_cards(projects, now_s, context.temp_allocator)
	cols, tile_w := launcher_grid_cols(w)
	inner_w := tile_w - 2
	gap_str := "  "

	b := strings.builder_make(allocator)

	// Header
	left_hdr := fmt.tprintf(" %s%smelz%s %s· projects%s", C_BOLD, C_CYAN, C_RESET, C_DIM, C_RESET)
	proj_word := len(projects) == 1 ? "project" : "projects"
	right_hdr := fmt.tprintf("%d %s · %s ", len(projects), proj_word, model)
	hdr_pad := w - visible_len(left_hdr) - visible_len(right_hdr)
	if hdr_pad < 1 do hdr_pad = 1
	strings.write_string(&b, left_hdr)
	for _ in 0 ..< hdr_pad do strings.write_byte(&b, ' ')
	fmt.sbprintf(&b, "%s%s%s\n", C_DIM, right_hdr, C_RESET)

	// Divider
	strings.write_string(&b, C_DIM)
	for _ in 0 ..< w do strings.write_string(&b, "─")
	strings.write_string(&b, C_RESET)
	strings.write_string(&b, "\n\n")

	// Render tile rows
	num_rows := (len(cards) + cols - 1) / cols
	for r := 0; r < num_rows; r += 1 {
		start_i := r * cols
		end_i := min(len(cards), start_i + cols)

		// Top borders
		strings.write_string(&b, "  ")
		for idx := start_i; idx < end_i; idx += 1 {
			if idx > start_i do strings.write_string(&b, gap_str)
			is_sel := idx == selected && !adding_mode
			bc := is_sel ? fmt.tprintf("%s%s", C_BOLD, cards[idx].accent) : C_BORDER
			fmt.sbprintf(&b, "%s╭", bc)
			for _ in 0 ..< inner_w do strings.write_string(&b, "─")
			fmt.sbprintf(&b, "╮%s", C_RESET)
		}
		strings.write_byte(&b, '\n')

		// 4 content rows per rounded tile
		for row_k := 0; row_k < 4; row_k += 1 {
			strings.write_string(&b, "  ")
			for idx := start_i; idx < end_i; idx += 1 {
				if idx > start_i do strings.write_string(&b, gap_str)
				c_item := cards[idx]
				is_sel := idx == selected && !adding_mode
				bc := is_sel ? fmt.tprintf("%s%s", C_BOLD, c_item.accent) : C_BORDER

				txt := ""
				tcol := C_DIM
				switch row_k {
				case 0:
					txt = c_item.line1
					tcol = is_sel ? fmt.tprintf("%s%s", C_BOLD, c_item.accent) : C_BOLD
				case 1:
					txt = c_item.line2
					tcol = is_sel ? "" : C_DIM
				case 2:
					txt = c_item.line3
					tcol = C_DIM
				case 3:
					txt = c_item.line4
					tcol = C_DIM
				}

				clamped := clamp_plain(txt, inner_w - 2, context.temp_allocator)
				pad := (inner_w - 2) - visible_len(clamped)
				if pad < 0 do pad = 0
				fmt.sbprintf(&b, "%s│%s %s%s%s", bc, C_RESET, tcol, clamped, C_RESET)
				for _ in 0 ..< pad do strings.write_byte(&b, ' ')
				fmt.sbprintf(&b, " %s│%s", bc, C_RESET)
			}
			strings.write_byte(&b, '\n')
		}

		// Bottom borders
		strings.write_string(&b, "  ")
		for idx := start_i; idx < end_i; idx += 1 {
			if idx > start_i do strings.write_string(&b, gap_str)
			is_sel := idx == selected && !adding_mode
			bc := is_sel ? fmt.tprintf("%s%s", C_BOLD, cards[idx].accent) : C_BORDER
			fmt.sbprintf(&b, "%s╰", bc)
			for _ in 0 ..< inner_w do strings.write_string(&b, "─")
			fmt.sbprintf(&b, "╯%s", C_RESET)
		}
		strings.write_string(&b, "\n\n")
	}

	// Inline "+ New project" path prompt when active
	if adding_mode {
		expanded := expand_project_path(add_input, context.temp_allocator)
		hint := "type a directory path (e.g. ~/work/my-app)"
		hint_col := C_DIM
		if len(expanded) > 0 {
			if os.exists(expanded) {
				hint = fmt.tprintf("✓ existing folder → %s", compact_home_path(expanded))
				hint_col = C_GREEN
			} else {
				hint = fmt.tprintf("+ will create folder → %s", compact_home_path(expanded))
				hint_col = C_CYAN
			}
		}
		box_w := min(w - 4, 76)
		box_inner := box_w - 2
		strings.write_string(&b, "  ")
		fmt.sbprintf(&b, "%s╭─ New project path ", C_GREEN)
		for _ in 0 ..< max(0, box_inner - 19) do strings.write_string(&b, "─")
		fmt.sbprintf(&b, "╮%s\n", C_RESET)

		input_line := fmt.tprintf("> %s█", add_input)
		strings.write_string(&b, "  ")
		write_tile_text_row(&b, C_GREEN, C_BOLD, input_line, box_inner)
		strings.write_byte(&b, '\n')

		strings.write_string(&b, "  ")
		write_tile_text_row(&b, C_GREEN, hint_col, hint, box_inner)
		strings.write_byte(&b, '\n')

		strings.write_string(&b, "  ")
		fmt.sbprintf(&b, "%s╰", C_GREEN)
		for _ in 0 ..< box_inner do strings.write_string(&b, "─")
		fmt.sbprintf(&b, "╯%s\n\n", C_RESET)
	}

	if len(notice) > 0 {
		fmt.sbprintf(&b, "  %s%s%s\n\n", C_YELLOW, notice, C_RESET)
	}

	// Footer shortcuts
	if adding_mode {
		fmt.sbprintf(&b, "  %sEnter create/open · Esc cancel%s\n", C_DIM, C_RESET)
	} else {
		fmt.sbprintf(&b, "  %s↑↓←→ / hjkl move · Enter open · n new session · + add · d remove · q quit%s\n", C_DIM, C_RESET)
	}

	return strings.to_string(b)
}

@(private = "file")
read_launcher_key :: proc(buf: []byte) -> int {
	n := c_read(0, &buf[0], c.size_t(len(buf)))
	return int(n)
}

// run_project_launcher displays the full-screen interactive project tile grid and returns the chosen workspace.
run_project_launcher :: proc(cfg: Config) -> Project_Choice {
	projects := load_projects(context.allocator)
	for &p in projects {
		p.git_badge = git_badge_for_dir(p.path, context.allocator)
	}
	if active, ok_a := daemon_list_active(daemon_socket_path(context.temp_allocator), context.temp_allocator); ok_a {
		for &p in projects {
			for a in active {
				if a.busy && ((len(p.last_session_id) > 0 && a.id == p.last_session_id) || (len(a.project_path) > 0 && a.project_path == p.path)) {
					p.running = true
					p.run_status = strings.clone(a.status, context.allocator)
					if len(p.last_session_id) == 0 do p.last_session_id = strings.clone(a.id, context.allocator)
				}
			}
		}
	}

	raw_st := term_enable_raw()
	defer {
		// Show cursor and restore terminal
		_, _ = os.write(os.stdout, transmute([]byte)string("\x1b[?25h"))
		term_disable_raw(&raw_st)
	}

	_, _ = os.write(os.stdout, transmute([]byte)string("\x1b[?25l"))

	selected := 0
	adding_mode := false
	add_buf := make([dynamic]byte, 0, 128)
	defer delete(add_buf)
	notice := ""

	key_buf: [16]byte
	for {
		free_all(context.temp_allocator)
		total_tiles := len(projects) + 2
		if selected >= total_tiles do selected = total_tiles - 1
		if selected < 0 do selected = 0

		w := renderer_term_width()
		cols, _ := launcher_grid_cols(w)
		now_s := time.to_unix_seconds(time.now())

		frame := render_project_screen(
			projects[:],
			selected,
			w,
			cfg.model,
			adding_mode,
			string(add_buf[:]),
			notice,
			now_s,
			context.temp_allocator,
		)
		out := fmt.tprintf("\x1b[?2026h\x1b[2J\x1b[H%s\x1b[?2026l", frame)
		_, _ = os.write(os.stdout, transmute([]byte)out)

		n := read_launcher_key(key_buf[:])
		if n <= 0 do return Project_Choice{kind = .Quit}
		b0 := key_buf[0]

		if adding_mode {
			notice = ""
			if b0 == 0x03 || b0 == 0x1b { // Ctrl+C or Esc
				adding_mode = false
				clear(&add_buf)
				continue
			}
			if b0 == '\r' || b0 == '\n' {
				raw_path := strings.trim_space(string(add_buf[:]))
				if len(raw_path) == 0 {
					notice = "Please enter a folder path."
					continue
				}
				full_path := expand_project_path(raw_path, context.allocator)
				if !os.exists(full_path) {
					if mk_err := os.make_directory_all(full_path); mk_err != nil {
						notice = fmt.tprintf("Could not create %s: %v", full_path, mk_err)
						continue
					}
				}
				idx := upsert_project(&projects, full_path, "", context.allocator)
				return Project_Choice{
					kind    = .Open_Project,
					project = projects[idx],
					dir     = projects[idx].path,
				}
			}
			if b0 == 0x7f || b0 == 0x08 { // Backspace
				if len(add_buf) > 0 do pop(&add_buf)
				continue
			}
			if b0 == 0x15 { // Ctrl+U clear line
				clear(&add_buf)
				continue
			}
			if b0 >= 0x20 && b0 != 0x7f {
				for bi := 0; bi < n; bi += 1 {
					if key_buf[bi] >= 0x20 && key_buf[bi] != 0x7f {
						append(&add_buf, key_buf[bi])
					}
				}
			}
			continue
		}

		// Navigation mode
		notice = ""
		if b0 == 0x03 || b0 == 'q' || b0 == 'Q' {
			return Project_Choice{kind = .Quit}
		}
		if b0 == 0x1b {
			if n == 1 do return Project_Choice{kind = .Quit}
			if n >= 3 && key_buf[1] == '[' {
				switch key_buf[2] {
				case 'A': // Up
					if selected - cols >= 0 do selected -= cols
				case 'B': // Down
					if selected + cols < total_tiles do selected += cols
				case 'C': // Right
					if selected + 1 < total_tiles do selected += 1
				case 'D': // Left
					if selected > 0 do selected -= 1
				case 'Z': // Shift+Tab
					selected = (selected - 1 + total_tiles) % total_tiles
				}
			}
			continue
		}

		switch b0 {
		case 'h':
			if selected > 0 do selected -= 1
		case 'l':
			if selected + 1 < total_tiles do selected += 1
		case 'k':
			if selected - cols >= 0 do selected -= cols
		case 'j':
			if selected + cols < total_tiles do selected += cols
		case '\t':
			selected = (selected + 1) % total_tiles
		case '+':
			adding_mode = true
			clear(&add_buf)
		case 'd', 0x7f, 0x08:
			if selected < len(projects) {
				removed_name := projects[selected].name
				remove_project_at(&projects, selected)
				notice = fmt.tprintf("Removed '%s' from list (folder untouched on disk).", removed_name)
			}
		case 'n', 'N':
			if selected < len(projects) {
				p := projects[selected]
				if !os.exists(p.path) {
					notice = fmt.tprintf("Folder does not exist: %s (press d to remove)", p.path)
					continue
				}
				return Project_Choice{
					kind              = .Open_Project,
					project           = p,
					dir               = p.path,
					force_new_session = true,
				}
			}
		case '\r', '\n':
			if selected < len(projects) {
				p := projects[selected]
				if !os.exists(p.path) {
					notice = fmt.tprintf("Folder does not exist: %s (press d to remove)", p.path)
					continue
				}
				return Project_Choice{
					kind    = .Open_Project,
					project = p,
					dir     = p.path,
				}
			} else if selected == len(projects) {
				// "+ New project" tile
				adding_mode = true
				clear(&add_buf)
			} else {
				// "No project" tile
				sdir := scratch_dir_path(context.allocator)
				os.make_directory_all(sdir)
				return Project_Choice{
					kind              = .No_Project,
					dir               = sdir,
					force_new_session = true,
				}
			}
		}
	}
}
