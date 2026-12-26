package motion

import "core:math"
import "core:math/linalg"

// A motion made for one object, on another of a slightly different size: the
// spots a hand or foot is kept on go onto the new surface, on the side they
// were on.

// A spot further from the surface than this, in metres, is off it. MotionBricks
// allows a hand 2 cm.
SPOT_SLACK :: f32(0.01)
// One this far away is not meant for this surface.
@(private)
SPOT_REACH :: f32(1)

// The object's surface in its own frame, in metres.
Surface :: struct {
	corners: [][3][3]f32,
	normals: [][3]f32,
}

// The own meshes of a scene as the object has them. Which way a mesh's faces
// look is told by its volume: how they are wound differs.
surface_of :: proc(scene: Scene, place: matrix[4, 4]f32, inches: f32, allocator := context.allocator) -> Surface {
	corners := make([dynamic][3][3]f32, allocator)
	normals := make([dynamic][3]f32, allocator)
	into := linalg.inverse(place)
	for mesh in scene.meshes {
		if !mesh.own {
			continue
		}
		m := into * linalg.matrix4_from_trs_f32(mesh.place.translation, mesh.place.rotation, mesh.place.scale)
		first := len(corners)
		volume: f32
		for tri in mesh.triangles {
			c: [3][3]f32
			for corner, k in tri {
				p := mesh.positions[corner]
				c[k] = (m * [4]f32{p.x, p.y, p.z, 1}).xyz / inches
			}
			volume += linalg.dot(c[0], linalg.cross(c[1], c[2]))
			append(&corners, c)
			append(&normals, linalg.normalize0(linalg.cross(c[1] - c[0], c[2] - c[0])))
		}
		if volume < 0 {
			for &n in normals[first:] {
				n = -n
			}
		}
	}
	return {corners[:], normals[:]}
}

// The spots that are off the surface and where they belong. A spot that is
// gripped is the middle of a bar, not a place on it, and stays; so does one
// whose side is not known or that no such side is near.
spots_fit :: proc(document: Document, surface: Surface, allocator := context.allocator) -> []Moved {
	moves := make([dynamic]Moved, allocator)
	for node in document.nodes {
		if !node.contact || node.normal == {} || gripped(document, node.id) {
			continue
		}
		turn := math.to_radians(node.yaw)
		c, s := math.cos(turn), math.sin(turn)
		n := node.normal
		normal := linalg.normalize0([3]f32{n.x * c - n.y * s, n.x * s + n.y * c, n.z})
		nearest := SPOT_REACH
		best := node.position
		for corners, i in surface.corners {
			if linalg.dot(surface.normals[i], normal) < 0.7 {
				continue
			}
			at := triangle_nearest(node.position, corners)
			if d := linalg.length(at - node.position); d < nearest {
				nearest, best = d, at
			}
		}
		if nearest > SPOT_SLACK && nearest < SPOT_REACH {
			append(&moves, Moved{node.id, best, node.yaw})
		}
	}
	return moves[:]
}

@(private)
gripped :: proc(document: Document, point: int) -> bool {
	for node in document.nodes {
		pose := node.pose.? or_continue
		for contact in pose.contacts {
			if contact.point == point && contact.fingers == .Grip {
				return true
			}
		}
	}
	return false
}

// The point of a triangle nearest to p (Ericson, Real-Time Collision
// Detection, 5.1.5).
@(private)
triangle_nearest :: proc(p: [3]f32, t: [3][3]f32) -> [3]f32 {
	a, b, c := t[0], t[1], t[2]
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := linalg.dot(ab, ap), linalg.dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return a
	}
	bp := p - b
	d3, d4 := linalg.dot(ab, bp), linalg.dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return b
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		return a + ab * (d1 / (d1 - d3))
	}
	cp := p - c
	d5, d6 := linalg.dot(ab, cp), linalg.dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return c
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		return a + ac * (d2 / (d2 - d6))
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 {
		return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)))
	}
	sum := va + vb + vc
	if sum == 0 {
		return a
	}
	return a + ab * (vb / sum) + ac * (vc / sum)
}
