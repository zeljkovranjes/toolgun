package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"

// How long toolgun waits for Windows Steam in its Wine to sign in before the
// editor starts: SteamAPI_Init fails without it.
WINE_STEAM_SIGN_IN :: 3 * time.Minute

// toolgun's Wine on a Mac (domain.Wine), in its settings folder.
toolgun_wine :: proc(s: Services, allocator := context.allocator) -> domain.Wine {
	return domain.wine_layout(join({s.env.config_directory(context.temp_allocator), domain.WINE_FOLDER}, context.temp_allocator), allocator)
}

// Gets Windows Steam in the Wine running and signed in, as the editor needs:
// when it does not run, puts the web helper wrapper in place (a Steam update
// takes it out), sets a remembered account to start offline
// (domain.steam_offline_login_users), starts Steam and waits until its
// sign-in log says a user is signed in. The first time, that is the user
// signing in in Steam's window.
wine_steam_ready :: proc(s: Services, wine: domain.Wine, progress: ^Progress = nil) -> (error: string) {
	if wine_steam_running(s, wine) {
		return ""
	}
	if problem := place_webhelper_wrapper(s, wine); problem != "" {
		return problem
	}
	users := join({wine.steam, "config", "loginusers.vdf"}, context.temp_allocator)
	if data, found := s.files.read_file(users, context.temp_allocator); found {
		if edited, changed := domain.steam_offline_login_users(string(data), context.temp_allocator); changed && !s.files.write_file(users, transmute([]byte)edited) {
			return fmt.aprintf("could not set Steam to start offline in %s", users)
		}
	}
	login_log := join({wine.steam, "logs", domain.WINE_STEAM_LOGIN_LOG}, context.temp_allocator)
	_, offset, _ := s.files.read_from(login_log, -1, 0, context.temp_allocator)
	if reason := s.processes.start(domain.wine_steam_command(wine, "-silent", allocator = context.temp_allocator), wine.steam, nil); reason != "" {
		return fmt.aprintf("could not start Steam in toolgun's Wine: %s", reason)
	}
	for waited: time.Duration; waited < WINE_STEAM_SIGN_IN; waited += time.Second {
		if !pause(progress, time.Second) {
			return "cancelled while Steam signs in"
		}
		data, size, has := s.files.read_from(login_log, offset, 1 << 20, context.temp_allocator)
		if !has {
			continue
		}
		if size < offset {
			// Steam started a new log.
			offset = 0
			continue
		}
		offset += i64(len(data))
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if domain.steam_logged_on(line) {
				return ""
			}
		}
	}
	return fmt.aprintf("Steam in toolgun's Wine did not sign in within %v; sign in in its window, then open the project again", WINE_STEAM_SIGN_IN)
}

// Whether the Wine's Windows Steam runs.
@(private = "file")
wine_steam_running :: proc(s: Services, wine: domain.Wine) -> bool {
	steam := join({wine.steam, "steam.exe"}, context.temp_allocator)
	for executable in s.processes.executables(context.temp_allocator) {
		if strings.equal_fold(filepath.base(executable), "steam.exe") && s.files.same(executable, steam) {
			return true
		}
	}
	return false
}

// Swaps each of Steam's web helpers (bin/cef/cef.win*/steamwebhelper.exe) for
// the wrapper in the Wine's folder, keeping the real one beside it as
// steamwebhelper_real.exe. A Steam update puts a new real helper back in place.
@(private = "file")
place_webhelper_wrapper :: proc(s: Services, wine: domain.Wine) -> (error: string) {
	wrapper := join({wine.root, domain.WINE_WEBHELPER_WRAPPER}, context.temp_allocator)
	_, wrapper_size, has_wrapper := s.files.read_from(wrapper, -1, 0, context.temp_allocator)
	if !has_wrapper {
		return fmt.aprintf("%s is missing: Steam's window stays black under Wine without it; run toolgun setup", wrapper)
	}
	cef := join({wine.steam, "bin", "cef"}, context.temp_allocator)
	// Before Steam's first run it has no cef folder yet: it downloads one, and
	// toolgun swaps the helpers on the next start.
	entries, _ := s.files.list_directory(cef, context.temp_allocator)
	for entry in entries {
		if entry.kind != .Directory || !strings.has_prefix(entry.name, "cef.win") {
			continue
		}
		helper := join({cef, entry.name, domain.WINE_WEBHELPER}, context.temp_allocator)
		_, size, has := s.files.read_from(helper, -1, 0, context.temp_allocator)
		if !has || size == wrapper_size {
			continue
		}
		real := join({cef, entry.name, domain.WINE_WEBHELPER_REAL}, context.temp_allocator)
		if domain.is_real_webhelper(size) && !s.files.copy_file(helper, real) || !s.files.copy_file(wrapper, helper) {
			return fmt.aprintf("could not put the web helper wrapper in %s", filepath.dir(helper))
		}
	}
	return ""
}
