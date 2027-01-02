package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
call_codemode :: proc(code: string) -> string {
	arguments, _ := json.marshal(struct {code: string}{code = code}, allocator = context.temp_allocator)
	return execute_tool(Tool_Call{name = "codemode", arguments = string(arguments)}, context.temp_allocator)
}

@(test)
test_codemode_tool_contract :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "melz-codemode-*", context.temp_allocator)
	testing.expect_value(t, dir_err, nil)
	if dir_err != nil do return
	defer os.remove_all(dir)

	config_home, has_config_home := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator)
	testing.expect_value(t, os.set_env("XDG_CONFIG_HOME", dir), nil)
	defer {
		if has_config_home {
			_ = os.set_env("XDG_CONFIG_HOME", config_home)
		} else {
			_ = os.unset_env("XDG_CONFIG_HOME")
		}
	}
	testing.expect_value(t, os.make_directory_all(melz_home_dir(context.temp_allocator)), nil)

	melz_bin, _ := filepath.join({dir, "melz-test-bin"}, context.temp_allocator)
	build, _, stderr, build_err := os.process_exec(os.Process_Desc{
		command = {"odin", "build", "src", fmt.tprintf("-out:%s", melz_bin)},
	}, context.temp_allocator)
	testing.expect(t, build_err == nil && build.exited && build.exit_code == 0, string(stderr))
	if build_err != nil || !build.exited || build.exit_code != 0 do return
	prev_arg := os.args[0]
	os.args[0] = melz_bin
	defer os.args[0] = prev_arg

	testing.expect_value(t, os.write_entire_file(melz_path("config.json", context.temp_allocator),
		`{"mcp_servers":{"fixture":{"command":["python3","tests/codemode_mcp.py"]}}}`), nil)
	testing.expect_value(t, os.write_entire_file(melz_path("codemode_state.json", context.temp_allocator),
		`{"count":5}`), nil)

	testing.expect_value(t, call_codemode(`
		console.log("isolated:", typeof require, typeof process, typeof fetch);
		console.warn("wait", { ok: true });
		console.error("example");
		const promise = Promise.resolve(20).then(n => n + 1);
		const x = await promise;
		state.count++;
		return {value: x * 2, count: state.count};
	`), "exit_code: 0\nisolated: undefined undefined undefined\n[warn] wait {\"ok\":true}\n[err] example\n{\"value\":42,\"count\":6}\n")
	testing.expect_value(t, call_codemode(`return state.count;`), "exit_code: 0\n6\n")
	testing.expect_value(t, call_codemode(`await new Promise(() => {}); state.count = 7;`), "exit_code: 0\n")
	testing.expect_value(t, call_codemode(`state.count = 7;`), "exit_code: 0\n")

	testing.expect_value(t, call_codemode(`
		console.log(sh("printf synchronous").trim());
		console.log((await shAsync("printf asynchronous")).trim());
		const servers = await mcp.list();
		const tools = await mcp.tools("fixture");
		const echo = await mcp.call("fixture", "echo", {value: "あ\n\u0000"});
		const resources = await mcp.resources("fixture");
		const rawRead = __host_melz(JSON.stringify(["mcp", "read", "fixture", resources.resources[0].uri]));
		return [servers[0], tools.tools[0].name, echo.value, JSON.parse(rawRead).result.text];
	`), "exit_code: 0\nexit_code: 0\nsynchronous\nexit_code: 0\nasynchronous\n[\"fixture\",\"echo\",\"あ\\n\\u0000\",\"hello\"]\n")

	testing.expect_value(t, call_codemode(`return JSON.parse(await subagent.list());`), "exit_code: 0\n[]\n")
	errors := [?]struct {script, message: string}{
		{`return await mcp.call("fixture", "absent");`, "fixture rejection"},
		{`return await mcp.tools("absent");`, "unknown MCP server"},
		{`console.log("before"); state.count = 8; await Promise.reject(new Error("rejected"));`, "before\n--- error ---\nError: rejected"},
		{`throw "primitive rejection";`, "primitive rejection"},
		{`return (;`, "SyntaxError"},
		{`function recur() { recur(); } recur();`, "stack"},
		{`return new Uint8Array(80 * 1024 * 1024).length;`, "memory"},
	}
	for entry in errors {
		result := call_codemode(entry.script)
		testing.expect(t, strings.has_prefix(result, "exit_code: 1\n"), result)
		testing.expect(t, strings.contains(result, entry.message), result)
	}
		testing.expect_value(t, call_codemode(`throw "";`), "exit_code: 1\n")
	testing.expect_value(t, call_codemode(`return state.count;`), "exit_code: 0\n7\n")
	timeout := execute_codemode(`while (true) {}`, context.temp_allocator, 150 * time.Millisecond)
	testing.expect(t, strings.has_prefix(timeout, "exit_code: 1\n") && strings.contains(timeout, "timed out"), timeout)

	marker, _ := filepath.join({dir, "running"}, context.temp_allocator)
	canceller := thread.create_and_start_with_poly_data(marker, proc(path: string) {
		start := time.tick_now()
		for !os.is_file(path) && time.tick_since(start) < 3 * time.Second {
			time.sleep(10 * time.Millisecond)
		}
		set_turn_cancelled(true)
	})
	cancelled := call_codemode(`
		console.log("started");
		sh('touch "$XDG_CONFIG_HOME/running"');
		while (true) {}
	`)
	thread.join(canceller)
	thread.destroy(canceller)
	set_turn_cancelled(false)
	testing.expect(t, os.is_file(marker), "the worker reached the host callback before cancellation")
	testing.expect(t, strings.has_prefix(cancelled, "exit_code: 1\nstarted\n") &&
		strings.contains(cancelled, "cancelled by user"), cancelled)
	testing.expect_value(t, os.write_entire_file(melz_path("codemode_state.json", context.temp_allocator), "invalid"), nil)
	testing.expect_value(t, call_codemode(`return Object.keys(state).length;`), "exit_code: 0\n0\n")
}
