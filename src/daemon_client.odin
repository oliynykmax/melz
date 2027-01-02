package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Daemon_Info :: struct {
	pid:      int,
	sessions: int,
	uptime_s: int,
	model:    string,
}

@(private = "file")
parse_session_usage_obj :: proc(obj: json.Object) -> Session_Usage {
	return Session_Usage{
		total_prompt_tokens     = json_int(obj, "total_prompt_tokens"),
		total_cache_hit_tokens  = json_int(obj, "total_cache_hit_tokens"),
		total_cache_miss_tokens = json_int(obj, "total_cache_miss_tokens"),
		total_completion_tokens = json_int(obj, "total_completion_tokens"),
		total_tokens            = json_int(obj, "total_tokens"),
		total_cost_usd          = json_f64(obj, "total_cost_usd"),
		last_prompt_tokens      = json_int(obj, "last_prompt_tokens"),
		api_calls               = json_int(obj, "api_calls"),
		tool_calls              = json_int(obj, "tool_calls"),
		compactions             = json_int(obj, "compactions"),
	}
}

daemon_ping :: proc(sock_path: string, allocator := context.temp_allocator) -> (Daemon_Info, bool) {
	fd, ok := unix_socket_connect(sock_path, 800)
	if !ok do return {}, false
	defer c_close(fd)

	if !unix_write_line(fd, `{"op":"ping"}`) do return {}, false
	line, ok_r := unix_read_line(fd, context.temp_allocator)
	if !ok_r do return {}, false

	parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if err != .None do return {}, false
	obj, ok_o := parsed.(json.Object)
	if !ok_o do return {}, false
	typ, _ := json_str(obj, "type")
	if typ != "pong" do return {}, false

	model, _ := json_str(obj, "model")
	return Daemon_Info{
		pid      = json_int(obj, "pid"),
		sessions = json_int(obj, "sessions"),
		uptime_s = json_int(obj, "uptime_s"),
		model    = strings.clone(model, allocator),
	}, true
}

daemon_shutdown :: proc(sock_path: string) -> bool {
	fd, ok := unix_socket_connect(sock_path, 1000)
	if !ok do return false
	defer c_close(fd)
	if !unix_write_line(fd, `{"op":"shutdown"}`) do return false
	_, _ = unix_read_line(fd, context.temp_allocator)
	return true
}

daemon_send_steer :: proc(sock_path: string, session_id: string, text: string) -> bool {
	fd, ok := unix_socket_connect(sock_path, 800)
	if !ok do return false
	defer c_close(fd)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"steer","session_id":`)
	write_json_string(&b, session_id)
	strings.write_string(&b, `,"text":`)
	write_json_string(&b, text)
	strings.write_byte(&b, '}')
	if !unix_write_line(fd, strings.to_string(b)) do return false
	_, _ = unix_read_line(fd, context.temp_allocator)
	return true
}

daemon_send_cancel :: proc(sock_path: string, session_id: string) -> bool {
	fd, ok := unix_socket_connect(sock_path, 800)
	if !ok do return false
	defer c_close(fd)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"cancel","session_id":`)
	write_json_string(&b, session_id)
	strings.write_byte(&b, '}')
	if !unix_write_line(fd, strings.to_string(b)) do return false
	_, _ = unix_read_line(fd, context.temp_allocator)
	return true
}

daemon_compact :: proc(
	sock_path: string,
	sess: ^Session,
	focus: string,
	allocator := context.temp_allocator,
) -> (Compact_Result, bool) {
	fd, ok := unix_socket_connect(sock_path, 120_000)
	if !ok do return {}, false
	defer c_close(fd)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"compact","session_id":`)
	write_json_string(&b, sess.id)
	strings.write_string(&b, `,"focus":`)
	write_json_string(&b, focus)
	strings.write_byte(&b, '}')
	if !unix_write_line(fd, strings.to_string(b)) do return {}, false

	line, ok_r := unix_read_line(fd, context.temp_allocator)
	if !ok_r do return {}, false

	parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if err != .None do return {}, false
	obj, ok_o := parsed.(json.Object)
	if !ok_o do return {}, false

	if !json_bool(obj, "ok", false) {
		e, _ := json_str(obj, "error")
		return Compact_Result{err = strings.clone(e, allocator)}, true
	}
	if su, ok_su := obj["session_usage"].(json.Object); ok_su {
		sess.usage = parse_session_usage_obj(su)
	}
	return Compact_Result{
		steps          = json_int(obj, "steps"),
		before_tokens  = json_int(obj, "before_tokens"),
		after_tokens   = json_int(obj, "after_tokens"),
		summary_tokens = json_int(obj, "summary_tokens"),
		elapsed        = time.Duration(json_int(obj, "elapsed_ms")) * time.Millisecond,
		checkpoint     = json_int(obj, "checkpoint"),
	}, true
}

@(private = "file")
Client_Ctrl_Watcher :: struct {
	sock_path:  string,
	session_id: string,
	hooks:      Turn_Hooks,
	done:       bool,
	mu:         sync.Mutex,
}

@(private = "file")
client_ctrl_watcher_proc :: proc(w: ^Client_Ctrl_Watcher) {
	defer free_all(context.temp_allocator)
	cancel_sent := false
	for {
		sync.mutex_lock(&w.mu)
		is_done := w.done
		sync.mutex_unlock(&w.mu)
		if is_done do break

		if !cancel_sent && is_turn_cancelled() {
			cancel_sent = true
			_ = daemon_send_cancel(w.sock_path, w.session_id)
		}
		if w.hooks.drain_steer != nil {
			steers := w.hooks.drain_steer(w.hooks.userdata)
			for sm in steers {
				_ = daemon_send_steer(w.sock_path, w.session_id, sm)
			}
		}
		time.sleep(80 * time.Millisecond)
	}
}

// daemon_run_turn streams an agent turn through the background daemon and dispatches all events
// into the caller's Turn_Hooks. Returns (result, true) if handled by the daemon, or ({}, false)
// if the daemon could not be reached.
daemon_run_turn :: proc(
	sock_path: string,
	sess: ^Session,
	cfg: Config,
	user_input: string,
	save_on_finish: bool,
	hooks: Turn_Hooks,
) -> (Turn_Result, bool) {
	// Persist local session before handing off if it hasn't been saved yet so daemon can load it seamlessly
	if save_on_finish {
		save_session(sess, cfg)
	}

	fd, ok := unix_socket_connect(sock_path, 0)
	if !ok do return {}, false
	defer c_close(fd)
	unix_socket_set_rcvtimeo(fd, 0) // blocking read while turn streams

	set_turn_cancelled(false)
	defer {
		set_turn_cancelled(false)
		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"turn","session_id":`)
	write_json_string(&b, sess.id)
	strings.write_string(&b, `,"input":`)
	write_json_string(&b, user_input)
	strings.write_string(&b, `,"model":`)
	write_json_string(&b, sess.model)
	strings.write_string(&b, `,"effort":`)
	write_json_string(&b, sess.effort)
	fmt.sbprintf(&b, `,"save":%v}}`, save_on_finish)

	if !unix_write_line(fd, strings.to_string(b)) do return {}, false

	watcher := Client_Ctrl_Watcher{
		sock_path  = sock_path,
		session_id = sess.id,
		hooks      = hooks,
	}
	wt := thread.create_and_start_with_poly_data(&watcher, client_ctrl_watcher_proc)
	defer {
		sync.mutex_lock(&watcher.mu)
		watcher.done = true
		sync.mutex_unlock(&watcher.mu)
		if wt != nil {
			thread.join(wt)
			thread.destroy(wt)
		}
	}

	for {
		line, ok_r := unix_read_line(fd, context.temp_allocator)
		if !ok_r {
			return Turn_Result{ok = false, err = "lost connection to melz daemon"}, true
		}
		if len(line) == 0 do continue

		parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
		if err != .None do continue
		obj, ok_o := parsed.(json.Object)
		if !ok_o do continue

		typ, _ := json_str(obj, "type")
		switch typ {
		case "delta":
			if hooks.on_delta != nil {
				kind_s, _ := json_str(obj, "kind")
				txt, _ := json_str(obj, "text")
				k: Stream_Delta_Kind = kind_s == "reasoning" ? .Reasoning : .Content
				hooks.on_delta(k, txt, hooks.userdata)
			}
		case "status":
			if hooks.on_status != nil {
				txt, _ := json_str(obj, "text")
				hooks.on_status(txt, hooks.userdata)
			}
		case "clear_stream":
			if hooks.on_clear_stream != nil {
				hooks.on_clear_stream(hooks.userdata)
			}
		case "log":
			if hooks.on_log != nil {
				txt, _ := json_str(obj, "text")
				hooks.on_log(txt, hooks.userdata)
			}
		case "assistant":
			if hooks.on_assistant_msg != nil {
				content, _ := json_str(obj, "content")
				reasoning, _ := json_str(obj, "reasoning")
				hooks.on_assistant_msg(Message{
					role              = "assistant",
					content           = content,
					reasoning_content = reasoning,
				}, hooks.userdata)
			}
		case "tool_start":
			if hooks.on_tool_start != nil {
				id, _ := json_str(obj, "id")
				name, _ := json_str(obj, "name")
				args, _ := json_str(obj, "arguments")
				hooks.on_tool_start(Tool_Call{id = id, name = name, arguments = args}, hooks.userdata)
			}
		case "tool_end":
			if hooks.on_tool_end != nil {
				id, _ := json_str(obj, "id")
				name, _ := json_str(obj, "name")
				args, _ := json_str(obj, "arguments")
				out, _ := json_str(obj, "output")
				hooks.on_tool_end(Tool_Call{id = id, name = name, arguments = args}, out, hooks.userdata)
			}
		case "error":
			emsg, _ := json_str(obj, "error")
			return Turn_Result{ok = false, err = strings.clone(emsg)}, true
		case "done":
			if sid, ok_sid := json_str(obj, "session_id"); ok_sid && len(sid) > 0 && sid != sess.id {
				sess.id = strings.clone(sid)
			}
			if su, ok_su := obj["session_usage"].(json.Object); ok_su {
				sess.usage = parse_session_usage_obj(su)
			}
			u := Usage{}
			if uo, ok_u := obj["usage"].(json.Object); ok_u {
				u.prompt_tokens = json_int(uo, "prompt_tokens")
				u.completion_tokens = json_int(uo, "completion_tokens")
				u.total_tokens = json_int(uo, "total_tokens")
				u.cost_usd = json_f64(uo, "cost_usd")
			}
			content, _ := json_str(obj, "content")
			err_s, _ := json_str(obj, "err")
			return Turn_Result{
				ok        = json_bool(obj, "ok", false),
				cancelled = json_bool(obj, "cancelled", false),
				content   = strings.clone(content),
				err       = strings.clone(err_s),
				usage     = u,
			}, true
		}
	}
}
