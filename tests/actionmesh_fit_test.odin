package tests

import "core:math"
import "core:mem/virtual"
import "core:testing"

import "../src/domain"

@(test)
actionmesh_fit_preserves_articulated_motion :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// A nonidentity bind and a blended elbow. A rigid whole-body alignment
	// cannot recover the rotating forearm, nor may the solver stretch it.
	points := [][3]f32{{-6,0,0},{0,4,0},{0,-4,0},{0,0,4},{0,0,-4},{10,2,0},{13,-2,0},{15,0,2},{14,0,-2},{19,1,0}}
	c := domain.Rig_Character{meshes = {{vertices = points}}}
	z := domain.rig_q_axis_angle({0,0,1},.7)
	rig := domain.Rig_Generated{
		bones = {{name = "upper",parent = -1,rotation = z},{name = "forearm",parent = 0,position = {10,0,0},rotation = z}},
		weights = {{{{0,1}},{{0,1}},{{0,1}},{{0,1}},{{0,1}},{{0,.4},{1,.6}},{{1,1}},{{1,1}},{{1,1}},{{1,1}}}},
	}
	s := domain.rig_motion_fit(&c,&rig)
	clip := domain.Clip{bone_count = 2,frames = 5, fps = 24,translations = make([][3]f32,10),rotations = make([]quaternion128,10)}
	target := make([][3]f32,len(points))
	for f in 0 ..< clip.frames {
		angle := .32*f32(f)
		shift := [3]f32{f32(f)*3,1,-2}
		for p,i in points {
			x := p.x-10
			turned := [3]f32{10+x*math.cos(angle)-p.y*math.sin(angle),x*math.sin(angle)+p.y*math.cos(angle),p.z}
			target[i] = shift + (i < 5 ? p : i == 5 ? .4*p+.6*turned : turned)
		}
		domain.rig_motion_frame(&s,target)
		domain.rig_motion_key(&s,&clip,f)
		_,peak := domain.rig_motion_error(&s,target)
		testing.expect(t,peak < .03,"articulated fit deviated by over 0.3 mm")
		testing.expect(t,domain.rig_length(clip.translations[f*2]-shift)<.02)
		testing.expect(t,clip.translations[f*2+1] == s.skeleton.bones[1].rest.translation)
		testing.expect(t,math.abs(clip.rotations[f*2+1].z-math.sin(angle*.5))<.004)
	}
}

@(test)
actionmesh_touching_branches_separate_in_motion :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	rig := domain.Rig_Generated{bones = {
		{parent = -1}, {parent = 0,position = {0,-10,0}},
		{parent = 1,position = {1,-10,0}}, {parent = 2,position = {1,-15,0}},
	}}
	v := make([][3]f32,48)
	moved := make([][3]f32,48)
	for &p,i in v {
		p = rig.bones[i/12].position
		moved[i] = i >= 24 ? [3]f32{-p.y,p.x,p.z} : p
	}
	c := domain.Rig_Character{meshes = {{vertices = v}}}
	domain.rig_motion_branch_parents(&c,&rig,{{points = v},{points = moved}})
	testing.expect_value(t,rig.bones[2].parent,0)
	testing.expect_value(t,rig.bones[3].parent,2)
}

@(test)
actionmesh_calibrates_weights_across_poses :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	profile := domain.Rig_Profile{maximum_influences = 4}
	c := domain.Rig_Character{meshes = {{vertices = {{1,0,0}}}}}
	rig := domain.Rig_Generated{profile = &profile,bones = {{parent = -1,deform = true},{parent = 0,deform = true}},weights = {{{{0,1}}}}}
	fit := domain.Motion_Fit{character = &c,rig = &rig,span = 2}
	poses := []domain.Motion_Sample{
		{points = {{1,3,0}},motions = {{rotation = 1},{rotation = 1,position = {0,4,0}}}},
		{points = {{1,-6,0}},motions = {{rotation = 1},{rotation = 1,position = {0,-8,0}}}},
	}
	domain.rig_motion_refine(&fit,poses,context.allocator)
	for pose in poses {
		p := domain.rig_skin_point(pose.motions,{1,0,0},rig.weights[0][0])
		testing.expect(t,domain.rig_length(p-pose.points[0])<.0001)
	}
}
