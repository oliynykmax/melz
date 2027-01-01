package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:thread"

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

	for step := 0; cfg.max_tool_steps <= 0 || step < cfg.max_tool_steps; step += 1 {
		if is_turn_cancelled() {
			return Turn_Result{ok = false, cancelled = true, err = "Cancelled by user", usage = total_turn_usage}
		}

		maybe_auto_compact(sess, api_key, cfg, hooks.on_log, hooks.userdata)

		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
		if hooks.on_status != nil {
			hooks.on_status(fmt.tprintf("%s…", sess.model), hooks.userdata)
		}

		res := call_deepseek_stream(
			cfg.api_url,
			api_key,
			sess.model,
			sess.effort,
			sess.messages[:],
			true,
			hooks.on_delta,
			hooks.on_log,
			hooks.userdata,
		)

		if res.cancelled {
			if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
			if hooks.on_log != nil {
				hooks.on_log(fmt.tprintf("%s[cancelled]%s Turn interrupted.", C_YELLOW, C_RESET), hooks.userdata)
			}
			return Turn_Result{ok = false, cancelled = true, err = res.err, usage = total_turn_usage}
		}

		if len(res.err) > 0 {
			if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)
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
		if hooks.on_clear_stream != nil do hooks.on_clear_stream(hooks.userdata)

		if len(res.message.tool_calls) > 0 {
			if is_turn_cancelled() {
				if hooks.on_log != nil {
					hooks.on_log(fmt.tprintf("%s[cancelled]%s Skipped remaining tools.", C_YELLOW, C_RESET), hooks.userdata)
				}
				return Turn_Result{ok = false, cancelled = true, err = "Cancelled by user", usage = total_turn_usage}
			}

			outputs := run_tool_calls_parallel(res.message.tool_calls, hooks, context.allocator)
			defer delete(outputs)

			for tc, i in res.message.tool_calls {
				sess.usage.tool_calls += 1
				if hooks.on_tool_end != nil do hooks.on_tool_end(tc, outputs[i], hooks.userdata)
				append(&sess.messages, Message{
					role         = strings.clone("tool"),
					tool_call_id = strings.clone(tc.id),
					content      = outputs[i],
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
Tool_Worker_Task :: struct {
	tc:        Tool_Call,
	out_slot:  ^string,
	allocator: mem.Allocator,
}

@(private = "file")
tool_worker_proc :: proc(task: ^Tool_Worker_Task) {
	defer free_all(context.temp_allocator)
	task.out_slot^ = execute_tool(task.tc, task.allocator)
}

// run_tool_calls_parallel executes 1 tool directly, or N > 1 tools concurrently on OS worker threads,
// returning outputs in deterministic original order.
run_tool_calls_parallel :: proc(
	calls: []Tool_Call,
	hooks: Turn_Hooks,
	allocator := context.allocator,
) -> []string {
	n := len(calls)
	outputs := make([]string, n, allocator)
	if n == 0 do return outputs

	if n == 1 {
		if hooks.on_tool_start != nil do hooks.on_tool_start(calls[0], hooks.userdata)
		outputs[0] = execute_tool(calls[0], allocator)
		return outputs
	}

	if hooks.on_status != nil {
		hooks.on_status(fmt.tprintf("running %d tools in parallel… (Ctrl+C cancel)", n), hooks.userdata)
	}

	tasks := make([]Tool_Worker_Task, n, context.temp_allocator)
	workers := make([]^thread.Thread, n, context.temp_allocator)

	for i := 0; i < n; i += 1 {
		tasks[i] = Tool_Worker_Task{
			tc        = calls[i],
			out_slot  = &outputs[i],
			allocator = allocator,
		}
		workers[i] = thread.create_and_start_with_poly_data(&tasks[i], tool_worker_proc)
	}

	for w in workers {
		thread.join(w)
		thread.destroy(w)
	}

	return outputs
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
