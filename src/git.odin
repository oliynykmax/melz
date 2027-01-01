package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

Git_Snapshot :: struct {
	valid:     bool,
	stash_ref: string, // non-empty if tree was dirty before the turn
	msg_count: int,    // sess.messages length before the turn
}

// git_status_summary returns a compact branch + diff stat string (e.g. "main +12 -3" or "main clean"),
// or "" if the current directory is not inside a git repo.
git_status_summary :: proc(allocator := context.allocator) -> string {
	st, out, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "rev-parse", "--abbrev-ref", "HEAD"}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return ""
	}
	branch := strings.trim_space(string(out))
	if len(branch) == 0 do return ""

	dst, dout, _, derr := os.process_exec(
		os.Process_Desc{command = {"git", "diff", "--numstat"}},
		context.temp_allocator,
	)
	added := 0
	deleted := 0
	if derr == nil && dst.exited && dst.exit_code == 0 {
		for line in strings.split_lines(strings.trim_space(string(dout)), context.temp_allocator) {
			fields := strings.fields(line, context.temp_allocator)
			if len(fields) >= 2 {
				if a, ok := strconv.parse_int(fields[0]); ok do added += a
				if d, ok := strconv.parse_int(fields[1]); ok do deleted += d
			}
		}
	}

	if added == 0 && deleted == 0 {
		return fmt.aprintf("%s clean", branch, allocator = allocator)
	}
	return fmt.aprintf("%s +%d -%d", branch, added, deleted, allocator = allocator)
}

git_diff_stat :: proc(allocator := context.allocator) -> string {
	st, out, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "diff", "--stat"}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return strings.clone("Not a git repository.", allocator)
	}
	s := strings.trim_space(string(out))
	if len(s) == 0 {
		return strings.clone("Working tree clean (no unstaged changes).", allocator)
	}
	return strings.clone(s, allocator)
}

// git_capture_snapshot snapshots tracked changes before an agent turn so /undo can revert them.
git_capture_snapshot :: proc(msg_count: int, allocator := context.allocator) -> Git_Snapshot {
	st, _, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "rev-parse", "--is-inside-work-tree"}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return Git_Snapshot{valid = false, msg_count = msg_count}
	}

	// `git stash create` produces a dangling commit of current dirty state without touching the working tree
	cst, cout, _, cerr := os.process_exec(
		os.Process_Desc{command = {"git", "stash", "create"}},
		context.temp_allocator,
	)
	ref := ""
	if cerr == nil && cst.exited && cst.exit_code == 0 {
		ref = strings.trim_space(string(cout))
	}
	return Git_Snapshot{
		valid     = true,
		stash_ref = strings.clone(ref, allocator),
		msg_count = msg_count,
	}
}

// git_restore_snapshot restores tracked files to the pre-turn snapshot.
git_restore_snapshot :: proc(snap: Git_Snapshot) -> (msg: string, ok: bool) {
	if !snap.valid {
		return "Rolled back conversation turn (not a git repo, files untouched).", true
	}

	// Reset tracked working tree to HEAD first
	st, _, _, err := os.process_exec(
		os.Process_Desc{command = {"git", "checkout", "--", "."}},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return "Warning: git checkout failed while restoring tracked files.", false
	}

	if len(snap.stash_ref) > 0 {
		ast, _, _, aerr := os.process_exec(
			os.Process_Desc{command = {"git", "stash", "apply", "--quiet", snap.stash_ref}},
			context.temp_allocator,
		)
		if aerr != nil || !ast.exited || ast.exit_code != 0 {
			return "Restored HEAD, but could not re-apply pre-turn dirty state cleanly.", false
		}
		return "Reverted last turn's file edits and restored pre-turn working tree.", true
	}

	return "Reverted last turn's file edits (restored clean HEAD).", true
}
