package assetcheck

import "core:fmt"
import "core:math"
import "core:strings"

import "../../formats/kv3"
import "../../formats/model"

Contract_Attachment :: struct {
	file, name: string,
	parents:    [dynamic]string,
}

// A weighted attachment can have additional AttachmentInfluence children.
// Check only names declared in this contract, after all mesh files and
// skeleton prefabs have contributed their bones.
contract_attachment :: proc(c: ^Contract_Review, file: string, node: kv3.Value) {
	name := kv3.get_string(node, "name")
	for rule in c.rules.attachments {
		if name != rule.name {
			continue
		}
		a := Contract_Attachment{file = file, name = name}
		if parent := kv3.get_string(node, "parent_bone"); parent != "" {
			append(&a.parents, parent)
		}
		for child in kv3.get_array(node, "children") {
			if kv3.get_string(child, "_class") == "AttachmentInfluence" && !kv3.get_bool(child, "disabled") {
				append(&a.parents, kv3.get_string(child, "parent_bone"))
			}
		}
		append(&c.attachments, a)
		return
	}
}

contract_finish :: proc(c: ^Contract_Review) {
	for rule in c.rules.attachments {
		found := false
		for a in c.attachments {
			if a.name != rule.name {
				continue
			}
			if found {
				contract_issue(c, .Contract_Attachment, a.file, a.name, "Duplicate attachment '%s'", a.name)
			}
			found = true
			if len(a.parents) == 0 {
				contract_issue(c, .Contract_Attachment, a.file, a.name, "Attachment '%s' has no parent bone", a.name)
			}
			for parent in a.parents {
				if parent == "" || !c.bones[strings.to_lower(parent, context.temp_allocator)] {
					contract_issue(c, .Contract_Attachment, a.file, a.name, "Attachment '%s' refers to missing bone '%s'", a.name, parent)
				}
			}
		}
		if rule.required && !found {
			contract_issue(c, .Contract_Attachment, c.model, rule.name, "Missing attachment '%s'", rule.name)
		}
	}
	if c.rules.bounds && !c.render {
		contract_issue(c, .Contract_Bounds, c.model, "", "No enabled geometry to establish render bounds")
	}
	if c.rules.collision {
		if !c.collision {
			contract_issue(c, .Contract_Collision, c.model, "", "No enabled collision geometry")
		} else if c.from_render && !c.render {
			contract_issue(c, .Contract_Collision, c.model, "", "Collision from render needs enabled render geometry")
		}
	}
	present := make([dynamic]string, context.temp_allocator)
	for rule in c.rules.attributes {
		if c.attributes[rule.name] {
			append(&present, rule.name)
		} else if rule.required {
			contract_issue(c, .Contract_Attribute, c.model, rule.name, "No referenced shader declares Attribute(\"%s\")", rule.name)
		}
	}
	if len(present) > 0 {
		append(&c.notes, fmt.aprintf("Shader attributes: %s", strings.join(present[:], ", ", context.temp_allocator)))
	}
}

@(private = "file")
finite :: proc(x: f64) -> bool {
	return x >= -f64(max(f32)) && x <= f64(max(f32))
}

@(private = "file")
positive :: proc(x: f64) -> bool {
	return x > 0 && finite(x) && f32(x) > 0
}

@(private = "file")
vector :: proc(v: kv3.Value) -> (p: [3]f64, ok: bool) {
	a, _ := v.(kv3.Array)
	if len(a) != 3 {
		return {}, false
	}
	for n, i in a {
		p[i], ok = kv3.value_number(n)
		if !ok || !finite(p[i]) {
			return {}, false
		}
	}
	return p, true
}

// Four points suffice only when they span a volume. Find two independent
// edges and a point off their plane, also rejecting malformed extra vertices.
@(private = "file")
valid_hull :: proc(points: kv3.Array) -> bool {
	origin, edge, normal: [3]f64
	volume := false
	for item, i in points {
		p, ok := vector(item)
		if !ok {
			return false
		}
		d := p - origin
		switch {
		case i == 0:
			origin = p
		case edge == [3]f64{}:
			edge = d
		case normal == [3]f64{}:
			normal = {edge.y*d.z-edge.z*d.y, edge.z*d.x-edge.x*d.z, edge.x*d.y-edge.y*d.x}
		case normal.x*d.x + normal.y*d.y + normal.z*d.z != 0:
			volume = true
		}
	}
	return volume
}

// ModelDoc source primitives; a PhysicsShapeList or a hitbox alone is not
// collision. Render planes are valid even though one dimension is zero.
contract_shape :: proc(c: ^Contract_Review, file, class: string, node: kv3.Value) {
	render := strings.has_prefix(class, "RenderPrimitive")
	if render {
		c.render = true
		if !c.rules.bounds && !c.from_render {
			return
		}
	} else if !c.rules.collision {
		return
	}
	valid := false
	switch class {
	case "PhysicsShapeBox", "RenderPrimitiveBox":
		d, ok := vector(kv3.get(node, "dimensions"))
		valid = ok && positive(d.x) && positive(d.y) && positive(d.z)
	case "PhysicsShapeSphere", "RenderPrimitiveSphere":
		valid = positive(kv3.get_number(node, "radius", 0))
	case "RenderPrimitivePlane":
		valid = positive(kv3.get_number(node, "width", 0)) && positive(kv3.get_number(node, "height", 0))
	case "PhysicsShapeCapsule", "PhysicsShapeCylinder":
		a, ok_a := vector(kv3.get(node, "point0"))
		b, ok_b := vector(kv3.get(node, "point1"))
		valid = ok_a && ok_b && (a != b || class == "PhysicsShapeCapsule") && positive(kv3.get_number(node, "radius", 0))
	case "PhysicsShapeHull":
		valid = valid_hull(kv3.get_array(node, "hull_vertices"))
	case:
		return
	}
	if !render {
		c.collision = true
	}
	for field in ([?]string{"origin", "angles", "offset_origin", "offset_angles", "center"}) {
		if value := kv3.get(node, field); value != nil {
			_, ok := vector(value)
			valid &&= ok
		}
	}
	if !valid {
		kind := render && c.rules.bounds ? Kind.Contract_Bounds : Kind.Contract_Collision
		contract_issue(c, kind, file, class, "Invalid %s geometry: check dimensions, vertices and transform", class)
	}
}

contract_mesh :: proc(c: ^Contract_Review, file: string, mesh: model.Mesh, scale: f64, collision: bool) {
	kind := collision || !c.rules.bounds ? Kind.Contract_Collision : Kind.Contract_Bounds
	valid := positive(scale) && len(mesh.positions) > 0 && len(mesh.indices) >= 3
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for p in mesh.positions {
		for x, k in p {
			valid &&= !math.is_nan(x) && !math.is_inf(x)
			lo[k], hi[k] = min(lo[k], x), max(hi[k], x)
		}
	}
	for x, i in hi {
		span := (f64(x) - f64(lo[i])) * scale
		valid &&= finite(f64(x)*scale) && finite(f64(lo[i])*scale) && finite(span)
	}
	// A plane is allowed. A line, even across all three axes, is not.
	area := false
	for i := 0; i + 2 < len(mesh.indices) && !area; i += 3 {
		a, b, d := int(mesh.indices[i]), int(mesh.indices[i+1]), int(mesh.indices[i+2])
		if max(a, b, d) >= len(mesh.positions) {
			valid = false
			break
		}
		u, v := mesh.positions[b] - mesh.positions[a], mesh.positions[d] - mesh.positions[a]
		area = u.x*v.y != u.y*v.x || u.y*v.z != u.z*v.y || u.z*v.x != u.x*v.z
	}
	if !valid || !area {
		contract_issue(c, kind, file, strings.clone(mesh.name), "Mesh '%s' has empty, degenerate or non-finite bounds", mesh.name)
	}
}
