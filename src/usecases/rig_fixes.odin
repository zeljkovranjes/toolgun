package usecases

import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"

// Kept independently of the FBX/GLB and of the output format. A different
// model with the same filename must never inherit vertex or landmark edits.
Rig_Fixes :: struct {
	version: int,
	centered: bool,
	centerline: f32,
	fingers: [2]int,
	points: []Rig_Point,
	attachments: []domain.Rig_Attachment,
}

// Hash the actual import, including external glTF buffers and the order of
// the material slots. Texture-only changes need not invalidate a repair.
rig_fixes_path :: proc(s: Services, c: ^domain.Rig_Character, allocator := context.allocator) -> string {
	folder := s.env.config_directory(context.temp_allocator)
	if folder == "" {
		return ""
	}
	state: xxhash.XXH3_state
	xxhash.XXH3_init_state(&state)
	_ = xxhash.XXH3_128_reset(&state)
	mix :: proc(state: ^xxhash.XXH3_state, data: []byte) {
		size := [1]u64{u64(len(data))}
		_ = xxhash.XXH3_128_update(state, slice.to_bytes(size[:]))
		if len(data) > 0 {
			_ = xxhash.XXH3_128_update(state, data)
		}
	}
	for m in c.meshes {
		mix(&state, transmute([]byte)m.name)
		mix(&state, slice.to_bytes(m.vertices))
		mix(&state, slice.to_bytes(m.triangles))
		mix(&state, slice.to_bytes(m.triangle_materials))
	}
	for material in c.materials {
		mix(&state, transmute([]byte)material.name)
	}
	for &b in c.existing_bones {
		mix(&state, transmute([]byte)b.name)
		mix(&state, slice.to_bytes(b.position[:]))
		parent := [1]int{b.parent}
		mix(&state, slice.to_bytes(parent[:]))
	}
	for weights in c.existing_skin {
		mix(&state, slice.to_bytes(weights))
	}
	return join({folder, "rigger", fmt.tprintf("%032x.json", u128(xxhash.XXH3_128_digest(&state)))}, allocator)
}

rig_save_fixes :: proc(s: Services, path: string, w: ^domain.Rig_Wizard, attachments: []domain.Rig_Attachment) -> bool {
	context.allocator = context.temp_allocator
	if path == "" || !s.files.make_directory(filepath.dir(path)) {
		return false
	}
	a := w.anatomy
	points := make([dynamic]Rig_Point)
	for p in a.points {
		if p.corrected {
			append(&points, Rig_Point{p.role, p.position})
		}
	}
	fixes := Rig_Fixes{1, a.centerline_corrected, a.symmetry_plane_x, {w.finger_counts[.L], w.finger_counts[.R]}, points[:], attachments}
	data, err := json.marshal(fixes, {pretty = true})
	if err != nil {
		return false
	}
	tmp := fmt.tprintf("%s.%d.tmp", path, time.to_unix_nanoseconds(time.now()))
	if !s.files.write_file(tmp, data) || !s.files.rename(tmp, path) {
		_ = s.files.remove_all(tmp)
		return false
	}
	return true
}

rig_load_fixes :: proc(s: Services, path: string) -> (fixes: Rig_Fixes, error: string) {
	if path == "" || s.files.kind(path) == .Missing {
		return
	}
	bad :: "Could not read the saved fixes. No changes applied."
	data, ok := s.files.read_file(path, context.allocator)
	if !ok || json.unmarshal(data, &fixes) != nil || fixes.version != 1 || !domain.rig_finite_f(fixes.centerline) {
		return {}, bad
	}
	for n in fixes.fingers {
		if n < -1 || n > 5 {
			return {}, bad
		}
	}
	for p in fixes.points {
		if p.role == "" || !domain.rig_finite(p.position) {
			return {}, bad
		}
	}
	return
}

// Fingers only exist once that hand has been detected. Apply just the edits
// for the newly available landmarks, never overwriting a subsequent drag.
rig_restore_points :: proc(w: ^domain.Rig_Wizard, fixes: Rig_Fixes) -> bool {
	ok := true
	if w.step == .Centerline && fixes.centered {
		ok = domain.rig_wizard_correct_centerline(w, fixes.centerline) == ""
	}
	for p in fixes.points {
		step := domain.Rig_Wizard_Step.Centerline
		if domain.rig_is_finger_role(p.role, .L) {
			step = .Left_Hand
		} else if domain.rig_is_finger_role(p.role, .R) {
			step = .Right_Hand
		}
		if step == w.step {
			ok = domain.rig_wizard_correct(w, p.role, p.position) == "" && ok
		}
	}
	return ok
}

// One-based in the command line, zero-based in the rig. An absent slot
// selects the entire mesh, not the first material.
rig_parse_attachment :: proc(text: string) -> (fix: domain.Rig_Attachment, ok: bool) {
	key, _, role := strings.partition(text, "=")
	part, at, delta := strings.partition(key, "@")
	mesh, colon, material := strings.partition(part, ":")
	index, parsed := strconv.parse_int(mesh)
	if !parsed || index <= 0 || !strings.contains(text, "=") || role == "" && at == "" {
		return
	}
	fix.part, fix.role = {index - 1, -1}, role
	if at != "" {
		values := strings.split(delta, ",", context.temp_allocator)
		if len(values) != 3 {
			return {}, false
		}
		for value, i in values {
			n, valid := strconv.parse_f32(value)
			if !valid || !domain.rig_finite_f(n) {
				return {}, false
			}
			fix.offset[i] = n
		}
	}
	if colon != "" {
		slot, valid := strconv.parse_int(material)
		if !valid || slot <= 0 {
			return {}, false
		}
		fix.part.material = slot - 1
	}
	return fix, true
}
