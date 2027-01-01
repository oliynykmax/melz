package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

TOOL_HEAD_BYTES    :: 10 * 1024
TOOL_TAIL_BYTES    :: 10 * 1024
TOOL_MAX_INFLIGHT  :: 1024 * 1024 // 1 MiB in-flight memory cap
DEFAULT_BASH_TIMEOUT :: 120       // seconds

g_log_seq: int

// Both `bash` and `codemode` are always exposed, with no permission prompts.
TOOLS_SCHEMA_JSON :: `[
  {
    "type": "function",
    "function": {
      "name": "bash",
      "description": "Execute a bash command directly in the workspace and return its exit code and output. Full access, no permission prompts. Large outputs are truncated head+tail and spilled to ~/.config/melz/logs/.",
      "parameters": {
        "type": "object",
        "properties": {
          "command": {
            "type": "string",
            "description": "The bash command to run."
          },
          "timeout": {
            "type": "integer",
            "description": "Optional timeout in seconds (default 120)."
          }
        },
        "required": ["command"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "codemode",
      "description": "Execute an async JavaScript snippet inside an embedded QuickJS sandbox (no direct FS/network; 64 MiB RAM cap) with pre-injected helpers: await mcp.list(), await mcp.tools(server), await mcp.call(server, tool, args), await mcp.resources(server), await mcp.readResource(server, uri), await subagent.spawn(name, task), await subagent.send(name, msg), await subagent.list(), await subagent.kill(name), sh(cmd), await shAsync(cmd), and persistent 'state' object. Use console.log() or return a value; only compact output enters context.",
      "parameters": {
        "type": "object",
        "properties": {
          "code": {
            "type": "string",
            "description": "Async JavaScript body to execute (top-level await and return are supported)."
          }
        },
        "required": ["code"]
      }
    }
  }
]`

execute_tool :: proc(tc: Tool_Call, allocator := context.allocator) -> string {
	parsed, err := json.parse(transmute([]byte)tc.arguments, .JSON, false, context.temp_allocator)
	if err != .None {
		return fmt.aprintf("Error: invalid JSON arguments: %v", err, allocator = allocator)
	}
	args, is_obj := parsed.(json.Object)
	if !is_obj {
		return strings.clone("Error: arguments must be a JSON object", allocator)
	}

	switch tc.name {
	case "bash":
		cmd, ok := json_str(args, "command")
		if !ok || len(cmd) == 0 {
			return strings.clone("Error: missing 'command'", allocator)
		}
		timeout_secs := json_int(args, "timeout")
		if timeout_secs <= 0 do timeout_secs = DEFAULT_BASH_TIMEOUT
		return execute_bash(cmd, timeout_secs, allocator)

	case "codemode":
		code, ok := json_str(args, "code")
		if !ok || len(code) == 0 {
			return strings.clone("Error: missing 'code'", allocator)
		}
		return execute_codemode(code, allocator)

	case:
		return fmt.aprintf("Error: unknown tool '%s' (available: 'bash', 'codemode')", tc.name, allocator = allocator)
	}
}

// truncate_head_tail applies head+tail truncation to the raw output body ONLY (not headers)
// and spills the full output to ~/.config/melz/logs/<id>.txt so the model can inspect any part of it.
truncate_head_tail :: proc(raw: string, allocator := context.allocator) -> string {
	limit := TOOL_HEAD_BYTES + TOOL_TAIL_BYTES
	if len(raw) <= limit {
		return strings.clone(raw, allocator)
	}

	logs_dir := melz_path("logs", context.temp_allocator)
	os.make_directory_all(logs_dir)
	seq := sync.atomic_add(&g_log_seq, 1) + 1
	now := time.now()
	h, min, s := time.clock_from_time(now)
	log_path := fmt.tprintf("%s/%02d%02d%02d-%d.txt", logs_dir, h, min, s, seq)
	_ = os.write_entire_file(log_path, raw)

	omitted := len(raw) - limit
	return fmt.aprintf(
		"%s\n\n... [omitted %d bytes; full output: %s] ...\n\n%s",
		raw[:TOOL_HEAD_BYTES],
		omitted,
		log_path,
		raw[len(raw) - TOOL_TAIL_BYTES:],
		allocator = allocator,
	)
}

@(private = "file")
Pipe_Reader_Ctx :: struct {
	file:       ^os.File,
	buf:        strings.Builder,
	capped:     bool,
	done:       bool,
	total_read: int,
}

@(private = "file")
pipe_reader_proc :: proc(ctx: ^Pipe_Reader_Ctx) {
	chunk: [4096]byte
	for {
		n, err := os.read(ctx.file, chunk[:])
		if n > 0 {
			ctx.total_read += n
			if strings.builder_len(ctx.buf) < TOOL_MAX_INFLIGHT {
				rem := TOOL_MAX_INFLIGHT - strings.builder_len(ctx.buf)
				take := n < rem ? n : rem
				strings.write_bytes(&ctx.buf, chunk[:take])
				if take < n {
					ctx.capped = true
				}
			} else {
				ctx.capped = true
			}
		}
		if n == 0 || err != nil {
			break
		}
	}
	sync.atomic_store(&ctx.done, true)
}

execute_bash :: proc(cmd: string, timeout_secs: int, allocator := context.allocator) -> string {
	out_r, out_w, perr := os.pipe()
	if perr != nil {
		return fmt.aprintf("Error creating pipe: %v", perr, allocator = allocator)
	}

	proc_handle, start_err := os.process_start(os.Process_Desc{
		command = {"bash", "-c", cmd},
		stdout  = out_w,
		stderr  = out_w,
	})
	os.close(out_w)
	if start_err != nil {
		os.close(out_r)
		return fmt.aprintf("Error launching bash: %v", start_err, allocator = allocator)
	}

	rctx := new(Pipe_Reader_Ctx)
	rctx.file = out_r
	rctx.buf = strings.builder_make(context.temp_allocator)
	defer free(rctx)

	reader_t := thread.create_and_start_with_poly_data(rctx, pipe_reader_proc)

	start_time := time.now()
	timed_out := false
	cancelled := false

	for !sync.atomic_load(&rctx.done) {
		if is_turn_cancelled() {
			cancelled = true
			_ = os.process_kill(proc_handle)
			break
		}
		if rctx.capped {
			_ = os.process_kill(proc_handle)
			break
		}
		if time.duration_seconds(time.since(start_time)) >= f64(timeout_secs) {
			timed_out = true
			_ = os.process_kill(proc_handle)
			break
		}
		time.sleep(25 * time.Millisecond)
	}

	state, _ := os.process_wait(proc_handle)
	os.close(out_r)
	thread.join(reader_t)
	thread.destroy(reader_t)

	raw_out := strings.to_string(rctx.buf)
	body := truncate_head_tail(raw_out, context.temp_allocator)

	b := strings.builder_make(allocator)
	if cancelled {
		strings.write_string(&b, "exit_code: -1 (cancelled by user)\n")
	} else if timed_out {
		fmt.sbprintf(&b, "exit_code: -1 (timed out after %ds)\n", timeout_secs)
	} else if rctx.capped {
		fmt.sbprintf(&b, "exit_code: %d (killed: output exceeded 1MB cap, saw %d bytes)\n", state.exit_code, rctx.total_read)
	} else {
		fmt.sbprintf(&b, "exit_code: %d\n", state.exit_code)
	}

	if len(body) > 0 {
		strings.write_string(&b, body)
		if body[len(body) - 1] != '\n' {
			strings.write_byte(&b, '\n')
		}
	}
	return strings.to_string(b)
}
