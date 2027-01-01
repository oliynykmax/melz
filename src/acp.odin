package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// cmd_acp runs `melz` as an Agent Client Protocol (ACP) JSON-RPC 2.0 stdio server,
// enabling editors (Zed, Neovim, JetBrains, VS Code) to drive the native melz agent loop.
// Supported methods:
//   - initialize
//   - session/new
//   - session/prompt  (streams `session/update` notifications for agent_message_chunk & tool_call)
//   - session/cancel
cmd_acp :: proc(cfg: Config) {
	api_key := ""
	if provider_requires_key(cfg) {
		sec, ok := load_api_key()
		if !ok {
			acp_write_error("null", -32001, "No API key available (configure keyctl, fnox, or key file)")
			os.exit(1)
		}
		api_key = sec.key
	}
	defer if len(api_key) > 0 {
		k := api_key
		wipe_secret(&k)
	}

	http_init()
	defer http_shutdown()

	skills := discover_skills(cfg)
	sessions := make(map[string]^Session)

	line_buf := make([dynamic]byte, 0, 4096)
	chunk: [4096]byte
	for {
		defer free_all(context.temp_allocator)
		n, err := os.read(os.stdin, chunk[:])
		if n > 0 {
			for b in chunk[:n] {
				if b == '\n' {
					line := strings.trim_space(string(line_buf[:]))
					clear(&line_buf)
					if len(line) > 0 {
						acp_handle_line(line, cfg, api_key, skills, &sessions)
					}
				} else if b != '\r' {
					append(&line_buf, b)
				}
			}
		}
		if n <= 0 || err != nil do break
	}
}

@(private = "file")
Acp_Stream_Ctx :: struct {
	session_id: string,
}

@(private = "file")
acp_send_line :: proc(s: string) {
	_, _ = os.write(os.stdout, transmute([]byte)s)
	_, _ = os.write(os.stdout, []byte{'\n'})
}

@(private = "file")
acp_write_result :: proc(id_raw: string, result_json: string) {
	acp_send_line(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, id_raw, result_json))
}

@(private = "file")
acp_write_error :: proc(id_raw: string, code: int, msg: string) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, id_raw, code)
	write_json_string(&b, msg)
	strings.write_string(&b, `}}`)
	acp_send_line(strings.to_string(b))
}

@(private = "file")
acp_notify_text_chunk :: proc(session_id: string, update_kind: string, text: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":`)
	write_json_string(&b, session_id)
	strings.write_string(&b, `,"update":{"sessionUpdate":`)
	write_json_string(&b, update_kind)
	strings.write_string(&b, `,"content":{"type":"text","text":`)
	write_json_string(&b, text)
	strings.write_string(&b, `}}}}`)
	acp_send_line(strings.to_string(b))
}

@(private = "file")
acp_delta_cb :: proc(kind: Stream_Delta_Kind, text: string, ud: rawptr) {
	ctx := cast(^Acp_Stream_Ctx)ud
	if ctx == nil || len(text) == 0 do return
	update_kind := kind == .Reasoning ? "agent_thought_chunk" : "agent_message_chunk"
	acp_notify_text_chunk(ctx.session_id, update_kind, text)
}

@(private = "file")
acp_tool_start_cb :: proc(tc: Tool_Call, ud: rawptr) {
	ctx := cast(^Acp_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":`)
	write_json_string(&b, ctx.session_id)
	strings.write_string(&b, `,"update":{"sessionUpdate":"tool_call","toolCallId":`)
	write_json_string(&b, tc.id)
	strings.write_string(&b, `,"title":`)
	write_json_string(&b, fmt.tprintf("%s: %s", tc.name, extract_tool_label(tc)))
	strings.write_string(&b, `,"status":"in_progress"}}}`)
	acp_send_line(strings.to_string(b))
}

@(private = "file")
acp_tool_end_cb :: proc(tc: Tool_Call, out: string, ud: rawptr) {
	ctx := cast(^Acp_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":`)
	write_json_string(&b, ctx.session_id)
	strings.write_string(&b, `,"update":{"sessionUpdate":"tool_call_update","toolCallId":`)
	write_json_string(&b, tc.id)
	strings.write_string(&b, `,"status":"completed","content":[{"type":"content","content":{"type":"text","text":`)
	write_json_string(&b, out)
	strings.write_string(&b, `}}]}}}`)
	acp_send_line(strings.to_string(b))
}

@(private = "file")
acp_raw_id :: proc(obj: json.Object) -> string {
	val, exists := obj["id"]
	if !exists do return ""
	#partial switch v in val {
	case json.Integer: return fmt.tprintf("%d", int(v))
	case json.Float:   return fmt.tprintf("%d", int(v))
	case json.String:
		b := strings.builder_make(context.temp_allocator)
		write_json_string(&b, string(v))
		return strings.to_string(b)
	}
	return "null"
}

@(private = "file")
acp_extract_prompt_text :: proc(params: json.Object) -> string {
	// ACP `prompt` can be an array of ContentBlocks (`[{"type":"text","text":"..."}]`) or a string
	if s, ok := json_str(params, "prompt"); ok do return s
	if arr, ok := params["prompt"].(json.Array); ok {
		b := strings.builder_make(context.temp_allocator)
		for item in arr {
			if blk, ok_b := item.(json.Object); ok_b {
				if t, ok_t := json_str(blk, "text"); ok_t {
					if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
					strings.write_string(&b, t)
				}
			}
		}
		return strings.to_string(b)
	}
	return ""
}

@(private = "file")
acp_handle_line :: proc(
	line: string,
	cfg: Config,
	api_key: string,
	skills: []Skill,
	sessions: ^map[string]^Session,
) {
	parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if err != .None do return
	obj, is_obj := parsed.(json.Object)
	if !is_obj do return

	id_raw := acp_raw_id(obj)
	method, has_m := json_str(obj, "method")
	if !has_m do return
	params, _ := obj["params"].(json.Object)

	switch method {
	case "initialize":
		acp_write_result(id_raw, `{"protocolVersion":1,"agentInfo":{"name":"melz","version":"0.1.0"},"agentCapabilities":{"loadSession":false}}`)

	case "session/new":
		sys_prompt := build_system_prompt(cfg, skills)
		s := new(Session)
		s^ = new_session(cfg, sys_prompt)
		sessions[s.id] = s
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"sessionId":`)
		write_json_string(&b, s.id)
		strings.write_byte(&b, '}')
		acp_write_result(id_raw, strings.to_string(b))

	case "session/cancel":
		set_turn_cancelled(true)
		if len(id_raw) > 0 do acp_write_result(id_raw, `{}`)

	case "session/prompt":
		sid, ok_sid := json_str(params, "sessionId")
		sess, exists := sessions[sid]
		if !ok_sid || !exists {
			acp_write_error(id_raw, -32602, "Unknown sessionId")
			return
		}
		prompt_text := acp_extract_prompt_text(params)
		if len(prompt_text) == 0 {
			acp_write_error(id_raw, -32602, "Empty prompt")
			return
		}

		ctx := Acp_Stream_Ctx{session_id = sid}
		res := run_agent_turn(sess, api_key, cfg, prompt_text, true, Turn_Hooks{
			userdata      = &ctx,
			on_delta      = acp_delta_cb,
			on_tool_start = acp_tool_start_cb,
			on_tool_end   = acp_tool_end_cb,
		})

		if res.cancelled {
			acp_write_result(id_raw, `{"stopReason":"cancelled"}`)
		} else if !res.ok {
			acp_write_error(id_raw, -32000, res.err)
		} else {
			acp_write_result(id_raw, `{"stopReason":"end_turn"}`)
		}

	case:
		if len(id_raw) > 0 {
			acp_write_error(id_raw, -32601, fmt.tprintf("Method not found: %s", method))
		}
	}
}
