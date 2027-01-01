package main

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

foreign import qjs {
	"../vendor/quickjs/libqjs.a",
	"system:m",
}

@(private = "file")
JSRuntime :: struct {}
@(private = "file")
JSContext :: struct {}

@(private = "file")
JSValueUnion :: struct #raw_union {
	uint64:  u64,
	float64: f64,
	ptr:     rawptr,
	int32:   i32,
}

@(private = "file")
JSValue :: struct {
	u:   JSValueUnion,
	tag: i64,
}

@(private = "file")
JS_TAG_UNDEFINED :: 3
@(private = "file")
JS_TAG_EXCEPTION :: 6

@(private = "file")
JS_EVAL_TYPE_GLOBAL :: c.int(0)
@(private = "file")
JS_CFUNC_GENERIC :: c.int(0)

@(private = "file")
JSPromiseState :: enum c.int {
	Not_A_Promise = -1,
	Pending       = 0,
	Fulfilled     = 1,
	Rejected      = 2,
}

@(private = "file")
JSCFunction :: #type proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue
@(private = "file")
JSInterruptHandler :: #type proc "c" (rt: ^JSRuntime, opaque: rawptr) -> c.int

@(default_calling_convention = "c")
foreign qjs {
	JS_NewRuntime          :: proc() -> ^JSRuntime ---
	JS_FreeRuntime         :: proc(rt: ^JSRuntime) ---
	JS_SetMemoryLimit      :: proc(rt: ^JSRuntime, limit: c.size_t) ---
	JS_SetMaxStackSize     :: proc(rt: ^JSRuntime, stack_size: c.size_t) ---
	JS_SetInterruptHandler :: proc(rt: ^JSRuntime, cb: JSInterruptHandler, opaque: rawptr) ---

	JS_NewContext          :: proc(rt: ^JSRuntime) -> ^JSContext ---
	JS_FreeContext         :: proc(ctx: ^JSContext) ---
	JS_SetContextOpaque    :: proc(ctx: ^JSContext, opaque: rawptr) ---
	JS_GetContextOpaque    :: proc(ctx: ^JSContext) -> rawptr ---

	JS_GetGlobalObject     :: proc(ctx: ^JSContext) -> JSValue ---
	JS_SetPropertyStr      :: proc(ctx: ^JSContext, this_obj: JSValue, prop: cstring, val: JSValue) -> c.int ---
	JS_GetPropertyStr      :: proc(ctx: ^JSContext, this_obj: JSValue, prop: cstring) -> JSValue ---
	JS_NewCFunction2       :: proc(ctx: ^JSContext, fn: JSCFunction, name: cstring, length: c.int, cproto: c.int, magic: c.int) -> JSValue ---
	JS_NewStringLen        :: proc(ctx: ^JSContext, str1: cstring, len1: c.size_t) -> JSValue ---
	JS_ToCStringLen2       :: proc(ctx: ^JSContext, plen: ^c.size_t, val1: JSValue, cesu8: bool) -> cstring ---
	JS_FreeCString         :: proc(ctx: ^JSContext, ptr: cstring) ---
	JS_FreeValue           :: proc(ctx: ^JSContext, v: JSValue) ---
	JS_GetException        :: proc(ctx: ^JSContext) -> JSValue ---
	JS_ThrowInternalError  :: proc(ctx: ^JSContext, fmt: cstring, #c_vararg args: ..any) -> JSValue ---

	JS_Eval                :: proc(ctx: ^JSContext, input: cstring, input_len: c.size_t, filename: cstring, eval_flags: c.int) -> JSValue ---
	JS_ExecutePendingJob   :: proc(rt: ^JSRuntime, pctx: ^^JSContext) -> c.int ---
	JS_PromiseState        :: proc(ctx: ^JSContext, promise: JSValue) -> JSPromiseState ---
	JS_PromiseResult       :: proc(ctx: ^JSContext, promise: JSValue) -> JSValue ---
}

@(private = "file")
js_undefined :: proc() -> JSValue {
	return JSValue{tag = JS_TAG_UNDEFINED}
}

@(private = "file")
js_is_exception :: proc(v: JSValue) -> bool {
	return i32(v.tag) == JS_TAG_EXCEPTION
}

@(private = "file")
js_to_string :: proc(ctx: ^JSContext, v: JSValue, allocator := context.temp_allocator) -> string {
	slen: c.size_t = 0
	cstr := JS_ToCStringLen2(ctx, &slen, v, false)
	if cstr == nil do return ""
	defer JS_FreeCString(ctx, cstr)
	return strings.clone(string(([^]byte)(cstr)[:slen]), allocator)
}

@(private = "file")
js_new_string :: proc(ctx: ^JSContext, s: string) -> JSValue {
	if len(s) == 0 do return JS_NewStringLen(ctx, "", 0)
	return JS_NewStringLen(ctx, cstring(raw_data(s)), c.size_t(len(s)))
}

@(private = "file")
QJS_Sandbox :: struct {
	out:      strings.Builder,
	deadline: time.Time,
}

@(private = "file")
qjs_interrupt_cb :: proc "c" (rt: ^JSRuntime, opaque: rawptr) -> c.int {
	_ = rt
	context = runtime.default_context()
	if is_turn_cancelled() do return 1
	sb := cast(^QJS_Sandbox)opaque
	if sb != nil && time.diff(time.now(), sb.deadline) <= 0 {
		return 1
	}
	return 0
}

@(private = "file")
qjs_host_log :: proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue {
	_ = this_val
	context = runtime.default_context()
	sb := cast(^QJS_Sandbox)JS_GetContextOpaque(ctx)
	if sb != nil {
		for i := 0; i < int(argc); i += 1 {
			if i > 0 do strings.write_byte(&sb.out, ' ')
			s := js_to_string(ctx, argv[i], context.temp_allocator)
			strings.write_string(&sb.out, s)
		}
		strings.write_byte(&sb.out, '\n')
	}
	return js_undefined()
}

@(private = "file")
qjs_host_sh :: proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue {
	_ = this_val
	context = runtime.default_context()
	if argc < 1 do return js_new_string(ctx, "")
	cmd := js_to_string(ctx, argv[0], context.temp_allocator)
	res := execute_bash(cmd, DEFAULT_BASH_TIMEOUT, context.temp_allocator)
	return js_new_string(ctx, res)
}

@(private = "file")
qjs_host_melz :: proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue {
	_ = this_val
	context = runtime.default_context()
	if argc < 1 do return js_new_string(ctx, "")
	raw_args := js_to_string(ctx, argv[0], context.temp_allocator)

	parsed, perr := json.parse(transmute([]byte)raw_args, .JSON, false, context.temp_allocator)
	if perr != .None {
		return JS_ThrowInternalError(ctx, "invalid melz args JSON")
	}
	arr, ok_a := parsed.(json.Array)
	if !ok_a {
		return JS_ThrowInternalError(ctx, "melz args must be an array")
	}

	melz_bin := os.args[0]
	if len(melz_bin) == 0 do melz_bin = "melz"
	cmd := make([dynamic]string, 0, len(arr) + 1, context.temp_allocator)
	append(&cmd, melz_bin)
	for v in arr {
		if s, ok_s := v.(json.String); ok_s {
			append(&cmd, s)
		}
	}

	st, stdout, stderr, err := os.process_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
	if err != nil {
		return JS_ThrowInternalError(ctx, "failed to invoke melz subprocess")
	}
	if !st.exited || st.exit_code != 0 {
		msg := strings.trim_space(len(stderr) > 0 ? string(stderr) : string(stdout))
		cmsg := strings.clone_to_cstring(msg, context.temp_allocator)
		return JS_ThrowInternalError(ctx, "%s", cmsg)
	}
	return js_new_string(ctx, strings.trim_space(string(stdout)))
}

@(private = "file")
qjs_host_read_state :: proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue {
	_ = this_val
	_ = argc
	_ = argv
	context = runtime.default_context()
	path := melz_path("codemode_state.json", context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return js_new_string(ctx, "{}")
	}
	return js_new_string(ctx, string(data))
}

@(private = "file")
qjs_host_write_state :: proc "c" (ctx: ^JSContext, this_val: JSValue, argc: c.int, argv: [^]JSValue) -> JSValue {
	_ = this_val
	context = runtime.default_context()
	if argc < 1 do return js_undefined()
	raw := js_to_string(ctx, argv[0], context.temp_allocator)
	os.make_directory_all(melz_home_dir(context.temp_allocator))
	_ = os.write_entire_file(melz_path("codemode_state.json", context.temp_allocator), raw)
	return js_undefined()
}

@(private = "file")
qjs_format_exception :: proc(ctx: ^JSContext, exc: JSValue, allocator := context.temp_allocator) -> string {
	msg := js_to_string(ctx, exc, allocator)
	stack_v := JS_GetPropertyStr(ctx, exc, "stack")
	defer JS_FreeValue(ctx, stack_v)
	if i32(stack_v.tag) != JS_TAG_UNDEFINED {
		st := strings.trim_space(js_to_string(ctx, stack_v, context.temp_allocator))
		if len(st) > 0 {
			return fmt.aprintf("%s\n%s", msg, st, allocator = allocator)
		}
	}
	return msg
}

@(private = "file")
QJS_PRELUDE :: `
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

// execute_codemode runs JavaScript inside an embedded, sandboxed QuickJS-NG VM in-process
// (64 MiB RAM cap, 1 MiB stack cap, 120s timeout / Ctrl+C interruptible, no direct FS/network/Node.js).
execute_codemode :: proc(code: string, allocator := context.allocator) -> string {
	rt := JS_NewRuntime()
	if rt == nil {
		return strings.clone("Error: failed to initialize QuickJS runtime", allocator)
	}
	defer JS_FreeRuntime(rt)

	JS_SetMemoryLimit(rt, 64 * 1024 * 1024)
	JS_SetMaxStackSize(rt, 1 * 1024 * 1024)

	ctx := JS_NewContext(rt)
	if ctx == nil {
		return strings.clone("Error: failed to initialize QuickJS context", allocator)
	}
	defer JS_FreeContext(ctx)

	sb := QJS_Sandbox{
		out      = strings.builder_make(context.temp_allocator),
		deadline = time.time_add(time.now(), 120 * time.Second),
	}
	JS_SetContextOpaque(ctx, &sb)
	JS_SetInterruptHandler(rt, qjs_interrupt_cb, &sb)

	global := JS_GetGlobalObject(ctx)
	JS_SetPropertyStr(ctx, global, "__host_log",         JS_NewCFunction2(ctx, qjs_host_log,         "__host_log",         1, JS_CFUNC_GENERIC, 0))
	JS_SetPropertyStr(ctx, global, "__host_sh",          JS_NewCFunction2(ctx, qjs_host_sh,          "__host_sh",          1, JS_CFUNC_GENERIC, 0))
	JS_SetPropertyStr(ctx, global, "__host_melz",        JS_NewCFunction2(ctx, qjs_host_melz,        "__host_melz",        1, JS_CFUNC_GENERIC, 0))
	JS_SetPropertyStr(ctx, global, "__host_read_state",  JS_NewCFunction2(ctx, qjs_host_read_state,  "__host_read_state",  0, JS_CFUNC_GENERIC, 0))
	JS_SetPropertyStr(ctx, global, "__host_write_state", JS_NewCFunction2(ctx, qjs_host_write_state, "__host_write_state", 1, JS_CFUNC_GENERIC, 0))
	JS_FreeValue(ctx, global)

	// Load sandbox prelude
	pre := JS_Eval(ctx, cstring(QJS_PRELUDE), c.size_t(len(QJS_PRELUDE)), "<prelude>", JS_EVAL_TYPE_GLOBAL)
	if js_is_exception(pre) {
		exc := JS_GetException(ctx)
		defer JS_FreeValue(ctx, exc)
		return fmt.aprintf("exit_code: 1\nQuickJS prelude error: %s", qjs_format_exception(ctx, exc), allocator = allocator)
	}
	JS_FreeValue(ctx, pre)

	// Wrap model script in an async IIFE that auto-persists `state` and prints return values
	script_b := strings.builder_make(context.temp_allocator)
	strings.write_string(&script_b, "(async () => {\n")
	strings.write_string(&script_b, code)
	strings.write_string(&script_b, "\n})().then(__r => { try { __host_write_state(JSON.stringify(state, null, 2)); } catch {} if (__r !== undefined) console.log(__r); });")
	script := strings.to_string(script_b)

	val := JS_Eval(ctx, cstring(raw_data(script)), c.size_t(len(script)), "<codemode>", JS_EVAL_TYPE_GLOBAL)
	exit_code := 0
	err_msg := ""

	if js_is_exception(val) {
		exit_code = 1
		exc := JS_GetException(ctx)
		defer JS_FreeValue(ctx, exc)
		err_msg = qjs_format_exception(ctx, exc)
	} else {
		// Pump promise jobs until settled
		for {
			pctx: ^JSContext = nil
			rc := JS_ExecutePendingJob(rt, &pctx)
			if rc < 0 {
				exit_code = 1
				exc := JS_GetException(pctx != nil ? pctx : ctx)
				err_msg = qjs_format_exception(pctx != nil ? pctx : ctx, exc)
				JS_FreeValue(pctx != nil ? pctx : ctx, exc)
				break
			}
			if rc == 0 do break
		}
		if exit_code == 0 && JS_PromiseState(ctx, val) == .Rejected {
			exit_code = 1
			rej := JS_PromiseResult(ctx, val)
			err_msg = qjs_format_exception(ctx, rej)
			JS_FreeValue(ctx, rej)
		}
		JS_FreeValue(ctx, val)
	}

	raw_b := strings.builder_make(context.temp_allocator)
	out_s := strings.to_string(sb.out)
	if len(out_s) > 0 {
		strings.write_string(&raw_b, out_s)
	}
	if len(err_msg) > 0 {
		strings.write_string(&raw_b, "--- error ---\n")
		strings.write_string(&raw_b, err_msg)
		if err_msg[len(err_msg) - 1] != '\n' do strings.write_byte(&raw_b, '\n')
	}

	body := truncate_head_tail(strings.to_string(raw_b), context.temp_allocator)
	return fmt.aprintf("exit_code: %d\n%s", exit_code, body, allocator = allocator)
}
