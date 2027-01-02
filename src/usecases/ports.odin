// What toolgun does, written against ports for the disk, the environment, the
// machine and the network so the same use cases serve the CLI, a GUI and tests.
package usecases

import "base:runtime"

import "../domain"

Entry_Kind :: enum {
	Missing,
	File,
	Directory,
	Other,
}

// A folder's entry. kind follows a symbolic link; link says whether it was one.
Entry :: struct {
	name: string,
	kind: Entry_Kind,
	link: bool,
}

File_System :: struct {
	kind:           proc(path: string) -> Entry_Kind,
	read_file:      proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool),
	write_file:     proc(path: string, data: []byte) -> bool,
	// Create exclusively, without following an existing file or link.
	write_new_file: proc(path: string, data: []byte) -> bool,
	copy_file:      proc(from, to: string) -> bool,
	// Makes a folder and any missing parents.
	make_directory: proc(path: string) -> bool,
	// Create one new folder; existing destinations are a conflict.
	make_new_directory: proc(path: string) -> bool,
	// Removes a file or a folder with all it holds (what a failed Smart
	// Port wrote in its own new folder).
	remove_tree:    proc(path: string) -> bool,
	list_directory: proc(path: string, allocator: runtime.Allocator) -> (entries: []Entry, ok: bool),
	absolute_path:  proc(path: string, allocator: runtime.Allocator) -> string,
	// Whether two paths are the same file or folder, through links.
	same:           proc(a, b: string) -> bool,
	// When a file was last written, in Unix seconds.
	modified:       proc(path: string) -> (unix_seconds: i64, ok: bool),
	// What a file holds from offset to its end, at most limit bytes, and its
	// size: for following a log as it grows.
	read_from:      proc(path: string, offset: i64, limit: int, allocator: runtime.Allocator) -> (data: []byte, size: i64, ok: bool),
	// What a file, folder or link is, not following a link: its kind, size,
	// permissions, modification time and, for a link, its target. path is left
	// empty for the caller.
	stat:           proc(path: string, allocator: runtime.Allocator) -> (entry: domain.Tree_Entry, ok: bool),
	// A digest of a file's contents (XXH3-128), read in pieces.
	hash_file:      proc(path: string) -> (digest: u128, ok: bool),
	// Renames a file or folder within one file system.
	rename:         proc(from, to: string) -> bool,
	// Makes link a symbolic link to target.
	make_link:      proc(target, link: string) -> bool,
	// Removes a file, a link (not what it points to) or a folder with all it holds.
	remove_all:     proc(path: string) -> bool,
	// Marks a file executable (0755 on Unix; no-op on Windows).
	set_executable: proc(path: string) -> bool,
}

Environment :: struct {
	get:               proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool),
	// A variable as the user saved it, where the system keeps it (the registry on
	// Windows), for a process started before it was set. Elsewhere: not found.
	get_saved:         proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool),
	working_directory: proc(allocator: runtime.Allocator) -> string,
	// toolgun's settings folder.
	config_directory:  proc(allocator: runtime.Allocator) -> string,
	// Where Steam is installed: the registry on Windows, its usual folders elsewhere.
	steam_roots:       proc(allocator: runtime.Allocator) -> []string,
	// Where a search for installs starts: drives, the home folder, mounts.
	search_roots:      proc(allocator: runtime.Allocator) -> []string,
	// The path of the running toolgun executable.
	executable_path:   proc(allocator: runtime.Allocator) -> string,
}

Processes :: struct {
	// The executables of running programs, as host paths: a program under Wine
	// or Proton gives its Windows executable, through its prefix's drives.
	executables: proc(allocator: runtime.Allocator) -> []string,
	// Starts a program that outlives toolgun, with env (KEY=VALUE) added to
	// toolgun's own environment. error is the system's reason.
	start:       proc(command: []string, working_directory: string, env: []string) -> (error: string),
	// Runs a program in toolgun's place, with env's KEY=VALUE entries set and a
	// bare KEY removed: on Linux and macOS it replaces toolgun and returns only
	// when it cannot start; on Windows toolgun waits for it and gives its exit code.
	exec:        proc(command: []string, env: []string) -> (exit_code: int, error: string),
	// Runs a program to its end, handing each line it writes (standard output
	// and error, a carriage return ending a line too) to on_line as it comes.
	// Cancelling progress kills the program. error is set when it could not start.
	run:         proc(command: []string, working_directory: string, on_line: Line_Handler, progress: ^Progress) -> (exit_code: int, error: string),
	// The environment of a running program of this user: the first of names
	// (executable file names) that runs, and which it was. Linux only; elsewhere
	// name is empty.
	environment: proc(names: []string, allocator: runtime.Allocator) -> (env: []string, name: string),
	// The programs of this user with a file open, a working folder or a file
	// mapped under one of folders (paths with links resolved). Other users'
	// programs cannot be seen. ok is false where toolgun cannot tell (Windows).
	holders:     proc(folders: []string, allocator: runtime.Allocator) -> (holders: []domain.Holder, ok: bool),
	// The running programs of this user with their command lines (empty where
	// the system does not give them).
	list:        proc(allocator: runtime.Allocator) -> []Running_Program,
	// Asks the windows of pids whose title holds title to close, as the X in
	// the title bar does, so a program can still ask about unsaved work. asked
	// is false when none is there (yet), able where toolgun cannot do it.
	close_windows: proc(pids: []int, title: string) -> (asked, able: bool),
	// Starts a program that is written to and read from line by line until it
	// is closed. error is the system's reason.
	converse:    proc(command: []string, working_directory: string) -> (conversation: Conversation, error: string),
	// Starts a program that is fed bytes until it is closed (pictures, to a
	// video encoder). error is the system's reason.
	feed:        proc(command: []string) -> (feed: Feed, error: string),
}

// A running program that takes bytes and says little: what it says is read
// when it is closed.
Feed :: struct {
	data:  rawptr,
	// False once the program has stopped reading.
	write: proc(data: rawptr, bytes: []byte) -> bool,
	// Ends its input and waits for it: how it ended and what it said.
	close: proc(data: rawptr, allocator: runtime.Allocator) -> (exit_code: int, said: string),
}

// A running program that answers lines with lines.
Conversation :: struct {
	data:  rawptr,
	// Writes a line; false once the program has stopped reading.
	write: proc(data: rawptr, line: string) -> bool,
	// Waits for the next line, without its line break; false once the program
	// has stopped writing.
	read:  proc(data: rawptr, allocator: runtime.Allocator) -> (line: string, ok: bool),
	// Ends the program: its input closes, and it is stopped when it does not
	// exit by itself. A read that waits returns.
	close: proc(data: rawptr),
}

Running_Program :: struct {
	pid:          int,
	executable:   string,
	command_line: string,
}

// Takes the lines of a running program; data is the caller's own.
Line_Handler :: struct {
	procedure: proc(data: rawptr, line: string),
	data:      rawptr,
}

System_Probe :: struct {
	read:             proc(allocator: runtime.Allocator) -> domain.System,
	// Logical processors, cheaply: what a launch can ask without reading the rest.
	threads:          proc() -> int,
	// Bytes this process can still take: the system's available memory, or
	// less under a cgroup (container, systemd scope) memory limit; 0 when
	// unknown.
	available_memory: proc() -> u64,
}

// The body of an HTTP GET, or why there is none.
Http_Response :: struct {
	body:  []byte,
	error: string,
}

// One request to a web server, not cached. The URL, the headers and a body
// up to 64 KiB can carry secrets (a session, a ticket, a signed address):
// they reach the transfer program through a pipe, never its command line or
// a file. A larger body goes through a temporary file, so only bodies
// without secrets may be that large.
Http_Request :: struct {
	method:    string,
	url:       string,
	// "Name: value".
	headers:   []string,
	body:      []byte,
	// A file sent as the body instead of body.
	body_file: string,
	// Seconds before giving up; 0 is two minutes.
	timeout:   int,
	// Cancelling it stops the request.
	progress:  ^Progress,
}

// A request's answer: the status and body, or why there is none.
Http_Reply :: struct {
	status:    int,
	body:      []byte,
	error:     string,
	cancelled: bool,
}

Http :: struct {
	// GETs every URL at once and returns the responses in the same order.
	get_all: proc(urls: []string, allocator: runtime.Allocator) -> []Http_Response,
	// Sends one request and waits for its answer.
	request: proc(request: Http_Request, allocator: runtime.Allocator) -> Http_Reply,
}

// Why the Steam client gave no login.
Steam_Failure :: enum u8 {
	None,
	// The library is not there or does not load.
	Library_Missing,
	// The library is not one this system runs.
	Unsupported,
	Not_Running,
	Signed_Out,
	// The account does not have the app.
	No_Licence,
	// Steam runs offline or cannot reach its servers.
	Offline,
	Failed,
}

// What the Steam client says of its account. ticket is a web API ticket in
// hex, a secret.
Steam_Login :: struct {
	ticket:   string,
	steam_id: u64,
	name:     string,
}

// The Steam client, through the Steam library of an install. Steam runs the
// caller as app_id from begin_login to end_login only, so the account is
// not shown in game for longer than a login takes.
Steam :: struct {
	// Loads library, starts as app_id and waits for a web ticket named for
	// identity. message is Steam's own words when it fails.
	begin_login: proc(library: string, app_id: u32, identity: string, allocator: runtime.Allocator) -> (login: Steam_Login, failure: Steam_Failure, message: string),
	// Cancels the ticket and shuts the library down.
	end_login:   proc(),
}

// The optional hand model (MediaPipe on ONNX Runtime). load downloads its
// pinned files into folder on first use, checks their SHA-256 and opens the
// model; error says why there is none.
Inference :: struct {
	load_hand_model:    proc(folder: string) -> (model: domain.Hand_Landmark_Model, error: string),
	release_hand_model: proc(model: domain.Hand_Landmark_Model),
}

// AssetRipper, run headless: the Unity importer's reader of built games and
// asset bundles. export writes inputs (a _Data folder, bundle files or
// folders of them) as a Unity project under out, installing AssetRipper in
// tool_folder on first use; on_line gets its log lines. error says why not.
Unity_Ripper :: struct {
	export: proc(tool_folder: string, inputs: []string, out: string, on_line: Line_Handler, progress: ^Progress) -> (error: string),
}

// The ports every use case takes.
Services :: struct {
	files:     File_System,
	env:       Environment,
	processes: Processes,
	system:    System_Probe,
	http:      Http,
	steam:     Steam,
	inference: Inference,
	ripper:    Unity_Ripper,
	// What the user says of files that do not state their units.
	unit:      domain.Unit_Said,
}
