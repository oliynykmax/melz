package main

import js "../vendor/odin-js"

import "core:fmt"
import "core:strings"
import "core:sys/posix"

@(private = "file")
CODEMODE_PRELUDE :: `
const console = {
  log: (...a) => __host_log(a.map(v => typeof v === "string" ? v : JSON.stringify(v)).join(" ")),
  error: (...a) => __host_log("[err] " + a.map(v => typeof v === "string" ? v : JSON.stringify(v)).join(" ")),
  warn: (...a) => __host_log("[warn] " + a.map(v => typeof v === "string" ? v : JSON.stringify(v)).join(" ")),
};

function _parseRpc(raw) {
  let obj;
  try { obj = JSON.parse(raw); } catch { return raw; }
  if (obj && obj.error) throw new Error(typeof obj.error === "string" ? obj.error : JSON.stringify(obj.error));
  if (obj && obj.result !== undefined) return obj.result;
  return obj;
}

const mcp = {
  list: async () => JSON.parse(__host_melz(JSON.stringify(["mcp", "list", "--json"]))),
  tools: async (server) => _parseRpc(__host_melz(JSON.stringify(["mcp", "tools", String(server)]))),
  call: async (server, tool, args = {}) => _parseRpc(__host_melz(JSON.stringify(["mcp", "call", String(server), String(tool), JSON.stringify(args)]))),
  resources: async (server) => _parseRpc(__host_melz(JSON.stringify(["mcp", "resources", String(server)]))),
  readResource: async (server, uri) => _parseRpc(__host_melz(JSON.stringify(["mcp", "read-resource", String(server), String(uri)]))),
};

const subagent = {
  spawn: async (name, task) => __host_melz(JSON.stringify(["subagent", "spawn", String(name), String(task)])),
  send: async (name, message) => __host_melz(JSON.stringify(["subagent", "send", String(name), String(message)])),
  list: async () => __host_melz(JSON.stringify(["subagent", "list"])),
  kill: async (name) => __host_melz(JSON.stringify(["subagent", "kill", String(name)])),
};

const sh = (cmd) => __host_sh(String(cmd));
const shAsync = async (cmd) => __host_sh(String(cmd));

let state = {};
try { state = JSON.parse(__host_read_state()); } catch { state = {}; }
`

run_codemode_worker :: proc() {
	channel := Codemode_Channel{fd = 0}
	if !codemode_limit_worker(.AS, 96 * 1024 * 1024) ||
	   !codemode_limit_worker(.STACK, CODEMODE_STACK_LIMIT) ||
	   !codemode_limit_worker(.CORE, 0) {
		_ = codemode_send(channel, .Error, "Failed to set codemode worker limits")
		return
	}
	when ODIN_OS == .Linux {
		// Linux applies RLIMIT_DATA to both the heap and writable anonymous mappings.
		if !codemode_limit_worker(.DATA, CODEMODE_MEMORY_LIMIT) {
			_ = codemode_send(channel, .Error, "Failed to set codemode worker memory limit")
			return
		}
	}
	kind, code, ok := codemode_receive(channel, context.temp_allocator)
	if !ok || kind != .Eval do return

	rt := js.runtime_create()
	defer js.runtime_destroy(rt)
	js.set_memory_limit(rt, CODEMODE_MEMORY_LIMIT)
	js.set_max_stack_size(rt, CODEMODE_STACK_LIMIT)
	js.set_user_data(rt, &channel)
	js.register_global_fn(rt, "__host_log", codemode_log)
	js.register_global_fn(rt, "__host_sh", codemode_shell)
	js.register_global_fn(rt, "__host_melz", codemode_subprocess)
	js.register_global_fn(rt, "__host_read_state", codemode_read_state)
	js.register_global_fn(rt, "__host_write_state", codemode_write_state)

	if js.is_exception(js.eval(rt, CODEMODE_PRELUDE, "<prelude>")) {
		exception := js.format_exception(rt, js.get_exception(rt))
		_ = codemode_send(channel, .Error, fmt.tprintf("odin-js prelude error: %s", exception))
		return
	}

	script := strings.concatenate({
		"(async () => {\n",
		code,
		"\n})().then(__r => { try { __host_write_state(JSON.stringify(state, null, 2)); } catch {} if (__r !== undefined) console.log(__r); });",
	}, context.temp_allocator)

	result := js.eval(rt, script, "<codemode>")
	if js.is_exception(result) {
		codemode_report_exception(rt, channel, js.get_exception(rt))
		return
	}
	// The engine's collector cannot see values held by Odin callers.
	append(&rt.temp_roots, result)
	if !js.run_pending_jobs(rt) {
		codemode_report_exception(rt, channel, js.get_exception(rt))
		return
	}
	if js.promise_state(result) == .Rejected {
		codemode_report_exception(rt, channel, js.promise_result(result))
		return
	}
	_ = codemode_send(channel, .Done, "")
}

@(private = "file")
codemode_limit_worker :: proc(resource: posix.Resource, cap: posix.rlim_t) -> bool {
	limit: posix.rlimit
	if posix.getrlimit(resource, &limit) != .OK do return false
	limit.rlim_cur = min(limit.rlim_cur, cap)
	limit.rlim_max = min(limit.rlim_max, cap)
	return posix.setrlimit(resource, &limit) == .OK
}

@(private = "file")
codemode_report_exception :: proc(rt: ^js.Runtime, channel: Codemode_Channel, exception: js.Value) {
	append(&rt.temp_roots, exception)
	_ = codemode_send(channel, .Error, js.format_exception(rt, exception))
}

@(private = "file")
codemode_host_request :: proc(rt: ^js.Runtime, kind: Codemode_Message, payload: string) -> js.Value {
	channel := cast(^Codemode_Channel)js.get_user_data(rt)
	if !codemode_send(channel^, kind, payload) {
		return js.throw_internal_error(rt, "codemode host disconnected")
	}
	reply, text, ok := codemode_receive(channel^, context.allocator)
	if !ok do return js.throw_internal_error(rt, "codemode host disconnected")
	defer delete(text)
	if reply == .Error do return js.throw_internal_error(rt, text)
	if reply != .Value do return js.throw_internal_error(rt, "unexpected codemode host reply")
	if kind == .Log || kind == .Write_State do return js.val_undefined()
	return js.new_string(rt, text)
}

@(private = "file")
codemode_log :: proc(rt: ^js.Runtime, this_val: js.Value, args: []js.Value) -> js.Value {
	message := strings.builder_make(context.temp_allocator)
	for arg, i in args {
		if i > 0 do strings.write_byte(&message, ' ')
		strings.write_string(&message, js.to_string(rt, arg))
		if rt.has_exception do return js.val_exception()
	}
	return codemode_host_request(rt, .Log, strings.to_string(message))
}

@(private = "file")
codemode_shell :: proc(rt: ^js.Runtime, this_val: js.Value, args: []js.Value) -> js.Value {
	if len(args) == 0 do return js.new_string(rt, "")
	command := js.to_string(rt, args[0])
	if rt.has_exception do return js.val_exception()
	return codemode_host_request(rt, .Shell, command)
}

@(private = "file")
codemode_subprocess :: proc(rt: ^js.Runtime, this_val: js.Value, args: []js.Value) -> js.Value {
	if len(args) == 0 do return js.new_string(rt, "")
	arguments := js.to_string(rt, args[0])
	if rt.has_exception do return js.val_exception()
	return codemode_host_request(rt, .Melz, arguments)
}

@(private = "file")
codemode_read_state :: proc(rt: ^js.Runtime, this_val: js.Value, args: []js.Value) -> js.Value {
	return codemode_host_request(rt, .Read_State, "")
}

@(private = "file")
codemode_write_state :: proc(rt: ^js.Runtime, this_val: js.Value, args: []js.Value) -> js.Value {
	if len(args) == 0 do return js.val_undefined()
	state := js.to_string(rt, args[0])
	if rt.has_exception do return js.val_exception()
	return codemode_host_request(rt, .Write_State, state)
}
