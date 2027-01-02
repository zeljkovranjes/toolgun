package tests

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// Clips written to a file and read onto the model they were made on put every
// joint where it was, whatever the model's own file keeps its bones in.

@(private = "file")
Made :: struct {
	name: string,
	up:   model.Up_Axis,
	unit: f32,
	// The armature above the body: how it is turned and sized.
	turn: quaternion128,
	size: [3]f32,
	// Where the file says its front is, when that is not the usual way.
	front: [3]f32,
}

// A lopsided creature 1.5 m tall, its joints each turned in a way of its own,
// under an armature that moves and turns too.
@(private = "file")
made_creature :: proc(how: Made) -> (skeleton: model.Skeleton, clip: model.Clip) {
	Joint :: struct {
		name:   string,
		parent: int,
		at:     [3]f32,
	}
	joints := []Joint {
		{"hips", 0, {0, .9, 0}},
		{"spine 1", 1, {0, 1.1, -.03}},
		{"head", 2, {0, 1.5, .04}},
		{"upper arm.L", 2, {.2, 1.35, 0}},
		{"hand.L", 4, {.55, 1.1, .1}},
		{"hand.R", 2, {-.4, 1.2, .2}},
		{"thigh.L", 1, {.1, .85, 0}},
		{"foot.L", 7, {.12, .05, .05}},
		{"tail", 1, {0, .8, -.4}},
	}
	stand := linalg.quaternion_inverse(domain.y_up_turn({up_axis = how.up, front = how.front}))
	world := make([]model.Transform, len(joints) + 1)
	bones := make([]model.Bone, len(joints) + 1)
	world[0] = {{.05, 0, .02} / how.unit, stand * how.turn, how.size}
	bones[0] = {name = "Armature", parent = -1, rest = world[0], holder = true}
	for j, i in joints {
		axis := linalg.normalize([3]f32{f32(i % 3) - .7, f32(i % 2) + .2, .5})
		world[i + 1] = {model.rotate(stand, j.at) / how.unit, stand * linalg.quaternion_angle_axis_f32(f32(i) * 1.1, axis), how.size}
		bones[i + 1] = {name = j.name, parent = j.parent, rest = model.transform_under(world[j.parent], world[i + 1])}
	}
	skeleton = {bones = bones, up_axis = how.up, front = how.front, unit_meters = how.unit, unit_stated = true}
	n, frames := len(bones), 24
	clip = {name = "walk", fps = 30, frames = frames, bone_count = n, translations = make([][3]f32, n * frames), rotations = make([]quaternion128, n * frames), scales = make([][3]f32, n * frames)}
	for f in 0 ..< frames {
		t := f32(f) / 30
		for b, i in bones {
			local := b.rest
			local.rotation *= linalg.quaternion_angle_axis_f32(.9 * linalg.sin(t * 7 + f32(i)), linalg.normalize([3]f32{1, f32(i) * .3, -.4}))
			switch i {
			case 0:
				local.translation += model.rotate(stand, {.4 * t, 0, 1.3 * t}) / how.unit
				// It starts facing its side.
				local.rotation = linalg.quaternion_angle_axis_f32(1.6 - t, model.rotate(stand, {0, 1, 0})) * local.rotation
			case 1, 3:
				// The hips bob, and a neck grows longer: 30 mm.
				local.translation *= 1 + .03 * linalg.sin(t * 9)
			}
			at := f * n + i
			clip.translations[at], clip.rotations[at], clip.scales[at] = local.translation, local.rotation, local.scale
		}
	}
	return
}

// The furthest a joint is from where it was in any frame, in millimetres. An FBX
// gives all its takes at the rate of the fastest.
@(private = "file")
furthest :: proc(skeleton: model.Skeleton, was, is: model.Clip) -> (mm: f32, bone: string, frame: int) {
	n := len(skeleton.bones)
	world := [2][]model.Transform{make([]model.Transform, n, context.temp_allocator), make([]model.Transform, n, context.temp_allocator)}
	unit := skeleton.unit_meters > 0 ? skeleton.unit_meters : .01
	for f in 0 ..< was.frames {
		for clip, k in ([2]model.Clip{was, is}) {
			for b, i in skeleton.bones {
				at := min(int(linalg.round(f32(f) * clip.fps / was.fps)), clip.frames - 1) * n + i
				local := model.Transform{clip.translations[at], clip.rotations[at], clip.scales[at]}
				world[k][i] = b.parent < 0 ? local : model.transform_mul(world[k][b.parent], local)
			}
		}
		for b, i in skeleton.bones {
			if d := linalg.distance(world[0][i].translation, world[1][i].translation) * unit * 1000; d > mm || d != d {
				mm, bone, frame = d, b.name, f
			}
		}
	}
	return
}

// Writes clips of source to each format and reads them back onto it.
@(private = "file")
round_trip :: proc(t: ^testing.T, s: usecases.Services, folder, name: string, source: usecases.Retarget_Source, clips: []model.Clip, most: f32) {
	for extension in ([]string{"fbx", "glb", "dmx", "bvh"}) {
		to := fmt.aprintf("%s/%s.%s", folder, name, extension)
		files, _, error := usecases.anim_write_clips(s, {source = source}, clips, to, "", true, "")
		if !testing.expectf(t, error == "" && len(files) > 0, "%s as %s: %s", name, extension, error) {
			continue
		}
		onto := source
		sources := make([dynamic]usecases.Clip_Source)
		infos := make([dynamic]usecases.Clip_Info)
		for file in files {
			other, open_error := usecases.retarget_open(s, file, images = false)
			if !testing.expectf(t, open_error == "", "%s: %s", file, open_error) {
				continue
			}
			if extension == "fbx" || extension == "glb" {
				// What holds the bones is no bone in the file written either.
				for b in source.skeleton.bones {
					k := model.find_bone(other.skeleton, b.name)
					testing.expectf(t, k >= 0 && other.skeleton.bones[k].holder == b.holder, "%s: %s is %s", file, b.name, b.holder ? "made a bone" : "no bone")
				}
			}
			scale: f32 = 1
			if other.skeleton.unit_meters > 0 {
				scale = other.skeleton.unit_meters / source.skeleton.unit_meters
			}
			for info, i in other.clips {
				append(&infos, info)
				append(&sources, usecases.Clip_Source{file = file, take = i, start = -1, end = -1, scale = scale})
			}
		}
		onto.clips, onto.clip_sources = infos[:], sources[:]
		if !testing.expectf(t, len(sources) == len(clips), "%s as %s: %d clips of %d", name, extension, len(sources), len(clips)) {
			continue
		}
		worst: f32
		where_to := ""
		reader: usecases.Clip_Files
		for clip, i in clips {
			back, load_error := usecases.retarget_load_clip(s, onto, i, files = &reader)
			testing.expectf(t, load_error == "" && abs(f32(back.frames - 1) / back.fps - f32(clip.frames - 1) / clip.fps) < .01, "%s as %s, %s: %d frames at %f, not %d at %f %s", name, extension, clip.name, back.frames, back.fps, clip.frames, clip.fps, load_error)
			testing.expectf(t, extension != "glb" || abs(back.fps - clip.fps) < .01 && back.frames == clip.frames, "%s as glb, %s: %d frames at %f, not %d at %f", name, clip.name, back.frames, back.fps, clip.frames, clip.fps)
			mm, bone, frame := furthest(source.skeleton, clip, back)
			if mm > worst || mm != mm {
				worst, where_to = mm, fmt.aprintf("%s in frame %d of %s", bone, frame, clip.name)
			}
			free_all(context.temp_allocator)
		}
		usecases.clip_files_close(&reader)
		testing.expectf(t, worst <= most, "%s as %s: %.3f mm off at %s", name, extension, worst, where_to)
		when #config(ROUND_TRIP, false) {
			fmt.printfln("%s as %s: %d clips, %.4f mm at most, %s", name, extension, len(clips), worst, where_to)
		}
	}
}

@(test)
clips_come_back_where_they_were :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	lying := linalg.quaternion_angle_axis_f32(-linalg.PI / 2, [3]f32{1, 0, 0})
	for how in ([]Made {
		{"plain_cm", .Y, .01, 1, 1, 0},
		{"plain_m", .Y, 1, 1, 1, 0},
		{"blender_cm", .Y, .01, lying, 100, 0},
		{"blender_m", .Y, 1, lying, .01, 0},
		{"z_up_cm", .Z, .01, 1, 1, 0},
		{"z_up_scaled", .Z, .01, 1, 100, 0},
		{"z_up_inches", .Z, .0254, lying, {2, 2, 2}, 0},
		{"z_up_turned", .Z, 1, 1, 1, {0, 1, 0}},
		{"x_up_m", .X, 1, 1, .5, 0},
	}) {
		skeleton, clip := made_creature(how)
		source := usecases.Retarget_Source{path = fmt.aprintf("%s/model.fbx", folder), skeleton = skeleton, model_scale = 1}
		// One that only stands lasts as long as before too.
		still := clip
		still.name = "stand"
		still.translations = make([][3]f32, len(clip.translations))
		still.rotations = make([]quaternion128, len(clip.rotations))
		still.scales = make([][3]f32, len(clip.scales))
		for f in 0 ..< clip.frames {
			copy(still.translations[f * clip.bone_count:], clip.translations[:clip.bone_count])
			copy(still.rotations[f * clip.bone_count:], clip.rotations[:clip.bone_count])
			copy(still.scales[f * clip.bone_count:], clip.scales[:clip.bone_count])
		}
		round_trip(t, s, folder, how.name, source, {clip, still}, .1)
	}
}

// Every clip of the files in ROUND_TRIP (in the environment, with : between
// them), for -define:ROUND_TRIP=true.
@(test)
clips_of_files_come_back_where_they_were :: proc(t: ^testing.T) {
	when !#config(ROUND_TRIP, false) {
		return
	}
	s := adapters.os_services()
	all := os.get_env("ROUND_TRIP", context.allocator)
	defer delete(all)
	list := all
	for path in strings.split_iterator(&list, ":") {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		folder := temp_folder(t)
		defer os.remove_all(folder)
		source, error := usecases.retarget_open(s, path, images = false)
		if !testing.expectf(t, error == "" && len(source.clips) > 0, "%s: %s, %d clips", path, error, len(source.clips)) {
			continue
		}
		clips := make([]model.Clip, len(source.clips))
		files: usecases.Clip_Files
		for &clip, i in clips {
			clip, _ = usecases.retarget_load_clip(s, source, i, files = &files)
		}
		usecases.clip_files_close(&files)
		name := path[strings.last_index_byte(path, '/') + 1:]
		fmt.printfln("%s: %v up, %g m, %d bones", name, source.skeleton.up_axis, source.skeleton.unit_meters, len(source.skeleton.bones))
		round_trip(t, s, folder, convert_plain(name), source, clips, 1)
	}
}

@(private = "file")
convert_plain :: proc(name: string) -> string {
	plain, _ := strings.replace_all(name, ".", "_")
	return plain
}
