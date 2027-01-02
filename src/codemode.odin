package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

CODEMODE_MEMORY_LIMIT :: 64 * 1024 * 1024
CODEMODE_STACK_LIMIT  :: 1024 * 1024
CODEMODE_TIMEOUT      :: 120 * time.Second
CODEMODE_WORKER_ARG   :: "--codemode-worker"

@(private = "package")
Codemode_Message :: enum u8 {
	Eval,
	Log,
	Shell,
	Melz,
	Read_State,
	Write_State,
	Value,
	Done,
	Error,
}

@(private = "package")
Codemode_Channel :: struct {
	fd:      posix.FD,
	start:   time.Tick,
	timeout: time.Duration,
}

// Only the JS worker is resource-limited. Host commands run with melz's normal
// environment, limits, and tool permissions.
execute_codemode :: proc(code: string, allocator := context.allocator, timeout := CODEMODE_TIMEOUT) -> string {
	output := strings.builder_make(context.temp_allocator)
	err_msg, failed := codemode_execute(code, &output, timeout).?
	exit_code := 0
	if failed do exit_code = 1
	if len(err_msg) > 0 {
		strings.write_string(&output, "--- error ---\n")
		strings.write_string(&output, err_msg)
		if !strings.has_suffix(err_msg, "\n") do strings.write_byte(&output, '\n')
	}
	body := truncate_head_tail(strings.to_string(output), context.temp_allocator)
	return fmt.aprintf("exit_code: %d\n%s", exit_code, body, allocator = allocator)
}

@(private = "file")
codemode_execute :: proc(code: string, output: ^strings.Builder, timeout: time.Duration) -> Maybe(string) {
	channel := Codemode_Channel{start = time.tick_now(), timeout = timeout}
	if reason := codemode_interrupted(channel); reason != "" do return reason

	sockets: [2]posix.FD
	socket_type := posix.Sock.STREAM
	when ODIN_OS == .Linux {
		socket_type = posix.Sock(c.int(socket_type) | posix.O_CLOEXEC)
	}
	if posix.socketpair(.UNIX, socket_type, posix.Protocol(0), &sockets) != .OK {
		return "Failed to open codemode worker socket"
	}
	channel.fd = sockets[0]
	defer posix.close(channel.fd)
	peer := os.new_file(uintptr(sockets[1]), "codemode worker socket")
	when ODIN_OS != .Linux {
		for fd in sockets {
			if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) == -1 {
				os.close(peer)
				return "Failed to set codemode worker socket flags"
			}
		}
	}
	if posix.fcntl(channel.fd, .SETFL, c.int(posix.O_NONBLOCK)) == -1 {
		os.close(peer)
		return "Failed to set codemode worker socket flags"
	}
	worker, err := os.process_start(os.Process_Desc{
		command = {os.args[0], CODEMODE_WORKER_ARG},
		stdin = peer,
	})
	os.close(peer)
	if err != nil do return fmt.tprintf("Failed to start codemode worker: %v", err)
	defer {
		_ = os.process_kill(worker)
		_, _ = os.process_wait(worker)
	}

	if !codemode_send(channel, .Eval, code) do return codemode_worker_error(channel)
	for {
		kind, text, ok := codemode_receive(channel, context.allocator)
		if !ok do return codemode_worker_error(channel)
		defer delete(text)
		if reason := codemode_interrupted(channel); reason != "" do return reason

		#partial switch kind {
		case .Done:
			return nil
		case .Error:
			return strings.clone(text, context.temp_allocator)
		case .Log:
			if strings.builder_len(output^) + len(text) >= CODEMODE_MEMORY_LIMIT {
				return "Codemode output exceeded the memory limit"
			}
			strings.write_string(output, text)
			strings.write_byte(output, '\n')
		case:
		}

		value, failed := codemode_handle_host(kind, text)
		if !codemode_send(channel, failed ? .Error : .Value, value) {
			return codemode_worker_error(channel)
		}
	}
}

@(private = "file")
codemode_handle_host :: proc(kind: Codemode_Message, payload: string) -> (string, bool) {
	#partial switch kind {
	case .Log:
		return "", false
	case .Shell:
		return execute_bash(payload, DEFAULT_BASH_TIMEOUT, context.temp_allocator), false
	case .Melz:
		return codemode_invoke_melz(payload)
	case .Read_State:
		data, err := os.read_entire_file(melz_path("codemode_state.json", context.temp_allocator), context.temp_allocator)
		return err != nil || len(data) == 0 ? "{}" : string(data), false
	case .Write_State:
		os.make_directory_all(melz_home_dir(context.temp_allocator))
		_ = os.write_entire_file(melz_path("codemode_state.json", context.temp_allocator), payload)
		return "", false
	case:
		return "Unexpected codemode host request", true
	}
}

@(private = "file")
codemode_invoke_melz :: proc(raw_args: string) -> (string, bool) {
	parsed, err := json.parse(transmute([]byte)raw_args, .JSON, false, context.temp_allocator)
	if err != .None do return "invalid melz args JSON", true
	args, ok := parsed.(json.Array)
	if !ok do return "melz args must be an array", true

	command := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
	append(&command, os.args[0] != "" ? os.args[0] : "melz")
	for arg in args {
		if text, is_string := arg.(json.String); is_string do append(&command, text)
	}

	state, stdout, stderr, exec_err := os.process_exec(os.Process_Desc{command = command[:]}, context.temp_allocator)
	if exec_err != nil do return "failed to invoke melz subprocess", true
	if !state.exited || state.exit_code != 0 {
		return strings.trim_space(len(stderr) > 0 ? string(stderr) : string(stdout)), true
	}
	return strings.trim_space(string(stdout)), false
}

@(private = "file")
codemode_worker_error :: proc(channel: Codemode_Channel) -> string {
	if reason := codemode_interrupted(channel); reason != "" do return reason
	return "Codemode worker stopped unexpectedly (engine failure or resource limit)"
}

@(private = "file")
codemode_interrupted :: proc(channel: Codemode_Channel) -> string {
	if channel.timeout == 0 do return ""
	if is_turn_cancelled() do return "InternalError: interrupted (cancelled by user)"
	if time.tick_since(channel.start) >= channel.timeout do return "InternalError: interrupted (timed out)"
	return ""
}

@(private = "file")
Codemode_Header :: struct #packed {
	kind:   Codemode_Message,
	length: u32le,
}

@(private = "package")
codemode_send :: proc(channel: Codemode_Channel, kind: Codemode_Message, payload: string) -> bool {
	if len(payload) > CODEMODE_MEMORY_LIMIT do return false
	header := Codemode_Header{kind, u32le(len(payload))}
	return codemode_transfer(channel, mem.ptr_to_bytes(&header), true) &&
	       codemode_transfer(channel, transmute([]byte)payload, true)
}

@(private = "package")
codemode_receive :: proc(channel: Codemode_Channel, allocator: mem.Allocator) -> (Codemode_Message, string, bool) {
	header: Codemode_Header
	if !codemode_transfer(channel, mem.ptr_to_bytes(&header), false) do return {}, "", false
	if header.length > CODEMODE_MEMORY_LIMIT || header.kind > .Error do return {}, "", false
	payload, err := make([]byte, int(header.length), allocator)
	if err != nil do return {}, "", false
	if !codemode_transfer(channel, payload, false) {
		delete(payload, allocator)
		return {}, "", false
	}
	return header.kind, string(payload), true
}

@(private = "file")
codemode_transfer :: proc(channel: Codemode_Channel, bytes: []byte, sending: bool) -> bool {
	events: posix.Poll_Event = {.OUT} if sending else {.IN}
	poll_fd := posix.pollfd{fd = channel.fd, events = events}
	remaining := bytes
	for len(remaining) > 0 {
		if codemode_interrupted(channel) != "" do return false
		count := posix.send(channel.fd, raw_data(remaining), c.size_t(len(remaining)), {.NOSIGNAL}) if sending else
		         posix.recv(channel.fd, raw_data(remaining), c.size_t(len(remaining)), {})
		if count > 0 {
			remaining = remaining[int(count):]
			continue
		}
		if count == 0 do return false
		err := posix.errno()
		if err == .EINTR do continue
		if err != .EAGAIN && err != .EWOULDBLOCK do return false
		if posix.poll(&poll_fd, 1, 25) < 0 && posix.errno() != .EINTR do return false
	}
	return true
}
