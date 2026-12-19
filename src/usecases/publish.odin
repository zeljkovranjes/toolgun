package usecases

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../formats/dotnet"

// How long the backend is given between posts while it compiles a version,
// and the step between tries when its servers fail (the engine's). Tests
// shorten them.
publish_compile_wait := 10 * time.Second
publish_retry_wait := 500 * time.Millisecond

// The engine's assembly, which holds its API version and the upload address.
@(private)
PUBLISH_ENGINE_ASSEMBLY :: "bin/managed/Sandbox.Engine.dll"

// Starts the Steam client of the first Steam folder there is.
@(private)
publish_start_steam :: proc(s: Services) -> (error: string) {
	for root in s.env.steam_roots(context.temp_allocator) {
		if s.files.kind(root) == .Directory {
			return steam_start(s, root)
		}
	}
	return steam_start(s, "")
}

// ---- the login ----------------------------------------------------------------------------

@(private)
publish_login :: proc(s: Services, engine_path: string, allocator := context.allocator) -> (account: Publish_Account) {
	context.allocator = allocator
	refuse :: proc(state: Publish_Connection, message: string) -> Publish_Account {
		return {state = state, message = strings.clone(message)}
	}
	if engine_path == "" {
		return refuse(.No_Install, "No s&box install was found.")
	}
	when ODIN_OS == .Darwin {
		return refuse(.Unsupported, "Publishing needs s&box's own Steam library, which a Mac cannot load.")
	}
	linux, windows := domain.publish_steam_libraries(engine_path, context.temp_allocator)
	library := ODIN_OS == .Windows ? windows : linux
	if s.files.kind(library) != .File {
		if ODIN_OS != .Windows && s.files.kind(windows) == .File {
			return refuse(.Unsupported, "This s&box install is the Windows build: its Steam library cannot load here.")
		}
		return refuse(.No_Install, "The s&box install has no Steam library.")
	}
	if !steam_running(s) {
		return refuse(.Steam_Closed, "Steam is not open.")
	}
	engine := publish_engine(s, engine_path)
	login, failure, said := s.steam.begin_login(library, domain.PUBLISH_APP_ID, domain.PUBLISH_TICKET_IDENTITY, context.temp_allocator)
	// Steam runs toolgun as s&box only while it logs in.
	defer s.steam.end_login()
	switch failure {
	case .None:
	case .Library_Missing:
		return refuse(.No_Install, fmt.tprintf("Steam's library could not load: %s", said))
	case .Unsupported:
		return refuse(.Unsupported, fmt.tprintf("This system cannot use the install's Steam library: %s", said))
	case .Not_Running:
		return refuse(.Steam_Closed, "Steam is not open.")
	case .Signed_Out:
		return refuse(.Steam_Signed_Out, "Sign in to Steam first.")
	case .No_Licence:
		return refuse(.No_Licence, "Your Steam account does not have s&box. Add it to your library on Steam; it is free.")
	case .Offline:
		return refuse(.Offline, "Steam is offline.")
	case .Failed:
		return refuse(.Offline, fmt.tprintf("Steam gave no login: %s", said))
	}
	account.session = {
		engine_path = strings.clone(engine_path),
		engine      = engine,
		launch      = publish_launch_id(),
	}
	body := domain.publish_login_body(login.ticket, engine, publish_now(), context.temp_allocator)
	reply := publish_send(s, &account, "POST", "/account/login/2", transmute([]byte)body, false, nil, context.temp_allocator, timeout = 20)
	switch {
	case reply.error != "":
		return refuse(.Offline, fmt.tprintf("Could not reach sbox.game: %s", reply.error))
	case reply.status >= 500:
		return refuse(.Offline, fmt.tprintf("sbox.game is unavailable (%d).", reply.status))
	case reply.status == 200:
		result, ok := domain.publish_login_reply(reply.body, context.temp_allocator)
		if !ok {
			return refuse(.Refused, "sbox.game turned the login down.")
		}
		account.state = .Connected
		account.name = strings.clone(login.name)
		account.steam_id = login.steam_id != 0 ? login.steam_id : result.id
		account.session.token = strings.clone(result.session)
		orgs := make([]Publish_Org, len(result.teams))
		for t, i in result.teams {
			orgs[i] = {strings.clone(t.ident), strings.clone(t.title)}
		}
		account.orgs = orgs
		return account
	}
	why, has := domain.publish_error_message(reply.body, context.temp_allocator)
	if !has {
		why = fmt.tprintf("it answered %d", reply.status)
	}
	return refuse(.Refused, fmt.tprintf("sbox.game turned the login down: %s", why))
}

// A new id for this run, as the engine names its launch (X-Session).
@(private)
publish_launch_id :: proc(allocator := context.allocator) -> string {
	random: [16]byte
	crypto.rand_bytes(random[:])
	return domain.publish_guid(random, allocator)
}

@(private)
publish_now :: proc() -> string {
	t := time.now()
	y, mon, d := time.date(t)
	h, m, sec := time.clock(t)
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mon), d, h, m, sec)
}

// What the backend is told of the install's engine: its API and network
// versions from its assembly and its version from its .version. Zeros when
// the assembly cannot be read.
@(private)
publish_engine :: proc(s: Services, engine_path: string, allocator := context.allocator) -> (engine: domain.Publish_Engine) {
	if text, ok := s.files.read_file(join({engine_path, ".version"}, context.temp_allocator), context.temp_allocator); ok {
		engine.version, engine.version_date = domain.publish_engine_version(string(text), allocator)
	} else {
		engine.version = strings.clone("0000000", allocator)
	}
	data, ok := s.files.read_file(join({engine_path, PUBLISH_ENGINE_ASSEMBLY}, context.temp_allocator), context.temp_allocator)
	if !ok {
		return
	}
	assembly, error := dotnet.read(data, context.temp_allocator)
	if error != "" {
		return
	}
	if api, found := dotnet.constant_getter(assembly, "Sandbox.Engine", "Protocol", "get_Api"); found {
		engine.api = int(api)
	}
	if network, found := dotnet.constant_getter(assembly, "Sandbox.Engine", "Protocol", "get_Network"); found {
		engine.network = int(network)
	}
	return
}

// The upload storage address for a file named name, built from the two
// literals the install's engine keeps it in. A secret: it never goes into a
// message.
@(private)
publish_storage_url :: proc(s: Services, engine_path: string, allocator := context.allocator) -> (prefix, query: string, error: string) {
	file := join({engine_path, PUBLISH_ENGINE_ASSEMBLY}, context.temp_allocator)
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return "", "", fmt.aprintf("Files over 2 MB upload through an address s&box keeps in %s, and it could not be read.", file, allocator = allocator)
	}
	assembly, read_error := dotnet.read(data, context.temp_allocator)
	if read_error != "" {
		return "", "", fmt.aprintf("Files over 2 MB upload through an address s&box keeps in %s, and it could not be read: %s.", file, read_error, allocator = allocator)
	}
	p, q, found := domain.publish_storage_parts(dotnet.user_strings(assembly, context.temp_allocator))
	if !found {
		return "", "", fmt.aprintf("Files over 2 MB upload through an address s&box keeps in %s, and this install does not have it.", file, allocator = allocator)
	}
	return strings.clone(p, allocator), strings.clone(q, allocator), ""
}

// ---- the backend --------------------------------------------------------------------------

// One request to the backend with the engine's headers, and the session's
// when authorised: a server failure is tried again up to five times, and a
// session the backend no longer takes is renewed once with a new login
// (same account) and the request sent again, as the engine's handlers do.
@(private)
publish_send :: proc(s: Services, account: ^Publish_Account, method, path: string, body: []byte, authorised: bool, progress: ^Progress, allocator := context.allocator, timeout := 0) -> (reply: Http_Reply) {
	url := strings.concatenate({domain.PUBLISH_BACKEND, path}, context.temp_allocator)
	renewed := false
	for {
		headers := make([dynamic]string, context.temp_allocator)
		version := toolgun_version(s)
		append(&headers, ..domain.publish_headers(account.session.engine, version != "" ? version : "dev", account.session.launch, publish_os_name(), publish_arch_name(), context.temp_allocator))
		if len(body) > 0 {
			append(&headers, "Content-Type: application/json")
		}
		// A login (not authorised) runs inside publish_renew, which holds the lock.
		token: string
		if authorised {
			sync.mutex_lock(&publish_session_lock)
			token = strings.clone(account.session.token, context.temp_allocator)
			sync.mutex_unlock(&publish_session_lock)
		}
		if token != "" {
			append(&headers, strings.concatenate({"Authorization: session ", token}, context.temp_allocator))
			append(&headers, fmt.tprintf("X-User-Id: %d", account.steam_id))
		}
		for tries := 1; ; tries += 1 {
			reply = s.http.request({method = method, url = url, headers = headers[:], body = body, timeout = timeout, progress = progress}, allocator)
			// The account poll retries with a fresh Steam ticket.
			if reply.error != "" || reply.status < 500 || path == "/account/login/2" || tries > 5 || progress_cancelled(progress) {
				break
			}
			time.sleep(publish_retry_wait * time.Duration(tries))
		}
		if !authorised || reply.status != 401 || renewed || account.steam_id == 0 || progress_cancelled(progress) {
			return
		}
		renewed = true
		if !publish_renew(s, account, token) {
			return
		}
	}
}

// Logs in again for a session the backend turned down, unless another
// request (uploads run on several threads) renewed it since: one login for
// all of them, as the engine shares one. false when there is no new session
// of the same account.
@(private)
publish_renew :: proc(s: Services, account: ^Publish_Account, rejected: string) -> bool {
	sync.mutex_lock(&publish_session_lock)
	defer sync.mutex_unlock(&publish_session_lock)
	if account.session.token != rejected {
		return account.session.token != ""
	}
	fresh := publish_login(s, account.session.engine_path, context.temp_allocator)
	if fresh.state != .Connected || fresh.steam_id != account.steam_id || fresh.session.token == "" {
		return false
	}
	allocator := runtime.default_allocator()
	account.session.token = strings.clone(fresh.session.token, allocator)
	orgs := make([]Publish_Org, len(fresh.orgs), allocator)
	for o, i in fresh.orgs {
		orgs[i] = {strings.clone(o.ident, allocator), strings.clone(o.title, allocator)}
	}
	account.orgs = orgs
	return true
}

@(private)
publish_session_lock: sync.Mutex

@(private)
publish_os_name :: proc() -> string {
	#partial switch ODIN_OS {
	case .Windows:
		return "Windows"
	case .Darwin:
		return "macOS"
	case .Linux:
		return "Linux"
	}
	return fmt.tprint(ODIN_OS)
}

@(private)
publish_arch_name :: proc() -> string {
	#partial switch ODIN_ARCH {
	case .amd64:
		return "X64"
	case .arm64:
		return "Arm64"
	}
	return fmt.tprint(ODIN_ARCH)
}

// ---- what sbox.game has -------------------------------------------------------------------

@(private)
publish_lookup :: proc(s: Services, org, ident: string, account: ^Publish_Account, allocator := context.allocator) -> (pkg: Publish_Package, error: string) {
	context.allocator = allocator
	pkg.url = domain.publish_package_url(org, ident)
	nobody: Publish_Account
	if account == nil {
		nobody.session.launch = publish_launch_id(context.temp_allocator)
	}
	reply := publish_send(s, account != nil ? account : &nobody, "GET", fmt.tprintf("/package/get/2/%s.%s", org, ident), nil, false, nil, context.temp_allocator)
	switch {
	case reply.error != "":
		return pkg, fmt.aprintf("Could not reach sbox.game: %s", reply.error)
	case reply.status == 404:
		// The editor publishes a new package as it does an old one: the first
		// version makes it.
		return pkg, ""
	case reply.status != 200:
		return pkg, fmt.aprintf("sbox.game answered %d to the package lookup.", reply.status)
	}
	info, ok := domain.publish_package_reply(reply.body, context.temp_allocator)
	if !ok {
		return pkg, strings.clone("sbox.game's answer to the package lookup could not be read.")
	}
	pkg.exists = true
	pkg.title = strings.clone(info.title)
	pkg.type = strings.clone(info.type)
	pkg.archived = info.archived
	return pkg, ""
}

// The live version's files, by the public manifest; none for a package
// without one.
@(private)
publish_live_files :: proc(s: Services, account: ^Publish_Account, org, ident: string, allocator := context.allocator) -> (files: []domain.Publish_Live_File, live: bool, error: string) {
	reply := publish_send(s, account, "GET", fmt.tprintf("/package/manifest/1/%s.%s", org, ident), nil, false, nil, context.temp_allocator)
	switch {
	case reply.error != "":
		return nil, false, fmt.aprintf("Could not reach sbox.game: %s", reply.error, allocator = allocator)
	case reply.status == 404:
		return nil, false, ""
	case reply.status != 200:
		return nil, false, fmt.aprintf("sbox.game answered %d for the live version's files.", reply.status, allocator = allocator)
	}
	list, ok := domain.publish_live_manifest(reply.body, allocator)
	if !ok {
		return nil, false, strings.clone("The live version's file list could not be read.", allocator)
	}
	return list, true, ""
}

// The account's teams as the backend's player overview lists them, read with
// the session: no Steam, so nothing shows the person in game. A session the
// backend no longer takes is renewed once by a login, as every request's is.
@(private)
publish_reread_orgs :: proc(s: Services, account: ^Publish_Account, allocator := context.allocator) -> (changed: bool, error: string) {
	if account == nil || account.state != .Connected || account.steam_id == 0 {
		return false, strings.clone("Not connected to sbox.game.", allocator)
	}
	sync.mutex_lock(&publish_session_lock)
	before := make([]string, len(account.orgs), context.temp_allocator)
	for o, i in account.orgs {
		before[i] = strings.clone(o.ident, context.temp_allocator)
	}
	sync.mutex_unlock(&publish_session_lock)
	reply := publish_send(s, account, "GET", fmt.tprintf("/player/%d/overview", account.steam_id), nil, true, nil, context.temp_allocator)
	switch {
	case reply.error != "":
		return false, fmt.aprintf("Could not reach sbox.game: %s", reply.error, allocator = allocator)
	case reply.status != 200:
		return false, fmt.aprintf("sbox.game answered %d for the teams.", reply.status, allocator = allocator)
	}
	teams, ok := domain.publish_player_teams(reply.body, context.temp_allocator)
	if !ok {
		return false, strings.clone("sbox.game's list of teams could not be read.", allocator)
	}
	orgs := make([]Publish_Org, len(teams), allocator)
	changed = len(teams) != len(before)
	for t, i in teams {
		orgs[i] = {strings.clone(t.ident, allocator), strings.clone(t.title, allocator)}
		changed ||= i < len(before) && before[i] != t.ident
	}
	sync.mutex_lock(&publish_session_lock)
	account.orgs = orgs
	sync.mutex_unlock(&publish_session_lock)
	return changed, ""
}

// Why the account cannot publish under org, "" when it can.
@(private)
publish_team_problem :: proc(account: ^Publish_Account, org: string) -> string {
	if len(account.orgs) == 0 {
		return fmt.tprintf("Your account is in no team yet. Make one on %s first.", domain.PUBLISH_SITE)
	}
	names := make([dynamic]string, context.temp_allocator)
	for o in account.orgs {
		if o.ident == org {
			return ""
		}
		append(&names, o.ident)
	}
	return fmt.tprintf("You are not in the team '%s'. Your teams: %s.", org, strings.join(names[:], ", ", context.temp_allocator))
}
