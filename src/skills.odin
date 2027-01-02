package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Skill :: struct {
	name:        string,
	description: string,
	path:        string,
}

Project_Doc :: struct {
	path:    string,
	content: string,
}

// discover_skills scans global (~/.agents/skills, ~/.config/melz/skills) and workspace
// (.agents/skills, cfg.skills_dir) in ascending priority order so project overrides global.
discover_skills :: proc(cfg: Config, allocator := context.allocator) -> []Skill {
	skills := make([dynamic]Skill, 0, allocator)

	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		agents_global, _ := filepath.join({home, ".agents", "skills"}, context.temp_allocator)
		scan_skills_dir(agents_global, &skills, allocator)
	}
	if home_cfg, err := os.user_config_dir(context.temp_allocator); err == nil {
		global_dir, _ := filepath.join({home_cfg, "melz", "skills"}, context.temp_allocator)
		scan_skills_dir(global_dir, &skills, allocator)
	}

	scan_skills_dir(".agents/skills", &skills, allocator)

	if len(cfg.skills_dir) > 0 {
		scan_skills_dir(cfg.skills_dir, &skills, allocator)
	}

	return skills[:]
}

// discover_project_instructions loads global (~/.agents/AGENTS.md, ~/.config/melz/AGENTS.md)
// then walks up from CWD (stopping at git root or $HOME) for AGENTS.md and CLAUDE.md.
discover_project_instructions :: proc(allocator := context.allocator) -> []Project_Doc {
	docs := make([dynamic]Project_Doc, 0, allocator)
	home := os.get_env("HOME", context.temp_allocator)

	if len(home) > 0 {
		g1, _ := filepath.join({home, ".agents", "AGENTS.md"}, context.temp_allocator)
		append_instruction_file(&docs, g1, allocator)
	}
	if home_cfg, cerr := os.user_config_dir(context.temp_allocator); cerr == nil {
		g2, _ := filepath.join({home_cfg, "melz", "AGENTS.md"}, context.temp_allocator)
		append_instruction_file(&docs, g2, allocator)
	}

	cwd, err := os.get_working_directory(context.temp_allocator)
	if err != nil || len(cwd) == 0 {
		return docs[:]
	}

	candidates := [?]string{"AGENTS.md", "CLAUDE.md"}

	dir := cwd
	for _ in 0 ..< 12 {
		for name in candidates {
			full, _ := filepath.join({dir, name}, context.temp_allocator)
			append_instruction_file(&docs, full, allocator)
		}

		// Stop at git root or $HOME
		git_marker, _ := filepath.join({dir, ".git"}, context.temp_allocator)
		if os.exists(git_marker) || dir == home {
			break
		}
		parent := filepath.dir(dir)
		if parent == dir || len(parent) == 0 {
			break
		}
		dir = parent
	}

	return docs[:]
}

@(private = "file")
append_instruction_file :: proc(docs: ^[dynamic]Project_Doc, path: string, allocator := context.allocator) {
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(data) > 0 {
		content := strings.trim_space(string(data))
		if len(content) > 12_000 {
			content = fmt.tprintf("%s\n... [truncated]", content[:12_000])
		}
		append(docs, Project_Doc{
			path    = strings.clone(path, allocator),
			content = strings.clone(content, allocator),
		})
	}
}

@(private = "file")
scan_skills_dir :: proc(dir: string, out: ^[dynamic]Skill, allocator := context.allocator) {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return
	}

	for entry in entries {
		if entry.type != .Directory do continue
		skill_file, _ := filepath.join({dir, entry.name, "SKILL.md"}, context.temp_allocator)
		data, rerr := os.read_entire_file(skill_file, context.temp_allocator)
		if rerr != nil do continue

		name, desc := parse_skill_frontmatter(string(data), entry.name)
		replaced := false
		for &existing in out {
			if existing.name == name {
				existing.description = strings.clone(desc, allocator)
				existing.path = strings.clone(skill_file, allocator)
				replaced = true
				break
			}
		}
		if !replaced {
			append(out, Skill{
				name        = strings.clone(name, allocator),
				description = strings.clone(desc, allocator),
				path        = strings.clone(skill_file, allocator),
			})
		}
	}
}

@(private = "file")
parse_skill_frontmatter :: proc(text: string, fallback_name: string) -> (name: string, desc: string) {
	name = fallback_name
	desc = ""

	lines := strings.split_lines(text, context.temp_allocator)
	if len(lines) < 3 || strings.trim_space(lines[0]) != "---" {
		return
	}

	for i := 1; i < len(lines); i += 1 {
		line := strings.trim_space(lines[i])
		if line == "---" do break
		if strings.has_prefix(line, "name:") {
			v := strings.trim_space(line[len("name:"):])
			if len(v) > 0 do name = v
		} else if strings.has_prefix(line, "description:") {
			v := strings.trim_space(line[len("description:"):])
			if len(v) > 0 do desc = v
		}
	}
	return
}

// find_skill looks up a discovered skill by name (case-insensitive).
find_skill :: proc(skills: []Skill, name: string) -> (Skill, bool) {
	for s in skills {
		if strings.equal_fold(s.name, name) do return s, true
	}
	return {}, false
}

// expand_skill_invocation turns a human-typed `/skill-name [request]` into a full prompt that embeds the
// skill's SKILL.md. Built-in slash commands always win over skills of the same name.
expand_skill_invocation :: proc(skills: []Skill, input: string, allocator := context.allocator) -> (expanded: string, skill_name: string, ok: bool) {
	if len(input) < 2 || input[0] != '/' do return "", "", false
	body := input[1:]
	name := body
	arg := ""
	if sp := strings.index_any(body, " \t\n"); sp >= 0 {
		name = body[:sp]
		arg = strings.trim_space(body[sp + 1:])
	}
	if is_builtin_slash_cmd(fmt.tprintf("/%s", name)) do return "", "", false
	skill, found := find_skill(skills, name)
	if !found do return "", "", false

	data, rerr := os.read_entire_file(skill.path, context.temp_allocator)
	if rerr != nil do return "", "", false

	request := len(arg) > 0 ? arg : "Apply this skill to the current task."
	out := fmt.aprintf(
		"<skill name=\"%s\" path=\"%s\">\n%s\n</skill>\n\nThe user explicitly invoked the `%s` skill. Follow its instructions above.\n\n%s",
		skill.name, skill.path, strings.trim_space(string(data)), skill.name, request,
		allocator = allocator,
	)
	return out, skill.name, true
}

// build_system_prompt combines cfg.system_prompt, discovered project instructions (AGENTS.md / CLAUDE.md),
// and the discovered skills catalog.
build_system_prompt :: proc(cfg: Config, skills: []Skill, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, cfg.system_prompt)
	strings.write_string(&b, "\n\n## Peer Sessions\nWhen running under the melz daemon, you can inspect or message other active project sessions via bash: `melz peer list` and `melz peer send <session-id-or-project> <message>` (steers running sessions mid-turn or wakes idle sessions).\n")

	docs := discover_project_instructions(context.temp_allocator)
	if len(docs) > 0 {
		strings.write_string(&b, "\n\n## Project Instructions\n")
		for doc in docs {
			fmt.sbprintf(&b, "\n### From `%s`\n%s\n", doc.path, doc.content)
		}
	}

	if len(skills) > 0 {
		strings.write_string(&b, "\n\n## Available Skills\n")
		strings.write_string(&b, "When a skill applies to the user's request, read its SKILL.md via `bash` before proceeding:\n")
		for s in skills {
			if len(s.description) > 0 {
				fmt.sbprintf(&b, "- **%s** (`%s`): %s\n", s.name, s.path, s.description)
			} else {
				fmt.sbprintf(&b, "- **%s** (`%s`)\n", s.name, s.path)
			}
		}
	}

	return strings.to_string(b)
}
