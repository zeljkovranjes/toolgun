package presenters

import "core:fmt"

import "../usecases"

// Publish's text: the account, the address a model goes to, what sbox.game
// already has there, and how far a publish is.

// The page where a team is made; a publish goes out under a team.
PUBLISH_TEAM_PAGE :: "https://sbox.game/~create"

// PICASSO, the s&box addon that brings published models into a game.
PUBLISH_PICASSO_PAGE :: "https://steamcommunity.com/sharedfiles/filedetails/?id=3847505906"

// How a new model becomes visible to others: it stays hidden until its state
// is switched on its listing page.
PUBLISH_RELEASE_HINT :: "To see your model on sbox.game, open Edit listing and switch Publish State to Released."

// The licences a model can be published under, as the backend names them, and
// their words. The first leaves the package's licence as it is.
Publish_Licence :: struct {
	value: string,
	name:  string,
}

PUBLISH_LICENCES := [?]Publish_Licence {
	{"", "Not set"},
	{"CC0", "CC0: free for anything"},
	{"CC_BY", "CC BY: credit the author"},
	{"CC_BYSA", "CC BY-SA: credit, share alike"},
	{"CC_BYNCND", "CC BY-NC-ND: credit, unchanged, not sold"},
}

// "sbox.game/team/ident": where the model's page will be.
publish_address :: proc(team, ident: string) -> string {
	return fmt.tprintf("sbox.game/%s/%s", team != "" ? team : "team", ident != "" ? ident : "name")
}

// The account in one line: who is logged in, or why nobody is.
publish_account_text :: proc(account: usecases.Publish_Account) -> string {
	if account.state == .Connected {
		return fmt.tprintf("Logged in as %s", account.name != "" ? account.name : "you")
	}
	if account.message != "" {
		return account.message
	}
	switch account.state {
	case .Not_Tried, .Connected:
	case .No_Install:
		return "No s&box install was found."
	case .Unsupported:
		return "Publishing from toolgun does not work on this system."
	case .Steam_Closed:
		return "Steam is not open."
	case .Steam_Signed_Out:
		return "Sign in to Steam."
	case .No_Licence:
		return "Add s&box to your Steam library."
	case .Offline:
		return "Steam or sbox.game could not be reached."
	case .Refused:
		return "sbox.game turned the login down."
	}
	return ""
}

// What publishing to the address does: makes a new model or updates one.
// problem is set when the address holds something that is not a model.
publish_package_text :: proc(pkg: usecases.Publish_Package, team, ident: string) -> (text: string, problem: bool) {
	if !pkg.exists {
		return "New model", false
	}
	if pkg.type != "" && pkg.type != "model" {
		return fmt.tprintf("%s is a %s, not a model. Choose another address.", publish_address(team, ident), pkg.type), true
	}
	return fmt.tprintf("Updates %s", pkg.title != "" ? pkg.title : ident), false
}

// The address the button is about: still looked up, not to be had, or known.
Publish_Looked :: enum {
	Looking,
	Failed,
	Known,
}

// What the button says it will do, what that is, and why it is off.
publish_button :: proc(looked: Publish_Looked, pkg: usecases.Publish_Package, title, ident: string) -> (text: string, told: usecases.Publish_Told, blocked: string) {
	name := title != "" ? title : ident
	switch looked {
	case .Looking:
		return fmt.tprintf("Publish %s", name), .Nothing, fmt.tprintf("Looking whether %s is taken…", ident)
	case .Failed:
		return fmt.tprintf("Publish %s", name), .Nothing, fmt.tprintf("Could not look whether %s is taken.", ident)
	case .Known:
		if pkg.exists {
			return fmt.tprintf("Update %s for everyone", pkg.title != "" ? pkg.title : name), .Updates, ""
		}
	}
	return fmt.tprintf("Publish %s", name), .Makes_New, ""
}

// How far sending is: the file going out, the files and bytes sent of those
// to send, and the share sent from 0 to 1000 (-1 before anything is known).
// Files sbox.game has already are not sent and do not count.
publish_progress :: proc(plan: usecases.Publish_Plan, sent: i64) -> (file: string, counts: string, permille: int) {
	files, done := 0, 0
	bytes: i64
	for f in plan.files {
		switch f.state {
		case .Already_There:
			continue
		case .Uploading:
			if file == "" {
				file = f.name
			}
		case .Uploaded:
			done += 1
		case .Waiting, .Failed:
		}
		files += 1
		bytes += f.size
	}
	shown := min(sent, bytes)
	permille = bytes > 0 ? int(shown * 1000 / bytes) : -1
	counts = fmt.tprintf("%d of %s · %s of %s", done, plural(files, "file", "files"), size_text(int(shown)), size_text(int(bytes)))
	return
}

// "Sent 3 files (4.1 MB). 9 were there already."
publish_sent_text :: proc(result: usecases.Publish_Result) -> string {
	sent := fmt.tprintf("Sent %s (%s).", plural(result.uploaded, "file", "files"), size_text(int(result.bytes_uploaded)))
	switch result.skipped {
	case 0:
		return sent
	case 1:
		return fmt.tprintf("%s 1 was there already.", sent)
	}
	return fmt.tprintf("%s %d were there already.", sent, result.skipped)
}
