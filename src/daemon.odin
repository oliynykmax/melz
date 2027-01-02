package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

foreign import libc "system:c"

@(private = "file")
AF_UNIX :: c.int(1)
@(private = "file")
SOCK_STREAM :: c.int(1)
@(private = "file")
SOL_SOCKET :: c.int(1)
@(private = "file")
SO_RCVTIMEO :: c.int(20)

@(private = "file")
Sockaddr_Un :: struct {
	sun_family: u16,
	sun_path:   [108]u8,
}

@(private = "file")
Timeval :: struct {
	tv_sec:  c.long,
	tv_usec: c.long,
}

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "socket")
	c_socket :: proc(domain: c.int, type: c.int, protocol: c.int) -> c.int ---
	@(link_name = "bind")
	c_bind :: proc(fd: c.int, addr: rawptr, addrlen: u32) -> c.int ---
	@(link_name = "listen")
	c_listen :: proc(fd: c.int, backlog: c.int) -> c.int ---
	@(link_name = "accept")
	c_accept :: proc(fd: c.int, addr: rawptr, addrlen: ^u32) -> c.int ---
	@(link_name = "connect")
	c_connect :: proc(fd: c.int, addr: rawptr, addrlen: u32) -> c.int ---
	@(link_name = "setsockopt")
	c_setsockopt :: proc(fd: c.int, level: c.int, optname: c.int, optval: rawptr, optlen: u32) -> c.int ---
	@(link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.ssize_t ---
	@(link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.ssize_t ---
	@(link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "shutdown")
	c_shutdown :: proc(fd: c.int, how: c.int) -> c.int ---
	@(link_name = "chmod")
	c_chmod :: proc(path: cstring, mode: u32) -> c.int ---
	@(link_name = "getpid")
	c_getpid :: proc() -> c.int ---
	@(link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
}

daemon_socket_path :: proc(allocator := context.temp_allocator) -> string {
	if env_s := os.get_env("MELZ_SOCKET", context.temp_allocator); len(env_s) > 0 {
		return strings.clone(env_s, allocator)
	}
	return melz_path("melz.sock", allocator)
}

daemon_pid_path :: proc(allocator := context.temp_allocator) -> string {
	return melz_path("melz.pid", allocator)
}

daemon_log_path :: proc(allocator := context.temp_allocator) -> string {
	return melz_path("daemon.log", allocator)
}

@(private = "file")
make_sockaddr_un :: proc(path: string) -> (addr: Sockaddr_Un, ok: bool) {
	if len(path) == 0 || len(path) >= len(addr.sun_path) do return addr, false
	addr.sun_family = u16(AF_UNIX)
	for i := 0; i < len(path); i += 1 {
		addr.sun_path[i] = path[i]
	}
	addr.sun_path[len(path)] = 0
	return addr, true
}

unix_socket_connect :: proc(path: string, timeout_ms := 1500) -> (c.int, bool) {
	addr, ok := make_sockaddr_un(path)
	if !ok do return -1, false
	fd := c_socket(AF_UNIX, SOCK_STREAM, 0)
	if fd < 0 do return -1, false
	if timeout_ms > 0 {
		tv := Timeval{
			tv_sec  = c.long(timeout_ms / 1000),
			tv_usec = c.long((timeout_ms % 1000) * 1000),
		}
		_ = c_setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size_of(tv))
	}
	if c_connect(fd, &addr, size_of(addr)) != 0 {
		c_close(fd)
		return -1, false
	}
	return fd, true
}

unix_socket_set_rcvtimeo :: proc(fd: c.int, timeout_ms: int) {
	tv := Timeval{
		tv_sec  = c.long(timeout_ms / 1000),
		tv_usec = c.long((timeout_ms % 1000) * 1000),
	}
	_ = c_setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size_of(tv))
}

unix_write_all :: proc(fd: c.int, data: []byte) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := c_write(fd, &data[off], c.size_t(rem))
		if n <= 0 do return false
		off += int(n)
	}
	return true
}

json_bool :: proc(obj: json.Object, key: string, default_val: bool = false) -> bool {
	if v, ok := obj[key]; ok {
		if b, is_b := v.(json.Boolean); is_b do return bool(b)
	}
	return default_val
}

unix_write_line :: proc(fd: c.int, line: string) -> bool {
	if !unix_write_all(fd, transmute([]byte)line) do return false
	nl := [1]byte{'\n'}
	return unix_write_all(fd, nl[:])
}

// unix_read_line reads a single '\n'-terminated line from fd into allocator.
// Returns ("", false) on EOF, timeout, or error.
unix_read_line :: proc(fd: c.int, allocator := context.temp_allocator) -> (string, bool) {
	b := strings.builder_make(allocator)
	ch: [1]byte
	for {
		n := c_read(fd, &ch[0], 1)
		if n <= 0 {
			if strings.builder_len(b) > 0 do return strings.to_string(b), true
			return "", false
		}
		if ch[0] == '\n' do return strings.to_string(b), true
		if ch[0] != '\r' do strings.write_byte(&b, ch[0])
	}
}

Daemon_Session :: struct {
	mu:           sync.Mutex,
	sess:         Session,
	project_path: string,
	status_text:  string,
	busy:         bool,
	steer_queue:  [dynamic]string,
	sub_mu:       sync.Mutex,
	subscribers:  [dynamic]c.int,
}

Daemon_State :: struct {
	mu:          sync.Mutex,
	cfg:         Config,
	api_key:     string,
	skills:      []Skill,
	sock_path:   string,
	listen_fd:   c.int,
	started_at:  time.Time,
	stopping:    bool,
	sessions:    map[string]^Daemon_Session,
}

@(private = "file")
daemon_get_or_load_session :: proc(d: ^Daemon_State, id: string, model: string, effort: string, project_path: string = "") -> ^Daemon_Session {
	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)

	if len(id) > 0 {
		if ds, ok := d.sessions[id]; ok {
			if len(model) > 0 do ds.sess.model = strings.clone(model)
			if len(effort) > 0 do ds.sess.effort = strings.clone(effort)
			if len(project_path) > 0 do ds.project_path = strings.clone(project_path)
			return ds
		}
		if loaded, ok := load_session(d.cfg, id); ok {
			ds := new(Daemon_Session)
			ds.sess = loaded
			if len(model) > 0 do ds.sess.model = strings.clone(model)
			if len(effort) > 0 do ds.sess.effort = strings.clone(effort)
			if len(project_path) > 0 do ds.project_path = strings.clone(project_path)
			ds.steer_queue = make([dynamic]string)
			ds.subscribers = make([dynamic]c.int)
			d.sessions[ds.sess.id] = ds
			return ds
		}
	}

	sys_prompt := build_system_prompt(d.cfg, d.skills)
	ds := new(Daemon_Session)
	ds.sess = new_session(d.cfg, sys_prompt)
	if len(model) > 0 do ds.sess.model = strings.clone(model)
	if len(effort) > 0 do ds.sess.effort = strings.clone(effort)
	if len(project_path) > 0 do ds.project_path = strings.clone(project_path)
	ds.steer_queue = make([dynamic]string)
	ds.subscribers = make([dynamic]c.int)
	d.sessions[ds.sess.id] = ds
	return ds
}

@(private = "file")
daemon_find_peer_session :: proc(d: ^Daemon_State, target: string, exclude_id: string) -> ^Daemon_Session {
	t := strings.to_lower(strings.trim_space(target), context.temp_allocator)
	if len(t) == 0 do return nil

	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)

	// 1. Exact session ID match
	if ds, ok := d.sessions[target]; ok do return ds

	// 2. Prefix match on session ID or exact match on project folder basename
	for id, ds in d.sessions {
		if id == exclude_id do continue
		if strings.has_prefix(strings.to_lower(id, context.temp_allocator), t) {
			return ds
		}
		if len(ds.project_path) > 0 {
			base := strings.to_lower(filepath.base(ds.project_path), context.temp_allocator)
			if base == t || strings.has_prefix(base, t) {
				return ds
			}
		}
	}
	return nil
}

@(private = "file")
daemon_add_subscriber :: proc(ds: ^Daemon_Session, fd: c.int) {
	if fd < 0 do return
	sync.mutex_lock(&ds.sub_mu)
	append(&ds.subscribers, fd)
	sync.mutex_unlock(&ds.sub_mu)
}

@(private = "file")
daemon_broadcast :: proc(ds: ^Daemon_Session, line: string) {
	sync.mutex_lock(&ds.sub_mu)
	defer sync.mutex_unlock(&ds.sub_mu)
	i := 0
	for i < len(ds.subscribers) {
		fd := ds.subscribers[i]
		if !unix_write_line(fd, line) {
			c_close(fd)
			ordered_remove(&ds.subscribers, i)
			continue
		}
		i += 1
	}
}

@(private = "file")
daemon_close_all_subscribers :: proc(ds: ^Daemon_Session) {
	sync.mutex_lock(&ds.sub_mu)
	defer sync.mutex_unlock(&ds.sub_mu)
	for fd in ds.subscribers {
		c_close(fd)
	}
	clear(&ds.subscribers)
}

@(private = "file")
Daemon_Stream_Ctx :: struct {
	ds: ^Daemon_Session,
}

@(private = "file")
daemon_emit :: proc(ctx: ^Daemon_Stream_Ctx, line: string) {
	if ctx == nil || ctx.ds == nil do return
	daemon_broadcast(ctx.ds, line)
}

@(private = "file")
daemon_delta_cb :: proc(kind: Stream_Delta_Kind, text: string, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil || len(text) == 0 do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"delta","kind":`)
	write_json_string(&b, kind == .Reasoning ? "reasoning" : "content")
	strings.write_string(&b, `,"text":`)
	write_json_string(&b, text)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
daemon_status_cb :: proc(msg: string, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil || ctx.ds == nil do return
	sync.mutex_lock(&ctx.ds.mu)
	ctx.ds.status_text = strings.clone(msg)
	sync.mutex_unlock(&ctx.ds.mu)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"status","text":`)
	write_json_string(&b, msg)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
Daemon_Turn_Task :: struct {
	d:      ^Daemon_State,
	ds:     ^Daemon_Session,
	input:  string,
	images: []Image_Attachment,
	save:   bool,
}

@(private = "file")
daemon_turn_worker :: proc(task: ^Daemon_Turn_Task) {
	defer free_all(context.temp_allocator)
	defer {
		delete(task.input)
		if len(task.images) > 0 do delete_image_attachments(task.images)
		free(task)
	}
	d := task.d
	ds := task.ds

	defer {
		sync.mutex_lock(&ds.mu)
		ds.busy = false
		ds.status_text = ""
		sync.mutex_unlock(&ds.mu)
		daemon_close_all_subscribers(ds)
	}

	_ = os.set_env("MELZ_SESSION_ID", ds.sess.id)

	sctx := Daemon_Stream_Ctx{ds = ds}
	res := run_agent_turn(&ds.sess, d.api_key, d.cfg, task.input, task.save, Turn_Hooks{
		userdata         = &sctx,
		on_delta         = daemon_delta_cb,
		on_status        = daemon_status_cb,
		on_clear_stream  = daemon_clear_stream_cb,
		on_log           = daemon_log_cb,
		on_assistant_msg = daemon_assistant_cb,
		on_tool_start    = daemon_tool_start_cb,
		on_tool_end      = daemon_tool_end_cb,
		drain_steer      = daemon_drain_steer_cb,
	}, task.images)

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"type":"done","ok":%v,"cancelled":%v,"session_id":`, res.ok, res.cancelled)
	write_json_string(&b, ds.sess.id)
	strings.write_string(&b, `,"content":`)
	write_json_string(&b, res.content)
	strings.write_string(&b, `,"err":`)
	write_json_string(&b, res.err)
	fmt.sbprintf(
		&b,
		`,"usage":{{"prompt_tokens":%d,"completion_tokens":%d,"total_tokens":%d,"cost_usd":%.6f}},"session_usage":`,
		res.usage.prompt_tokens, res.usage.completion_tokens, res.usage.total_tokens, res.usage.cost_usd,
	)
	write_session_usage_json(&b, ds.sess.usage)
	strings.write_byte(&b, '}')
	daemon_broadcast(ds, strings.to_string(b))
}

@(private = "file")
daemon_spawn_turn :: proc(
	d: ^Daemon_State,
	ds: ^Daemon_Session,
	input: string,
	save: bool,
	initial_fd: c.int,
	images: []Image_Attachment = nil,
) -> bool {
	sync.mutex_lock(&ds.mu)
	if ds.busy {
		sync.mutex_unlock(&ds.mu)
		return false
	}
	ds.busy = true
	ds.status_text = fmt.aprintf("%s…", ds.sess.model)
	sync.mutex_unlock(&ds.mu)

	if initial_fd >= 0 {
		daemon_add_subscriber(ds, initial_fd)
	}

	tt := new(Daemon_Turn_Task)
	tt.d = d
	tt.ds = ds
	tt.input = strings.clone(input)
	tt.images = clone_image_attachments(images)
	tt.save = save
	t := thread.create_and_start_with_poly_data(tt, daemon_turn_worker, self_cleanup = true)
	if t == nil {
		sync.mutex_lock(&ds.mu)
		ds.busy = false
		sync.mutex_unlock(&ds.mu)
		daemon_close_all_subscribers(ds)
		delete(tt.input)
		if len(tt.images) > 0 do delete_image_attachments(tt.images)
		free(tt)
		return false
	}
	return true
}

@(private = "file")
daemon_clear_stream_cb :: proc(ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil do return
	daemon_emit(ctx, `{"type":"clear_stream"}`)
}

@(private = "file")
daemon_log_cb :: proc(msg: string, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"log","text":`)
	write_json_string(&b, msg)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
daemon_assistant_cb :: proc(msg: Message, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"assistant","content":`)
	write_json_string(&b, msg.content)
	strings.write_string(&b, `,"reasoning":`)
	write_json_string(&b, msg.reasoning_content)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
daemon_tool_start_cb :: proc(tc: Tool_Call, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"tool_start","id":`)
	write_json_string(&b, tc.id)
	strings.write_string(&b, `,"name":`)
	write_json_string(&b, tc.name)
	strings.write_string(&b, `,"arguments":`)
	write_json_string(&b, tc.arguments)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
daemon_tool_end_cb :: proc(tc: Tool_Call, output: string, ud: rawptr) {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"tool_end","id":`)
	write_json_string(&b, tc.id)
	strings.write_string(&b, `,"name":`)
	write_json_string(&b, tc.name)
	strings.write_string(&b, `,"arguments":`)
	write_json_string(&b, tc.arguments)
	strings.write_string(&b, `,"output":`)
	write_json_string(&b, output)
	strings.write_byte(&b, '}')
	daemon_emit(ctx, strings.to_string(b))
}

@(private = "file")
daemon_drain_steer_cb :: proc(ud: rawptr) -> []string {
	ctx := cast(^Daemon_Stream_Ctx)ud
	if ctx == nil || ctx.ds == nil do return nil
	sync.mutex_lock(&ctx.ds.mu)
	defer sync.mutex_unlock(&ctx.ds.mu)
	if len(ctx.ds.steer_queue) == 0 do return nil
	out := make([]string, len(ctx.ds.steer_queue), context.temp_allocator)
	for s, i in ctx.ds.steer_queue {
		out[i] = s
	}
	clear(&ctx.ds.steer_queue)
	return out
}

@(private = "file")
write_session_usage_json :: proc(b: ^strings.Builder, u: Session_Usage) {
	fmt.sbprintf(
		b,
		`{{"total_prompt_tokens":%d,"total_cache_hit_tokens":%d,"total_cache_miss_tokens":%d,"total_completion_tokens":%d,"total_tokens":%d,"total_cost_usd":%.6f,"last_prompt_tokens":%d,"api_calls":%d,"tool_calls":%d,"compactions":%d}}`,
		u.total_prompt_tokens,
		u.total_cache_hit_tokens,
		u.total_cache_miss_tokens,
		u.total_completion_tokens,
		u.total_tokens,
		u.total_cost_usd,
		u.last_prompt_tokens,
		u.api_calls,
		u.tool_calls,
		u.compactions,
	)
}

@(private = "file")
Client_Conn_Task :: struct {
	d:  ^Daemon_State,
	fd: c.int,
}

@(private = "file")
daemon_handle_client :: proc(task: ^Client_Conn_Task) {
	defer free_all(context.temp_allocator)
	defer free(task)
	fd := task.fd
	d := task.d
	keep_open := false
	defer if !keep_open do c_close(fd)

	line, ok := unix_read_line(fd, context.temp_allocator)
	if !ok || len(line) == 0 do return

	parsed, err := json.parse(transmute([]byte)line, .JSON, false, context.temp_allocator)
	if err != .None {
		_ = unix_write_line(fd, `{"type":"error","error":"invalid json"}`)
		return
	}
	obj, ok_obj := parsed.(json.Object)
	if !ok_obj {
		_ = unix_write_line(fd, `{"type":"error","error":"expected json object"}`)
		return
	}

	op, _ := json_str(obj, "op")
	switch op {
	case "ping":
		sync.mutex_lock(&d.mu)
		n_sess := len(d.sessions)
		model := d.cfg.model
		sync.mutex_unlock(&d.mu)
		uptime_s := int(time.duration_seconds(time.since(d.started_at)))
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, `{{"type":"pong","pid":%d,"sessions":%d,"uptime_s":%d,"model":`, int(c_getpid()), n_sess, uptime_s)
		write_json_string(&b, model)
		strings.write_byte(&b, '}')
		_ = unix_write_line(fd, strings.to_string(b))

	case "shutdown":
		_ = unix_write_line(fd, `{"type":"ok"}`)
		sync.mutex_lock(&d.mu)
		d.stopping = true
		lfd := d.listen_fd
		sync.mutex_unlock(&d.mu)
		if lfd >= 0 {
			_ = c_shutdown(lfd, 2)
			c_close(lfd)
		}

	case "session_new", "session_load":
		sid, _ := json_str(obj, "id")
		model, _ := json_str(obj, "model")
		effort, _ := json_str(obj, "effort")
		proj, _ := json_str(obj, "project_path")
		ds := daemon_get_or_load_session(d, op == "session_load" ? sid : "", model, effort, proj)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"type":"session","id":`)
		write_json_string(&b, ds.sess.id)
		strings.write_string(&b, `,"model":`)
		write_json_string(&b, ds.sess.model)
		strings.write_string(&b, `,"effort":`)
		write_json_string(&b, ds.sess.effort)
		strings.write_string(&b, `,"usage":`)
		write_session_usage_json(&b, ds.sess.usage)
		strings.write_byte(&b, '}')
		_ = unix_write_line(fd, strings.to_string(b))

	case "list_active":
		sync.mutex_lock(&d.mu)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"type":"sessions","sessions":[`)
		first := true
		for _, ds in d.sessions {
			if !first do strings.write_byte(&b, ',')
			first = false
			sync.mutex_lock(&ds.mu)
			busy := ds.busy
			st := ds.status_text
			proj := ds.project_path
			mc := len(ds.sess.messages)
			sync.mutex_unlock(&ds.mu)
			strings.write_string(&b, `{"id":`)
			write_json_string(&b, ds.sess.id)
			strings.write_string(&b, `,"project_path":`)
			write_json_string(&b, proj)
			fmt.sbprintf(&b, `,"busy":%v,"msg_count":%d,"status":`, busy, mc)
			write_json_string(&b, st)
			strings.write_byte(&b, '}')
		}
		sync.mutex_unlock(&d.mu)
		strings.write_string(&b, `]}`)
		_ = unix_write_line(fd, strings.to_string(b))

	case "attach":
		sid, _ := json_str(obj, "session_id")
		sync.mutex_lock(&d.mu)
		ds, exists := d.sessions[sid]
		sync.mutex_unlock(&d.mu)
		if !exists {
			_ = unix_write_line(fd, `{"type":"idle"}`)
			return
		}
		sync.mutex_lock(&ds.mu)
		is_busy := ds.busy
		st := ds.status_text
		sync.mutex_unlock(&ds.mu)
		if !is_busy {
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, `{"type":"idle","session_usage":`)
			write_session_usage_json(&b, ds.sess.usage)
			strings.write_byte(&b, '}')
			_ = unix_write_line(fd, strings.to_string(b))
			return
		}
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"type":"status","text":`)
		write_json_string(&b, len(st) > 0 ? st : "running in background…")
		strings.write_byte(&b, '}')
		_ = unix_write_line(fd, strings.to_string(b))
		daemon_add_subscriber(ds, fd)
		keep_open = true

	case "peer_send":
		from_id, _ := json_str(obj, "from")
		target, _ := json_str(obj, "target")
		msg, _ := json_str(obj, "message")
		if len(target) == 0 || len(msg) == 0 {
			_ = unix_write_line(fd, `{"type":"error","error":"target and message required"}`)
			return
		}
		ds := daemon_find_peer_session(d, target, from_id)
		if ds == nil {
			_ = unix_write_line(fd, `{"type":"error","error":"target session not found on daemon"}`)
			return
		}
		from_label := len(from_id) > 0 ? from_id : "peer"
		peer_msg := fmt.tprintf("[Message from peer session %s]: %s", from_label, msg)

		sync.mutex_lock(&ds.mu)
		is_busy := ds.busy
		if is_busy {
			append(&ds.steer_queue, strings.clone(peer_msg))
		}
		sync.mutex_unlock(&ds.mu)

		if is_busy {
			log_b := strings.builder_make(context.temp_allocator)
			strings.write_string(&log_b, `{"type":"log","text":`)
			write_json_string(&log_b, fmt.tprintf("%s[peer ← %s]%s %s", C_MAGENTA, from_label, C_RESET, msg))
			strings.write_byte(&log_b, '}')
			daemon_broadcast(ds, strings.to_string(log_b))

			rb := strings.builder_make(context.temp_allocator)
			strings.write_string(&rb, `{"type":"ok","delivered":"steered","target_id":`)
			write_json_string(&rb, ds.sess.id)
			strings.write_byte(&rb, '}')
			_ = unix_write_line(fd, strings.to_string(rb))
		} else {
			if daemon_spawn_turn(d, ds, peer_msg, true, -1) {
				rb := strings.builder_make(context.temp_allocator)
				strings.write_string(&rb, `{"type":"ok","delivered":"woken","target_id":`)
				write_json_string(&rb, ds.sess.id)
				strings.write_byte(&rb, '}')
				_ = unix_write_line(fd, strings.to_string(rb))
			} else {
				_ = unix_write_line(fd, `{"type":"error","error":"could not wake peer session"}`)
			}
		}

	case "steer":
		sid, _ := json_str(obj, "session_id")
		text, _ := json_str(obj, "text")
		sync.mutex_lock(&d.mu)
		ds, exists := d.sessions[sid]
		sync.mutex_unlock(&d.mu)
		if exists && len(text) > 0 {
			sync.mutex_lock(&ds.mu)
			append(&ds.steer_queue, strings.clone(text))
			sync.mutex_unlock(&ds.mu)
			_ = unix_write_line(fd, `{"type":"ok"}`)
		} else {
			_ = unix_write_line(fd, `{"type":"error","error":"session not found"}`)
		}

	case "cancel":
		set_turn_cancelled(true)
		_ = unix_write_line(fd, `{"type":"ok"}`)

	case "compact":
		sid, _ := json_str(obj, "session_id")
		focus, _ := json_str(obj, "focus")
		ds := daemon_get_or_load_session(d, sid, "", "")
		cr := compact_session(&ds.sess, d.api_key, d.cfg, focus, context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		if len(cr.err) > 0 {
			strings.write_string(&b, `{"type":"compact_done","ok":false,"error":`)
			write_json_string(&b, cr.err)
			strings.write_byte(&b, '}')
		} else {
			fmt.sbprintf(
				&b,
				`{{"type":"compact_done","ok":true,"steps":%d,"before_tokens":%d,"after_tokens":%d,"summary_tokens":%d,"elapsed_ms":%d,"checkpoint":%d,"session_usage":`,
				cr.steps, cr.before_tokens, cr.after_tokens, cr.summary_tokens,
				int(time.duration_milliseconds(cr.elapsed)), cr.checkpoint,
			)
			write_session_usage_json(&b, ds.sess.usage)
			strings.write_byte(&b, '}')
		}
		_ = unix_write_line(fd, strings.to_string(b))

	case "turn":
		sid, _ := json_str(obj, "session_id")
		input, _ := json_str(obj, "input")
		model, _ := json_str(obj, "model")
		effort, _ := json_str(obj, "effort")
		proj, _ := json_str(obj, "project_path")
		save := json_bool(obj, "save", true)
		var_images: []Image_Attachment
		if imgs_arr, ok_imgs := obj["images"].(json.Array); ok_imgs && len(imgs_arr) > 0 {
			var_images = parse_images_json_array(imgs_arr, context.temp_allocator)
		}
		ds := daemon_get_or_load_session(d, sid, model, effort, proj)

		if !daemon_spawn_turn(d, ds, input, save, fd, var_images) {
			_ = unix_write_line(fd, `{"type":"error","error":"session is already running a turn"}`)
			return
		}
		keep_open = true

	case:
		_ = unix_write_line(fd, `{"type":"error","error":"unknown op"}`)
	}
}

// daemon_start_listener creates and binds the Unix domain socket with 0600 permissions.
daemon_start_listener :: proc(sock_path: string) -> (c.int, bool) {
	os.make_directory_all(melz_home_dir(context.temp_allocator))
	_ = os.remove(sock_path)

	addr, ok := make_sockaddr_un(sock_path)
	if !ok do return -1, false

	fd := c_socket(AF_UNIX, SOCK_STREAM, 0)
	if fd < 0 do return -1, false
	if c_bind(fd, &addr, size_of(addr)) != 0 {
		c_close(fd)
		return -1, false
	}
	c_path := strings.clone_to_cstring(sock_path, context.temp_allocator)
	_ = c_chmod(c_path, 0o600)
	if c_listen(fd, 16) != 0 {
		c_close(fd)
		_ = os.remove(sock_path)
		return -1, false
	}
	return fd, true
}

// daemon_serve_loop runs the accept loop until d.stopping is set or listen_fd is closed.
daemon_serve_loop :: proc(d: ^Daemon_State) {
	for {
		cfd := c_accept(d.listen_fd, nil, nil)
		if cfd < 0 {
			sync.mutex_lock(&d.mu)
			stop := d.stopping
			sync.mutex_unlock(&d.mu)
			if stop do break
			continue
		}
		task := new(Client_Conn_Task)
		task.d = d
		task.fd = cfd
		t := thread.create_and_start_with_poly_data(task, daemon_handle_client, self_cleanup = true)
		if t == nil {
			c_close(cfd)
			free(task)
		}
	}
}

// cmd_serve runs `melz serve [--socket <path>]` as a persistent local background daemon.
cmd_serve :: proc(cfg: Config, args: []string) {
	sock_path := daemon_socket_path(context.allocator)
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--socket" && i + 1 < len(args) {
			i += 1
			sock_path = strings.clone(args[i])
		}
	}

	sec, ok_key := load_api_key()
	if !ok_key {
		print_secret_setup_help()
		os.exit(1)
	}
	defer wipe_secret(&sec.key)

	http_init()
	defer http_shutdown()

	lfd, ok_listen := daemon_start_listener(sock_path)
	if !ok_listen {
		fmt.eprintf("Error: could not listen on Unix socket %s\n", sock_path)
		os.exit(1)
	}
	defer {
		c_close(lfd)
		_ = os.remove(sock_path)
		_ = os.remove(daemon_pid_path(context.temp_allocator))
	}

	pid_str := fmt.tprintf("%d\n", int(c_getpid()))
	_ = os.write_entire_file(daemon_pid_path(context.temp_allocator), transmute([]byte)pid_str)

	d := Daemon_State{
		cfg        = cfg,
		api_key    = sec.key,
		skills     = discover_skills(cfg),
		sock_path  = sock_path,
		listen_fd  = lfd,
		started_at = time.now(),
		sessions   = make(map[string]^Daemon_Session),
	}

	fmt.eprintf("[melz-daemon] listening on %s (pid %d, model %s)\n", sock_path, int(c_getpid()), cfg.model)
	daemon_serve_loop(&d)
	fmt.eprintln("[melz-daemon] shutting down.")
}

read_daemon_pid :: proc() -> (int, bool) {
	data, err := os.read_entire_file(daemon_pid_path(context.temp_allocator), context.temp_allocator)
	if err != nil do return 0, false
	pid, ok := strconv.parse_int(strings.trim_space(string(data)))
	if !ok || pid <= 0 do return 0, false
	return pid, true
}

daemon_pid_alive :: proc(pid: int) -> bool {
	if pid <= 0 do return false
	return c_kill(c.int(pid), 0) == 0
}

daemon_kill_pid :: proc(pid: int) {
	if pid > 0 {
		_ = c_kill(c.int(pid), 15) // SIGTERM
	}
}
