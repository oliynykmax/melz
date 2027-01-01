package main

import "core:fmt"
import "core:os"
import "core:strings"

// CODEMODE_PRELUDE is injected before the model's JS snippet in Node.js.
// Uses async execFile so Promise.all([subagent.spawn(...), mcp.call(...)]) runs in parallel!
@(private = "file")
CODEMODE_PRELUDE :: `
const { execFile, exec, execSync } = require("child_process");
const { promisify } = require("util");
const fs = require("fs");
const path = require("path");

const execFileAsync = promisify(execFile);
const execAsync = promisify(exec);

const os = require("os");
const MELZ_BIN = process.env.MELZ_BIN || "melz";
const STATE_PATH = path.join(os.homedir(), ".config", "melz", "codemode_state.json");

async function _runMelz(args) {
  const { stdout } = await execFileAsync(MELZ_BIN, args, {
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
  });
  return stdout.trim();
}

function _parseRpc(raw) {
  const obj = JSON.parse(raw);
  if (obj.error) {
    throw new Error(typeof obj.error === "string" ? obj.error : JSON.stringify(obj.error));
  }
  return obj.result !== undefined ? obj.result : obj;
}

const mcp = {
  async list() {
    return JSON.parse(await _runMelz(["mcp", "list"]));
  },
  async tools(server) {
    const res = _parseRpc(await _runMelz(["mcp", "tools", server]));
    return res.tools || res;
  },
  async call(server, tool, args = {}) {
    return _parseRpc(await _runMelz(["mcp", "call", server, tool, JSON.stringify(args)]));
  },
  async resources(server) {
    const res = _parseRpc(await _runMelz(["mcp", "resources", server]));
    return res.resources || res;
  },
  async readResource(server, uri) {
    return _parseRpc(await _runMelz(["mcp", "read", server, uri]));
  },
};

const subagent = {
  async spawn(name, task) {
    return await _runMelz(["subagent", "spawn", name, task]);
  },
  async send(name, message) {
    return await _runMelz(["subagent", "send", name, message]);
  },
  async list() {
    return JSON.parse(await _runMelz(["subagent", "list"]));
  },
  async kill(name) {
    return await _runMelz(["subagent", "kill", name]);
  },
};

function sh(cmd) {
  return execSync(cmd, { shell: "/bin/bash", encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
}

async function shAsync(cmd) {
  const { stdout } = await execAsync(cmd, { shell: "/bin/bash", encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
  return stdout;
}

let state = {};
try {
  if (fs.existsSync(STATE_PATH)) {
    state = JSON.parse(fs.readFileSync(STATE_PATH, "utf8"));
  }
} catch (_) {}

(async () => {
  try {
    const __result = await (async () => {
`

@(private = "file")
CODEMODE_EPILOGUE :: `
    })();
    try {
      fs.mkdirSync(path.dirname(STATE_PATH), { recursive: true });
      fs.writeFileSync(STATE_PATH, JSON.stringify(state, null, 2));
    } catch (_) {}
    if (__result !== undefined) {
      if (typeof __result === "string") {
        console.log(__result);
      } else {
        console.log(JSON.stringify(__result, null, 2));
      }
    }
  } catch (err) {
    console.error(err && err.stack ? err.stack : String(err));
    process.exit(1);
  }
})();
`

execute_codemode :: proc(code: string, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, CODEMODE_PRELUDE)
	strings.write_string(&b, code)
	strings.write_string(&b, "\n")
	strings.write_string(&b, CODEMODE_EPILOGUE)

	full_script := strings.to_string(b)

	home_dir := melz_home_dir(context.temp_allocator)
	os.make_directory_all(home_dir)
	tmp_script := melz_path(".codemode_run.js", context.temp_allocator)
	if werr := os.write_entire_file(tmp_script, full_script); werr != nil {
		return fmt.aprintf("Error writing temp codemode script: %v", werr, allocator = allocator)
	}
	defer _ = os.remove(tmp_script)

	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc{command = {"node", tmp_script}},
		context.temp_allocator,
	)
	if err != nil {
		return fmt.aprintf("Error launching node for codemode: %v", err, allocator = allocator)
	}

	raw_b := strings.builder_make(context.temp_allocator)
	if len(stdout) > 0 {
		strings.write_bytes(&raw_b, stdout)
		if stdout[len(stdout) - 1] != '\n' do strings.write_byte(&raw_b, '\n')
	}
	if len(stderr) > 0 {
		strings.write_string(&raw_b, "--- stderr ---\n")
		strings.write_bytes(&raw_b, stderr)
		if stderr[len(stderr) - 1] != '\n' do strings.write_byte(&raw_b, '\n')
	}

	raw_str := strings.to_string(raw_b)
	if len(raw_str) == 0 && state.exit_code == 0 {
		return strings.clone("(no output)", allocator)
	}

	body := truncate_head_tail(raw_str, context.temp_allocator)
	if state.exit_code != 0 {
		return fmt.aprintf("exit_code: %d\n%s", state.exit_code, body, allocator = allocator)
	}
	return strings.clone(body, allocator)
}
