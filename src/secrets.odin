package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

Secret_Source :: enum {
	None,
	Keyring,
	Fnox,
}

Secret_Result :: struct {
	key:    string,
	source: Secret_Source,
}

// load_api_key loads the DeepSeek API key strictly from secure secret backends
// (never environment variables, never plaintext key files on disk):
//   1. Linux kernel keyring (`keyctl search @u user melz_deepseek_key` + `keyctl pipe`)
//   2. `fnox get DEEPSEEK_API_KEY` (if fnox is installed and configured)
load_api_key :: proc(allocator := context.allocator) -> (res: Secret_Result, ok: bool) {
	// 1. Linux kernel keyring (in-memory only, never on disk or env)
	if key, found := load_from_keyctl("melz_deepseek_key", allocator); found {
		return Secret_Result{key = key, source = .Keyring}, true
	}

	// 2. fnox secret manager via pipe (never in env)
	if key, found := load_from_fnox("DEEPSEEK_API_KEY", allocator); found {
		return Secret_Result{key = key, source = .Fnox}, true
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
	case .Keyring: return "linux-keyring (keyctl)"
	case .Fnox:    return "fnox (pipe)"
	case .None:    return "none"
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

print_secret_setup_help :: proc() {
	fmt.eprintln("Error: Could not load DeepSeek API key from any secure source.")
	fmt.eprintln("Supported sources (checked in order; never env vars or plaintext files):")
	fmt.eprintln("  1. Linux kernel keyring:  keyctl session - bash -c 'keyctl link @u @s && read -rs KEY && KID=$(printf \"%s\" \"$KEY\" | keyctl padd user melz_deepseek_key @u) && keyctl setperm \"$KID\" 0x3f3f0000'")
	fmt.eprintln("  2. fnox secret manager:   fnox set DEEPSEEK_API_KEY")
}
