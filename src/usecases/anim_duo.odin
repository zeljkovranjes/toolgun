// Two models with a clip each, opened to be looked at together.
package usecases

import "core:fmt"
import "core:path/filepath"

import "../domain"

Anim_Duo_Session :: struct {
	sides: [domain.Duo_Side]Anim_Session,
	takes: [domain.Duo_Side]domain.Anim_Take,
	pair:  domain.Pair,
	notes: []string,
}

// Opens two models with the clip of each that is meant: a name, a file that
// holds it, or nothing for a model with one clip.
anim_duo_open :: proc(s: Services, models, clips, contracts: [domain.Duo_Side]string, offset: [4]f32, said: []domain.Pair_Said, engine_path: string, allocator := context.allocator) -> (session: Anim_Duo_Session, error: string) {
	context.allocator = allocator
	notes := make([dynamic]string)
	bodies: [domain.Duo_Side]domain.Anim_Body
	for side in domain.Duo_Side {
		own := &session.sides[side]
		files: []string
		name := clips[side]
		if name != "" && s.files.kind(name) == .File {
			files = make([]string, 1)
			files[0] = name
		}
		own^, error = anim_open(s, models[side], files, contracts[side], engine_path)
		if error != "" {
			return
		}
		all := own.source.clips
		if files != nil {
			if own.added != 1 {
				return session, fmt.aprintf("%s holds %d clips: a file named for one of the two holds one", filepath.base(name), own.added)
			}
			name = all[len(all) - 1].name
		} else if name == "" {
			if len(all) != 1 {
				return session, fmt.aprintf("%s has %d clips: say which with --clips A,B", filepath.base(models[side]), len(all))
			}
			name = all[0].name
		}
		takes, left, take_error := anim_takes(s, own^, {name})
		if take_error != "" {
			return session, take_error
		}
		if len(takes) == 0 {
			return session, len(left) > 0 ? left[0] : fmt.aprintf("%s cannot be read", name)
		}
		// Of two clips of one name the file's is the last.
		session.takes[side] = takes[len(takes) - 1]
		bodies[side] = own.body
		for note in own.notes {
			append(&notes, fmt.aprintf("%v: %s", side, note))
		}
	}
	a, b := session.takes[.A].clip, session.takes[.B].clip
	if apart := abs(f32(a.frames - 1) / a.fps - f32(b.frames - 1) / b.fps); apart > .5 / a.fps {
		append(&notes, fmt.aprintf("one clip is %.2f s longer than the other: looked at as far as both go", apart))
	}
	session.pair, error = domain.pair_make(bodies, session.takes, offset, said)
	session.notes = notes[:]
	return
}
