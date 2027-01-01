package main

import "core:fmt"
import "core:strings"

C_ITALIC    :: "\x1b[3m"
C_UNDER     :: "\x1b[4m"
C_STRIKE    :: "\x1b[9m"
C_NO_BOLD   :: "\x1b[22m"
C_NO_ITAL   :: "\x1b[23m"
C_NO_STRIKE :: "\x1b[29m"
C_CODE_BG   :: "\x1b[38;5;117m"
C_BORDER    :: "\x1b[38;5;240m"

// render_markdown_line renders a single line of Markdown, updating `in_code_block` state across calls.
// Shared by both full-document `render_markdown` and progressive live streaming.
render_markdown_line :: proc(b: ^strings.Builder, line: string, in_code_block: ^bool) {
	trimmed := strings.trim_space(line)

	// Fenced code blocks (``` or ~~~)
	if strings.has_prefix(trimmed, "```") || strings.has_prefix(trimmed, "~~~") {
		if !in_code_block^ {
			in_code_block^ = true
			lang := strings.trim_space(trimmed[3:])
			if len(lang) > 0 {
				fmt.sbprintf(b, "%s╭─ %s ─%s", C_DIM, lang, C_RESET)
			} else {
				fmt.sbprintf(b, "%s╭───────%s", C_DIM, C_RESET)
			}
		} else {
			in_code_block^ = false
			fmt.sbprintf(b, "%s╰───────%s", C_DIM, C_RESET)
		}
		return
	}

	if in_code_block^ {
		fmt.sbprintf(b, "%s│%s %s%s%s", C_DIM, C_RESET, C_CODE_BG, line, C_RESET)
		return
	}

	// Horizontal rules (---, ***, ___, or spaced variants like "- - -")
	if is_horizontal_rule(trimmed) {
		fmt.sbprintf(b, "%s────────────────────────────────────────%s", C_DIM, C_RESET)
		return
	}

	// Headings (# through ######)
	if level, rest, is_h := parse_heading(trimmed); is_h {
		switch level {
		case 1:
			strings.write_string(b, C_BOLD)
			strings.write_string(b, C_UNDER)
		case 2, 3:
			strings.write_string(b, C_BOLD)
			strings.write_string(b, C_CYAN)
		case:
			strings.write_string(b, C_BOLD)
		}
		write_inline_md(b, rest)
		strings.write_string(b, C_RESET)
		return
	}

	// Blockquotes (supports nested `> > `)
	if strings.has_prefix(trimmed, ">") && (len(trimmed) == 1 || trimmed[1] == ' ' || trimmed[1] == '>') {
		depth := 0
		rest := trimmed
		for strings.has_prefix(rest, ">") {
			depth += 1
			rest = rest[1:]
			if len(rest) > 0 && rest[0] == ' ' do rest = rest[1:]
		}
		for _ in 0 ..< depth {
			fmt.sbprintf(b, "%s│ %s", C_DIM, C_RESET)
		}
		strings.write_string(b, C_ITALIC)
		write_inline_md(b, rest)
		strings.write_string(b, C_RESET)
		return
	}

	// Markdown tables (| a | b | and | --- | --- |)
	if strings.has_prefix(trimmed, "|") && strings.has_suffix(trimmed, "|") && len(trimmed) >= 2 {
		if is_table_separator(trimmed) {
			render_table_separator(b, trimmed)
		} else {
			render_table_row(b, trimmed)
		}
		return
	}

	// Leading indentation for lists
	indent_len := 0
	for indent_len < len(line) && (line[indent_len] == ' ' || line[indent_len] == '\t') {
		indent_len += 1
	}
	rest := line[indent_len:]

	// Task lists (- [ ] / - [x] / - [X])
	if strings.has_prefix(rest, "- [ ] ") || strings.has_prefix(rest, "* [ ] ") {
		strings.write_string(b, line[:indent_len])
		fmt.sbprintf(b, "%s☐%s ", C_DIM, C_RESET)
		write_inline_md(b, rest[6:])
		return
	}
	if strings.has_prefix(rest, "- [x] ") || strings.has_prefix(rest, "- [X] ") ||
	   strings.has_prefix(rest, "* [x] ") || strings.has_prefix(rest, "* [X] ") {
		strings.write_string(b, line[:indent_len])
		fmt.sbprintf(b, "%s☑%s ", C_GREEN, C_RESET)
		write_inline_md(b, rest[6:])
		return
	}

	// Unordered list items (- / * / + )
	if strings.has_prefix(rest, "- ") || strings.has_prefix(rest, "* ") || strings.has_prefix(rest, "+ ") {
		strings.write_string(b, line[:indent_len])
		fmt.sbprintf(b, "%s•%s ", C_DIM, C_RESET)
		write_inline_md(b, rest[2:])
		return
	}

	// Ordered list items (1. , 2) , etc.)
	if num_end, ok_ol := parse_ordered_list_prefix(rest); ok_ol {
		strings.write_string(b, line[:indent_len])
		fmt.sbprintf(b, "%s%s%s ", C_CYAN, rest[:num_end], C_RESET)
		write_inline_md(b, rest[num_end + 1:])
		return
	}

	write_inline_md(b, line)
}

// is_table_line reports whether a line looks like a Markdown pipe-table row.
is_table_line :: proc(line: string) -> bool {
	t := strings.trim_space(line)
	return len(t) >= 2 && strings.has_prefix(t, "|") && strings.has_suffix(t, "|")
}

@(private = "file")
Table_Align :: enum {
	Left,
	Center,
	Right,
}

@(private = "file")
parse_table_cells :: proc(line: string, allocator := context.temp_allocator) -> []string {
	t := strings.trim_space(line)
	if len(t) >= 2 && t[0] == '|' && t[len(t) - 1] == '|' {
		t = t[1:len(t) - 1]
	}
	raw := strings.split(t, "|", allocator)
	for &c in raw {
		c = strings.trim_space(c)
	}
	return raw
}

@(private = "file")
parse_table_alignments :: proc(sep_line: string, num_cols: int, allocator := context.temp_allocator) -> []Table_Align {
	aligns := make([]Table_Align, num_cols, allocator)
	cells := parse_table_cells(sep_line, context.temp_allocator)
	for i := 0; i < min(len(cells), num_cols); i += 1 {
		c := cells[i]
		left_col := strings.has_prefix(c, ":")
		right_col := strings.has_suffix(c, ":")
		if left_col && right_col {
			aligns[i] = .Center
		} else if right_col {
			aligns[i] = .Right
		} else {
			aligns[i] = .Left
		}
	}
	return aligns
}

@(private = "file")
write_table_border :: proc(b: ^strings.Builder, widths: []int, left, mid, right: string) {
	strings.write_string(b, C_DIM)
	strings.write_string(b, left)
	for w, i in widths {
		if i > 0 do strings.write_string(b, mid)
		for _ in 0 ..< w + 2 {
			strings.write_string(b, "─")
		}
	}
	strings.write_string(b, right)
	strings.write_string(b, C_RESET)
	strings.write_byte(b, '\n')
}

// render_table_block renders a complete Markdown table with aligned columns, bold header,
// ANSI-aware width measurement, and box-drawing borders.
render_table_block :: proc(b: ^strings.Builder, raw_lines: []string) {
	if len(raw_lines) == 0 do return

	Parsed_Row :: struct {
		cells:  []string,
		is_sep: bool,
	}

	rows := make([dynamic]Parsed_Row, 0, len(raw_lines), context.temp_allocator)
	num_cols := 0
	sep_idx := -1

	for line, idx in raw_lines {
		t := strings.trim_space(line)
		if is_table_separator(t) {
			if sep_idx < 0 do sep_idx = idx
			append(&rows, Parsed_Row{is_sep = true})
			continue
		}
		raw_cells := parse_table_cells(t, context.temp_allocator)
		rendered := make([]string, len(raw_cells), context.temp_allocator)
		for rc, ci in raw_cells {
			cb := strings.builder_make(context.temp_allocator)
			write_inline_md(&cb, rc)
			rendered[ci] = strings.to_string(cb)
		}
		if len(rendered) > num_cols do num_cols = len(rendered)
		append(&rows, Parsed_Row{cells = rendered})
	}

	if num_cols == 0 do return

	widths := make([]int, num_cols, context.temp_allocator)
	for i := 0; i < num_cols; i += 1 do widths[i] = 1

	for row in rows {
		if row.is_sep do continue
		for cell, ci in row.cells {
			vl := visible_len(cell)
			if vl > widths[ci] do widths[ci] = vl
		}
	}

	aligns := make([]Table_Align, num_cols, context.temp_allocator)
	if sep_idx >= 0 {
		aligns = parse_table_alignments(raw_lines[sep_idx], num_cols, context.temp_allocator)
	}

	write_table_border(b, widths, "┌", "┬", "┐")
	for row, ri in rows {
		if row.is_sep {
			write_table_border(b, widths, "├", "┼", "┤")
			continue
		}
		is_header := sep_idx > 0 && ri < sep_idx
		fmt.sbprintf(b, "%s│%s", C_DIM, C_RESET)
		for ci := 0; ci < num_cols; ci += 1 {
			cell := ci < len(row.cells) ? row.cells[ci] : ""
			vl := visible_len(cell)
			pad := max(0, widths[ci] - vl)
			lpad := 0
			rpad := pad
			switch aligns[ci] {
			case .Left:
				lpad = 0
				rpad = pad
			case .Right:
				lpad = pad
				rpad = 0
			case .Center:
				lpad = pad / 2
				rpad = pad - lpad
			}
			strings.write_byte(b, ' ')
			for _ in 0 ..< lpad do strings.write_byte(b, ' ')
			if is_header do strings.write_string(b, C_BOLD)
			strings.write_string(b, cell)
			if is_header do strings.write_string(b, C_NO_BOLD)
			for _ in 0 ..< rpad do strings.write_byte(b, ' ')
			fmt.sbprintf(b, " %s│%s", C_DIM, C_RESET)
		}
		strings.write_byte(b, '\n')
	}
	write_table_border(b, widths, "└", "┴", "┘")
}

// render_markdown converts Markdown to clean ANSI-styled terminal output.
render_markdown :: proc(md: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	lines := strings.split_lines(strings.trim_space(md), context.temp_allocator)
	in_code_block := false
	table_buf := make([dynamic]string, 0, 8, context.temp_allocator)

	for line in lines {
		if !in_code_block && is_table_line(line) {
			append(&table_buf, line)
			continue
		}
		if len(table_buf) > 0 {
			render_table_block(&b, table_buf[:])
			clear(&table_buf)
		}
		render_markdown_line(&b, line, &in_code_block)
		strings.write_byte(&b, '\n')
	}

	if len(table_buf) > 0 {
		render_table_block(&b, table_buf[:])
	}
	if in_code_block {
		fmt.sbprintf(&b, "%s╰───────%s\n", C_DIM, C_RESET)
	}

	return strings.to_string(b)
}

@(private = "file")
is_horizontal_rule :: proc(s: string) -> bool {
	if len(s) < 3 do return false
	ch: byte = 0
	count := 0
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b == ' ' || b == '\t' do continue
		if b != '-' && b != '*' && b != '_' do return false
		if ch == 0 do ch = b
		if b != ch do return false
		count += 1
	}
	return count >= 3
}

@(private = "file")
parse_heading :: proc(s: string) -> (level: int, rest: string, ok: bool) {
	i := 0
	for i < len(s) && i < 6 && s[i] == '#' {
		i += 1
	}
	if i == 0 || i >= len(s) || s[i] != ' ' {
		return 0, "", false
	}
	return i, strings.trim_space(s[i + 1:]), true
}

@(private = "file")
parse_ordered_list_prefix :: proc(s: string) -> (delim_end: int, ok: bool) {
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i += 1
	}
	if i == 0 || i + 1 >= len(s) do return 0, false
	if (s[i] == '.' || s[i] == ')') && s[i + 1] == ' ' {
		return i + 1, true
	}
	return 0, false
}

@(private = "file")
is_table_separator :: proc(s: string) -> bool {
	has_dash := false
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '|', ' ', '\t', ':':
		case '-': has_dash = true
		case: return false
		}
	}
	return has_dash
}

@(private = "file")
render_table_separator :: proc(b: ^strings.Builder, s: string) {
	cells := strings.split(s[1:len(s) - 1], "|", context.temp_allocator)
	strings.write_string(b, C_DIM)
	strings.write_string(b, "├")
	for cell, i in cells {
		if i > 0 do strings.write_string(b, "┼")
		w := max(len(strings.trim_space(cell)) + 2, 5)
		for _ in 0 ..< w do strings.write_string(b, "─")
	}
	strings.write_string(b, "┤")
	strings.write_string(b, C_RESET)
}

@(private = "file")
render_table_row :: proc(b: ^strings.Builder, s: string) {
	cells := strings.split(s[1:len(s) - 1], "|", context.temp_allocator)
	fmt.sbprintf(b, "%s│%s", C_DIM, C_RESET)
	for cell in cells {
		strings.write_byte(b, ' ')
		write_inline_md(b, strings.trim_space(cell))
		fmt.sbprintf(b, " %s│%s", C_DIM, C_RESET)
	}
}

@(private = "file")
is_word_byte :: proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

@(private = "file")
write_inline_md :: proc(b: ^strings.Builder, s: string) {
	i := 0
	n := len(s)
	for i < n {
		// Backslash escapes (\*, \`, \_, \\, \[, \])
		if s[i] == '\\' && i + 1 < n {
			next := s[i + 1]
			if next == '*' || next == '`' || next == '_' || next == '\\' || next == '[' || next == ']' || next == '~' {
				strings.write_byte(b, next)
				i += 2
				continue
			}
		}

		// Double-backtick inline code: ``...``
		if i + 1 < n && s[i] == '`' && s[i + 1] == '`' {
			end := strings.index(s[i + 2:], "``")
			if end >= 0 {
				strings.write_string(b, C_CODE_BG)
				strings.write_string(b, strings.trim_space(s[i + 2:i + 2 + end]))
				strings.write_string(b, C_RESET)
				i = i + 4 + end
				continue
			}
		}

		// Single-backtick inline code: `...`
		if s[i] == '`' {
			end := strings.index_byte(s[i + 1:], '`')
			if end >= 0 {
				strings.write_string(b, C_CODE_BG)
				strings.write_string(b, s[i + 1:i + 1 + end])
				strings.write_string(b, C_RESET)
				i = i + 2 + end
				continue
			}
		}

		// Bold + Italic: ***...***
		if i + 2 < n && s[i] == '*' && s[i + 1] == '*' && s[i + 2] == '*' {
			end := strings.index(s[i + 3:], "***")
			if end > 0 {
				strings.write_string(b, C_BOLD)
				strings.write_string(b, C_ITALIC)
				write_inline_md(b, s[i + 3:i + 3 + end])
				strings.write_string(b, C_NO_ITAL)
				strings.write_string(b, C_NO_BOLD)
				i = i + 6 + end
				continue
			}
		}

		// Bold: **...**
		if i + 1 < n && s[i] == '*' && s[i + 1] == '*' {
			end := strings.index(s[i + 2:], "**")
			if end > 0 {
				strings.write_string(b, C_BOLD)
				write_inline_md(b, s[i + 2:i + 2 + end])
				strings.write_string(b, C_NO_BOLD)
				i = i + 4 + end
				continue
			}
		}

		// Bold: __...__ (word-boundary safe so __init__ isn't mangled unless spaced)
		if i + 1 < n && s[i] == '_' && s[i + 1] == '_' && (i == 0 || !is_word_byte(s[i - 1])) {
			end := strings.index(s[i + 2:], "__")
			if end > 0 {
				after := i + 4 + end
				if after >= n || !is_word_byte(s[after]) {
					strings.write_string(b, C_BOLD)
					write_inline_md(b, s[i + 2:i + 2 + end])
					strings.write_string(b, C_NO_BOLD)
					i = after
					continue
				}
			}
		}

		// Strikethrough: ~~...~~
		if i + 1 < n && s[i] == '~' && s[i + 1] == '~' {
			end := strings.index(s[i + 2:], "~~")
			if end > 0 {
				strings.write_string(b, C_STRIKE)
				write_inline_md(b, s[i + 2:i + 2 + end])
				strings.write_string(b, C_NO_STRIKE)
				i = i + 4 + end
				continue
			}
		}

		// Italic: *...*
		if s[i] == '*' && i + 1 < n && s[i + 1] != ' ' && s[i + 1] != '*' {
			end := strings.index_byte(s[i + 1:], '*')
			if end > 0 && s[i + end] != ' ' {
				strings.write_string(b, C_ITALIC)
				write_inline_md(b, s[i + 1:i + 1 + end])
				strings.write_string(b, C_NO_ITAL)
				i = i + 2 + end
				continue
			}
		}

		// Italic: _..._ (word-boundary safe so snake_case_var stays intact!)
		if s[i] == '_' && (i == 0 || !is_word_byte(s[i - 1])) && i + 1 < n && s[i + 1] != ' ' && s[i + 1] != '_' {
			end := strings.index_byte(s[i + 1:], '_')
			if end > 0 && s[i + end] != ' ' {
				after := i + 2 + end
				if after >= n || !is_word_byte(s[after]) {
					strings.write_string(b, C_ITALIC)
					write_inline_md(b, s[i + 1:i + 1 + end])
					strings.write_string(b, C_NO_ITAL)
					i = after
					continue
				}
			}
		}

		// Autolink: <https://...> or <http://...>
		if s[i] == '<' && (strings.has_prefix(s[i + 1:], "https://") || strings.has_prefix(s[i + 1:], "http://")) {
			end := strings.index_byte(s[i + 1:], '>')
			if end > 0 {
				url := s[i + 1:i + 1 + end]
				fmt.sbprintf(b, "%s%s%s%s", C_UNDER, C_CYAN, url, C_RESET)
				i = i + 2 + end
				continue
			}
		}

		// Markdown link: [label](url)
		if s[i] == '[' {
			close_br := strings.index_byte(s[i + 1:], ']')
			if close_br >= 0 {
				after_br := i + 2 + close_br
				if after_br < n && s[after_br] == '(' {
					close_par := strings.index_byte(s[after_br + 1:], ')')
					if close_par >= 0 {
						label := s[i + 1:i + 1 + close_br]
						url := s[after_br + 1:after_br + 1 + close_par]
						fmt.sbprintf(b, "%s%s%s%s %s(%s)%s", C_UNDER, C_CYAN, label, C_RESET, C_DIM, url, C_RESET)
						i = after_br + 2 + close_par
						continue
					}
				}
			}
		}

		strings.write_byte(b, s[i])
		i += 1
	}
}
