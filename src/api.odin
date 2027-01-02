package main

import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:time"

DEEPSEEK_API_URL :: "https://api.deepseek.com/chat/completions"
DEFAULT_MODEL :: "deepseek-flash"
MAX_API_RETRIES :: 4
KEEP_RECENT_TOOL_OUTPUTS :: 6

Tool_Call :: struct {
	id:        string,
	name:      string,
	arguments: string, // raw JSON string from API
}

Message :: struct {
	role:              string, // "system", "user", "assistant", "tool"
	content:           string,
	images:            []Image_Attachment, // attached pictures; sent as data URLs in API mode, metadata in session JSON
	reasoning_content: string, // persisted locally for display/resume; stripped on prior turns when sending to API
	tool_call_id:      string,
	tool_calls:        []Tool_Call,
}

Usage :: struct {
	prompt_tokens:            int,
	completion_tokens:        int,
	total_tokens:             int,
	prompt_cache_hit_tokens:  int,
	prompt_cache_miss_tokens: int,
	cost_usd:                 f64,
}

Chat_Result :: struct {
	message:   Message,
	usage:     Usage,
	err:       string,
	cancelled: bool,
}

Stream_Delta_Kind :: enum {
	Reasoning,
	Content,
}

Stream_Delta_Proc :: proc(kind: Stream_Delta_Kind, text: string, userdata: rawptr)
Log_Proc          :: proc(msg: string, userdata: rawptr)

// write_messages_json is the single canonical serializer for Message slices,
// shared by both API requests (api_format=true, reasoning stripped) and session persistence (api_format=false, reasoning kept).
write_messages_json :: proc(b: ^strings.Builder, messages: []Message, api_format: bool) {
	total_tools := 0
	for m in messages {
		if m.role == "tool" do total_tools += 1
	}

	strings.write_byte(b, '[')
	tool_seen := 0
	for msg, idx in messages {
		if idx > 0 do strings.write_byte(b, ',')
		strings.write_string(b, `{"role":`)
		write_json_string(b, msg.role)

		// Persist reasoning_content locally in sessions, but NEVER echo it to DeepSeek API.
		if !api_format && len(msg.reasoning_content) > 0 {
			strings.write_string(b, `,"reasoning_content":`)
			write_json_string(b, msg.reasoning_content)
		}

		if len(msg.tool_call_id) > 0 {
			strings.write_string(b, `,"tool_call_id":`)
			write_json_string(b, msg.tool_call_id)
		}

		if len(msg.tool_calls) > 0 {
			if len(msg.content) > 0 {
				strings.write_string(b, `,"content":`)
				write_json_string(b, msg.content)
			} else if api_format {
				strings.write_string(b, `,"content":null`)
			} else {
				strings.write_string(b, `,"content":""`)
			}
			strings.write_string(b, `,"tool_calls":[`)
			for tc, ti in msg.tool_calls {
				if ti > 0 do strings.write_byte(b, ',')
				if api_format {
					strings.write_string(b, `{"id":`)
					write_json_string(b, tc.id)
					strings.write_string(b, `,"type":"function","function":{"name":`)
					write_json_string(b, tc.name)
					strings.write_string(b, `,"arguments":`)
					write_json_string(b, tc.arguments)
					strings.write_string(b, `}}`)
				} else {
					strings.write_string(b, `{"id":`)
					write_json_string(b, tc.id)
					strings.write_string(b, `,"name":`)
					write_json_string(b, tc.name)
					strings.write_string(b, `,"arguments":`)
					write_json_string(b, tc.arguments)
					strings.write_byte(b, '}')
				}
			}
			strings.write_byte(b, ']')
		} else if len(msg.images) > 0 {
			if api_format {
				strings.write_string(b, `,"content":[`)
				txt := len(msg.content) > 0 ? msg.content : "Describe the attached image(s)."
				strings.write_string(b, `{"type":"text","text":`)
				write_json_string(b, txt)
				strings.write_byte(b, '}')
				for img in msg.images {
					if data_url, ok := image_to_data_url(img, context.temp_allocator); ok {
						strings.write_string(b, `,{"type":"image_url","image_url":{"url":`)
						write_json_string(b, data_url)
						strings.write_string(b, `}}`)
					} else {
						strings.write_string(b, `,{"type":"text","text":`)
						write_json_string(b, fmt.tprintf("[Image unavailable: %s]", img.label))
						strings.write_byte(b, '}')
					}
				}
				strings.write_byte(b, ']')
			} else {
				strings.write_string(b, `,"content":`)
				write_json_string(b, msg.content)
				strings.write_string(b, `,"images":`)
				write_images_json(b, msg.images)
			}
		} else {
			content_out := msg.content
			if msg.role == "tool" {
				tool_seen += 1
				if (total_tools - tool_seen) >= KEEP_RECENT_TOOL_OUTPUTS && len(msg.content) > 2048 {
					content_out = elide_old_tool_output(msg.content, context.temp_allocator)
				}
			}
			strings.write_string(b, `,"content":`)
			write_json_string(b, content_out)
		}
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

// build_chat_request_json builds an OpenAI-compatible DeepSeek chat completions payload.
build_chat_request_json :: proc(
	model: string,
	effort: string,
	messages: []Message,
	include_tools: bool,
	stream: bool,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)

	strings.write_string(&b, `{"model":`)
	write_json_string(&b, model)

	if stream {
		strings.write_string(&b, `,"stream":true,"stream_options":{"include_usage":true}`)
	}

	if effort == "none" || effort == "off" {
		strings.write_string(&b, `,"thinking":{"type":"disabled"}`)
	} else if len(effort) > 0 {
		strings.write_string(&b, `,"reasoning_effort":`)
		write_json_string(&b, effort)
	}

	strings.write_string(&b, `,"messages":`)
	write_messages_json(&b, messages, true)

	if include_tools {
		strings.write_string(&b, `,"tools":`)
		strings.write_string(&b, TOOLS_SCHEMA_JSON)
	}

	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

elide_old_tool_output :: proc(s: string, allocator := context.allocator) -> string {
	kb := (len(s) + 512) / 1024
	if kb < 1 do kb = 1
	// Preserve log file pointer if present
	if idx := strings.index(s, "[full output: "); idx >= 0 {
		if end := strings.index_byte(s[idx:], ']'); end >= 0 {
			ref := s[idx:idx + end + 1]
			return fmt.aprintf("[older tool output elided: ~%dKB · %s]", kb, ref, allocator = allocator)
		}
	}
	return fmt.aprintf("[older tool output elided: ~%dKB]", kb, allocator = allocator)
}

// write_json_string writes a properly escaped JSON string literal.
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, `\u%04x`, ch)
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
Stream_Tool_Accum :: struct {
	id:   strings.Builder,
	name: strings.Builder,
	args: strings.Builder,
}

@(private = "file")
SSE_Accum :: struct {
	content:   strings.Builder,
	reasoning: strings.Builder,
	tools:     [dynamic]Stream_Tool_Accum,
	usage:     Usage,
	on_delta:  Stream_Delta_Proc,
	userdata:  rawptr,
	got_chunk: bool,
	api_err:   string,
}

@(private = "file")
sse_handle_line :: proc(line: string, userdata: rawptr) {
	acc := cast(^SSE_Accum)userdata
	trimmed := strings.trim_space(line)
	if !strings.has_prefix(trimmed, "data:") {
		return
	}
	payload := strings.trim_space(trimmed[5:])
	if len(payload) == 0 || payload == "[DONE]" {
		return
	}

	parsed, err := json.parse(transmute([]byte)payload, .JSON, false, context.temp_allocator)
	if err != .None do return
	root, is_obj := parsed.(json.Object)
	if !is_obj do return

	if err_val, has_err := root["error"]; has_err {
		acc.api_err = fmt.aprintf("API error: %v", err_val, allocator = context.temp_allocator)
		return
	}

	if u_obj, ok_u := root["usage"].(json.Object); ok_u {
		pt := json_int(u_obj, "prompt_tokens")
		ct := json_int(u_obj, "completion_tokens")
		tt := json_int(u_obj, "total_tokens")
		hit := json_int(u_obj, "prompt_cache_hit_tokens")
		miss := json_int(u_obj, "prompt_cache_miss_tokens")
		if hit == 0 {
			if details, ok_d := u_obj["prompt_tokens_details"].(json.Object); ok_d {
				hit = json_int(details, "cached_tokens")
			}
		}
		if hit > 0 && miss == 0 && pt >= hit {
			miss = pt - hit
		}
		if pt > 0 do acc.usage.prompt_tokens = pt
		if ct > 0 do acc.usage.completion_tokens = ct
		if tt > 0 do acc.usage.total_tokens = tt
		if hit > 0 do acc.usage.prompt_cache_hit_tokens = hit
		if miss > 0 do acc.usage.prompt_cache_miss_tokens = miss
	}

	choices, has_c := root["choices"].(json.Array)
	if !has_c || len(choices) == 0 do return
	c0, ok_c0 := choices[0].(json.Object)
	if !ok_c0 do return
	delta, ok_d := c0["delta"].(json.Object)
	if !ok_d do return

	acc.got_chunk = true

	if r_str, ok_r := delta["reasoning_content"].(json.String); ok_r && len(r_str) > 0 {
		strings.write_string(&acc.reasoning, r_str)
		if acc.on_delta != nil {
			acc.on_delta(.Reasoning, r_str, acc.userdata)
		}
	}

	if c_str, ok_c := delta["content"].(json.String); ok_c && len(c_str) > 0 {
		strings.write_string(&acc.content, c_str)
		if acc.on_delta != nil {
			acc.on_delta(.Content, c_str, acc.userdata)
		}
	}

	if tc_arr, ok_tc := delta["tool_calls"].(json.Array); ok_tc {
		for tc_val in tc_arr {
			tc_obj, ok_o := tc_val.(json.Object)
			if !ok_o do continue
			idx := json_int(tc_obj, "index")
			if idx < 0 do idx = 0
			for len(acc.tools) <= idx {
				append(&acc.tools, Stream_Tool_Accum{
					id   = strings.builder_make(context.temp_allocator),
					name = strings.builder_make(context.temp_allocator),
					args = strings.builder_make(context.temp_allocator),
				})
			}
			t := &acc.tools[idx]
			if id_s, ok_id := tc_obj["id"].(json.String); ok_id && len(id_s) > 0 {
				strings.write_string(&t.id, id_s)
			}
			if fn_obj, ok_fn := tc_obj["function"].(json.Object); ok_fn {
				if n_s, ok_n := fn_obj["name"].(json.String); ok_n && len(n_s) > 0 {
					strings.write_string(&t.name, n_s)
				}
				if a_s, ok_a := fn_obj["arguments"].(json.String); ok_a && len(a_s) > 0 {
					strings.write_string(&t.args, a_s)
				}
			}
		}
	}
}

@(private = "file")
sleep_with_cancel :: proc(ms: int) -> bool {
	elapsed := 0
	for elapsed < ms {
		if is_turn_cancelled() do return false
		step := 100
		if ms - elapsed < step do step = ms - elapsed
		time.sleep(time.Duration(step) * time.Millisecond)
		elapsed += step
	}
	return !is_turn_cancelled()
}

// call_deepseek_stream sends a streaming request to DeepSeek with automatic retries + jittered backoff.
call_deepseek_stream :: proc(
	api_key: string,
	model: string,
	effort: string,
	messages: []Message,
	include_tools: bool,
	on_delta: Stream_Delta_Proc,
	on_log: Log_Proc,
	userdata: rawptr,
	allocator := context.allocator,
) -> Chat_Result {
	req_body := build_chat_request_json(model, effort, messages, include_tools, true, context.temp_allocator)

	for attempt := 0; attempt <= MAX_API_RETRIES; attempt += 1 {
		if is_turn_cancelled() {
			return Chat_Result{cancelled = true, err = strings.clone("Cancelled by user (Ctrl+C)", allocator)}
		}

		acc := SSE_Accum{
			content   = strings.builder_make(context.temp_allocator),
			reasoning = strings.builder_make(context.temp_allocator),
			tools     = make([dynamic]Stream_Tool_Accum, 0, 4, context.temp_allocator),
			on_delta  = on_delta,
			userdata  = userdata,
		}

		resp := http_post_json_stream(DEEPSEEK_API_URL, api_key, req_body, sse_handle_line, &acc, 30, context.temp_allocator)

		if resp.cancelled {
			return Chat_Result{cancelled = true, err = strings.clone("Cancelled by user (Ctrl+C)", allocator)}
		}

		should_retry := false
		err_detail := ""

		if len(resp.err) > 0 {
			err_detail = resp.err
			should_retry = resp.transient && !acc.got_chunk
		} else if resp.status < 200 || resp.status >= 300 {
			err_detail = fmt.tprintf("HTTP %d: %s", resp.status, resp.body)
			should_retry = resp.transient
		} else if len(acc.api_err) > 0 {
			err_detail = acc.api_err
		}

		if len(err_detail) > 0 {
			if should_retry && attempt < MAX_API_RETRIES {
				base_ms := 1000 << uint(attempt) // 1s, 2s, 4s, 8s
				jitter_ms := int(rand.int63_max(500))
				wait_ms := base_ms + jitter_ms
				if on_log != nil {
					on_log(fmt.tprintf("%s[retry %d/%d]%s %s — retrying in %.1fs...",
						C_YELLOW, attempt + 1, MAX_API_RETRIES, C_RESET, err_detail, f64(wait_ms) / 1000.0), userdata)
				}
				if !sleep_with_cancel(wait_ms) {
					return Chat_Result{cancelled = true, err = strings.clone("Cancelled by user (Ctrl+C)", allocator)}
				}
				continue
			}
			return Chat_Result{err = strings.clone(err_detail, allocator)}
		}

		msg := Message{
			role              = strings.clone("assistant", allocator),
			content           = strings.clone(strings.to_string(acc.content), allocator),
			reasoning_content = strings.clone(strings.to_string(acc.reasoning), allocator),
		}

		if len(acc.tools) > 0 {
			calls := make([dynamic]Tool_Call, 0, len(acc.tools), allocator)
			for t in acc.tools {
				name_s := strings.to_string(t.name)
				if len(name_s) == 0 do continue
				append(&calls, Tool_Call{
					id        = strings.clone(strings.to_string(t.id), allocator),
					name      = strings.clone(name_s, allocator),
					arguments = strings.clone(strings.to_string(t.args), allocator),
				})
			}
			msg.tool_calls = calls[:]
		}

		acc.usage.cost_usd = calculate_usage_cost_usd(model, acc.usage, time.now())
		return Chat_Result{
			message = msg,
			usage   = acc.usage,
		}
	}

	return Chat_Result{err = strings.clone("Exceeded max API retries", allocator)}
}

// call_deepseek non-streaming helper (used by compaction) with retries.
call_deepseek :: proc(
	api_key: string,
	model: string,
	effort: string,
	messages: []Message,
	include_tools: bool,
	on_log: Log_Proc = nil,
	userdata: rawptr = nil,
	allocator := context.allocator,
) -> Chat_Result {
	return call_deepseek_stream(api_key, model, effort, messages, include_tools, nil, on_log, userdata, allocator)
}

json_int :: proc(obj: json.Object, key: string) -> int {
	val, exists := obj[key]
	if !exists do return 0
	#partial switch v in val {
	case json.Integer: return int(v)
	case json.Float:   return int(v)
	}
	return 0
}

json_f64 :: proc(obj: json.Object, key: string) -> f64 {
	val, exists := obj[key]
	if !exists do return 0
	#partial switch v in val {
	case json.Float:   return v
	case json.Integer: return f64(v)
	}
	return 0
}

json_bool :: proc(obj: json.Object, key: string, default_val: bool = false) -> bool {
	if v, ok := obj[key]; ok {
		if b, is_b := v.(json.Boolean); is_b do return bool(b)
	}
	return default_val
}

json_str :: proc(obj: json.Object, key: string) -> (string, bool) {
	val, exists := obj[key]
	if !exists do return "", false
	s, ok := val.(json.String)
	return s, ok
}
