package build

import "core:fmt"
import "core:os"
import "core:path/filepath"

main :: proc() {
	cmd := "build"
	if len(os.args) > 1 {
		cmd = os.args[1]
	}

	switch cmd {
	case "build", "release":
		ensure_odin_js()
		run({"odin", "build", "src", "-out:melz", "-o:speed"})
	case "debug":
		ensure_odin_js()
		run({"odin", "build", "src", "-out:melz", "-debug"})
	case "vet":
		ensure_odin_js()
		run({"odin", "check", "src", "-vet", "-strict-style"})
	case "test":
		ensure_odin_js()
		run({"odin", "test", "src"})
	case "run":
		ensure_odin_js()
		run({"odin", "run", "src"})
	case "install":
		ensure_odin_js()
		run({"odin", "build", "src", "-out:melz", "-o:speed"})
		home := os.get_env("HOME", context.temp_allocator)
		dest_dir, _ := filepath.join({home, ".local", "bin"}, context.temp_allocator)
		os.make_directory_all(dest_dir)
		dest, _ := filepath.join({dest_dir, "melz"}, context.temp_allocator)
		data, err := os.read_entire_file("melz", context.temp_allocator)
		if err != nil {
			fmt.eprintf("install: failed reading melz: %v\n", err)
			os.exit(1)
		}
		tmp_dest, _ := filepath.join({dest_dir, "melz.tmp"}, context.temp_allocator)
		if werr := os.write_entire_file(tmp_dest, data, os.Permissions_Read_All + {.Write_User, .Execute_User, .Execute_Group, .Execute_Other}); werr != nil {
			fmt.eprintf("install: failed writing %s: %v\n", tmp_dest, werr)
			os.exit(1)
		}
		if rerr := os.rename(tmp_dest, dest); rerr != nil {
			_ = os.remove(tmp_dest)
			fmt.eprintf("install: failed replacing %s: %v\n", dest, rerr)
			os.exit(1)
		}
		fmt.printf("Installed %s\n", dest)
	case "clean":
		_ = os.remove("melz")
		fmt.println("Cleaned melz")
	case:
		fmt.println("Usage: odin run build.odin -file -- [build|debug|vet|test|run|install|clean]")
		os.exit(1)
	}
}

ensure_odin_js :: proc() {
	run({"git", "submodule", "update", "--init", "--checkout", "--", "vendor/odin-js"})
}

run :: proc(command: []string) {
	p, err := os.process_start(os.Process_Desc{
		command = command,
		stdin   = os.stdin,
		stdout  = os.stdout,
		stderr  = os.stderr,
	})
	if err != nil {
		fmt.eprintf("failed to start %v: %v\n", command, err)
		os.exit(1)
	}
	state, werr := os.process_wait(p)
	if werr != nil || !state.exited || state.exit_code != 0 {
		os.exit(state.exit_code != 0 ? state.exit_code : 1)
	}
}
