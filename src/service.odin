package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "readlink")
	c_readlink :: proc(pathname: cstring, buf: rawptr, bufsiz: c.size_t) -> c.ssize_t ---
}

systemd_unit_path :: proc(allocator := context.temp_allocator) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do home = "."
	p, _ := filepath.join({home, ".config", "systemd", "user", "melz.service"}, allocator)
	return p
}

build_systemd_unit :: proc(exe_path: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		"[Unit]\n" +
		"Description=melz AI Coding Harness Daemon\n" +
		"After=network-online.target\n" +
		"\n" +
		"[Service]\n" +
		"Type=simple\n" +
		"ExecStart=%s serve\n" +
		"Restart=on-failure\n" +
		"RestartSec=2\n" +
		"\n" +
		"[Install]\n" +
		"WantedBy=default.target\n",
		exe_path,
		allocator = allocator,
	)
}

@(private = "file")
resolve_self_exe :: proc(allocator := context.temp_allocator) -> string {
	buf: [4096]byte
	n := c_readlink("/proc/self/exe", &buf[0], c.size_t(len(buf)))
	if n > 0 {
		return strings.clone(string(buf[:n]), allocator)
	}
	if len(os.args) > 0 do return strings.clone(os.args[0], allocator)
	return strings.clone("melz", allocator)
}

@(private = "file")
systemd_user_available :: proc() -> bool {
	state, _, _, err := os.process_exec({
		command = {"systemctl", "--user", "show-environment"},
	}, context.temp_allocator)
	return err == nil && state.exit_code == 0
}

@(private = "file")
run_systemctl_user :: proc(args: []string) -> (bool, string) {
	cmd := make([dynamic]string, 0, len(args) + 2, context.temp_allocator)
	append(&cmd, "systemctl", "--user")
	for a in args do append(&cmd, a)
	state, stdout, stderr, err := os.process_exec({
		command = cmd[:],
	}, context.temp_allocator)
	if err != nil do return false, fmt.tprintf("%v", err)
	out := strings.trim_space(len(stderr) > 0 ? string(stderr) : string(stdout))
	return state.exit_code == 0, out
}

@(private = "file")
spawn_detached_daemon :: proc(exe_path: string, sock_path: string) -> bool {
	os.make_directory_all(melz_home_dir(context.temp_allocator))
	log_path := daemon_log_path(context.temp_allocator)
	shell_cmd := fmt.tprintf("nohup %q serve --socket %q >>%q 2>&1 </dev/null &", exe_path, sock_path, log_path)
	state, _, _, err := os.process_exec({
		command = {"/bin/bash", "-c", shell_cmd},
	}, context.temp_allocator)
	if err != nil || state.exit_code != 0 do return false

	for _ in 0 ..< 25 {
		if _, alive := daemon_ping(sock_path); alive do return true
		time.sleep(100 * time.Millisecond)
	}
	return false
}

@(private = "file")
stop_daemon_now :: proc(sock_path: string) -> bool {
	stopped := false
	if daemon_shutdown(sock_path) {
		stopped = true
		for _ in 0 ..< 20 {
			if _, alive := daemon_ping(sock_path); !alive do break
			time.sleep(50 * time.Millisecond)
		}
	}
	if pid, ok_pid := read_daemon_pid(); ok_pid && daemon_pid_alive(pid) {
		daemon_kill_pid(pid)
		stopped = true
		for _ in 0 ..< 20 {
			if !daemon_pid_alive(pid) do break
			time.sleep(50 * time.Millisecond)
		}
	}
	_ = os.remove(sock_path)
	_ = os.remove(daemon_pid_path(context.temp_allocator))
	return stopped
}

print_service_help :: proc() {
	fmt.println("Usage: melz service <install|uninstall|start|stop|restart|status>")
	fmt.println("")
	fmt.println("Commands:")
	fmt.println("  install     Install systemd user unit (~/.config/systemd/user/melz.service) and start daemon")
	fmt.println("  uninstall   Stop daemon, disable & remove systemd user unit and runtime socket/pid files")
	fmt.println("  start       Start the melz background daemon")
	fmt.println("  stop        Stop the melz background daemon")
	fmt.println("  restart     Restart the melz background daemon")
	fmt.println("  status      Show service installation, PID, socket, and active sessions")
}

cmd_service :: proc(args: []string) {
	if len(args) == 0 {
		print_service_help()
		return
	}
	sock_path := daemon_socket_path(context.temp_allocator)
	unit_path := systemd_unit_path(context.temp_allocator)
	exe_path := resolve_self_exe(context.temp_allocator)

	switch args[0] {
	case "install":
		unit_dir := filepath.dir(unit_path)
		os.make_directory_all(unit_dir)
		unit_content := build_systemd_unit(exe_path, context.temp_allocator)
		if err := os.write_entire_file(unit_path, transmute([]byte)unit_content); err != nil {
			fmt.eprintf("Error writing %s: %v\n", unit_path, err)
			os.exit(1)
		}
		fmt.printf("%sInstalled%s %s\n", C_GREEN, C_RESET, unit_path)

		if systemd_user_available() {
			_, _ = run_systemctl_user({"daemon-reload"})
			ok_en, out_en := run_systemctl_user({"enable", "--now", "melz.service"})
			if ok_en {
				fmt.printf("%sEnabled and started%s melz.service via systemd --user\n", C_GREEN, C_RESET)
			} else {
				fmt.eprintf("%sWarning:%s systemctl --user enable --now failed: %s\n", C_YELLOW, C_RESET, out_en)
			}
		} else {
			if _, alive := daemon_ping(sock_path); alive {
				fmt.printf("%sDaemon already running%s (%s)\n", C_GREEN, C_RESET, sock_path)
			} else if spawn_detached_daemon(exe_path, sock_path) {
				if info, ok_p := daemon_ping(sock_path); ok_p {
					fmt.printf("%sStarted%s background daemon (pid %d · %s)\n", C_GREEN, C_RESET, info.pid, sock_path)
				} else {
					fmt.printf("%sStarted%s background daemon (%s)\n", C_GREEN, C_RESET, sock_path)
				}
			} else {
				fmt.eprintf("%sWarning:%s systemd --user bus unavailable and detached start failed (see %s)\n",
					C_YELLOW, C_RESET, daemon_log_path(context.temp_allocator))
				os.exit(1)
			}
		}

	case "uninstall":
		if systemd_user_available() {
			_, _ = run_systemctl_user({"disable", "--now", "melz.service"})
		}
		_ = stop_daemon_now(sock_path)
		if os.exists(unit_path) {
			if err := os.remove(unit_path); err != nil {
				fmt.eprintf("Error removing %s: %v\n", unit_path, err)
				os.exit(1)
			}
			fmt.printf("%sRemoved%s %s\n", C_GREEN, C_RESET, unit_path)
		} else {
			fmt.printf("Unit file not present (%s)\n", unit_path)
		}
		if systemd_user_available() {
			_, _ = run_systemctl_user({"daemon-reload"})
		}
		fmt.printf("%sUninstalled%s melz service.\n", C_GREEN, C_RESET)

	case "start":
		if info, alive := daemon_ping(sock_path); alive {
			fmt.printf("melz daemon is already running (pid %d · %s)\n", info.pid, sock_path)
			return
		}
		if systemd_user_available() && os.exists(unit_path) {
			ok_s, out_s := run_systemctl_user({"start", "melz.service"})
			if !ok_s {
				fmt.eprintf("Error starting melz.service: %s\n", out_s)
				os.exit(1)
			}
			fmt.printf("%sStarted%s melz.service\n", C_GREEN, C_RESET)
			return
		}
		if spawn_detached_daemon(exe_path, sock_path) {
			if info, ok_p := daemon_ping(sock_path); ok_p {
				fmt.printf("%sStarted%s melz daemon (pid %d · %s)\n", C_GREEN, C_RESET, info.pid, sock_path)
			} else {
				fmt.printf("%sStarted%s melz daemon (%s)\n", C_GREEN, C_RESET, sock_path)
			}
		} else {
			fmt.eprintf("Error: failed to start melz daemon (see %s)\n", daemon_log_path(context.temp_allocator))
			os.exit(1)
		}

	case "stop":
		if systemd_user_available() && os.exists(unit_path) {
			_, _ = run_systemctl_user({"stop", "melz.service"})
		}
		if stop_daemon_now(sock_path) {
			fmt.printf("%sStopped%s melz daemon.\n", C_GREEN, C_RESET)
		} else {
			fmt.println("melz daemon is not running.")
		}

	case "restart":
		if systemd_user_available() && os.exists(unit_path) {
			ok_r, out_r := run_systemctl_user({"restart", "melz.service"})
			if !ok_r {
				fmt.eprintf("Error restarting melz.service: %s\n", out_r)
				os.exit(1)
			}
			fmt.printf("%sRestarted%s melz.service\n", C_GREEN, C_RESET)
			return
		}
		_ = stop_daemon_now(sock_path)
		if spawn_detached_daemon(exe_path, sock_path) {
			if info, ok_p := daemon_ping(sock_path); ok_p {
				fmt.printf("%sRestarted%s melz daemon (pid %d · %s)\n", C_GREEN, C_RESET, info.pid, sock_path)
			}
		} else {
			fmt.eprintf("Error: failed to restart melz daemon (see %s)\n", daemon_log_path(context.temp_allocator))
			os.exit(1)
		}

	case "status":
		unit_installed := os.exists(unit_path)
		info, alive := daemon_ping(sock_path)
		fmt.printf("Unit:     %s (%s)\n", unit_installed ? "installed" : "not installed", unit_path)
		if alive {
			fmt.printf("Daemon:   %srunning%s (pid %d · uptime %ds · model %s · sessions %d)\n",
				C_GREEN, C_RESET, info.pid, info.uptime_s, info.model, info.sessions)
		} else {
			fmt.printf("Daemon:   %sstopped%s\n", C_DIM, C_RESET)
		}
		fmt.printf("Socket:   %s\n", sock_path)
		fmt.printf("Log:      %s\n", daemon_log_path(context.temp_allocator))

	case:
		fmt.eprintf("Unknown service subcommand: %s\n", args[0])
		print_service_help()
		os.exit(1)
	}
}
