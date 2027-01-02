package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

Session_Usage :: struct {
	total_prompt_tokens:     int,
	total_cache_hit_tokens:  int,
	total_cache_miss_tokens: int,
	total_completion_tokens: int,
	total_tokens:            int,
	total_cost_usd:          f64,
	last_prompt_tokens:      int,
	api_calls:               int,
	tool_calls:              int,
	compactions:             int,
}

Session :: struct {
	id:         string,
	title:      string,
	updated_at: i64,
	model:      string,
	effort:     string,
	messages:   [dynamic]Message,
	usage:      Session_Usage,
}

Session_Summary :: struct {
	id:           string,
	title:        string,
	updated_at:   i64,
	msg_count:    int,
	total_tokens: int,
	cost_usd:     f64,
}

@(private = "file")
ID_ADJECTIVES := [?]string{
	"amber", "brisk", "calm", "crisp", "dusk", "ember", "fern", "flint",
	"frost", "gleam", "hazel", "ivory", "jade", "keen", "lunar", "mist",
	"moss", "noble", "ochre", "opal", "pine", "plush", "quartz", "rapid",
	"rust", "sage", "slate", "solar", "stark", "swift", "tidal", "vivid",
}

@(private = "file")
ID_NOUNS := [?]string{
	"arch", "badger", "brook", "cedar", "cliff", "comet", "crane", "crest",
	"crow", "drift", "eagle", "finch", "forge", "fox", "grove", "hawk",
	"heron", "isle", "kite", "lark", "lynx", "marsh", "mesa", "otter",
	"owl", "peak", "pike", "raven", "ridge", "river", "spark", "wolf",
}

generate_session_id :: proc(allocator := context.allocator) -> string {
	rnd: [4]byte
	crypto.rand_bytes(rnd[:])
	adj := ID_ADJECTIVES[int(rnd[0]) % len(ID_ADJECTIVES)]
	noun := ID_NOUNS[int(rnd[1]) % len(ID_NOUNS)]
	return fmt.aprintf("%s-%s-%02x%02x", adj, noun, rnd[2], rnd[3], allocator = allocator)
}

estimate_session_tokens :: proc(sess: ^Session) -> int {
	chars := 0
	for m in sess.messages {
		chars += len(m.content) + 16 + len(m.images) * 4000
		for tc in m.tool_calls {
			chars += len(tc.name) + len(tc.arguments) + 24
		}
	}
	return chars / 4 + 350 // rough token count + tool schema overhead
}

new_session :: proc(cfg: Config, system_prompt: string, allocator := context.allocator) -> Session {
	sess := Session{
		id         = generate_session_id(allocator),
		updated_at = time.to_unix_seconds(time.now()),
		model      = strings.clone(cfg.model, allocator),
		effort     = strings.clone(cfg.effort, allocator),
		messages   = make([dynamic]Message, 0, 16, allocator),
	}
	append(&sess.messages, Message{
		role    = strings.clone("system", allocator),
		content = strings.clone(system_prompt, allocator),
	})
	sess.usage.last_prompt_tokens = estimate_session_tokens(&sess)
	return sess
}

@(private = "file")
derive_session_title :: proc(sess: ^Session) -> string {
	if len(sess.title) > 0 do return sess.title
	for m in sess.messages {
		if m.role == "user" && len(m.content) > 0 && !strings.has_prefix(m.content, "[Context Handoff") {
			one := strings.trim_space(m.content)
			if nl := strings.index_byte(one, '\n'); nl >= 0 do one = one[:nl]
			return clamp_plain(one, 48)
		}
	}
	return ""
}

record_usage :: proc(sess: ^Session, u: Usage) {
	sess.usage.api_calls += 1
	sess.usage.total_prompt_tokens += u.prompt_tokens
	sess.usage.total_cache_hit_tokens += u.prompt_cache_hit_tokens
	sess.usage.total_cache_miss_tokens += u.prompt_cache_miss_tokens
	sess.usage.total_completion_tokens += u.completion_tokens
	sess.usage.total_tokens += u.total_tokens
	if u.cost_usd > 0 {
		sess.usage.total_cost_usd += u.cost_usd
	} else if u.prompt_tokens > 0 || u.completion_tokens > 0 {
		sess.usage.total_cost_usd += calculate_usage_cost_usd(sess.model, u, time.now())
	}
	if u.prompt_tokens > 0 {
		sess.usage.last_prompt_tokens = u.prompt_tokens
	} else {
		sess.usage.last_prompt_tokens = estimate_session_tokens(sess)
	}
}

context_pct :: proc(sess: ^Session, cfg: Config) -> int {
	if cfg.max_context_tokens <= 0 do return 0
	return (sess.usage.last_prompt_tokens * 100) / cfg.max_context_tokens
}

session_file_path :: proc(cfg: Config, id: string, allocator := context.allocator) -> string {
	dir := cfg.sessions_dir
	if len(dir) == 0 do dir = melz_path("sessions", context.temp_allocator)
	p, _ := filepath.join({dir, fmt.tprintf("%s.json", id)}, allocator)
	return p
}

@(private = "file")
save_session_to_path :: proc(sess: ^Session, path: string) -> bool {
	sess.updated_at = time.to_unix_seconds(time.now())
	title := derive_session_title(sess)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, `  "id": `)
	write_json_string(&b, sess.id)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "title": `)
	write_json_string(&b, title)
	strings.write_string(&b, ",\n")
	fmt.sbprintf(&b, "  \"updated_at\": %d,\n", sess.updated_at)
	strings.write_string(&b, `  "model": `)
	write_json_string(&b, sess.model)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, `  "effort": `)
	write_json_string(&b, sess.effort)
	strings.write_string(&b, ",\n")

	fmt.sbprintf(
		&b,
		"  \"usage\": {{\"total_prompt_tokens\":%d,\"total_cache_hit_tokens\":%d,\"total_cache_miss_tokens\":%d,\"total_completion_tokens\":%d,\"total_tokens\":%d,\"total_cost_usd\":%.6f,\"last_prompt_tokens\":%d,\"api_calls\":%d,\"tool_calls\":%d,\"compactions\":%d}},\n",
		sess.usage.total_prompt_tokens,
		sess.usage.total_cache_hit_tokens,
		sess.usage.total_cache_miss_tokens,
		sess.usage.total_completion_tokens,
		sess.usage.total_tokens,
		sess.usage.total_cost_usd,
		sess.usage.last_prompt_tokens,
		sess.usage.api_calls,
		sess.usage.tool_calls,
		sess.usage.compactions,
	)

	strings.write_string(&b, `  "messages": `)
	write_messages_json(&b, sess.messages[:], false)
	strings.write_string(&b, "\n}\n")

	return os.write_entire_file(path, strings.to_string(b)) == nil
}

save_session :: proc(sess: ^Session, cfg: Config) -> bool {
	dir := cfg.sessions_dir
	if len(dir) == 0 do dir = melz_path("sessions", context.temp_allocator)
	os.make_directory_all(dir)
	path := session_file_path(cfg, sess.id, context.temp_allocator)
	return save_session_to_path(sess, path)
}

// list_session_summaries returns saved sessions sorted newest-first by updated_at (or file mtime).
list_session_summaries :: proc(cfg: Config, allocator := context.allocator) -> []Session_Summary {
	dir := cfg.sessions_dir
	if len(dir) == 0 do dir = melz_path("sessions", context.temp_allocator)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return nil
	}

	out := make([dynamic]Session_Summary, 0, allocator)
	for entry in entries {
		if entry.type == .Directory do continue
		if !strings.has_suffix(entry.name, ".json") do continue
		if strings.contains(entry.name, ".precompact-") do continue

		id := entry.name[:len(entry.name) - len(".json")]
		sum := Session_Summary{
			id         = strings.clone(id, allocator),
			updated_at = time.to_unix_seconds(entry.modification_time),
		}

		path, _ := filepath.join({dir, entry.name}, context.temp_allocator)
		if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
			if parsed, perr := json.parse(data, .JSON, false, context.temp_allocator); perr == .None {
				if root, ok_r := parsed.(json.Object); ok_r {
					if t, ok_t := json_str(root, "title"); ok_t do sum.title = strings.clone(t, allocator)
					if ua := json_int(root, "updated_at"); ua > 0 do sum.updated_at = i64(ua)
					model := cfg.model
					if m, ok_m := json_str(root, "model"); ok_m && len(m) > 0 do model = m
					if u_obj, ok_u := root["usage"].(json.Object); ok_u {
						sum.total_tokens = json_int(u_obj, "total_tokens")
						cost := json_f64(u_obj, "total_cost_usd")
						if cost > 0 {
							sum.cost_usd = cost
						} else {
							sum.cost_usd = estimate_legacy_cost_usd(
								model,
								json_int(u_obj, "total_prompt_tokens"),
								json_int(u_obj, "total_completion_tokens"),
								json_int(u_obj, "total_cache_hit_tokens"),
								json_int(u_obj, "total_cache_miss_tokens"),
							)
						}
					}
					if msgs, ok_m := root["messages"].(json.Array); ok_m {
						sum.msg_count = len(msgs)
					}
				}
			}
		}
		append(&out, sum)
	}

	slice.sort_by(out[:], proc(a, b: Session_Summary) -> bool {
		if a.updated_at != b.updated_at do return a.updated_at > b.updated_at
		return a.id > b.id
	})
	return out[:]
}

// list_sessions returns saved session IDs sorted newest-first, excluding pre-compaction archives.
list_sessions :: proc(cfg: Config, allocator := context.allocator) -> []string {
	sums := list_session_summaries(cfg, context.temp_allocator)
	if len(sums) == 0 do return nil
	ids := make([]string, len(sums), allocator)
	for s, i in sums {
		ids[i] = strings.clone(s.id, allocator)
	}
	return ids
}

// load_session loads a session by exact ID, unique prefix match, or latest if id == "".
load_session :: proc(cfg: Config, id: string, allocator := context.allocator) -> (sess: Session, ok: bool) {
	target_id := id
	if len(target_id) == 0 {
		ids := list_sessions(cfg, context.temp_allocator)
		if len(ids) == 0 do return {}, false
		target_id = ids[0]
	} else {
		exact := session_file_path(cfg, target_id, context.temp_allocator)
		if !os.exists(exact) {
			// Try prefix match (e.g. "amber-fox" or "amber")
			ids := list_sessions(cfg, context.temp_allocator)
			matched := ""
			for cand in ids {
				if strings.has_prefix(cand, target_id) {
					matched = cand
					break
				}
			}
			if len(matched) == 0 do return {}, false
			target_id = matched
		}
	}

	path := session_file_path(cfg, target_id, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return {}, false
	}

	parsed, perr := json.parse(data, .JSON, false, context.temp_allocator)
	if perr != .None {
		return {}, false
	}
	root, is_obj := parsed.(json.Object)
	if !is_obj do return {}, false

	sess.id = strings.clone(target_id, allocator)
	if t, ok_t := json_str(root, "title"); ok_t do sess.title = strings.clone(t, allocator)
	sess.updated_at = i64(json_int(root, "updated_at"))
	if v, ok_s := json_str(root, "model"); ok_s && len(v) > 0 {
		sess.model = strings.clone(v, allocator)
	} else {
		sess.model = strings.clone(cfg.model, allocator)
	}
	if v, ok_s := json_str(root, "effort"); ok_s && len(v) > 0 {
		sess.effort = strings.clone(v, allocator)
	} else {
		sess.effort = strings.clone(cfg.effort, allocator)
	}

	if u_obj, ok_u := root["usage"].(json.Object); ok_u {
		sess.usage.total_prompt_tokens     = json_int(u_obj, "total_prompt_tokens")
		sess.usage.total_cache_hit_tokens  = json_int(u_obj, "total_cache_hit_tokens")
		sess.usage.total_cache_miss_tokens = json_int(u_obj, "total_cache_miss_tokens")
		sess.usage.total_completion_tokens = json_int(u_obj, "total_completion_tokens")
		sess.usage.total_tokens            = json_int(u_obj, "total_tokens")
		sess.usage.total_cost_usd          = json_f64(u_obj, "total_cost_usd")
		sess.usage.last_prompt_tokens      = json_int(u_obj, "last_prompt_tokens")
		sess.usage.api_calls               = json_int(u_obj, "api_calls")
		sess.usage.tool_calls              = json_int(u_obj, "tool_calls")
		sess.usage.compactions             = json_int(u_obj, "compactions")
	}

	sess.messages = make([dynamic]Message, 0, 16, allocator)
	if msgs, ok_m := root["messages"].(json.Array); ok_m {
		for mv in msgs {
			mobj, ok_o := mv.(json.Object)
			if !ok_o do continue
			msg := Message{}
			if s, ok_s := json_str(mobj, "role"); ok_s do msg.role = strings.clone(s, allocator)
			if s, ok_s := json_str(mobj, "content"); ok_s do msg.content = strings.clone(s, allocator)
			if s, ok_s := json_str(mobj, "reasoning_content"); ok_s do msg.reasoning_content = strings.clone(s, allocator)
			if s, ok_s := json_str(mobj, "tool_call_id"); ok_s do msg.tool_call_id = strings.clone(s, allocator)
			if imgs, ok_i := mobj["images"].(json.Array); ok_i && len(imgs) > 0 {
				msg.images = parse_images_json_array(imgs, allocator)
			}
			if tcs, ok_t := mobj["tool_calls"].(json.Array); ok_t && len(tcs) > 0 {
				calls := make([dynamic]Tool_Call, 0, len(tcs), allocator)
				for tv in tcs {
					tobj, ok_to := tv.(json.Object)
					if !ok_to do continue
					tc := Tool_Call{}
					if s, ok_s := json_str(tobj, "id"); ok_s do tc.id = strings.clone(s, allocator)
					if s, ok_s := json_str(tobj, "name"); ok_s do tc.name = strings.clone(s, allocator)
					if s, ok_s := json_str(tobj, "arguments"); ok_s do tc.arguments = strings.clone(s, allocator)
					append(&calls, tc)
				}
				msg.tool_calls = calls[:]
			}
			append(&sess.messages, msg)
		}
	}

	// Ensure context_pct is accurate immediately on resume even before first API call
	if sess.usage.last_prompt_tokens <= 0 {
		sess.usage.last_prompt_tokens = estimate_session_tokens(&sess)
	}

	return sess, true
}

Compact_Result :: struct {
	summary:        string,
	steps:          int,
	before_tokens:  int,
	after_tokens:   int,
	summary_tokens: int,
	elapsed:        time.Duration,
	checkpoint:     int,
	err:            string,
}

fmt_tokens_compact :: proc(n: int, allocator := context.temp_allocator) -> string {
	if n >= 1_000_000 {
		return fmt.aprintf("%.1fM", f64(n) / 1_000_000.0, allocator = allocator)
	}
	if n >= 1_000 {
		return fmt.aprintf("%.1fk", f64(n) / 1_000.0, allocator = allocator)
	}
	return fmt.aprintf("%d", n, allocator = allocator)
}

fmt_compact_duration :: proc(d: time.Duration, allocator := context.temp_allocator) -> string {
	secs := time.duration_seconds(d)
	if secs < 0 do secs = 0
	if secs < 1.0 {
		return fmt.aprintf("%.1fs", secs, allocator = allocator)
	}
	total_s := int(secs + 0.5)
	if total_s < 60 {
		return fmt.aprintf("%ds", total_s, allocator = allocator)
	}
	mins := total_s / 60
	rem_s := total_s % 60
	if rem_s == 0 {
		return fmt.aprintf("%dm", mins, allocator = allocator)
	}
	return fmt.aprintf("%dm%02ds", mins, rem_s, allocator = allocator)
}

format_compact_banner :: proc(r: Compact_Result, width: int, allocator := context.temp_allocator) -> string {
	w := width
	if w < 40 do w = 40

	title := " Conversation compacted "
	title_w := visible_len(title)
	b := strings.builder_make(allocator)

	if w > title_w {
		rem := w - title_w
		left := rem / 2
		right := rem - left
		strings.write_string(&b, C_DIM)
		for _ in 0 ..< left do strings.write_string(&b, "─")
		strings.write_string(&b, C_RESET)
		strings.write_string(&b, title)
		strings.write_string(&b, C_DIM)
		for _ in 0 ..< right do strings.write_string(&b, "─")
		strings.write_string(&b, C_RESET)
	} else {
		strings.write_string(&b, strings.trim_space(title))
	}

	step_word := r.steps == 1 ? "step" : "steps"
	detail := fmt.tprintf(
		"%d %s summarized · context %s → ~%s (%s summary) · took %s",
		r.steps,
		step_word,
		fmt_tokens_compact(r.before_tokens),
		fmt_tokens_compact(r.after_tokens),
		fmt_tokens_compact(r.summary_tokens),
		fmt_compact_duration(r.elapsed),
	)
	detail_w := visible_len(detail)
	strings.write_byte(&b, '\n')
	if w > detail_w {
		pad := (w - detail_w) / 2
		for _ in 0 ..< pad do strings.write_byte(&b, ' ')
	}
	strings.write_string(&b, C_DIM)
	strings.write_string(&b, detail)
	strings.write_string(&b, C_RESET)
	return strings.to_string(b)
}

// compact_session summarizes the conversation into a `user`-role handoff checkpoint,
// archives the pre-compaction snapshot in sessions/archive/, and handles trailing tool results safely.
compact_session :: proc(
	sess: ^Session,
	api_key: string,
	cfg: Config,
	focus: string,
	allocator := context.allocator,
) -> Compact_Result {
	if len(sess.messages) <= 2 {
		return Compact_Result{err = strings.clone("Nothing to compact yet.", allocator)}
	}

	before_tokens := sess.usage.last_prompt_tokens
	compact_msgs := make([dynamic]Message, 0, len(sess.messages) + 1, context.temp_allocator)
	for m in sess.messages {
		append(&compact_msgs, m)
	}

	trailing_tool := sess.messages[len(sess.messages) - 1].role == "tool"
	prompt :=
		"Summarize the conversation so far into a concise, structured continuation handoff. " +
		"Preserve: (1) user goals & constraints, (2) completed work, file paths, and command/tool results, " +
		"(3) key technical decisions & bugs fixed, and (4) remaining next steps. " +
		"Do not call any tools."
	if trailing_tool {
		prompt = fmt.tprintf("%s\nInclude the latest tool output above in your summary.", prompt)
	}
	if len(focus) > 0 {
		prompt = fmt.tprintf("%s\n\nFocus especially on: %s", prompt, focus)
	}
	append(&compact_msgs, Message{role = "user", content = prompt})

	start := time.now()
	res := call_deepseek(api_key, sess.model, "low", compact_msgs[:], false, allocator = context.temp_allocator)
	elapsed := time.since(start)
	if len(res.err) > 0 {
		return Compact_Result{err = strings.clone(res.err, allocator)}
	}
	if before_tokens <= 0 {
		before_tokens = res.usage.prompt_tokens > 0 ? res.usage.prompt_tokens : estimate_session_tokens(sess)
	}
	record_usage(sess, res.usage)

	sys_msg := sess.messages[0]
	old_count := len(sess.messages) - 1

	// Archive pre-compaction snapshot into sessions/archive/ (never pollutes list_sessions)
	sess.usage.compactions += 1
	base_dir := len(cfg.sessions_dir) > 0 ? cfg.sessions_dir : melz_path("sessions", context.temp_allocator)
	archive_dir, _ := filepath.join({base_dir, "archive"}, context.temp_allocator)
	os.make_directory_all(archive_dir)
	archive_path, _ := filepath.join(
		{archive_dir, fmt.tprintf("%s.precompact-%d.json", sess.id, sess.usage.compactions)},
		context.temp_allocator,
	)
	save_session_to_path(sess, archive_path)

	clear(&sess.messages)
	append(&sess.messages, sys_msg)

	// Use `user` role handoff instead of putting a fake summary in the assistant's mouth
	handoff := fmt.aprintf(
		"[Context Handoff — Checkpoint #%d summarizing %d prior messages. Continue from here.]\n\n%s",
		sess.usage.compactions,
		old_count,
		res.message.content,
		allocator = context.allocator,
	)
	append(&sess.messages, Message{
		role    = strings.clone("user", context.allocator),
		content = handoff,
	})

	sess.usage.last_prompt_tokens = estimate_session_tokens(sess)
	after_tokens := sess.usage.last_prompt_tokens
	summary_tokens := (len(res.message.content) + 3) / 4
	if len(res.message.content) > 0 && summary_tokens == 0 do summary_tokens = 1

	save_session(sess, cfg)
	return Compact_Result{
		summary        = strings.clone(res.message.content, allocator),
		steps          = old_count,
		before_tokens  = before_tokens,
		after_tokens   = after_tokens,
		summary_tokens = summary_tokens,
		elapsed        = elapsed,
		checkpoint     = sess.usage.compactions,
	}
}

maybe_auto_compact :: proc(sess: ^Session, api_key: string, cfg: Config, on_log: Log_Proc = nil, userdata: rawptr = nil) {
	if cfg.compact_threshold_pct <= 0 || cfg.max_context_tokens <= 0 {
		return
	}
	pct := context_pct(sess, cfg)
	if pct < cfg.compact_threshold_pct {
		return
	}
	if on_log != nil {
		on_log(fmt.tprintf("%s[auto-compact]%s Context reached %d%% (%d / %d tokens) — compacting...",
			C_YELLOW, C_RESET, pct, sess.usage.last_prompt_tokens, cfg.max_context_tokens), userdata)
	}
	cr := compact_session(sess, api_key, cfg, "", context.temp_allocator)
	if on_log != nil {
		if len(cr.err) > 0 {
			on_log(fmt.tprintf("%s[auto-compact failed]%s %s", C_RED, C_RESET, cr.err), userdata)
		} else {
			on_log(format_compact_banner(cr, renderer_term_width(), context.temp_allocator), userdata)
		}
	}
}
