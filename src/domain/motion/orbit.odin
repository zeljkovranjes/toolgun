package motion

import "core:math"
import "core:math/linalg"

// The camera of the editor's 3D view, and what a pointer means in it. Inches,
// +Z up, as the scene.

Orbit :: struct {
	target:   [3]f32,
	// Where the eye is from the target, in radians.
	yaw:      f32,
	pitch:    f32,
	distance: f32,
}

// A line of sight, or an axis something is dragged along; direction is a unit.
Ray :: struct {
	from:      [3]f32,
	direction: [3]f32,
}

ORBIT_FOV :: f32(math.RAD_PER_DEG * 40)
ORBIT_PITCH_LIMIT :: f32(1.5)

orbit_axes :: proc(o: Orbit) -> (eye, forward, left, up: [3]f32) {
	out := [3]f32{math.cos(o.pitch) * math.cos(o.yaw), math.cos(o.pitch) * math.sin(o.yaw), math.sin(o.pitch)}
	eye = o.target + out * o.distance
	forward = -out
	left = linalg.normalize(linalg.cross([3]f32{0, 0, 1}, forward))
	up = linalg.cross(forward, left)
	return
}

// Pixels from the view's middle per unit of slope, for a view so tall.
orbit_focal :: proc(height: f32) -> f32 {
	return height / 2 / math.tan(ORBIT_FOV / 2)
}

// The line of sight through a point of the view, in pixels right of and below
// its middle.
orbit_ray :: proc(o: Orbit, point: [2]f32, focal: f32) -> Ray {
	eye, forward, left, up := orbit_axes(o)
	return {eye, linalg.normalize(forward * focal - left * point.x - up * point.y)}
}

// Moves the target with the pointer, so what is under it stays there.
orbit_pan :: proc(o: ^Orbit, move: [2]f32, focal: f32) {
	_, _, left, up := orbit_axes(o^)
	o.target += (left * move.x + up * move.y) * o.distance / focal
}

// Looks at a box from where the eye is, all of it in a view so wide and tall.
orbit_frame :: proc(o: ^Orbit, lo, hi: [3]f32, size: [2]f32) {
	o.target = (lo + hi) / 2
	radius := max(linalg.length(hi - lo) / 2, 1)
	half := ORBIT_FOV / 2
	if size.x < size.y && size.x > 0 {
		half = math.atan(math.tan(half) * size.x / size.y)
	}
	o.distance = radius / math.sin(half)
}

// Where a line of sight meets a plane in front of the eye.
ray_plane :: proc(ray: Ray, point, normal: [3]f32) -> (at: [3]f32, ok: bool) {
	slope := linalg.dot(ray.direction, normal)
	if abs(slope) < 1e-4 {
		return
	}
	t := linalg.dot(point - ray.from, normal) / slope
	return ray.from + ray.direction * t, t > 0
}

// How far along an axis its nearest point to a line of sight is.
ray_along :: proc(ray, axis: Ray) -> (distance: f32, ok: bool) {
	b := linalg.dot(axis.direction, ray.direction)
	below := 1 - b * b
	if below < 1e-4 {
		return
	}
	w := axis.from - ray.from
	return (b * linalg.dot(ray.direction, w) - linalg.dot(axis.direction, w)) / below, true
}

// The degrees about the up axis a line of sight points to from a centre, on
// the level plane through it.
ray_yaw :: proc(ray: Ray, center: [3]f32) -> (degrees: f32, ok: bool) {
	at := ray_plane(ray, center, {0, 0, 1}) or_return
	d := at - center
	if abs(d.x) + abs(d.y) < 1e-3 {
		return
	}
	return math.to_degrees(math.atan2(d.y, d.x)), true
}

// Where a line of sight first meets a triangle, from either side.
ray_triangle :: proc(ray: Ray, a, b, c: [3]f32) -> (distance: f32, ok: bool) {
	ab, ac := b - a, c - a
	p := linalg.cross(ray.direction, ac)
	det := linalg.dot(ab, p)
	if abs(det) < 1e-9 {
		return
	}
	s := ray.from - a
	u := linalg.dot(s, p) / det
	if u < 0 || u > 1 {
		return
	}
	q := linalg.cross(s, ab)
	v := linalg.dot(ray.direction, q) / det
	if v < 0 || u + v > 1 {
		return
	}
	distance = linalg.dot(ac, q) / det
	return distance, distance > 1e-4
}
