package main

import "core:fmt"
import "core:strings"

C_ITALIC   :: "\x1b[3m"
C_UNDER    :: "\x1b[4m"
C_NO_BOLD  :: "\x1b[22m"
C_NO_ITAL  :: "\x1b[23m"
C_CODE_BG  :: "\x1b[38;5;117m"

// render_markdown converts common Markdown syntax to clean ANSI-styled terminal output.
render_markdown :: proc(md: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	lines := strings.split_lines(strings.trim_space(md), context.temp_allocator)

	in_code_block := false

	for line in lines {
		trimmed := strings.trim_space(line)

		// Fenced code blocks
		if strings.has_prefix(trimmed, "```") {
			if !in_code_block {
				in_code_block = true
				lang := strings.trim_space(trimmed[3:])
				if len(lang) > 0 {
					fmt.sbprintf(&b, "%s╭─ %s ─%s\n", C_DIM, lang, C_RESET)
				} else {
					fmt.sbprintf(&b, "%s╭───────%s\n", C_DIM, C_RESET)
				}
			} else {
				in_code_block = false
				fmt.sbprintf(&b, "%s╰───────%s\n", C_DIM, C_RESET)
			}
			continue
		}

		if in_code_block {
			fmt.sbprintf(&b, "%s│%s %s%s%s\n", C_DIM, C_RESET, C_CODE_BG, line, C_RESET)
			continue
		}

		// Horizontal rule
		if trimmed == "---" || trimmed == "***" || trimmed == "___" {
			fmt.sbprintf(&b, "%s────────────────────────────────────────%s\n", C_DIM, C_RESET)
			continue
		}

		// Headings (# / ## / ###)
		if strings.has_prefix(trimmed, "### ") {
			strings.write_string(&b, C_BOLD)
			strings.write_string(&b, C_CYAN)
			write_inline_md(&b, trimmed[4:])
			strings.write_string(&b, C_RESET)
			strings.write_byte(&b, '\n')
			continue
		}
		if strings.has_prefix(trimmed, "## ") {
			strings.write_string(&b, C_BOLD)
			strings.write_string(&b, C_CYAN)
			write_inline_md(&b, trimmed[3:])
			strings.write_string(&b, C_RESET)
			strings.write_byte(&b, '\n')
			continue
		}
		if strings.has_prefix(trimmed, "# ") {
			strings.write_string(&b, C_BOLD)
			strings.write_string(&b, C_UNDER)
			write_inline_md(&b, trimmed[2:])
			strings.write_string(&b, C_RESET)
			strings.write_byte(&b, '\n')
			continue
		}

		// Blockquote
		if strings.has_prefix(trimmed, "> ") {
			fmt.sbprintf(&b, "%s│ %s", C_DIM, C_ITALIC)
			write_inline_md(&b, trimmed[2:])
			strings.write_string(&b, C_RESET)
			strings.write_byte(&b, '\n')
			continue
		}

		// Unordered list items (- / * ) preserving leading indentation
		indent_len := 0
		for indent_len < len(line) && (line[indent_len] == ' ' || line[indent_len] == '\t') {
			indent_len += 1
		}
		rest := line[indent_len:]
		if strings.has_prefix(rest, "- ") || strings.has_prefix(rest, "* ") {
			strings.write_string(&b, line[:indent_len])
			fmt.sbprintf(&b, "%s•%s ", C_CYAN, C_RESET)
			write_inline_md(&b, rest[2:])
			strings.write_byte(&b, '\n')
			continue
		}

		// Normal paragraph line
		write_inline_md(&b, line)
		strings.write_byte(&b, '\n')
	}

	if in_code_block {
		fmt.sbprintf(&b, "%s╰───────%s\n", C_DIM, C_RESET)
	}

	return strings.to_string(b)
}

@(private = "file")
write_inline_md :: proc(b: ^strings.Builder, s: string) {
	i := 0
	n := len(s)
	for i < n {
		// Inline code: `...`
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

		// Bold: **...**
		if i + 1 < n && s[i] == '*' && s[i + 1] == '*' {
			end := strings.index(s[i + 2:], "**")
			if end >= 0 {
				strings.write_string(b, C_BOLD)
				write_inline_md(b, s[i + 2:i + 2 + end])
				strings.write_string(b, C_NO_BOLD)
				i = i + 4 + end
				continue
			}
		}

		// Bold: __...__
		if i + 1 < n && s[i] == '_' && s[i + 1] == '_' {
			end := strings.index(s[i + 2:], "__")
			if end >= 0 {
				strings.write_string(b, C_BOLD)
				write_inline_md(b, s[i + 2:i + 2 + end])
				strings.write_string(b, C_NO_BOLD)
				i = i + 4 + end
				continue
			}
		}

		// Italic: *...* (not followed by space)
		if s[i] == '*' && i + 1 < n && s[i + 1] != ' ' && s[i + 1] != '*' {
			end := strings.index_byte(s[i + 1:], '*')
			if end > 0 && s[i + end] != ' ' {
				strings.write_string(b, C_ITALIC)
				strings.write_string(b, s[i + 1:i + 1 + end])
				strings.write_string(b, C_NO_ITAL)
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
