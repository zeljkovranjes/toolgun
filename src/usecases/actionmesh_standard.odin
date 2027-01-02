package usecases

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/gltf"

// The wizard measures a normalized, front-facing character. Only rotate
// its working copy: the source samples, export mesh and animations must
// all stay in the same object coordinates as the original GLB.
@(private = "file")
actionmesh_binding :: proc(s: Services, source: ^domain.Rig_Character, kind: domain.Creature_Kind, progress: ^Progress) -> (rig: domain.Rig_Generated, detected: domain.Creature_Kind, error: string) {
	if issue := domain.rig_character_validate(source); issue != "" {return {},kind,issue}
	work := source^
	work.meshes = slice.clone(source.meshes)
	defer rig_close_character(&work)
	largest := 0
	for &part,i in work.meshes {
		part.vertices = slice.clone(part.vertices)
		part.corner_normals = slice.clone(part.corner_normals)
		if len(part.vertices) > len(work.meshes[largest].vertices) {largest = i}
	}
	w := domain.rig_wizard_make(nil)
	if kind == .None {
		lookup := find_engines(s,"",search = false)
		if len(lookup.installs) == 0 {return {},kind,"A person is fitted with s&box's Citizen, and s&box was not found. Choose its folder on the page s&box install."}
		w.profile,error = rig_load_profile(s,.Citizen,lookup.installs[0].path)
		if error != "" {return}
		domain.rig_humanoid_normalize(&work,exact = false)
		domain.rig_proxy_prepare(&work)
		domain.rig_sections_register(&work)
		w.new_skin = true
		error = rig_load_landmarks(s,w,&work)
	} else {
		domain.rig_creature_orient(&work,kind,.Auto)
		error = rig_load_creature(w,&work,kind)
	}
	if error != "" {return}
	for w.rig == nil {
		if progress_cancelled(progress) {return {},kind,"Cancelled"}
		if error = domain.rig_wizard_continue(w); error != "" {return}
	}
	rig,detected = w.rig^,w.creature
	from,to := work.meshes[largest].vertices,source.meshes[largest].vertices
	turn,_,a,b := domain.face_fit_rotation(from,to)
	rotation := linalg.normalize(linalg.quaternion_from_matrix3_f32(turn))
	for &bone in rig.bones {
		bone.position = turn*(bone.position-a)+b
		bone.rotation = linalg.normalize(rotation*bone.rotation)
	}
	error = domain.rig_export_validate(source,&rig,{.Fbx})
	return
}

// Calibrate the skin on a bounded set of poses before solving every key.
// Hold at most 48 MiB of sampled positions irrespective of clip length.
@(private = "file")
actionmesh_refine_binding :: proc(surface: ^gltf.Actionmesh_Surface, rig: ^domain.Rig_Generated, detected: domain.Creature_Kind, target: [][3]f32, progress: ^Progress) -> string {
	count := min(surface.frames,12,(48<<20)/size_of([3]f32)/surface.vertices)
	if count < 2 {return ""}
	output := context.allocator
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	poses := make([]domain.Motion_Sample,count)
	for &pose,i in poses {
		if progress_cancelled(progress) {return "Cancelled"}
		frame := i*(surface.frames-1)/(count-1)
		if issue := gltf.actionmesh_surface_frame(surface,frame,target); issue != "" {
			return strings.clone(issue,output)
		}
		pose.points = slice.clone(target)
	}
	if detected == .Generic {
		domain.rig_motion_branch_parents(&surface.character,rig,poses)
	}
	// A first pass corrects the geometric bind. Re-solving those poses
	// gives a better basis for fitting the second pass around the joints.
	// Preserve every row in the output arena: unchanged rows are shared.
	for _ in 0 ..< 2 {
		fit := domain.rig_motion_fit(&surface.character,rig)
		for &pose in poses {
			if progress_cancelled(progress) {return "Cancelled"}
			domain.rig_motion_frame(&fit,pose.points)
			pose.motions = slice.clone(fit.motions)
		}
		domain.rig_motion_refine(&fit,poses,output)
	}
	return ""
}

@(private)
actionmesh_standard :: proc(s: Services, kind: domain.Creature_Kind, data: []byte, path: string, log: Line_Handler, progress: ^Progress) -> (character: domain.Rig_Character, rig: domain.Rig_Generated, skeleton: domain.Skeleton, clip: domain.Clip, error: string) {
	surface,issue := gltf.read_actionmesh_surface(data,path)
	if issue != "" {return {},{},{},{},issue}
	character = surface.character
	detected: domain.Creature_Kind
	rig,detected,error = actionmesh_binding(s,&character,kind,progress)
	if error != "" {return}
	n := len(rig.bones)
	if n > domain.CREATURE_BONE_LIMIT || surface.frames > (16<<20)/n {
		return {},{},{},{},"Too many joint keys. Use a shorter clip or a larger stride."
	}
	target := make([][3]f32, surface.vertices)
	if error = actionmesh_refine_binding(&surface,&rig,detected,target,progress); error != "" {return}
	fit := domain.rig_motion_fit(&character,&rig)
	skeleton = fit.skeleton
	clip = {name = "motion", fps = surface.fps, frames = surface.frames, bone_count = n,
	        translations = make([][3]f32,n*surface.frames), rotations = make([]quaternion128,n*surface.frames)}
	sum,worst: f64
	peak: f32
	worst_frame := 0
	for f in 0 ..< surface.frames {
		if progress_cancelled(progress) {return {},{},{},{},"Cancelled"}
		if log.procedure != nil && f%30 == 0 {
			log.procedure(log.data,fmt.tprintf("Fitting %s: frame %d / %d",domain.CREATURE_NAMES[detected],f+1,surface.frames))
		}
		if error = gltf.actionmesh_surface_frame(&surface,f,target); error != "" {return}
		domain.rig_motion_frame(&fit,target)
		domain.rig_motion_key(&fit,&clip,f)
		squared,maximum := domain.rig_motion_error(&fit,target)
		if math.is_nan(squared) || math.is_inf(squared) {return {},{},{},{},"Non-finite fitted surface. Check the mesh and anatomy."}
		sum += squared
		peak = max(peak,maximum)
		if squared > worst {worst,worst_frame = squared,f}
	}
	if log.procedure != nil {
		rms := math.sqrt(sum/f64(surface.frames*surface.vertices))
		high := math.sqrt(worst/f64(surface.vertices))
		percent := rms*100/f64(fit.span)
		note := percent > 3 ? " Large deviations. Try another anatomy or keep the original deformation." : ""
		log.procedure(log.data,fmt.tprintf("Standard rig: %s, %d bones. RMS %.2f cm (%.2f%% of size). Worst frame %d: %.2f cm RMS. Peak vertex: %.2f cm.%s",domain.CREATURE_NAMES[detected],n,rms,percent,worst_frame+1,high,peak,note))
	}
	return
}
