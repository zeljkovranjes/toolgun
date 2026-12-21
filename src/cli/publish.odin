package main

import "core:fmt"

import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun publish status|model: publishing to sbox.game through the Steam
// client, without the editor.
publish_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("publish needs a command: status or model")
	}
	switch args[0] {
	case "status":
		return publish_status_command(s, args[1:])
	case "model":
		return publish_model_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown publish command '%s'", args[0]))
}

// toolgun publish status [--engine DIR] [--json]: logs in and shows the
// Steam name and the teams.
publish_status_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 0, {"json"})
	if !ok {
		return usage_error(error)
	}
	_, as_json := parsed.flags["json"]
	account := usecases.publish_connect(s, engine_for(s, parsed))
	if as_json {
		fmt.println(jsondoc.to_string(presenters.publish_account_json(account), context.temp_allocator))
		return account.state == .Connected ? EXIT_OK : EXIT_FAILURE
	}
	if account.state != .Connected {
		return failure(account.message)
	}
	fmt.print(presenters.publish_status_text(account))
	return EXIT_OK
}

// toolgun publish model MODEL.vmdl --org TEAM [--ident I] [--title T]
// [--thumbnail FILE] [--license L] [--note TEXT] [--dry-run] [--json]
// [--engine DIR]: compiles what is out of date, logs in and publishes the
// model with what it references; --dry-run stops before anything is sent.
publish_model_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"org", "ident", "title", "thumbnail", "license", "note", "engine"}, 1, {"dry-run", "offline", "json", "add-collision", "add-ragdoll"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("publish model needs a MODEL: a .vmdl in a project's Assets")
	}
	request := usecases.Publish_Model_Request {
		model     = parsed.positional[0],
		org       = parsed.flags["org"],
		ident     = parsed.flags["ident"],
		title     = parsed.flags["title"],
		thumbnail = parsed.flags["thumbnail"],
		license   = parsed.flags["license"],
		note      = parsed.flags["note"],
	}
	if request.org == "" {
		return usage_error("publish model needs --org TEAM: the team to publish under")
	}
	_, dry_run := parsed.flags["dry-run"]
	_, offline := parsed.flags["offline"]
	if offline && !dry_run {
		return usage_error("--offline requires --dry-run")
	}
	_, as_json := parsed.flags["json"]
	engine_path := engine_for(s, parsed)

	check, check_error := usecases.publish_model_check(s, request.model, engine_path)
	if check_error != "" {
		return failure(check_error)
	}
	if len(check.problems) > 0 {
		return failure(check.problems[0])
	}
	// The fixes asked for, before anything is collected: what they write
	// compiles with the rest.
	_, add_collision := parsed.flags["add-collision"]
	_, add_ragdoll := parsed.flags["add-ragdoll"]
	fixes := make([dynamic]string, context.temp_allocator)
	if add_collision {
		switch {
		case check.has_collision:
			append(&fixes, "The model has collision already: --add-collision left it as it is.")
		case !check.can_add_collision:
			append(&fixes, "toolgun cannot fit collision to this model (it has a skeleton, or no mesh it can read): --add-collision did nothing.")
		case:
			note, fix_error := usecases.publish_add_collision(s, check.model, engine_path)
			if fix_error != "" {
				return failure(fix_error)
			}
			append(&fixes, note)
		}
	}
	if add_ragdoll {
		switch {
		case check.has_ragdoll:
			append(&fixes, "The model has a ragdoll already: --add-ragdoll left it as it is.")
		case !check.can_add_ragdoll:
			append(&fixes, "toolgun's Ragdoll tool does not know this model's skeleton: --add-ragdoll did nothing.")
		case:
			note, fix_error := usecases.publish_add_ragdoll(s, check.model, engine_path)
			if fix_error != "" {
				return failure(fix_error)
			}
			append(&fixes, note)
		}
	}
	if len(fixes) > 0 {
		if check, check_error = usecases.publish_model_check(s, check.model, engine_path); check_error != "" {
			return failure(check_error)
		}
	}
	if !as_json {
		for line in fixes {
			fmt.printfln("note: %s", line)
		}
		for line in check.notes {
			fmt.printfln("note: %s", line)
		}
	}
	request.model = check.model
	if request.ident == "" {
		request.ident = check.ident
	}
	if request.title == "" {
		request.title = check.title
	}
	if problem := usecases.publish_ident_problem(request.ident); problem != "" {
		return failure(fmt.tprintf("bad ident '%s': %s", request.ident, problem))
	}
	if problem := usecases.publish_title_problem(request.title); problem != "" {
		return failure(fmt.tprintf("bad title: %s", problem))
	}
	switch request.license {
	case "", "CC0", "CC_BY", "CC_BYSA", "CC_BYNCND":
	case:
		return failure(fmt.tprintf("unknown licence '%s': use CC0, CC_BY, CC_BYSA or CC_BYNCND", request.license))
	}

	progress: usecases.Progress
	if offline {
		plan, plan_error := usecases.publish_model_plan(s, request, engine_path, &progress)
		if plan_error != "" {
			return failure(plan_error)
		}
		if as_json {
			fmt.println(jsondoc.to_string(presenters.publish_model_json(plan, request, nil, nil, ""), context.temp_allocator))
		} else {
			fmt.print(presenters.publish_plan_text(plan, request, true))
		}
		return EXIT_OK
	}
	account := usecases.publish_connect(s, engine_path)
	if account.state != .Connected {
		return failure(account.message)
	}
	if len(account.orgs) == 0 {
		return failure("your account is in no team yet: make one on https://sbox.game first")
	}
	member := false
	for o in account.orgs {
		member ||= o.ident == request.org
	}
	if !member {
		return failure(fmt.tprintf("you are not in the team '%s'; your teams: %s", request.org, presenters.publish_teams_text(account)))
	}

	if !as_json {
		fmt.printfln("Logged in as %s. Collecting the files, compiling what is out of date...", account.name)
	}
	plan, plan_error := usecases.publish_model_plan(s, request, engine_path, &progress)
	if plan_error != "" {
		return failure(plan_error)
	}

	if dry_run {
		preview, preview_error := usecases.publish_model_preview(s, &account, &plan, request)
		if preview_error != "" {
			return failure(preview_error)
		}
		if as_json {
			fmt.println(jsondoc.to_string(presenters.publish_model_json(plan, request, &preview, nil, ""), context.temp_allocator))
		} else {
			fmt.print(presenters.publish_plan_text(plan, request, true))
			fmt.print(presenters.publish_preview_text(preview))
		}
		return len(preview.problems) > 0 ? EXIT_FAILURE : EXIT_OK
	}

	if !as_json {
		fmt.printfln("Publishing %d files...", len(plan.files))
	}
	result, publish_error := usecases.publish_model(s, &account, &plan, request, &progress)
	// After the publish: it can add the live version's picture, and its note.
	if !as_json {
		fmt.print(presenters.publish_plan_text(plan, request, true))
	}
	if as_json {
		fmt.println(jsondoc.to_string(presenters.publish_model_json(plan, request, nil, &result, publish_error), context.temp_allocator))
		return publish_error == "" ? EXIT_OK : EXIT_FAILURE
	}
	if publish_error != "" {
		return failure(publish_error)
	}
	fmt.print(presenters.publish_result_text(result, request))
	return EXIT_OK
}
