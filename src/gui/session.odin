package main

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import sdl "vendor:sdl3"

import "../adapters"
import "../presenters"

// toolgun-gui --session NAME [--engine DIR] [--project PATH] [--tool KEY]: toolgun's
// window for one s&box editor, as the editor's toolgun button starts it (NAME is
// sbox-PID). The window uses that editor's install and opens its project, and KEY
// (a tool's key, as in GUI settings: retargeter, rigger, asset_check …) opens that
// tool's window. One window serves a session: the first listens on a loopback port
// it writes, with a token, to sessions/NAME in toolgun's settings folder; a later
// launch with the same NAME hands its tool to it, which comes to the front, and
// exits.
Session :: struct {
	name:      string,
	engine:    string,
	tool:      Maybe(presenters.Tool),
	// The rendezvous file and what a hand-off must carry.
	file:      string,
	token:     string,
	listener:  net.TCP_Socket,
	listening: bool,
	// Hand-offs the listener took, for the main thread: a tool, or nil for the
	// toolgun window.
	lock:      sync.Mutex,
	asked:     [dynamic]Maybe(presenters.Tool),
}

session: Session

session_parse :: proc(args: []string) {
	for i := 0; i + 1 < len(args); i += 2 {
		value := args[i + 1]
		switch args[i] {
		case "--session":
			session.name = value
		case "--engine":
			session.engine = value
		case "--tool":
			session.tool = session_tool(value)
			if session.tool == nil {
				fmt.eprintfln("toolgun: --tool %s is not a tool's key", value)
			}
		}
	}
}

// Before SDL starts: hands the request to the session's window when it runs, so
// this launch can exit. Otherwise this window becomes the session's.
session_forward :: proc() -> (handed: bool) {
	if session.name == "" || shot.path != "" {
		return false
	}
	for c in session.name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {
			fmt.eprintfln("toolgun: --session %s: only letters, digits, '-', '_' and '.'", session.name)
			session.name = ""
			return false
		}
	}
	services := adapters.os_services()
	folder, _ := filepath.join({services.env.config_directory(context.temp_allocator), "sessions"}, context.temp_allocator)
	_ = os.make_directory_all(folder)
	session.file, _ = filepath.join({folder, session.name}, context.allocator)

	// Twice: a file left by a window that is gone is taken over once.
	for _ in 0 ..< 2 {
		if f, err := os.open(session.file, {.Write, .Create, .Excl}); err == nil {
			// This window is the session's; listening fills the file in.
			os.close(f)
			return false
		}
		if session_hand_off() {
			return true
		}
		_ = os.remove(session.file)
	}
	session.file = ""
	return false
}

// Sends "TOKEN KEY" to the port in the session's file; true once the window
// there answers ok.
@(private = "file")
session_hand_off :: proc() -> bool {
	// A window that has just made the file writes its port within moments.
	text: string
	for _ in 0 ..< 30 {
		data, err := os.read_entire_file(session.file, context.temp_allocator)
		if err != nil {
			return false
		}
		if text = strings.trim_space(string(data)); text != "" {
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	port_text, _, token := strings.partition(text, " ")
	port, ok := strconv.parse_int(port_text)
	if !ok || token == "" {
		return false
	}
	socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if dial_err != nil {
		return false
	}
	defer net.close(socket)
	key := "-"
	if tool, has := session.tool.?; has {
		key = presenters.TOOLS[tool].key
	}
	message := fmt.tprintf("%s %s\n", token, key)
	if _, err := net.send_tcp(socket, transmute([]byte)message); err != nil {
		return false
	}
	_ = net.set_option(socket, .Receive_Timeout, 5 * time.Second)
	reply: [16]byte
	n, _ := net.recv_tcp(socket, reply[:])
	return strings.has_prefix(string(reply[:n]), "ok")
}

// After the window is up: opens the asked tool, and listens for later launches.
session_start :: proc() {
	if tool, has := session.tool.?; has {
		tool_open(tool)
	}
	if session.file == "" {
		return
	}
	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0}, 8)
	if err != nil {
		fmt.eprintfln("toolgun: session %s: no loopback port: %v", session.name, err)
		_ = os.remove(session.file)
		return
	}
	endpoint, _ := net.bound_endpoint(listener)
	secret: [16]byte
	crypto.rand_bytes(secret[:])
	session.token = string(hex.encode(secret[:]))
	if os.write_entire_file(session.file, fmt.tprintf("%d %s\n", endpoint.port, session.token)) != nil {
		net.close(listener)
		return
	}
	session.listener, session.listening = listener, true
	thread.create_and_start(session_listen, self_cleanup = true, name = "toolgun session")
}

// The listener's thread: each connection is one hand-off.
@(private = "file")
session_listen :: proc() {
	for {
		client, _, err := net.accept_tcp(session.listener)
		if err != nil {
			return
		}
		_ = net.set_option(client, .Receive_Timeout, 2 * time.Second)
		buffer: [256]byte
		n, _ := net.recv_tcp(client, buffer[:])
		line := strings.trim_space(string(buffer[:n]))
		token, _, key := strings.partition(line, " ")
		if token == session.token {
			sync.mutex_lock(&session.lock)
			request: Maybe(presenters.Tool)
			if key != "-" {
				request = session_tool(key)
			}
			append(&session.asked, request)
			sync.mutex_unlock(&session.lock)
			_, _ = net.send_tcp(client, transmute([]byte)string("ok\n"))
			wake()
		}
		net.close(client)
	}
}

// On the main thread, when the loop wakes: the hand-offs, each bringing the
// toolgun window or its tool's window to the front.
session_poll :: proc() {
	if !session.listening {
		return
	}
	sync.mutex_lock(&session.lock)
	asked := slice.clone(session.asked[:], context.temp_allocator)
	clear(&session.asked)
	sync.mutex_unlock(&session.lock)
	for request in asked {
		if tool, has := request.?; has {
			tool_open(tool)
		} else if front := windows[.Main].window; front != nil {
			if .MINIMIZED in sdl.GetWindowFlags(front) {
				_ = sdl.RestoreWindow(front)
			}
			_ = sdl.RaiseWindow(front)
		}
	}
}

// The window is closing: later launches start a window of their own.
session_end :: proc() {
	if session.listening {
		_ = os.remove(session.file)
	}
}

@(private = "file")
session_tool :: proc(key: string) -> Maybe(presenters.Tool) {
	for info, tool in presenters.TOOLS {
		if info.key == key {
			return tool
		}
	}
	return nil
}
