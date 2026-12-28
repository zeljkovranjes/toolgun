package usecases

import "core:fmt"

import "../domain"
import weapon "../domain/weapon"
import "../formats/model"
import "../formats/vmdl"

// What a dropped weapon lies on: hulls round it as it rests, carried by the
// world model's root bone, and its weight. Without them its Rigidbody has no mass, and
// flies on as it was thrown.

// What weapons of a type weigh, kilograms, as s&box's own do.
@(private = "file")
WEAPON_MASS := [weapon.Weapon_Type]f32 {
	.Pistol   = 1,
	.Revolver = 1.2,
	.Rifle    = 3,
	.Smg      = 2.5,
	.Shotgun  = 4,
	.Sniper   = 5,
	.Launcher = 7,
	.Melee    = 1.5,
	.Throwable = 0.6,
	.Item     = 0.5,
	.Unarmed  = 0.5,
	.Custom   = 2,
}

@(private)
weapon_collision_add :: proc(b: ^Bake, rig: ^weapon.Export_Rig, text: string) -> string {
	mesh := &rig.asset.mesh
	if len(rig.triangles) == 0 {
		return text
	}
	positions := make([][3]f32, len(rig.triangles) * 3, context.temp_allocator)
	indices := make([]u32, len(positions), context.temp_allocator)
	parts := make([dynamic]model.Mesh_Part, context.temp_allocator)
	for t, i in rig.triangles {
		for k in 0 ..< 3 {
			at := i * 3 + k
			positions[at], indices[at] = mesh.positions[mesh.indices[t * 3 + k]], u32(at)
		}
		material := mesh.triangle_material != nil ? int(mesh.triangle_material[t]) : -1
		if len(parts) > 0 && parts[len(parts) - 1].material == material {
			parts[len(parts) - 1].count += 3
		} else {
			append(&parts, model.Mesh_Part{first = i * 3, count = 3, material = material})
		}
	}
	names := make([]domain.Material, len(b.session.source_of), context.temp_allocator)
	for source, i in b.session.source_of {
		if source >= 0 && source < len(b.session.materials.materials) {
			names[i].name = b.session.materials.materials[source].name
		}
	}
	options := domain.COLLISION_DEFAULTS
	options.max_hulls, options.max_vertices, options.resolution = 6, 24, 40_000
	// Not in the temporary allocator, which it frees of its scratch.
	shapes := domain.collision_build({{positions = positions, indices = indices, parts = parts[:]}}, names, options)
	for &s in shapes {
		// Most weapons are metal, whatever their materials are called.
		if s.surface == "default" {
			s.surface = "metal"
		}
		if s.kind == .Box {
			// A box would be read in the bone's frame, a hull is not.
			corners := make([][3]f32, 8, context.temp_allocator)
			for &c, i in corners {
				side := [3]f32{i & 1 != 0 ? 0.5 : -0.5, i & 2 != 0 ? 0.5 : -0.5, i & 4 != 0 ? 0.5 : -0.5}
				c = s.origin + s.axes * (side * s.dimensions)
			}
			s.kind, s.points = .Hull, corners
		}
	}
	bone := weapon.engine_bone(rig.root_name)
	physics := domain.collision_modeldoc(shapes, 1, b.name, context.temp_allocator)
	for &s in physics.shapes {
		s.bone = bone
	}
	physics.markups = []vmdl.Body_Markup{{body = bone, mass = WEAPON_MASS[b.session.setup.type]}}
	out, error := vmdl.splice_physics(text, physics, {.Shapes, .Markups})
	if error != "" {
		append(&b.result.notes, fmt.aprintf("The weapon has no collision: %s", error))
		return text
	}
	return out
}
