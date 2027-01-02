package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// init.odin implements `/init`: scan the current project and scaffold an AGENTS.md
// with the context an agent needs (stack, layout, build/test commands, conventions).
// Generation is deterministic and offline — no model call, no tokens spent.

@(private)
INIT_SKIP_DIRS := [?]string{
	".git", ".hg", ".svn", "node_modules", "vendor", "third_party", "dist", "build",
	"target", ".venv", "venv", "__pycache__", ".cache", "obj", "bin", "out",
	".idea", ".vscode", ".next", ".nuxt", ".svelte-kit", ".direnv", ".zig-cache",
	"zig-out", ".tox", ".mypy_cache", ".pytest_cache", ".gradle", ".terraform",
}

@(private)
Init_Ext_Lang :: struct {
	ext:  string,
	lang: string,
}

@(private)
INIT_EXT_LANG := [?]Init_Ext_Lang{
	{".odin", "Odin"},       {".go", "Go"},         {".rs", "Rust"},
	{".py", "Python"},       {".ts", "TypeScript"}, {".tsx", "TypeScript"},
	{".js", "JavaScript"},   {".jsx", "JavaScript"}, {".mjs", "JavaScript"},
	{".c", "C"},             {".h", "C/C++"},       {".cc", "C++"},
	{".cpp", "C++"},         {".hpp", "C++"},       {".java", "Java"},
	{".kt", "Kotlin"},       {".rb", "Ruby"},       {".php", "PHP"},
	{".cs", "C#"},           {".swift", "Swift"},   {".zig", "Zig"},
	{".lua", "Lua"},         {".sh", "Shell"},      {".sql", "SQL"},
	{".ex", "Elixir"},       {".exs", "Elixir"},    {".html", "HTML"},
	{".css", "CSS"},         {".vue", "Vue"},       {".svelte", "Svelte"},
}

@(private)
Init_Count :: struct {
	name:  string,
	count: int,
}

@(private)
Init_Cmd :: struct {
	label: string,
	cmd:   string,
}

// ---- filesystem helpers -----------------------------------------------------

@(private)
init_path :: proc(root: string, name: string, allocator := context.temp_allocator) -> string {
	p, _ := filepath.join({root, name}, allocator)
	return p
}

@(private)
init_has :: proc(root: string, name: string) -> bool {
	return os.exists(init_path(root, name))
}

@(private)
init_base_name :: proc(p: string) -> string {
	q := strings.trim_right(p, "/")
	if i := strings.last_index(q, "/"); i >= 0 {
		return q[i + 1:]
	}
	return q
}

// init_project_root returns the git toplevel for the working directory, or the
// working directory itself when it is not inside a repository.
init_project_root :: proc(allocator := context.allocator) -> string {
	st, out, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "rev-parse", "--show-toplevel"}},
		allocator,
	)
	if err == nil && st.exited && st.exit_code == 0 {
		if top := strings.trim_space(string(out)); len(top) > 0 {
			return strings.clone(top, allocator)
		}
	}
	if cwd, cerr := os.get_working_directory(allocator); cerr == nil && len(cwd) > 0 {
		return strings.clone(cwd, allocator)
	}
	return strings.clone(".", allocator)
}

// ---- scanning ---------------------------------------------------------------

@(private)
init_lang_for_ext :: proc(ext: string, allocator := context.temp_allocator) -> string {
	if len(ext) < 2 do return ""
	e := strings.to_lower(ext, allocator)
	for m in INIT_EXT_LANG {
		if m.ext == e do return m.lang
	}
	return ""
}

@(private)
init_bump :: proc(counts: ^[dynamic]Init_Count, name: string, allocator := context.temp_allocator) {
	for &c in counts^ {
		if c.name == name {
			c.count += 1
			return
		}
	}
	append(counts, Init_Count{name = strings.clone(name, allocator), count = 1})
}

// init_collect_files returns paths relative to `root`. Inside a git repository it
// asks git for tracked files, so build artifacts and ignored paths never pollute
// the scan; otherwise it walks the tree, skipping vendor/cache directories.
@(private)
init_collect_files :: proc(root: string, allocator := context.temp_allocator) -> []string {
	st, out, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "ls-files"}, working_dir = root},
		allocator,
	)
	files := make([dynamic]string, 0, 64, allocator)
	if err == nil && st.exited && st.exit_code == 0 {
		for line in strings.split_lines(string(out), allocator) {
			s := strings.trim_space(line)
			if len(s) > 0 do append(&files, s)
		}
		if len(files) > 0 do return files[:]
	}
	init_walk_files(root, "", 0, &files, allocator)
	return files[:]
}

@(private)
init_walk_files :: proc(root: string, rel: string, depth: int, files: ^[dynamic]string, allocator := context.temp_allocator) {
	if depth > 4 do return
	dir := len(rel) == 0 ? root : init_path(root, rel, allocator)
	entries, err := os.read_all_directory_by_path(dir, allocator)
	if err != nil do return
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		child := len(rel) == 0 ? e.name : fmt.aprintf("%s/%s", rel, e.name, allocator = allocator)
		if e.type == .Directory {
			if slice.contains(INIT_SKIP_DIRS[:], e.name) do continue
			init_walk_files(root, child, depth + 1, files, allocator)
			continue
		}
		append(files, child)
	}
}

// init_skip_path reports whether a relative path sits inside a hidden or
// vendored directory, which shouldn't skew the language mix.
@(private)
init_skip_path :: proc(rel: string) -> bool {
	rest := rel
	for {
		slash := strings.index(rest, "/")
		if slash < 0 do return false
		dir := rest[:slash]
		if strings.has_prefix(dir, ".") do return true
		if slice.contains(INIT_SKIP_DIRS[:], dir) do return true
		rest = rest[slash + 1:]
	}
}

@(private)
init_count_langs :: proc(files: []string, counts: ^[dynamic]Init_Count, allocator := context.temp_allocator) {
	for f in files {
		if init_skip_path(f) do continue
		if lang := init_lang_for_ext(filepath.ext(f), allocator); len(lang) > 0 {
			init_bump(counts, lang, allocator)
		}
	}
}

@(private)
init_count_ext :: proc(files: []string, ext: string) -> int {
	n := 0
	for f in files {
		if init_skip_path(f) do continue
		if filepath.ext(f) == ext do n += 1
	}
	return n
}

// ---- metadata extraction ----------------------------------------------------

// init_readme reads README title and opening paragraph.
@(private)
init_readme :: proc(root: string, allocator := context.temp_allocator) -> (title: string, summary: string) {
	names := [?]string{"README.md", "README", "readme.md", "Readme.md"}
	data: []byte
	found := false
	for n in names {
		if !init_has(root, n) do continue
		d, err := os.read_entire_file(init_path(root, n), allocator)
		if err != nil do continue
		data, found = d, true
		break
	}
	if !found do return "", ""

	para := make([dynamic]string, 0, 3, allocator)
	collecting := false
	for raw in strings.split_lines(string(data), allocator) {
		line := strings.trim_space(raw)
		if len(title) == 0 {
			if strings.has_prefix(line, "# ") {
				title = strings.clone(strings.trim_space(line[2:]), allocator)
				continue
			}
			continue
		}
		if len(line) == 0 {
			if len(para) > 0 do break
			continue
		}
		// skip badges, code fences, headings, lists, tables, HTML
		if strings.has_prefix(line, "#") || strings.has_prefix(line, "[![") ||
		   strings.has_prefix(line, "```") || strings.has_prefix(line, "-") ||
		   strings.has_prefix(line, "*") || strings.has_prefix(line, "|") ||
		   strings.has_prefix(line, ">") || strings.has_prefix(line, "<") {
			if len(para) > 0 do break
			continue
		}
		collecting = true
		append(&para, line)
		if len(para) >= 3 do break
	}
	_ = collecting
	if len(para) > 0 {
		summary = strings.clone(strings.join(para[:], " ", allocator), allocator)
	}
	return title, summary
}

// init_pkg_scripts extracts the keys of the "scripts" object in a package.json.
@(private)
init_pkg_scripts :: proc(pkg_json: string, allocator := context.temp_allocator) -> []string {
	scripts := make([dynamic]string, 0, 8, allocator)
	data, err := os.read_entire_file(pkg_json, allocator)
	if err != nil do return scripts[:]
	text := string(data)
	idx := strings.index(text, "\"scripts\"")
	if idx < 0 do return scripts[:]
	rest := text[idx + len("\"scripts\""):]
	open := strings.index(rest, "{")
	if open < 0 do return scripts[:]
	rest = rest[open + 1:]

	depth := 1
	i := 0
	for i < len(rest) && depth > 0 {
		c := rest[i]
		switch c {
		case '{':
			depth += 1
			i += 1
		case '}':
			depth -= 1
			i += 1
		case '"':
			j := i + 1
			for j < len(rest) && rest[j] != '"' {
				if rest[j] == '\\' do j += 1
				j += 1
			}
			if j >= len(rest) do break
			key := rest[i + 1:j]
			i = j + 1
			if depth == 1 {
				k := i
				for k < len(rest) && (rest[k] == ' ' || rest[k] == '\t') do k += 1
				if k < len(rest) && rest[k] == ':' {
					append(&scripts, key)
				}
			}
		case:
			i += 1
		}
	}
	return scripts[:]
}

// init_read_targets extracts `name:` targets from a Makefile or Justfile.
@(private)
init_read_targets :: proc(path: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	data, err := os.read_entire_file(path, allocator)
	if err != nil do return out[:]
	for raw in strings.split_lines(string(data), allocator) {
		if len(raw) == 0 do continue
		if raw[0] == ' ' || raw[0] == '\t' || raw[0] == '#' || raw[0] == '.' do continue
		colon := strings.index(raw, ":")
		if colon <= 0 do continue
		if strings.index(raw, "=") >= 0 do continue
		name := strings.trim_space(raw[:colon])
		if len(name) == 0 do continue
		if strings.index_any(name, " \t$()") >= 0 do continue
		if slice.contains(out[:], name) do continue
		append(&out, name)
	}
	return out[:]
}

// init_odin_build_cases extracts the sub-commands of a build.odin driver
// (`case "build", "release":` -> "build").
@(private)
init_odin_build_cases :: proc(path: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	data, err := os.read_entire_file(path, allocator)
	if err != nil do return out[:]
	for raw in strings.split_lines(string(data), allocator) {
		line := strings.trim_space(raw)
		if !strings.has_prefix(line, "case ") do continue
		rest := strings.trim_space(line[len("case "):])
		first := ""
		i := 0
		for i < len(rest) {
			if rest[i] == '"' {
				j := i + 1
				for j < len(rest) && rest[j] != '"' do j += 1
				first = rest[i + 1:j]
				break
			}
			i += 1
		}
		if len(first) == 0 do continue
		if slice.contains(out[:], first) do continue
		append(&out, first)
	}
	return out[:]
}

@(private)
init_indent_of :: proc(line: string) -> int {
	for i in 0 ..< len(line) {
		if line[i] != ' ' && line[i] != '\t' do return i
	}
	return len(line)
}

// init_push_cmd records a shell command line from CI config, dropping shell noise.
@(private)
init_push_cmd :: proc(out: ^[dynamic]string, line: string, allocator := context.temp_allocator) {
	s := strings.trim_space(line)
	if len(s) == 0 || strings.has_prefix(s, "#") do return
	noise := [?]string{"if ", "then", "else", "fi", "for ", "done", "echo ", "exit", "elif ", "esac", "return", "set -", "true", "false", "while "}
	for n in noise {
		if s == strings.trim_right(n, " ") || strings.has_prefix(s, n) do return
	}
	// bare variable assignment (FOO=...) is not a command worth documenting
	first := s
	if sp := strings.index_any(s, " \t"); sp > 0 do first = s[:sp]
	if eq := strings.index(first, "="); eq > 0 do return
	s = strings.trim_right(s, "\\")
	s = strings.trim_space(s)
	if len(s) == 0 do return
	if slice.contains(out[:], s) do return
	append(out, s)
}

// init_extract_run_lines pulls the shell commands out of a CI config, handling
// both inline `run: cmd` and indented `run: |` blocks.
@(private)
init_extract_run_lines :: proc(text: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 6, allocator)
	lines := strings.split_lines(text, allocator)
	i := 0
	for i < len(lines) {
		line := lines[i]
		trimmed := strings.trim_space(line)
		rest := ""
		if strings.has_prefix(trimmed, "run:") {
			rest = strings.trim_space(trimmed[len("run:"):])
		} else if strings.has_prefix(trimmed, "- run:") {
			rest = strings.trim_space(trimmed[len("- run:"):])
		} else {
			i += 1
			continue
		}
		block := len(rest) == 0 || strings.has_prefix(rest, "|") || strings.has_prefix(rest, ">")
		if !block {
			init_push_cmd(&out, strings.trim(rest, "\"'"), allocator)
			i += 1
			continue
		}
		indent := init_indent_of(line)
		pending := strings.builder_make(allocator)
		defer strings.builder_destroy(&pending)
		i += 1
		for i < len(lines) {
			l := lines[i]
			t := strings.trim_space(l)
			if len(t) == 0 {
				i += 1
				continue
			}
			if init_indent_of(l) <= indent do break
			if strings.has_suffix(t, "\\") {
				strings.write_string(&pending, strings.trim_space(t[:len(t) - 1]))
				strings.write_byte(&pending, ' ')
				i += 1
				continue
			}
			if strings.builder_len(pending) > 0 {
				strings.write_string(&pending, t)
				init_push_cmd(&out, strings.to_string(pending), allocator)
				strings.builder_reset(&pending)
			} else {
				init_push_cmd(&out, t, allocator)
			}
			i += 1
		}
	}
	return out[:]
}

@(private)
init_find_value :: proc(text: string, key: string, allocator := context.temp_allocator) -> string {
	for raw in strings.split_lines(text, allocator) {
		line := strings.trim_space(raw)
		if !strings.has_prefix(line, key) do continue
		rest := strings.trim_space(line[len(key):])
		if !strings.has_prefix(rest, "=") do continue
		return strings.trim_space(rest[1:])
	}
	return ""
}

@(private)
init_title :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	first := true
	for r in s {
		if r == '-' || r == '_' {
			strings.write_byte(&b, ' ')
			first = true
			continue
		}
		if first && r >= 'a' && r <= 'z' {
			strings.write_rune(&b, r - 32)
		} else {
			strings.write_rune(&b, r)
		}
		first = false
	}
	return strings.to_string(b)
}

@(private)
init_clip :: proc(s: string, max: int, allocator := context.temp_allocator) -> string {
	if len(s) <= max do return s
	return fmt.aprintf("%s…", s[:max], allocator = allocator)
}

// ---- command detection ------------------------------------------------------

init_detect_commands :: proc(root: string, files: []string, allocator := context.allocator) -> []Init_Cmd {
	out := make([dynamic]Init_Cmd, 0, 8, allocator)
	add :: proc(out: ^[dynamic]Init_Cmd, label: string, cmd: string, allocator := context.allocator) {
		for c in out^ do if c.cmd == cmd do return
		append(out, Init_Cmd{label = strings.clone(label, allocator), cmd = strings.clone(cmd, allocator)})
	}

	// Odin
	if init_has(root, "build.odin") {
		for name in init_odin_build_cases(init_path(root, "build.odin"), allocator) {
			add(&out, init_title(name, allocator), fmt.aprintf("odin run build.odin -file -- %s", name, allocator = allocator), allocator)
		}
	} else if init_count_ext(files, ".odin") > 0 {
		target := init_has(root, "src") ? "src" : "."
		add(&out, "Build", fmt.aprintf("odin build %s", target, allocator = allocator), allocator)
		add(&out, "Test", fmt.aprintf("odin test %s", target, allocator = allocator), allocator)
	}

	// Node / JS
	if init_has(root, "package.json") {
		pm := "npm"
		switch {
		case init_has(root, "pnpm-lock.yaml"): pm = "pnpm"
		case init_has(root, "yarn.lock"):      pm = "yarn"
		case init_has(root, "bun.lockb") || init_has(root, "bun.lock"): pm = "bun"
		}
		scripts := init_pkg_scripts(init_path(root, "package.json"), allocator)
		pref := [?]string{"build", "test", "lint", "format", "typecheck", "dev", "start"}
		added := 0
		for want in pref {
			if added >= 6 do break
			if slice.contains(scripts, want) {
				add(&out, init_title(want, allocator), fmt.aprintf("%s run %s", pm, want, allocator = allocator), allocator)
				added += 1
			}
		}
		for s in scripts {
			if added >= 6 do break
			if slice.contains(pref[:], s) do continue
			add(&out, init_title(s, allocator), fmt.aprintf("%s run %s", pm, s, allocator = allocator), allocator)
			added += 1
		}
		if added == 0 {
			add(&out, "Install", fmt.aprintf("%s install", pm, allocator = allocator), allocator)
		}
	}

	// Rust
	if init_has(root, "Cargo.toml") {
		add(&out, "Build", "cargo build", allocator)
		add(&out, "Test", "cargo test", allocator)
		add(&out, "Lint", "cargo clippy --all-targets", allocator)
	}

	// Go
	if init_has(root, "go.mod") {
		add(&out, "Build", "go build ./...", allocator)
		add(&out, "Test", "go test ./...", allocator)
		add(&out, "Vet", "go vet ./...", allocator)
	}

	// Python
	if init_has(root, "pyproject.toml") || init_has(root, "setup.py") ||
	   init_has(root, "requirements.txt") || init_has(root, "pytest.ini") {
		add(&out, "Test", "pytest", allocator)
		if init_has(root, "pyproject.toml") do add(&out, "Install", "pip install -e .", allocator)
	}

	// CMake / Zig
	if init_has(root, "CMakeLists.txt") {
		add(&out, "Build", "cmake -B build && cmake --build build", allocator)
	}
	if init_has(root, "build.zig") {
		add(&out, "Build", "zig build", allocator)
		add(&out, "Test", "zig build test", allocator)
	}

	// Justfile (recipes reuse Makefile syntax)
	justfile := ""
	if init_has(root, "Justfile") do justfile = "Justfile"
	if init_has(root, "justfile") do justfile = "justfile"
	if len(justfile) > 0 {
		n := 0
		for r in init_read_targets(init_path(root, justfile), allocator) {
			if n >= 5 do break
			add(&out, init_title(r, allocator), fmt.aprintf("just %s", r, allocator = allocator), allocator)
			n += 1
		}
	}

	// Makefile
	makefile := ""
	if init_has(root, "Makefile") do makefile = "Makefile"
	if init_has(root, "makefile") do makefile = "makefile"
	if len(makefile) > 0 {
		targets := init_read_targets(init_path(root, makefile), allocator)
		pref := [?]string{"build", "test", "check", "lint", "fmt", "format", "run", "install"}
		n := 0
		for want in pref {
			if n >= 5 do break
			if slice.contains(targets, want) {
				add(&out, init_title(want, allocator), fmt.aprintf("make %s", want, allocator = allocator), allocator)
				n += 1
			}
		}
	}

	return out[:]
}

// ---- markdown generation ----------------------------------------------------

init_generate :: proc(root: string, notes: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)

	name := init_base_name(root)
	title, summary := init_readme(root, allocator)

	fmt.sbprintf(&b, "# AGENTS.md\n\n")
	if len(summary) > 0 {
		fmt.sbprintf(&b, "%s\n\n", summary)
	}
	strings.write_string(&b, "<!-- Generated by `melz /init` from a scan of this repository. Edit freely: melz loads this file automatically. -->\n\n")

	// --- Project ---
	strings.write_string(&b, "## Project\n\n")
	name_line := len(title) > 0 ? title : name
	fmt.sbprintf(&b, "- **Name:** %s\n", name_line)

	repo_files := init_collect_files(root, allocator)
	counts := make([dynamic]Init_Count, 0, 8, allocator)
	init_count_langs(repo_files, &counts, allocator)
	slice.sort_by(counts[:], proc(a, b: Init_Count) -> bool {
		if a.count != b.count do return a.count > b.count
		return a.name < b.name
	})
	if len(counts) > 0 {
		fmt.sbprintf(&b, "- **Primary language:** %s (%d files)\n", counts[0].name, counts[0].count)
		if len(counts) > 1 {
			also := strings.builder_make(allocator)
			limit := min(len(counts), 4)
			for i in 1 ..< limit {
				if i > 1 do strings.write_string(&also, ", ")
				fmt.sbprintf(&also, "%s (%d)", counts[i].name, counts[i].count)
			}
			fmt.sbprintf(&b, "- **Also present:** %s\n", strings.to_string(also))
		}
	}
	if init_has(root, "Cargo.toml")   do strings.write_string(&b, "- **Manifest:** `Cargo.toml`\n")
	if init_has(root, "go.mod")       do strings.write_string(&b, "- **Manifest:** `go.mod`\n")
	if init_has(root, "package.json") do strings.write_string(&b, "- **Manifest:** `package.json`\n")
	if init_has(root, "pyproject.toml") do strings.write_string(&b, "- **Manifest:** `pyproject.toml`\n")
	if init_has(root, "build.odin")   do strings.write_string(&b, "- **Manifest:** `build.odin` (Odin build driver)\n")
	strings.write_byte(&b, '\n')

	// --- Layout ---
	{
		dir_files := make([dynamic]string, 0, 8, allocator)
		dir_counts := make([dynamic]int, 0, 8, allocator)
		root_files := make([dynamic]string, 0, 8, allocator)
		for f in repo_files {
			slash := strings.index(f, "/")
			if slash < 0 {
				append(&root_files, f)
				continue
			}
			dir := f[:slash]
			if strings.has_prefix(dir, ".") do continue
			idx := -1
			for d, i in dir_files {
				if d == dir {
					idx = i
					break
				}
			}
			if idx < 0 {
				append(&dir_files, dir)
				append(&dir_counts, 1)
			} else {
				dir_counts[idx] += 1
			}
		}
		if len(dir_files) + len(root_files) > 0 {
			strings.write_string(&b, "## Layout\n\n")
			shown := 0
			for d, i in dir_files {
				if shown >= 10 do break
				fmt.sbprintf(&b, "- `%s/` (%d files)\n", d, dir_counts[i])
				shown += 1
			}
			slice.sort(root_files[:])
			for f in root_files {
				if shown >= 18 do break
				fmt.sbprintf(&b, "- `%s`\n", f)
				shown += 1
			}
			strings.write_byte(&b, '\n')
		}
	}

	// --- Commands ---
	cmds := init_detect_commands(root, repo_files, allocator)
	if len(cmds) > 0 {
		strings.write_string(&b, "## Commands\n\n")
		for c in cmds {
			fmt.sbprintf(&b, "- **%s:** `%s`\n", c.label, c.cmd)
		}
		strings.write_byte(&b, '\n')
	}

	// --- CI ---
	ci := make([dynamic]string, 0, 4, allocator)
	wf_dir := init_path(root, ".github/workflows")
	if wf, werr := os.read_all_directory_by_path(wf_dir, allocator); werr == nil {
		for e in wf {
			if e.type != .Regular do continue
			data, rerr := os.read_entire_file(e.fullpath, allocator)
			if rerr != nil do continue
			duh := init_extract_run_lines(string(data), allocator)
			if len(duh) == 0 do continue
			joined := strings.builder_make(allocator)
			limit := min(len(duh), 4)
			for i in 0 ..< limit {
				if i > 0 do strings.write_string(&joined, ", ")
				fmt.sbprintf(&joined, "`%s`", init_clip(duh[i], 80, allocator))
			}
			append(&ci, fmt.aprintf("- `.github/workflows/%s`: %s", e.name, strings.to_string(joined), allocator = allocator))
		}
	}
	if len(ci) > 0 {
		strings.write_string(&b, "## CI\n\n")
		for line in ci do fmt.sbprintf(&b, "%s\n", line)
		strings.write_byte(&b, '\n')
	}

	// --- Conventions ---
	conv := make([dynamic]string, 0, 6, allocator)
	if init_has(root, ".editorconfig") {
		data, err := os.read_entire_file(init_path(root, ".editorconfig"), allocator)
		if err == nil {
			text := string(data)
			style := init_find_value(text, "indent_style", allocator)
			size := init_find_value(text, "indent_size", allocator)
			line := "- Indentation: "
			if len(style) > 0 {
				line = fmt.tprintf("- Indentation: `%s`", style)
				if style == "space" && len(size) > 0 {
					line = fmt.tprintf("%s (size %s)", line, size)
				}
				line = fmt.tprintf("%s — see `.editorconfig`", line)
			} else {
				line = "- Editor settings live in `.editorconfig`"
			}
			append(&conv, line)
		}
	}
	formatters := [?]string{"odinfmt.json", "rustfmt.toml", ".prettierrc", ".prettierrc.json", "ruff.toml", ".clang-format", "biome.json", ".swiftformat"}
	found_fmt := make([dynamic]string, 0, 4, allocator)
	for f in formatters {
		if init_has(root, f) do append(&found_fmt, fmt.tprintf("`%s`", f))
	}
	if len(found_fmt) > 0 {
		append(&conv, fmt.tprintf("- Formatter config: %s", strings.join(found_fmt[:], ", ", allocator)))
	}
	licenses := [?]string{"LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING"}
	for l in licenses {
		if init_has(root, l) {
			append(&conv, fmt.tprintf("- License: see `%s`", l))
			break
		}
	}
	if init_has(root, "CONTRIBUTING.md") {
		append(&conv, "- Contribution rules: see `CONTRIBUTING.md`")
	}
	if gi, gerr := os.read_entire_file(init_path(root, ".gitignore"), allocator); gerr == nil {
		text := string(gi)
		if strings.index(text, ".env") >= 0 || strings.index(text, "key") >= 0 {
			append(&conv, "- Secrets (`.env`, key files) are gitignored — never commit credentials.")
		}
	}
	if len(conv) > 0 {
		strings.write_string(&b, "## Conventions\n\n")
		for line in conv do fmt.sbprintf(&b, "%s\n", line)
		strings.write_byte(&b, '\n')
	}

	// --- Working agreements ---
	strings.write_string(&b, "## Working agreements\n\n")
	test_cmd := ""
	for c in cmds {
		if c.label == "Test" {
			test_cmd = c.cmd
			break
		}
	}
	if len(test_cmd) > 0 {
		fmt.sbprintf(&b, "- Run `%s` after changes; don't claim something works without it.\n", test_cmd)
	}
	strings.write_string(&b, "- Read a file before editing it, and keep every diff scoped to the task at hand.\n")
	strings.write_string(&b, "- Reuse the helpers and patterns already in this repo before adding dependencies or new abstractions.\n")
	strings.write_string(&b, "- Don't commit, push, or rewrite history unless the user asks for it.\n")
	strings.write_string(&b, "- Report what was not verified instead of guessing.\n")

	if len(notes) > 0 {
		strings.write_string(&b, "\n## Notes\n\n")
		fmt.sbprintf(&b, "%s\n", notes)
	}

	return strings.to_string(b)
}

// ---- writer -----------------------------------------------------------------

// init_scaffold writes AGENTS.md at `root` unless one already exists (force overrides).
init_scaffold :: proc(root: string, force: bool, notes: string, allocator := context.allocator) -> (path: string, wrote: bool, msg: string) {
	target := init_path(root, "AGENTS.md", allocator)
	if os.exists(target) && !force {
		return target, false, fmt.aprintf("AGENTS.md already exists in %s — use `/init --force` to overwrite it.", init_base_name(root), allocator = allocator)
	}
	md := init_generate(root, notes, allocator)
	if werr := os.write_entire_file(target, md); werr != nil {
		return target, false, fmt.aprintf("Could not write %s: %v", target, werr, allocator = allocator)
	}
	lines := strings.count(md, "\n")
	return target, true, fmt.aprintf("Wrote %s (%d lines). melz loads it automatically from now on.", target, lines, allocator = allocator)
}
