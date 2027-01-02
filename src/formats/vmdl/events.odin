package vmdl

import "core:strings"

import "../kv3"

// The sounds and steps Toolgun finds in a clip, put into its AnimFile as
// AnimEvents. Each has a note that says so: by it a later run knows them from
// the user's own, which stay as they are.

SOUND_EVENT :: "AE_CL_PLAYSOUND"

// ModelDoc shows a node's note and the compiler passes over it.
OWN_EVENT_NOTE :: "toolgun anim events"

Sound_Event :: struct {
	frame:      int,
	// An s&box path: sounds/hit.sound.
	sound:      string,
	attachment: string,
}

// What the user puts at a time by hand: no later run takes it for its own.
@(private = "file")
ADDED_EVENT_NOTE :: "toolgun anim events: put here by hand"

Clip_Events :: struct {
	clip:   string,
	steps:  []Footstep,
	sounds: []Sound_Event,
	// Put in beside what is there, which stays; what is there already is not
	// put in again.
	added:  []Sound_Event,
	// Only the added ones are written: what an earlier run found stays too.
	only_added: bool,
}

// What a model's own text says of the clips named and of its attachments.
Event_Places :: struct {
	attachments: []Attachment,
	// One per name: whether it has an AnimFile, and whether that has footsteps
	// that are not Toolgun's.
	listed:      []bool,
	stepped:     []bool,
}

event_places :: proc(text: string, clips: []string, allocator := context.allocator) -> (places: Event_Places, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	attachments := make([dynamic]Attachment, allocator)
	places.listed, places.stepped = make([]bool, len(clips), allocator), make([]bool, len(clips), allocator)
	for list in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		switch kv3.get_string(list, "_class") {
		case "AttachmentList":
			collect_attachments(list, &attachments, allocator)
		case "AnimationList":
			for name, i in clips {
				span, ok := find_anim_file(text, list, name)
				if !ok || places.listed[i] {
					continue
				}
				places.listed[i] = true
				node, _ := kv3.parse(text[span[0]:span[1]], context.temp_allocator)
				for c in kv3.get_array(node, "children") {
					if kv3.get_string(c, "event_class") == FOOTSTEP_EVENT && !is_own_event(c) {
						places.stepped[i] = true
					}
				}
			}
		}
	}
	places.attachments = attachments[:]
	return
}

// Through the folders a list may have.
@(private = "file")
collect_attachments :: proc(list: kv3.Value, out: ^[dynamic]Attachment, allocator := context.allocator) {
	for c in kv3.get_array(list, "children") {
		if kv3.get_string(c, "_class") == "Attachment" {
			append(out, Attachment{strings.clone(kv3.get_string(c, "name"), allocator), strings.clone(kv3.get_string(c, "parent_bone"), allocator)})
		} else {
			collect_attachments(c, out, allocator)
		}
	}
}

// An event Toolgun found: by itself, or with the clip it made.
@(private)
is_own_event :: proc(node: kv3.Value, _ := "") -> bool {
	note := kv3.get_string(node, "note")
	return kv3.get_string(node, "_class") == "AnimEvent" && (note == OWN_EVENT_NOTE || strings.has_prefix(note, MADE_NOTE))
}

// A model's text with each clip's events in its AnimFile, in place of those a
// run before this one wrote, and the attachments added to its list. Every other
// byte stays. A clip the text has no AnimFile of is left out.
splice_events :: proc(text: string, clips: []Clip_Events, attachments: []Attachment, allocator := context.allocator) -> (result: string, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, _ := member_of(root, "rootNode")
	_, children, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	start, _, span_ok := kv3.member_span(text, children)
	items, close, items_ok := kv3.item_spans(text, start, context.temp_allocator)
	lists := kv3.get_array(node, "children")
	if !span_ok || !items_ok || len(items) != len(lists) {
		return "", "VMDL: its root's children cannot be located"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	edits := make([dynamic]Edit, context.temp_allocator)
	outer: for &clip in clips {
		for list in lists {
			if kv3.get_string(list, "_class") != "AnimationList" {
				continue
			}
			if span, found := find_anim_file(text, list, clip.clip); found {
				append(&edits, Edit{span[0], span[1], with_events(text[span[0]:span[1]], &clip, newline)})
				continue outer
			}
		}
	}
	if len(attachments) > 0 {
		added := attachments
		own: kv3.Member
		has := false
		for list in lists {
			if kv3.get_string(list, "_class") == "AttachmentList" && !has {
				_, own, has = member_of(list, "children")
			}
		}
		if has {
			own_start, _, _ := kv3.member_span(text, own)
			own_items, own_close, _ := kv3.item_spans(text, own_start, context.temp_allocator)
			append(&edits, insertion(text, own_start, own_close, own_items, newline, proc(w: ^Writer, data: rawptr) {
				attachment_nodes(w, (^[]Attachment)(data)^)
			}, &added))
		} else {
			append(&edits, insertion(text, start, close, items, newline, proc(w: ^Writer, data: rawptr) {
				model_attachments(w, (^[]Attachment)(data)^)
			}, &added))
		}
	}
	return apply(text, edits[:], allocator), ""
}

// An AnimFile's text, from its '{' to its '}', with a clip's events.
@(private = "file")
with_events :: proc(text: string, clip: ^Clip_Events, newline: string) -> string {
	node, _ := kv3.parse(text, context.temp_allocator)
	added := make([dynamic]Sound_Event, context.temp_allocator)
	next: for e in clip.added {
		for c in kv3.get_array(node, "children") {
			if kv3.get_string(c, "event_class") == SOUND_EVENT && int(kv3.get_number(c, "event_frame", -1)) == e.frame && strings.equal_fold(kv3.get_string(kv3.get(c, "event_keys"), "name"), e.sound) {
				continue next
			}
		}
		append(&added, e)
	}
	clip.added = added[:]
	none :: proc(_: kv3.Value, _: string) -> bool {return false}
	return with_children(text, "", clip.only_added ? none : is_own_event, len(clip.steps) + len(clip.sounds) + len(clip.added) > 0, newline, proc(w: ^Writer, data: rawptr) {
		event_nodes(w, (^Clip_Events)(data))
	}, clip)
}

// Whether a child of an AnimFile came with the clip that has this note, or is an
// event found in it: both are of the frames it had.
@(private)
came_with_clip :: proc(node: kv3.Value, note: string) -> bool {
	return kv3.get_string(node, "note") == note || is_own_event(node)
}

// Whether an earlier run found sounds in the clip of this name, which go when it
// is made anew.
has_found_sounds :: proc(text, clip: string) -> bool {
	root, _ := kv3.parse(text, context.temp_allocator)
	for list in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if kv3.get_string(list, "_class") != "AnimationList" {
			continue
		}
		if span, found := find_anim_file(text, list, clip); found {
			node, _ := kv3.parse(text[span[0]:span[1]], context.temp_allocator)
			for c in kv3.get_array(node, "children") {
				if kv3.get_string(c, "event_class") == SOUND_EVENT && is_own_event(c) {
					return true
				}
			}
		}
	}
	return false
}

// An AnimFile's text with the children write gives, if it has any, in place of
// those that gone says, of a note.
@(private)
with_children :: proc(text, note: string, gone: proc(node: kv3.Value, note: string) -> bool, any_new: bool, newline: string, write: proc(w: ^Writer, data: rawptr), data: rawptr) -> string {
	node, _ := kv3.parse(text, context.temp_allocator)
	_, children, has := member_of(node, "children")
	if !has {
		if !any_new {
			return text
		}
		// A list of its own, after the _class line.
		_, class, _ := member_of(node, "_class")
		at := class.at
		for at < len(text) && text[at] != '\n' {
			at += 1
		}
		at = min(at + 1, len(text))
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, class.at),
		}
		open_array(&w, "children")
		write(&w, data)
		close_array(&w)
		return strings.concatenate({text[:at], strings.to_string(w.b), text[at:]}, context.temp_allocator)
	}

	start, _, _ := kv3.member_span(text, children)
	spans, _, _ := kv3.item_spans(text, start, context.temp_allocator)
	cuts := make([dynamic]Edit, context.temp_allocator)
	for c, i in kv3.get_array(node, "children") {
		if !gone(c, note) {
			continue
		}
		// With the line break before it, as it was put in.
		from, to := spans[i][0], spans[i][1]
		for from > 0 && (text[from - 1] == ' ' || text[from - 1] == '\t') {
			from -= 1
		}
		if strings.has_suffix(text[:from], newline) {
			from -= len(newline)
		}
		if to < len(text) && text[to] == ',' {
			to += 1
		}
		append(&cuts, Edit{from, to, ""})
	}
	left := apply(text, cuts[:], context.temp_allocator)
	if !any_new {
		return left
	}
	// The list begins where it did: only what is in it went.
	spans_left, close, _ := kv3.item_spans(left, start, context.temp_allocator)
	return apply(left, {insertion(left, start, close, spans_left, newline, write, data)}, context.temp_allocator)
}

@(private = "file")
event_nodes :: proc(w: ^Writer, clip: ^Clip_Events) {
	for f in clip.steps {
		footstep_node(w, f, OWN_EVENT_NOTE)
	}
	for list, by_hand in ([2][]Sound_Event{clip.sounds, clip.added}) {
		for e in list {
			open_object(w, "")
			str_member(w, "_class", "AnimEvent")
			str_member(w, "note", by_hand == 1 ? ADDED_EVENT_NOTE : OWN_EVENT_NOTE)
			str_member(w, "event_class", SOUND_EVENT)
			number(w, "event_frame", f32(e.frame))
			open_object(w, "event_keys")
			str_member(w, "name", e.sound)
			str_member(w, "attachment", e.attachment)
			close_object(w, false)
			close_object(w, true)
		}
	}
}
