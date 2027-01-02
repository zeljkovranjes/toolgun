package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain/hold"
import "../domain/weapon"
import "../usecases"

// toolgun hold item FILE --to NEW.hold_item.json [--name NAME] [--use KIND] [--type TYPE]
// [--action ACTION] [--round]
// toolgun hold start FILE --to FOLDER [--clip NAME] [--from S] [--until S]
// toolgun hold send FILE --to PROJECT [--character NAME] [--clip NAME] [--from S]
// [--until S]: a clip onto a character of the movie open in s&box.
// toolgun hold clean FOLDER [--feet 0-1] [--calm 0-1]: sliding feet and shaking
// out of the movement of a character in Movie Maker.
// toolgun hold fit FOLDER [--item FILE.hold_item.json] [--action ACTION]
// [--round]: an item a character holds in a motion, used as the action says. Movie Maker's Hold item runs the last one.
// toolgun hold save FOLDER --to NEW.fbx|.glb: the result as an animation.
// toolgun hold keep FOLDER [--item 2]: the hands as they are set, saved with the item.
hold_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("hold needs item, start, fit, save, keep, send or clean")
	}
	parsed, error, ok := parse_arguments(args[1:], {"to", "name", "use", "type", "clip", "from", "until", "item", "character", "feet", "calm", "engine", "action"}, 1, {"overwrite", "round"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error(fmt.tprintf("hold %s needs a %s", args[0], args[0] == "item" || args[0] == "start" || args[0] == "send" ? "FILE" : "FOLDER"))
	}
	path := parsed.positional[0]
	to := parsed.flags["to"]
	what: hold.What
	_, round := parsed.flags["round"]
	if word, has := parsed.flags["action"]; has {
		if args[0] != "item" && args[0] != "fit" && args[0] != "save" {
			return usage_error("--action goes with hold item, fit or save")
		}
		known: bool
		if what, known = hold.what_from(word); !known {
			return usage_error("--action needs drink, eat, call, look, smoke, read, aim, carry or carry-both")
		}
	}
	switch args[0] {
	case "item":
		if !strings.has_suffix(to, usecases.HOLD_ITEM_EXTENSION) {
			return usage_error("hold item needs --to NEW.hold_item.json")
		}
		if _, overwrite := parsed.flags["overwrite"]; !overwrite && s.files.kind(to) != .Missing {
			return failure(fmt.tprintf("%s exists. Use --overwrite to replace it.", to))
		}
		use: Maybe(hold.Use_Kind)
		if word, has := parsed.flags["use"]; has {
			for id, k in hold.USE_IDS {
				if strings.equal_fold(id, word) {
					use = k
				}
			}
			if use == nil {
				return usage_error("--use needs none, shoulder, eyes, mouth, ear or chest")
			}
		}
		type: Maybe(weapon.Weapon_Type)
		if word, has := parsed.flags["type"]; has {
			for t in weapon.Weapon_Type {
				if strings.equal_fold(weapon.weapon_type_name(t), word) {
					type = t
				}
			}
			if type == nil {
				return usage_error(fmt.tprintf("unknown type '%s'", word))
			}
		}
		item, problem := usecases.hold_item_prepare(s, path, to, use, type, engine = engine_for(s, parsed), what = what, round = round)
		if problem != "" {
			return failure(problem)
		}
		if name := parsed.flags["name"]; name != "" {
			item.name = name
		}
		if !s.files.write_file(to, transmute([]byte)usecases.hold_item_text(&item)) {
			return failure(fmt.tprintf("Cannot write %s.", to))
		}
		fmt.printfln("wrote    %s (%s)", to, item.kind)
		for kind in item.has {
			h := &item.held[kind]
			fmt.printfln("%-8s %s, used at %s", weapon.CHARACTER_NAMES[kind], h.has[.Support] ? "one or two hands" : "one hand", hold.USE_IDS[h.use])
		}
		for note in item.notes {
			fmt.printfln("note     %s", note)
		}
		return EXIT_OK
	case "start", "send":
		if to == "" {
			return usage_error(args[0] == "send" ? "hold send needs --to PROJECT" : "hold start needs --to FOLDER")
		}
		span: [2]f32
		for name, i in ([2]string{"from", "until"}) {
			if word, has := parsed.flags[name]; has {
				v, number := strconv.parse_f32(word)
				if !number || v < 0 {
					return usage_error(fmt.tprintf("--%s needs seconds", name))
				}
				span[i] = v
			}
		}
		if args[0] == "send" {
			folder, character_problem := movie_character(s, to, parsed.flags["character"])
			if character_problem != "" {
				return failure(character_problem)
			}
			sent, problem := usecases.send_clip(s, path, parsed.flags["clip"], folder, span[0], span[1], engine_for(s, parsed))
			if problem == "" {
				problem = movie_answer(s, to, folder)
			}
			if problem != "" {
				return failure(problem)
			}
			fmt.printfln("sent     %s, %d frames at %v fps%s", sent.name, sent.frames, sent.fps, sent.as_is ? ", on the same bones" : sent.preset != "" ? fmt.tprintf(", from %s", sent.preset) : "")
			fmt.println("shown    at the playhead, press Apply in Movie Maker")
			return EXIT_OK
		}
		if problem := usecases.hold_session_start(s, path, parsed.flags["clip"], to, span[0], span[1], engine_for(s, parsed)); problem != "" {
			return failure(problem)
		}
		fmt.printfln("wrote    %s", filepath.join({to, "motion.json"}, context.temp_allocator) or_else to)
		return EXIT_OK
	case "fit":
		session, problem := usecases.hold_session_read(s, path)
		if problem == "" && parsed.flags["item"] != "" {
			session.item_path = parsed.flags["item"]
		}
		if problem == "" && what != .None {
			problem = hold_act(s, &session, what, round, engine_for(s, parsed))
		}
		result: usecases.Hold_Result
		if problem == "" {
			result, problem = usecases.hold_session_fit(s, &session)
		}
		if problem == "" {
			problem = usecases.hold_result_write(s, &session, &result)
		}
		if problem != "" {
			return failure(problem)
		}
		fmt.printfln("main     %s hand", result.main == .Left ? "left" : "right")
		for b in result.blocks {
			fmt.printfln("%6.2f to %6.2f  %-5s  sure %.2f", b.from, b.to, hold.BLOCK_KIND_IDS[b.kind], b.sure)
		}
		fmt.printfln("palms    %.2f in from their place at worst, %.2f on average", result.worst_gap, result.mean_gap)
		for m in result.marks {
			fmt.printfln("check    %6.2f to %6.2f  %s, %s %.1f", m.from, m.to, hold.MARK_IDS[m.kind], m.side == .Left ? "left" : "right", m.value)
		}
		return EXIT_OK
	case "clean":
		strength := [2]f32{.5, .5}
		for name, i in ([2]string{"feet", "calm"}) {
			if word, has := parsed.flags[name]; has {
				v, number := strconv.parse_f32(word)
				if !number || !(v >= 0 && v <= 1) {
					return usage_error(fmt.tprintf("--%s needs 0 to 1", name))
				}
				strength[i] = v
			}
		}
		result, problem := usecases.clean_motion(s, path, strength[0], strength[1], engine_for(s, parsed))
		if problem != "" {
			return failure(problem)
		}
		fmt.printfln("clean    %s", strength[0] > 0 ? usecases.clean_line(result) : "feet left as they are")
		return EXIT_OK
	case "keep":
		session, problem := usecases.hold_session_read(s, path)
		if problem == "" {
			problem = usecases.hold_item_keep(s, &session, parsed.flags["item"] == "2" ? 1 : 0)
		}
		if problem != "" {
			return failure(problem)
		}
		fmt.println("kept     the hands are saved with the item")
		return EXIT_OK
	case "save":
		if to == "" {
			return usage_error("hold save needs --to NEW.fbx or .glb")
		}
		_, overwrite := parsed.flags["overwrite"]
		session, problem := usecases.hold_session_read(s, path)
		if problem == "" && parsed.flags["item"] != "" {
			session.item_path = parsed.flags["item"]
		}
		if problem == "" && what != .None {
			problem = hold_act(s, &session, what, round, engine_for(s, parsed))
		}
		result: usecases.Hold_Result
		if problem == "" {
			result, problem = usecases.hold_session_fit(s, &session)
		}
		if problem == "" {
			problem = usecases.hold_animation_write(s, &session, &result, to, overwrite)
		}
		if problem != "" {
			return failure(problem)
		}
		fmt.printfln("wrote    %s", to)
		fmt.printfln("item     put it on the bone %s", usecases.hold_carrier(&session, result.main))
		return EXIT_OK
	}
	return usage_error("hold needs item, start, fit, save, keep, send or clean")
}

// The item used as an action says, in this motion, as the window's tiles do it.
@(private = "file")
hold_act :: proc(s: usecases.Services, session: ^usecases.Hold_Session, what: hold.What, round: bool, engine: string) -> string {
	if session.item_path == "" {
		return "Choose an item first."
	}
	if _, problem := usecases.hold_item_take_up(s, session.item_path, what, round, engine = engine); problem != "" {
		return problem
	}
	session.item = {}
	usecases.hold_document_renew(&session.document)
	return usecases.hold_document_save(s, session)
}

// The folder of a character of the movie that is open in s&box; without a name
// the only one there is.
@(private = "file")
movie_character :: proc(s: usecases.Services, project, name: string) -> (folder, problem: string) {
	text := usecases.hold_live_text(s, project, context.temp_allocator)
	if text == "" {
		return "", "Open the project in s&box with its movie first."
	}
	live := usecases.hold_live_parse(project, text, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for c in live.characters {
		if c.folder == "" {
			continue
		}
		append(&names, c.name)
		if name == "" || strings.equal_fold(c.name, name) {
			folder = c.folder
		}
	}
	switch {
	case len(names) == 0:
		return "", live.message != "" ? live.message : "There is no character in the open movie."
	case folder == "":
		return "", fmt.tprintf("There is no %s in the open movie. It has: %s", name, strings.join(names[:], ", ", context.temp_allocator))
	case name == "" && len(names) > 1:
		return "", fmt.tprintf("Say which one with --character: %s", strings.join(names[:], ", ", context.temp_allocator))
	}
	return folder, ""
}

// Has s&box show what was sent, and waits for what it says.
@(private = "file")
movie_answer :: proc(s: usecases.Services, project, folder: string) -> string {
	request, asked := usecases.hold_ask(s, folder, context.temp_allocator, send = true)
	if !asked {
		return "The project cannot be written to."
	}
	for _ in 0 ..< 50 {
		time.sleep(200 * time.Millisecond)
		live := usecases.hold_live_parse(project, usecases.hold_live_text(s, project, context.temp_allocator), context.temp_allocator)
		if message, answered := usecases.hold_live_answer(&live, request); answered {
			return message
		}
	}
	usecases.hold_ask_back(s, project, request)
	return "s&box did not answer. Open the movie there, and update Hold item in the project if it is an older one."
}
