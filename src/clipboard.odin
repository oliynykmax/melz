package main

import "core:encoding/base64"
import "core:fmt"
import "core:os"

// copy_to_clipboard copies text via OSC 52 (works over SSH, tmux, kitty, ghostty, alacritty, iTerm2, WezTerm)
// and also tries local Wayland/X11 clipboard utilities if available.
copy_to_clipboard :: proc(text: string) {
	if len(text) == 0 do return

	// 1. OSC 52 terminal escape sequence
	if os.is_tty(os.stdout) {
		encoded := base64.encode(transmute([]byte)text, base64.ENC_TABLE, context.temp_allocator)
		fmt.printf("\x1b]52;c;%s\x07", encoded)
	}

	// 2. Best-effort local system clipboard (wl-copy / xclip / xsel)
	_ = try_pipe_clipboard({"wl-copy"}, text) ||
		try_pipe_clipboard({"xclip", "-selection", "clipboard"}, text) ||
		try_pipe_clipboard({"xsel", "--clipboard", "--input"}, text)
}

@(private = "file")
try_pipe_clipboard :: proc(cmd: []string, text: string) -> bool {
	in_r, in_w, perr := os.pipe()
	if perr != nil do return false

	p, serr := os.process_start(os.Process_Desc{
		command = cmd,
		stdin   = in_r,
	})
	os.close(in_r)
	if serr != nil {
		os.close(in_w)
		return false
	}
	_, _ = os.write(in_w, transmute([]byte)text)
	os.close(in_w)
	st, werr := os.process_wait(p)
	return werr == nil && st.exited && st.exit_code == 0
}
