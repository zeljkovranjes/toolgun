package presenters

import "core:fmt"
import "core:strings"

import "../jsondoc"
import "../usecases"

// What the command line prints for toolgun publish: the account, a plan and
// what a publish did. Nothing here ever shows the login itself.

@(rodata)
PUBLISH_STATE_WORDS := [usecases.Publish_Connection]string {
	.Not_Tried        = "not_tried",
	.Connected        = "connected",
	.No_Install       = "no_install",
	.Unsupported      = "unsupported",
	.Steam_Closed     = "steam_closed",
	.Steam_Signed_Out = "steam_signed_out",
	.No_Licence       = "no_licence",
	.Offline          = "offline",
	.Refused          = "refused",
}

@(rodata)
PUBLISH_FILE_WORDS := [usecases.Publish_File_State]string {
	.Waiting       = "upload",
	.Already_There = "already there",
	.Uploading     = "uploading",
	.Uploaded      = "uploaded",
	.Failed        = "failed",
}

// A size as people read it: bytes, KB or MB.
publish_size :: proc(bytes: i64) -> string {
	switch {
	case bytes < 1024:
		return fmt.tprintf("%d B", bytes)
	case bytes < 1024 * 1024:
		return fmt.tprintf("%.1f KB", f64(bytes) / 1024)
	}
	return fmt.tprintf("%.1f MB", f64(bytes) / (1024 * 1024))
}

publish_teams_text :: proc(account: usecases.Publish_Account) -> string {
	if len(account.orgs) == 0 {
		return "none yet: make one on https://sbox.game"
	}
	names := make([dynamic]string, context.temp_allocator)
	for o in account.orgs {
		append(&names, o.title != "" && o.title != o.ident ? fmt.tprintf("%s (%s)", o.ident, o.title) : o.ident)
	}
	return strings.join(names[:], ", ", context.temp_allocator)
}

publish_status_text :: proc(account: usecases.Publish_Account) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "Logged in as %s", account.name)
	fmt.sbprintfln(&b, "steam id   %d", account.steam_id)
	fmt.sbprintfln(&b, "teams      %s", publish_teams_text(account))
	return strings.to_string(b)
}

publish_account_json :: proc(account: usecases.Publish_Account, allocator := context.temp_allocator) -> jsondoc.Object {
	context.allocator = allocator
	root := make(jsondoc.Object)
	jsondoc.set(&root, "state", PUBLISH_STATE_WORDS[account.state])
	if account.state != .Connected {
		jsondoc.set(&root, "message", account.message)
		return root
	}
	jsondoc.set(&root, "name", account.name)
	jsondoc.set(&root, "steam_id", fmt.aprint(account.steam_id))
	teams := make(jsondoc.Array)
	for o in account.orgs {
		t := make(jsondoc.Object)
		jsondoc.set(&t, "ident", o.ident)
		jsondoc.set(&t, "title", o.title)
		append(&teams, t)
	}
	jsondoc.set(&root, "teams", teams)
	return root
}

// The plan's files: name, size and what happens to each.
publish_plan_text :: proc(plan: usecases.Publish_Plan, request: usecases.Publish_Model_Request, with_state: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "model      %s", request.model)
	fmt.sbprintfln(&b, "package    %s.%s, \"%s\"", request.org, request.ident, request.title)
	fmt.sbprintfln(&b, "files      %d, %s%s", len(plan.files), publish_size(plan.bytes), plan.compiled > 0 ? fmt.tprintf(" (compiled %d)", plan.compiled) : "")
	rows := make([dynamic][]string, context.temp_allocator)
	for f in plan.files {
		if with_state {
			append(&rows, row(f.name, publish_size(f.size), PUBLISH_FILE_WORDS[f.state]))
		} else {
			append(&rows, row(f.name, publish_size(f.size)))
		}
	}
	if len(rows) > 0 {
		strings.write_string(&b, format_table(rows[:], "  "))
	}
	for n in plan.notes {
		fmt.sbprintfln(&b, "note: %s", n)
	}
	return strings.to_string(b)
}

publish_preview_text :: proc(preview: usecases.Publish_Preview) -> string {
	b := strings.builder_make(context.temp_allocator)
	// A package that is not there yet is a note of the preview's.
	if p := preview.lookup; p.exists {
		fmt.sbprintfln(&b, "sbox.game  %s \"%s\" at %s", p.type, p.title, p.url)
	}
	fmt.sbprintfln(&b, "would send %s, %s; %s already in the live version", plural(preview.upload, "file", "files"), publish_size(preview.upload_bytes), plural(preview.same, "file", "files"))
	for n in preview.notes {
		fmt.sbprintfln(&b, "note: %s", n)
	}
	for problem in preview.problems {
		fmt.sbprintfln(&b, "problem: %s", problem)
	}
	strings.write_string(&b, "Nothing was sent: this was a dry run.\n")
	return strings.to_string(b)
}

publish_result_text :: proc(result: usecases.Publish_Result, request: usecases.Publish_Model_Request) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "%s %s.%s in %.1f s: sent %s (%s), %s already on sbox.game.", result.created ? "Created" : "Published", request.org, request.ident, result.seconds, plural(result.uploaded, "file", "files"), publish_size(result.bytes_uploaded), plural(result.skipped, "file", "files"))
	fmt.sbprintfln(&b, "page       %s", result.url)
	fmt.sbprintfln(&b, "edit       %s", result.edit_url)
	for n in result.notes {
		fmt.sbprintfln(&b, "note: %s", n)
	}
	return strings.to_string(b)
}

publish_model_json :: proc(plan: usecases.Publish_Plan, request: usecases.Publish_Model_Request, preview: ^usecases.Publish_Preview, result: ^usecases.Publish_Result, error: string, allocator := context.temp_allocator) -> jsondoc.Object {
	context.allocator = allocator
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", request.model)
	jsondoc.set(&root, "package", fmt.aprintf("%s.%s", request.org, request.ident))
	jsondoc.set(&root, "title", request.title)
	jsondoc.set(&root, "compiled", jsondoc.Number(fmt.aprint(plan.compiled)))
	jsondoc.set(&root, "bytes", jsondoc.Number(fmt.aprint(plan.bytes)))
	files := make(jsondoc.Array)
	for f in plan.files {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "name", f.name)
		jsondoc.set(&o, "path", f.path)
		jsondoc.set(&o, "size", jsondoc.Number(fmt.aprint(f.size)))
		jsondoc.set(&o, "crc", f.hash)
		jsondoc.set(&o, "state", PUBLISH_FILE_WORDS[f.state])
		append(&files, o)
	}
	jsondoc.set(&root, "files", files)
	strings_of :: proc(list: []string) -> jsondoc.Array {
		a := make(jsondoc.Array)
		for s in list {
			append(&a, s)
		}
		return a
	}
	jsondoc.set(&root, "notes", strings_of(plan.notes))
	if preview != nil {
		p := make(jsondoc.Object)
		jsondoc.set(&p, "exists", preview.lookup.exists)
		jsondoc.set(&p, "type", preview.lookup.type)
		jsondoc.set(&p, "live", preview.live)
		jsondoc.set(&p, "upload", jsondoc.Number(fmt.aprint(preview.upload)))
		jsondoc.set(&p, "upload_bytes", jsondoc.Number(fmt.aprint(preview.upload_bytes)))
		jsondoc.set(&p, "same", jsondoc.Number(fmt.aprint(preview.same)))
		jsondoc.set(&p, "problems", strings_of(preview.problems))
		jsondoc.set(&p, "notes", strings_of(preview.notes))
		jsondoc.set(&root, "dry_run", p)
	}
	if result != nil && error == "" {
		r := make(jsondoc.Object)
		jsondoc.set(&r, "url", result.url)
		jsondoc.set(&r, "edit_url", result.edit_url)
		jsondoc.set(&r, "created", result.created)
		jsondoc.set(&r, "uploaded", jsondoc.Number(fmt.aprint(result.uploaded)))
		jsondoc.set(&r, "skipped", jsondoc.Number(fmt.aprint(result.skipped)))
		jsondoc.set(&r, "bytes_uploaded", jsondoc.Number(fmt.aprint(result.bytes_uploaded)))
		jsondoc.set(&r, "notes", strings_of(result.notes))
		jsondoc.set(&root, "result", r)
	}
	if error != "" {
		jsondoc.set(&root, "error", error)
	}
	return root
}
