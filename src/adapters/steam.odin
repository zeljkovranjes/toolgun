package adapters

import "base:runtime"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

import "../usecases"

// The Steam client through the steam_api library an s&box install ships,
// loaded at run time and called through its flat C API, declared here by
// hand. Callbacks come by manual dispatch, so nothing runs on another thread.

// GetTicketForWebApiResponse_t's callback number (k_iSteamUserCallbacks + 68).
@(private = "file")
WEB_TICKET_CALLBACK :: 168
// The longest ticket the callback carries.
@(private = "file")
WEB_TICKET_MAX :: 2560
// How long the engine waits for its ticket.
@(private = "file")
WEB_TICKET_SECONDS :: 10

// CallbackMsg_t.
@(private = "file")
Callback_Message :: struct {
	user:     i32,
	callback: i32,
	param:    [^]u8,
	size:     i32,
}

@(private = "file")
Steam_Api :: struct {
	library:       dynlib.Library,
	path:          string,
	init_flat:     proc "c" (message: ^[1024]u8) -> i32,
	shutdown:      proc "c" (),
	pipe:          proc "c" () -> i32,
	dispatch_init: proc "c" (),
	run_frame:     proc "c" (pipe: i32),
	next_callback: proc "c" (pipe: i32, message: ^Callback_Message) -> bool,
	free_callback: proc "c" (pipe: i32),
	user:          proc "c" () -> rawptr,
	friends:       proc "c" () -> rawptr,
	logged_on:     proc "c" (user: rawptr) -> bool,
	steam_id:      proc "c" (user: rawptr) -> u64,
	web_ticket:    proc "c" (user: rawptr, identity: cstring) -> u32,
	cancel_ticket: proc "c" (user: rawptr, ticket: u32),
	persona_name:  proc "c" (friends: rawptr) -> cstring,
}

// The library stays loaded once loaded: unloading Steam's library while it
// keeps threads of its own is not safe.
@(private = "file")
steam_client: struct {
	lock:   sync.Mutex,
	api:    Steam_Api,
	loaded: bool,
	// Between begin_login and end_login.
	active: bool,
	user:   rawptr,
	ticket: u32,
}

@(private = "file")
steam_load :: proc(path: string) -> (failure: usecases.Steam_Failure, message: string) {
	if steam_client.loaded {
		if steam_client.api.path == path {
			return .None, ""
		}
		return .Failed, "Steam's library of another install is already loaded: restart toolgun to use this one"
	}
	if !os.exists(path) {
		return .Library_Missing, fmt.tprintf("%s is not there", path)
	}
	library, ok := dynlib.load_library(path)
	if !ok {
		reason := dynlib.last_error()
		lower := strings.to_lower(reason, context.temp_allocator)
		// A library for another system or processor.
		if strings.contains(lower, "elf") || strings.contains(lower, "wrong") || strings.contains(lower, "%1") || strings.contains(lower, "architecture") {
			return .Unsupported, fmt.tprintf("this system cannot load %s: %s", path, reason)
		}
		return .Library_Missing, fmt.tprintf("could not load %s: %s", path, reason)
	}
	a := &steam_client.api
	a.library = library
	symbols := [?]struct {
		name:  string,
		place: ^rawptr,
	} {
		{"SteamAPI_InitFlat", (^rawptr)(&a.init_flat)},
		{"SteamAPI_Shutdown", (^rawptr)(&a.shutdown)},
		{"SteamAPI_GetHSteamPipe", (^rawptr)(&a.pipe)},
		{"SteamAPI_ManualDispatch_Init", (^rawptr)(&a.dispatch_init)},
		{"SteamAPI_ManualDispatch_RunFrame", (^rawptr)(&a.run_frame)},
		{"SteamAPI_ManualDispatch_GetNextCallback", (^rawptr)(&a.next_callback)},
		{"SteamAPI_ManualDispatch_FreeLastCallback", (^rawptr)(&a.free_callback)},
		{"SteamAPI_SteamUser_v023", (^rawptr)(&a.user)},
		{"SteamAPI_SteamFriends_v018", (^rawptr)(&a.friends)},
		{"SteamAPI_ISteamUser_BLoggedOn", (^rawptr)(&a.logged_on)},
		{"SteamAPI_ISteamUser_GetSteamID", (^rawptr)(&a.steam_id)},
		{"SteamAPI_ISteamUser_GetAuthTicketForWebApi", (^rawptr)(&a.web_ticket)},
		{"SteamAPI_ISteamUser_CancelAuthTicket", (^rawptr)(&a.cancel_ticket)},
		{"SteamAPI_ISteamFriends_GetPersonaName", (^rawptr)(&a.persona_name)},
	}
	for s in symbols {
		address, found := dynlib.symbol_address(library, s.name)
		if !found {
			_ = dynlib.unload_library(library)
			a^ = {}
			return .Unsupported, fmt.tprintf("%s has no %s: this Steam library is older or newer than toolgun knows", path, s.name)
		}
		s.place^ = address
	}
	a.path = strings.clone(path, runtime.default_allocator())
	steam_client.loaded = true
	return .None, ""
}

@(private)
steam_begin_login :: proc(library: string, app_id: u32, identity: string, allocator: runtime.Allocator) -> (login: usecases.Steam_Login, failure: usecases.Steam_Failure, message: string) {
	sync.mutex_lock(&steam_client.lock)
	defer sync.mutex_unlock(&steam_client.lock)
	// The library prints as it loads and starts; none of it reaches the person.
	saved := steam_output_divert()
	defer steam_output_restore(saved)
	if steam_client.active {
		steam_stop()
	}
	if failure, message = steam_load(library); failure != .None {
		return login, failure, strings.clone(message, allocator)
	}
	a := &steam_client.api
	// Steam takes the app from the environment, as when Steam starts a game.
	app := fmt.tprint(app_id)
	_ = os.set_env("SteamAppId", app)
	_ = os.set_env("SteamGameId", app)
	text: [1024]u8
	result := a.init_flat(&text)
	if result != 0 {
		os.unset_env("SteamAppId")
		os.unset_env("SteamGameId")
		said := strings.trim_space(string(cstring(raw_data(text[:]))))
		failure = steam_init_failure(result, said)
		if said == "" {
			said = fmt.tprintf("Steam could not start (code %d)", result)
		}
		return login, failure, strings.clone(said, allocator)
	}
	steam_client.active = true
	// The library takes manual dispatch only once it is up.
	a.dispatch_init()
	steam_client.user = a.user()
	if steam_client.user == nil {
		return login, .Failed, strings.clone("Steam gave no user", allocator)
	}
	if !a.logged_on(steam_client.user) {
		return login, .Offline, strings.clone("Steam is offline", allocator)
	}
	pipe := a.pipe()
	identity_c := strings.clone_to_cstring(identity, context.temp_allocator)
	steam_client.ticket = a.web_ticket(steam_client.user, identity_c)
	if steam_client.ticket == 0 {
		return login, .Failed, strings.clone("Steam gave no ticket", allocator)
	}
	ticket: []u8
	steam_result: i32 = -1
	deadline := time.tick_now()
	wait: for time.duration_seconds(time.tick_since(deadline)) < WEB_TICKET_SECONDS {
		a.run_frame(pipe)
		m: Callback_Message
		for a.next_callback(pipe, &m) {
			if m.callback == WEB_TICKET_CALLBACK && m.size >= 12 {
				handle := u32(m.param[0]) | u32(m.param[1]) << 8 | u32(m.param[2]) << 16 | u32(m.param[3]) << 24
				if handle == steam_client.ticket {
					steam_result = i32(u32(m.param[4]) | u32(m.param[5]) << 8 | u32(m.param[6]) << 16 | u32(m.param[7]) << 24)
					length := int(i32(u32(m.param[8]) | u32(m.param[9]) << 8 | u32(m.param[10]) << 16 | u32(m.param[11]) << 24))
					length = clamp(length, 0, min(WEB_TICKET_MAX, int(m.size) - 12))
					ticket = make([]u8, length, context.temp_allocator)
					copy(ticket, m.param[12:][:length])
					a.free_callback(pipe)
					break wait
				}
			}
			a.free_callback(pipe)
		}
		time.sleep(20 * time.Millisecond)
	}
	switch {
	case steam_result == -1:
		return login, .Failed, strings.clone("Steam gave no ticket within 10 seconds", allocator)
	case steam_result != 1 || len(ticket) == 0:
		return login, .Failed, fmt.aprintf("Steam refused the ticket (result %d)", steam_result, allocator = allocator)
	}
	// Hex, as the engine passes it on (V_binarytohex).
	hex := make([]u8, 2 * len(ticket), allocator)
	digits := "0123456789abcdef"
	for b, i in ticket {
		hex[2 * i], hex[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	login.ticket = string(hex)
	login.steam_id = a.steam_id(steam_client.user)
	if friends := a.friends(); friends != nil {
		login.name = strings.clone(string(a.persona_name(friends)), allocator)
	}
	return login, .None, ""
}

@(private)
steam_end_login :: proc() {
	sync.mutex_lock(&steam_client.lock)
	defer sync.mutex_unlock(&steam_client.lock)
	if steam_client.active {
		saved := steam_output_divert()
		steam_stop()
		steam_output_restore(saved)
	}
}

@(private = "file")
steam_stop :: proc() {
	a := &steam_client.api
	if steam_client.ticket != 0 && steam_client.user != nil {
		a.cancel_ticket(steam_client.user, steam_client.ticket)
	}
	a.shutdown()
	os.unset_env("SteamAppId")
	os.unset_env("SteamGameId")
	steam_client.active, steam_client.user, steam_client.ticket = false, nil, 0
}

// What a failed SteamAPI_InitFlat means: 2 is no Steam client to talk to
// (not running, or at its sign-in window), 3 an old client; otherwise
// Steam's words say whether the account lacks the app. A Steam client this
// user has none of (its steamclient library does not load) is one not running.
@(private = "file")
steam_init_failure :: proc(result: i32, said: string) -> usecases.Steam_Failure {
	lower := strings.to_lower(said, context.temp_allocator)
	signed_in, known := steam_signed_in()
	switch {
	// Before the words are read: this message carries a path, and a path can
	// hold any word.
	case strings.contains(lower, "steamclient"):
		return .Not_Running
	case known && !signed_in:
		return .Signed_Out
	case strings.contains(lower, "log") && strings.contains(lower, "on") || strings.contains(lower, "sign"):
		return .Signed_Out
	case strings.contains(lower, "licen") || strings.contains(lower, "own") || strings.contains(lower, "subscri"):
		return .No_Licence
	case result == 2:
		return .Not_Running
	}
	return .Failed
}
