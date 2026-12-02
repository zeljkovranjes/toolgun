package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

TEXTURE_STATE_NAMES := [domain.Texture_State]string {
	.None        = "",
	.Found       = "found",
	.Embedded    = "embedded",
	.Procedural  = "made from the material",
	.Missing     = "MISSING",
	.Undecodable = "NOT DECODED",
}

PART_PROBLEM_NAMES := [domain.Part_Problem]string {
	.No_Material       = "no material in the file",
	.Color_Missing     = "colour texture missing",
	.Color_Undecodable = "colour texture not decoded",
	.Alpha_Missing     = "opacity texture missing",
	.Alpha_Undecodable = "opacity texture not decoded",
	.Deformed          = "deformed at rest",
	.Unweighted        = "vertices without weights",
	.Bad_Joint         = "weights on missing bones",
	.Not_Finite        = "positions not numbers",
}

// A texture as the material names it and what became of it; "-" for none.
texture_use_text :: proc(use: domain.Texture_Use) -> string {
	if use.state == .None {
		return "-"
	}
	name := use.written
	if i := strings.last_index_any(name, `/\`); i >= 0 {
		name = name[i + 1:]
	}
	if name == "" {
		name = "image"
	}
	return fmt.tprintf("%s (%s)", name, TEXTURE_STATE_NAMES[use.state])
}

part_problems_text :: proc(p: domain.Part_Check) -> string {
	b := strings.builder_make(context.temp_allocator)
	for problem in domain.Part_Problem {
		if problem not_in p.problems {
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, PART_PROBLEM_NAMES[problem])
		#partial switch problem {
		case .Deformed:
			fmt.sbprintf(&b, " (moved %.0f%% of its size)", p.deformation * 100)
		case .Unweighted:
			fmt.sbprintf(&b, " (%d)", p.unweighted)
		case .Bad_Joint:
			fmt.sbprintf(&b, " (%d)", p.bad_joints)
		case .Not_Finite:
			fmt.sbprintf(&b, " (%d)", p.non_finite)
		}
	}
	return strings.to_string(b)
}

// A part's name: its mesh's, numbered when the mesh has several.
part_name :: proc(source: usecases.Retarget_Source, p: domain.Part_Check) -> string {
	mesh := source.meshes[p.mesh]
	name := mesh.name != "" ? mesh.name : fmt.tprintf("mesh %d", p.mesh)
	return len(mesh.parts) > 1 ? fmt.tprintf("%s[%d]", name, p.part) : name
}

@(private = "file")
size_text :: proc(lo, hi: [3]f32) -> string {
	d := hi - lo
	return fmt.tprintf("%.3g×%.3g×%.3g", d.x, d.y, d.z)
}

// One row per part: name, material, its .vmat or shader, the colour and
// opacity textures, the size skinned at rest and in the bind pose, and the
// verdict.
check_rows :: proc(check: usecases.Retarget_Check) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("part", "material", "colour", "opacity", "rest", "bind", "result"))
	source := check.source
	for p in check.parts {
		material, color, alpha := "-", "-", "-"
		if p.material >= 0 && p.material < len(source.materials) {
			material = source.materials[p.material].name
			if p.material < len(source.material_reports) {
				r := source.material_reports[p.material]
				color, alpha = texture_use_text(r.color), texture_use_text(r.alpha)
				if r.color.state == .None && r.alpha.state == .None {
					c := source.materials[p.material].base_color
					color = fmt.tprintf("constant %.2f %.2f %.2f", c.r, c.g, c.b)
				}
			}
		}
		result := "ok"
		if p.problems != {} {
			result = fmt.tprintf("%s: %s", domain.part_failed(p) ? "FAIL" : "note", part_problems_text(p))
		}
		append(&rows, row(part_name(source, p), material, color, alpha, size_text(p.rest_lo, p.rest_hi), size_text(p.bind_lo, p.bind_hi), result))
	}
	return rows[:]
}

// Why a check failed, in a line: each failing part and its problems.
check_failures :: proc(check: usecases.Retarget_Check) -> string {
	b := strings.builder_make(context.temp_allocator)
	for p in check.parts {
		if !domain.part_failed(p) {
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_string(&b, "; ")
		}
		fmt.sbprintf(&b, "%s: %s", part_name(check.source, p), part_problems_text(p))
	}
	return strings.to_string(b)
}
