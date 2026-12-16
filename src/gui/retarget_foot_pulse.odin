package main

import "core:math"
import "core:math/linalg"

import sdl "vendor:sdl3"

import "../domain"

// The grid and the wave share a world-space plane, so a landing stays put
// under a travelling camera. In this orthographic view its circle projects
// to an ellipse, horizontal at any yaw. Keep a few pixels of bloom when the
// front or side camera sees the floor exactly edge-on.
@(private)
draw_foot_pulses :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale, height: f32) {
	LIFETIME :: 0.48
	plants := domain.recent_foot_plants(view.plants[:], view.pose_time, LIFETIME)
	if len(plants) == 0 {
		return
	}
	ground := linalg.dot(view.center, view.up) + view.ground
	tilt := abs(linalg.dot(rows[2], view.up))
	for plant in plants {
		age := clamp((view.pose_time - plant.seconds) / LIFETIME, 0, 1)
		trail := 1 - age
		radius := height * scale * (0.028 + 0.105 * (1 - trail * trail * trail))
		axes := [2]f32{radius, max(radius * tilt, min(radius, px(5)))}
		p := plant.point + view.up * (ground - linalg.dot(plant.point, view.up))
		center, _ := project(rows, origin, scale, view.look, p)
		tint := to_fcolor(plant.side == 0 ? ui.theme.bones[.Left_Leg] : ui.theme.bones[.Right_Leg])
		foot_wave(center, axes, tint, trail * trail * (1 + 2 * age))
	}
}

// Radial shader for the SDL renderer. Interpolate the colour and opacity of
// concentric stops in a single draw: a soft flash at the strike, then a thin
// hot crest with a feathered halo. Only the wave's own pixels are shaded;
// the mesh drawn afterwards occludes it without a post-process or readback.
@(private = "file")
foot_wave :: proc(center, axes: [2]f32, tint: sdl.FColor, strength: f32) {
	N :: 64
	// Keep a soft pixel footprint on each axis even at a grazing angle.
	width := [2]f32{clamp(px(1.35), axes.x * 0.018, axes.x * 0.09), clamp(px(1.35), axes.y * 0.018, axes.y * 0.09)}
	// Radius, offset in widths, opacity and mix towards white. The central
	// light dies away sooner than the moving rim.
	RINGS :: 10
	stops := [RINGS + 1][4]f32{
		{0, 0, 0.6 * strength, 0.65},
		{0.28, 0, 0.32 * strength, 0.12},
		{0.62, 0, 0.09, 0},
		{1, -4, 0.16, 0},
		{1, -1.6, 0.42, 0},
		{1, -0.6, 0.88, 0.22},
		{1, 0, 1, 0.8},
		{1, 0.6, 0.88, 0.22},
		{1, 1.6, 0.36, 0},
		{1, 3.2, 0.13, 0},
		{1, 6, 0, 0},
	}
	// A shared unit fan and strips. No per-frame allocation or trig.
	@(static) directions: [N][2]f32
	@(static) indices: [N * (3 + 6 * (RINGS - 1))]i32
	if directions[0].x == 0 {
		for &dir, i in directions {
			a := f32(i) * (math.TAU / N)
			dir = {math.cos(a), math.sin(a)}
			j := (i + 1) % N
			indices[3 * i + 1], indices[3 * i + 2] = i32(1 + i), i32(1 + j)
			for k in 0 ..< RINGS - 1 {
				at := 3 * N + 6 * (N * k + i)
				x, y := i32(1 + k * N + i), i32(1 + k * N + j)
				indices[at], indices[at + 1], indices[at + 2] = x, x + N, y
				indices[at + 3], indices[at + 4], indices[at + 5] = y, x + N, y + N
			}
		}
	}
	vertices: [1 + N * RINGS]sdl.Vertex = ---
	for stop, k in stops {
		color := sdl.FColor{tint.r + (1 - tint.r) * stop.w, tint.g + (1 - tint.g) * stop.w, tint.b + (1 - tint.b) * stop.w, strength * stop.z}
		if k == 0 {
			vertices[0] = {sdl.FPoint(center), color, {}}
			continue
		}
		radii := axes * stop.x + width * stop.y
		for dir, i in directions {
			vertices[1 + N * (k - 1) + i] = {sdl.FPoint(center + radii * dir), color, {}}
		}
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], len(vertices), &indices[0], len(indices))
}
