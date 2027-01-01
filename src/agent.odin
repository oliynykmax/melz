package main

import "core:fmt"
import "core:strings"

Turn_Result :: struct {
	ok:        bool,
	cancelled: bool,
	content:   string,
	err:       string,
	usage:     Usage,
}

// Turn_Hooks decouples the core agent loop from presentation (TUI vs. headless -p vs. subagent).
// Every callback is optional; nil hooks are silently skipped.
Turn_Hooks :: struct {
	userdata:         rawptr,
	on_delta:         Stream_Delta_Proc,
	on_status:        proc(msg: string, ud: rawptr),
	on_clear_stream:  proc(ud: rawptr),
	on_log:           Log_Proc,
	on_assistant_msg: proc(msg: Message, ud: rawptr),
	on_tool_start:    proc(tc: Tool_Call, ud: rawptr),
	on_tool_end:      proc(tc: Tool_Call, output: string, ud: rawptr),
	drain_steer:      proc(ud: rawptr) -> []string,
}

// stderr_log_proc is a convenience Log_Proc for headless CLI mode.
stderr_log_proc :: proc(msg: string, ud: rawptr) {
	_ = ud
	fmt.eprintln(msg)
}

// headless_assistant_proc prints plain assistant content to stdout in -p mode.
headless_assistant_proc :: proc(msg: Message, ud: rawptr) {
	_ = ud
	if len(msg.content) > 0 {
		fmt.println(msg.content)
	}
}

// run_agent_turn is the single canonical agent execution loop shared by TUI, headless -p, and subagents.
run_agent_turn :: proc(
	sess: ^Session,
	api_key: string,
	cfg: Config,
	user_input: string,
	save_on_finish: bool,
	hooks: Turn_Hooks,
) -> Turn_Result {
	set_turn_cancelled(false)
	defer {
		set_turn_cancelled(false)
		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
		if save_on_finish do save_session(sess, cfg)
	}

	append(&sess.messages, Message{
		role    = strings.clone("user"),
		content = strings.clone(user_input),
	})

	last_content := ""
	total_turn_usage := Usage{}

	for step := 0; step < cfg.max_tool_steps; step += 1 {
		if is_turn_cancelled() {
			return Turn_Result{ok = false, cancelled = true, err = "Cancelled by user", usage = total_turn_usage}
		}

		maybe_auto_compact(sess, api_key, cfg, hooks.on_log, hooks.userdata)

		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
		if hooks.on_status != nil {
			hooks.on_status(fmt.tprintf("streaming %s… (type to queue · >msg to steer · Ctrl+C cancel)", sess.model), hooks.userdata)
		}

		res := call_deepseek_stream(
			api_key,
			sess.model,
			sess.effort,
			sess.messages[:],
			true,
			hooks.on_delta,
			hooks.on_log,
			hooks.userdata,
		)

		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)

		if res.cancelled {
			if hooks.on_log != nil {
				hooks.on_log(fmt.tprintf("%s[cancelled]%s Turn interrupted.", C_YELLOW, C_RESET), hooks.userdata)
			}
			return Turn_Result{ok = false, cancelled = true, err = res.err, usage = total_turn_usage}
		}

		if len(res.err) > 0 {
			if hooks.on_log != nil {
				hooks.on_log(fmt.tprintf("%s[error]%s %s", C_RED, C_RESET, res.err), hooks.userdata)
			}
			return Turn_Result{ok = false, err = res.err, usage = total_turn_usage}
		}

		record_usage(sess, res.usage)
		total_turn_usage.prompt_tokens += res.usage.prompt_tokens
		total_turn_usage.completion_tokens += res.usage.completion_tokens
		total_turn_usage.total_tokens += res.usage.total_tokens

		append(&sess.messages, res.message)
		if len(res.message.content) > 0 {
			last_content = res.message.content
		}
		if hooks.on_assistant_msg != nil {
			hooks.on_assistant_msg(res.message, hooks.userdata)
		}

		if len(res.message.tool_calls) > 0 {
			for tc in res.message.tool_calls {
				if is_turn_cancelled() {
					if hooks.on_log != nil {
						hooks.on_log(fmt.tprintf("%s[cancelled]%s Skipped remaining tools.", C_YELLOW, C_RESET), hooks.userdata)
					}
					return Turn_Result{ok = false, cancelled = true, err = "Cancelled by user", usage = total_turn_usage}
				}
				sess.usage.tool_calls += 1
				if hooks.on_tool_start != nil do hooks.on_tool_start(tc, hooks.userdata)
				out := execute_tool(tc)
				if hooks.on_tool_end != nil do hooks.on_tool_end(tc, out, hooks.userdata)
				append(&sess.messages, Message{
					role         = strings.clone("tool"),
					tool_call_id = strings.clone(tc.id),
					content      = out,
				})
			}

			if inject_steers(sess, hooks) {
				continue
			}
			continue
		}

		if inject_steers(sess, hooks) {
			continue
		}

		return Turn_Result{ok = true, content = last_content, usage = total_turn_usage}
	}

	if hooks.on_log != nil {
		hooks.on_log(fmt.tprintf("%s[warn]%s Reached max_tool_steps (%d).", C_YELLOW, C_RESET, cfg.max_tool_steps), hooks.userdata)
	}
	return Turn_Result{ok = true, content = last_content, usage = total_turn_usage}
}

@(private = "file")
inject_steers :: proc(sess: ^Session, hooks: Turn_Hooks) -> bool {
	if hooks.drain_steer == nil do return false
	steers := hooks.drain_steer(hooks.userdata)
	if len(steers) == 0 do return false
	for sm in steers {
		if hooks.on_log != nil {
			hooks.on_log(fmt.tprintf("%s[steering →]%s %s", C_MAGENTA, C_RESET, sm), hooks.userdata)
		}
		append(&sess.messages, Message{role = strings.clone("user"), content = sm})
	}
	return true
}
