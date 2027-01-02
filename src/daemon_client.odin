package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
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

Active_Session_Info :: struct {
	id:           string,
	project_path: string,
	busy:         bool,
	status:       string,
	msg_count:    int,
}

@(private = "file")
g_turn_detached: bool

set_turn_detached :: proc(v: bool) {
	sync.atomic_store(&g_turn_detached, v)
}

is_turn_detached :: proc() -> bool {
	return sync.atomic_load(&g_turn_detached)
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

daemon_list_active :: proc(sock_path: string, allocator := context.temp_allocator) -> ([]Active_Session_Info, bool) {
	fd, ok := unix_socket_connect(sock_path, 800)
	if !ok do return nil, false
	defer c_close(fd)

	if !unix_write_line(fd, `{"op":"list_active"}`) do return nil, false
	line, ok_r := unix_read_line(fd, context.temp_allocator)
	if !ok_r do return nil, false

	parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if err != .None do return nil, false
	obj, ok_o := parsed.(json.Object)
	if !ok_o do return nil, false
	arr, ok_a := obj["sessions"].(json.Array)
	if !ok_a do return nil, true

	out := make([dynamic]Active_Session_Info, 0, len(arr), allocator)
	for item in arr {
		so, ok_s := item.(json.Object)
		if !ok_s do continue
		id, _ := json_str(so, "id")
		proj, _ := json_str(so, "project_path")
		st, _ := json_str(so, "status")
		append(&out, Active_Session_Info{
			id           = strings.clone(id, allocator),
			project_path = strings.clone(proj, allocator),
			busy         = json_bool(so, "busy", false),
			status       = strings.clone(st, allocator),
			msg_count    = json_int(so, "msg_count"),
		})
	}
	return out[:], true
}

daemon_peer_send :: proc(
	sock_path: string,
	from_id: string,
	target: string,
	message: string,
	allocator := context.temp_allocator,
) -> (delivered: string, target_id: string, err_msg: string) {
	fd, ok := unix_socket_connect(sock_path, 1500)
	if !ok do return "", "", strings.clone("melz daemon is not running (start with: melz service start)", allocator)
	defer c_close(fd)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"peer_send","from":`)
	write_json_string(&b, from_id)
	strings.write_string(&b, `,"target":`)
	write_json_string(&b, target)
	strings.write_string(&b, `,"message":`)
	write_json_string(&b, message)
	strings.write_byte(&b, '}')
	if !unix_write_line(fd, strings.to_string(b)) {
		return "", "", strings.clone("failed writing to daemon", allocator)
	}

	line, ok_r := unix_read_line(fd, context.temp_allocator)
	if !ok_r do return "", "", strings.clone("no response from daemon", allocator)

	parsed, perr := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if perr != .None do return "", "", strings.clone("invalid response from daemon", allocator)
	obj, ok_o := parsed.(json.Object)
	if !ok_o do return "", "", strings.clone("invalid response from daemon", allocator)

	typ, _ := json_str(obj, "type")
	if typ != "ok" {
		e, _ := json_str(obj, "error")
		return "", "", strings.clone(len(e) > 0 ? e : "peer_send failed", allocator)
	}
	del, _ := json_str(obj, "delivered")
	tid, _ := json_str(obj, "target_id")
	return strings.clone(del, allocator), strings.clone(tid, allocator), ""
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
	stream_fd:  c.int,
	hooks:      Turn_Hooks,
	done:       bool,
	mu:         sync.Mutex,
}

@(private = "file")
client_ctrl_watcher_proc :: proc(w: ^Client_Ctrl_Watcher) {
	defer free_all(context.temp_allocator)
	cancel_sent := false
	detach_sent := false
	for {
		sync.mutex_lock(&w.mu)
		is_done := w.done
		sync.mutex_unlock(&w.mu)
		if is_done do break

		if !detach_sent && is_turn_detached() {
			detach_sent = true
			// Unblock client reader immediately without cancelling the daemon's running turn
			_ = c_shutdown(w.stream_fd, 2)
			break
		}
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

@(private = "file")
daemon_pump_stream :: proc(
	sock_path: string,
	fd: c.int,
	sess: ^Session,
	hooks: Turn_Hooks,
) -> Turn_Result {
	set_turn_cancelled(false)
	set_turn_detached(false)
	defer {
		set_turn_cancelled(false)
		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
	}

	watcher := Client_Ctrl_Watcher{
		sock_path  = sock_path,
		session_id = sess.id,
		stream_fd  = fd,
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
			if is_turn_detached() {
				return Turn_Result{ok = true}
			}
			return Turn_Result{ok = false, err = "lost connection to melz daemon"}
		}
		if len(line) == 0 do continue

		parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
		if err != .None do continue
		obj, ok_o := parsed.(json.Object)
		if !ok_o do continue

		typ, _ := json_str(obj, "type")
		switch typ {
		case "idle":
			if su, ok_su := obj["session_usage"].(json.Object); ok_su {
				sess.usage = parse_session_usage_obj(su)
			}
			return Turn_Result{ok = true}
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
			return Turn_Result{ok = false, err = strings.clone(emsg)}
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
			}
		}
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
	project_path: string = "",
	images: []Image_Attachment = nil,
) -> (Turn_Result, bool) {
	if save_on_finish {
		save_session(sess, cfg)
	}

	fd, ok := unix_socket_connect(sock_path, 0)
	if !ok do return {}, false
	defer c_close(fd)
	unix_socket_set_rcvtimeo(fd, 0)

	proj := project_path
	if len(proj) == 0 {
		if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
			proj = cwd
		}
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
	strings.write_string(&b, `,"project_path":`)
	write_json_string(&b, proj)
	if len(images) > 0 {
		strings.write_string(&b, `,"images":`)
		write_images_json(&b, images)
	}
	fmt.sbprintf(&b, `,"save":%v}}`, save_on_finish)

	if !unix_write_line(fd, strings.to_string(b)) do return {}, false
	return daemon_pump_stream(sock_path, fd, sess, hooks), true
}

// daemon_attach subscribes to an already-running session on the daemon and streams its live output.
daemon_attach :: proc(
	sock_path: string,
	sess: ^Session,
	hooks: Turn_Hooks,
) -> bool {
	fd, ok := unix_socket_connect(sock_path, 0)
	if !ok do return false
	defer c_close(fd)
	unix_socket_set_rcvtimeo(fd, 0)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":"attach","session_id":`)
	write_json_string(&b, sess.id)
	strings.write_byte(&b, '}')
	if !unix_write_line(fd, strings.to_string(b)) do return false

	_ = daemon_pump_stream(sock_path, fd, sess, hooks)
	return true
}

// cmd_peer implements `melz peer <list|send>` for inter-session communication across running sessions.
cmd_peer :: proc(args: []string) {
	sock := daemon_socket_path(context.temp_allocator)
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" {
		fmt.println("Usage:")
		fmt.println("  melz peer list                           List active sessions on the melz daemon")
		fmt.println("  melz peer send <session|project> <msg>   Send a message to another session (steers if running, wakes if idle)")
		return
	}

	switch args[0] {
	case "list":
		items, ok := daemon_list_active(sock, context.temp_allocator)
		if !ok {
			fmt.eprintln("Error: melz daemon is not running (start with: melz service start)")
			os.exit(1)
		}
		if len(items) == 0 {
			fmt.println("No active sessions on daemon.")
			return
		}
		for s in items {
			proj := len(s.project_path) > 0 ? filepath.base(s.project_path) : "(scratch)"
			state := s.busy ? fmt.tprintf("%srunning%s", C_GREEN, C_RESET) : fmt.tprintf("%sidle%s", C_DIM, C_RESET)
			if len(s.status) > 0 && s.busy {
				fmt.printf("  %-18s  %-16s  %s  (%d msgs · %s)\n", s.id, proj, state, s.msg_count, s.status)
			} else {
				fmt.printf("  %-18s  %-16s  %s  (%d msgs)\n", s.id, proj, state, s.msg_count)
			}
		}

	case "send":
		if len(args) < 3 {
			fmt.eprintln("Usage: melz peer send <session-id|project-name> <message>")
			os.exit(1)
		}
		target := args[1]
		msg := strings.join(args[2:], " ", context.temp_allocator)
		from_id := os.get_env("MELZ_SESSION_ID", context.temp_allocator)
		delivered, target_id, err := daemon_peer_send(sock, from_id, target, msg, context.temp_allocator)
		if len(err) > 0 {
			fmt.eprintf("Error: %s\n", err)
			os.exit(1)
		}
		fmt.printf("Delivered to %s (%s).\n", target_id, delivered)

	case:
		fmt.eprintf("Unknown peer subcommand: %s\n", args[0])
		os.exit(1)
	}
}
