package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

find_mcp_server :: proc(cfg: Config, name: string) -> (Mcp_Server_Config, bool) {
	for srv in cfg.mcp_servers {
		if srv.name == name {
			return srv, true
		}
	}
	return {}, false
}

// mcp_rpc spawns a stdio MCP server, completes the MCP initialize handshake,
// sends a JSON-RPC 2.0 request (id=2), and returns the raw JSON response line.
mcp_rpc :: proc(
	srv: Mcp_Server_Config,
	method: string,
	params_json: string,
	allocator := context.allocator,
) -> (result_json: string, err_msg: string) {
	in_r, in_w, err_in := os.pipe()
	if err_in != nil {
		return "", fmt.aprintf("pipe(stdin) failed: %v", err_in, allocator = allocator)
	}
	out_r, out_w, err_out := os.pipe()
	if err_out != nil {
		os.close(in_r)
		os.close(in_w)
		return "", fmt.aprintf("pipe(stdout) failed: %v", err_out, allocator = allocator)
	}

	proc_handle, start_err := os.process_start(os.Process_Desc{
		command = srv.command,
		stdin   = in_r,
		stdout  = out_w,
		stderr  = os.stderr,
	})
	os.close(in_r)
	os.close(out_w)
	if start_err != nil {
		os.close(in_w)
		os.close(out_r)
		return "", fmt.aprintf("failed to start MCP server '%s': %v", srv.name, start_err, allocator = allocator)
	}
	defer {
		os.close(in_w)
		os.close(out_r)
		_ = os.process_kill(proc_handle)
		_, _ = os.process_wait(proc_handle)
	}

	// 1. Send initialize request (id: 1)
	init_req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"melz","version":"0.1.0"}}}` + "\n"
	if _, werr := os.write(in_w, transmute([]byte)init_req); werr != nil {
		return "", fmt.aprintf("write initialize failed: %v", werr, allocator = allocator)
	}

	// Read until response with id == 1
	if _, ok := read_rpc_response_for_id(out_r, 1, context.temp_allocator); !ok {
		return "", strings.clone("MCP server closed before initialize response", allocator)
	}

	// 2. Send notifications/initialized
	notif := `{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n"
	_, _ = os.write(in_w, transmute([]byte)notif)

	// 3. Send actual request (id: 2)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":2,"method":`)
	write_json_string(&b, method)
	if len(params_json) > 0 {
		strings.write_string(&b, `,"params":`)
		strings.write_string(&b, params_json)
	} else {
		strings.write_string(&b, `,"params":{}`)
	}
	strings.write_string(&b, "}\n")
	req_str := strings.to_string(b)
	if _, werr := os.write(in_w, transmute([]byte)req_str); werr != nil {
		return "", fmt.aprintf("write request failed: %v", werr, allocator = allocator)
	}

	resp_line, ok_resp := read_rpc_response_for_id(out_r, 2, allocator)
	if !ok_resp {
		return "", strings.clone("MCP server closed before method response", allocator)
	}
	return resp_line, ""
}

@(private = "file")
read_file_line :: proc(f: ^os.File, allocator := context.allocator) -> (string, bool) {
	buf := make([dynamic]byte, 0, 512, allocator)
	b: [1]byte
	for {
		n, err := os.read(f, b[:])
		if n == 0 || err != nil {
			if len(buf) == 0 {
				delete(buf)
				return "", false
			}
			break
		}
		if b[0] == '\n' do break
		if b[0] != '\r' do append(&buf, b[0])
	}
	return string(buf[:]), true
}

@(private = "file")
read_rpc_response_for_id :: proc(f: ^os.File, want_id: int, allocator := context.allocator) -> (string, bool) {
	for _ in 0 ..< 200 {
		line, ok := read_file_line(f, context.temp_allocator)
		if !ok do return "", false
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 || trimmed[0] != '{' do continue

		parsed, err := json.parse(transmute([]byte)trimmed, .JSON, false, context.temp_allocator)
		if err != .None do continue
		obj, is_obj := parsed.(json.Object)
		if !is_obj do continue
		if _, has_id := obj["id"]; !has_id do continue
		if json_int(obj, "id") == want_id {
			return strings.clone(trimmed, allocator), true
		}
	}
	return "", false
}

// cmd_mcp handles `melz mcp <list|tools|call|resources|read> ...` for both bash and codemode.
cmd_mcp :: proc(cfg: Config, args: []string) {
	if len(args) == 0 || args[0] == "list" {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for srv, idx in cfg.mcp_servers {
			if idx > 0 do strings.write_byte(&b, ',')
			write_json_string(&b, srv.name)
		}
		strings.write_byte(&b, ']')
		fmt.println(strings.to_string(b))
		return
	}

	sub := args[0]
	switch sub {
	case "tools":
		if len(args) < 2 {
			fmt.eprintln("Usage: melz mcp tools <server>")
			os.exit(1)
		}
		srv, ok := find_mcp_server(cfg, args[1])
		if !ok {
			fmt.eprintf("Error: unknown MCP server '%s'\n", args[1])
			os.exit(1)
		}
		resp, err := mcp_rpc(srv, "tools/list", "{}")
		if len(err) > 0 {
			fmt.eprintln(err)
			os.exit(1)
		}
		fmt.println(resp)

	case "call":
		if len(args) < 3 {
			fmt.eprintln("Usage: melz mcp call <server> <tool> [json_args]")
			os.exit(1)
		}
		srv, ok := find_mcp_server(cfg, args[1])
		if !ok {
			fmt.eprintf("Error: unknown MCP server '%s'\n", args[1])
			os.exit(1)
		}
		tool_args := "{}"
		if len(args) >= 4 && len(args[3]) > 0 {
			tool_args = args[3]
		}
		pb := strings.builder_make(context.temp_allocator)
		strings.write_string(&pb, `{"name":`)
		write_json_string(&pb, args[2])
		strings.write_string(&pb, `,"arguments":`)
		strings.write_string(&pb, tool_args)
		strings.write_byte(&pb, '}')

		resp, err := mcp_rpc(srv, "tools/call", strings.to_string(pb))
		if len(err) > 0 {
			fmt.eprintln(err)
			os.exit(1)
		}
		fmt.println(resp)

	case "resources":
		if len(args) < 2 {
			fmt.eprintln("Usage: melz mcp resources <server>")
			os.exit(1)
		}
		srv, ok := find_mcp_server(cfg, args[1])
		if !ok {
			fmt.eprintf("Error: unknown MCP server '%s'\n", args[1])
			os.exit(1)
		}
		resp, err := mcp_rpc(srv, "resources/list", "{}")
		if len(err) > 0 {
			fmt.eprintln(err)
			os.exit(1)
		}
		fmt.println(resp)

	case "read":
		if len(args) < 3 {
			fmt.eprintln("Usage: melz mcp read <server> <uri>")
			os.exit(1)
		}
		srv, ok := find_mcp_server(cfg, args[1])
		if !ok {
			fmt.eprintf("Error: unknown MCP server '%s'\n", args[1])
			os.exit(1)
		}
		pb := strings.builder_make(context.temp_allocator)
		strings.write_string(&pb, `{"uri":`)
		write_json_string(&pb, args[2])
		strings.write_byte(&pb, '}')
		resp, err := mcp_rpc(srv, "resources/read", strings.to_string(pb))
		if len(err) > 0 {
			fmt.eprintln(err)
			os.exit(1)
		}
		fmt.println(resp)

	case:
		fmt.eprintln("Usage: melz mcp <list|tools|call|resources|read> ...")
		os.exit(1)
	}
}
