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
		ensure_quickjs()
		run({"odin", "build", "src", "-out:melz", "-o:speed"})
	case "debug":
		ensure_quickjs()
		run({"odin", "build", "src", "-out:melz", "-debug"})
	case "vet":
		ensure_quickjs()
		run({"odin", "check", "src", "-vet", "-strict-style"})
	case "test":
		ensure_quickjs()
		run({"odin", "test", "src"})
	case "run":
		ensure_quickjs()
		run({"odin", "run", "src"})
	case "install":
		ensure_quickjs()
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
		_ = os.remove("vendor/quickjs/libqjs.a")
		fmt.println("Cleaned melz and vendor/quickjs/libqjs.a")
	case:
		fmt.println("Usage: odin run build.odin -file -- [build|debug|vet|test|run|install|clean]")
		os.exit(1)
	}
}

ensure_quickjs :: proc() {
	if os.exists("vendor/quickjs/libqjs.a") do return
	fmt.println("Building vendored QuickJS-NG static library...")
	run({"clang", "-O2", "-fPIC", "-D_GNU_SOURCE", "-c",
		"vendor/quickjs/quickjs.c",
		"vendor/quickjs/dtoa.c",
		"vendor/quickjs/libregexp.c",
		"vendor/quickjs/libunicode.c",
	})
	run({"ar", "rcs", "vendor/quickjs/libqjs.a", "quickjs.o", "dtoa.o", "libregexp.o", "libunicode.o"})
	_ = os.remove("quickjs.o")
	_ = os.remove("dtoa.o")
	_ = os.remove("libregexp.o")
	_ = os.remove("libunicode.o")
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
