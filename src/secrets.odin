package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

Secret_Source :: enum {
	None,
	Keyring,
	Fnox,
	Config_File,
	Local_File,
}

Secret_Result :: struct {
	key:    string,
	source: Secret_Source,
}

// load_api_key loads the DeepSeek API key without ever reading environment variables.
// Order of precedence:
//   1. Linux kernel keyring (`keyctl search @u user melz_deepseek_key` + `keyctl pipe`)
//   2. `fnox get DEEPSEEK_API_KEY` (if fnox is installed and configured)
//   3. `~/.config/melz/deepseek.key` (recommended chmod 600)
//   4. `./deepseek_key` (local dev fallback)
load_api_key :: proc(allocator := context.allocator) -> (res: Secret_Result, ok: bool) {
	// 1. Linux kernel keyring (in-memory only, never on disk or env)
	if key, found := load_from_keyctl("melz_deepseek_key", allocator); found {
		return Secret_Result{key = key, source = .Keyring}, true
	}

	// 2. fnox secret manager via pipe (never in env)
	if key, found := load_from_fnox("DEEPSEEK_API_KEY", allocator); found {
		return Secret_Result{key = key, source = .Fnox}, true
	}

	// 3. ~/.config/melz/deepseek.key
	if home, err := os.user_config_dir(context.temp_allocator); err == nil {
		cfg_path, _ := filepath.join({home, "melz", "deepseek.key"}, context.temp_allocator)
		if key, found := load_from_file(cfg_path, allocator); found {
			return Secret_Result{key = key, source = .Config_File}, true
		}
	}

	// 4. ./deepseek_key fallback
	if key, found := load_from_file("deepseek_key", allocator); found {
		return Secret_Result{key = key, source = .Local_File}, true
	}

	return {}, false
}

// wipe_secret zeroes the underlying bytes of a secret string before freeing it.
wipe_secret :: proc(s: ^string, allocator := context.allocator) {
	if len(s^) == 0 {
		return
	}
	raw := transmute([]byte)s^
	mem.zero(raw_data(raw), len(raw))
	delete(s^, allocator)
	s^ = ""
}

secret_source_label :: proc(src: Secret_Source) -> string {
	switch src {
	case .Keyring:     return "linux-keyring (keyctl)"
	case .Fnox:        return "fnox (pipe)"
	case .Config_File: return "~/.config/melz/deepseek.key"
	case .Local_File:  return "./deepseek_key (plaintext fallback)"
	case .None:        return "none"
	}
	return "unknown"
}

@(private = "file")
load_from_keyctl :: proc(name: string, allocator := context.allocator) -> (string, bool) {
	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc{command = {"keyctl", "search", "@u", "user", name}},
		context.temp_allocator,
	)
	_ = stderr
	if err != nil || !state.exited || state.exit_code != 0 {
		return "", false
	}
	key_id := strings.trim_space(string(stdout))
	if len(key_id) == 0 {
		return "", false
	}

	pstate, pstdout, pstderr, perr := os.process_exec(
		os.Process_Desc{command = {"keyctl", "pipe", key_id}},
		context.temp_allocator,
	)
	_ = pstderr
	if perr != nil || !pstate.exited || pstate.exit_code != 0 {
		return "", false
	}
	val := strings.trim_space(string(pstdout))
	if len(val) == 0 {
		return "", false
	}
	defer mem.zero(raw_data(pstdout), len(pstdout))
	return strings.clone(val, allocator), true
}

@(private = "file")
load_from_fnox :: proc(name: string, allocator := context.allocator) -> (string, bool) {
	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc{command = {"fnox", "get", name}},
		context.temp_allocator,
	)
	_ = stderr
	if err != nil || !state.exited || state.exit_code != 0 {
		return "", false
	}
	val := strings.trim_space(string(stdout))
	if len(val) == 0 {
		return "", false
	}
	defer mem.zero(raw_data(stdout), len(stdout))
	return strings.clone(val, allocator), true
}

@(private = "file")
load_from_file :: proc(path: string, allocator := context.allocator) -> (string, bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return "", false
	}
	defer mem.zero(raw_data(data), len(data))

	val := strings.trim_space(string(data))
	if len(val) == 0 {
		return "", false
	}
	return strings.clone(val, allocator), true
}

print_secret_setup_help :: proc() {
	fmt.eprintln("Error: Could not load DeepSeek API key from any secure source.")
	fmt.eprintln("Supported sources (checked in order, never via env vars):")
	fmt.eprintln("  1. Linux kernel keyring:  keyctl session - bash -c 'keyctl link @u @s && KID=$(tr -d \"\\n\" < deepseek_key | keyctl padd user melz_deepseek_key @u) && keyctl setperm \"$KID\" 0x3f3f0000'")
	fmt.eprintln("  2. fnox secret manager:   fnox set DEEPSEEK_API_KEY")
	fmt.eprintln("  3. Config key file:       mkdir -p ~/.config/melz && chmod 600 ~/.config/melz/deepseek.key")
	fmt.eprintln("  4. Local fallback file:   ./deepseek_key")
}
