package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

format_name :: proc(kind: domain.Model_Format) -> string {
	switch kind {
	case .FBX:
		return "FBX"
	case .GLTF:
		return "glTF"
	case .BVH:
		return "BVH"
	case .VMDL:
		return "VMDL"
	case .MDL:
		return "MDL"
	case .DMX:
		return "DMX"
	case .MMD:
		return "MMD"
	case .RenderWare:
		return "RenderWare"
	case .ANT:
		return "EA ANT"
	case .OBJ:
		return "OBJ"
	}
	return ""
}

up_axis_name :: proc(axis: domain.Up_Axis) -> string {
	switch axis {
	case .Y:
		return "Y"
	case .Z:
		return "Z"
	case .X:
		return "X"
	}
	return ""
}

rest_pose_name :: proc(pose: domain.Rest_Pose) -> string {
	switch pose {
	case .T:
		return "T"
	case .A:
		return "A"
	case .Unknown:
	}
	return "unknown"
}

rig_kind_name :: proc(kind: domain.Rig_Kind) -> string {
	switch kind {
	case .Humanoid:
		return "humanoid"
	case .Quadruped:
		return "quadruped"
	case .Multiped:
		return "multiped"
	case .Other:
	}
	return "other"
}

// A source in a line: format, bones, axis, units and the height they give,
// meshes and clips.
source_summary :: proc(source: usecases.Retarget_Source) -> string {
	units := "units unknown"
	if source.skeleton.unit_meters > 0 {
		units = fmt.tprintf("%s, %.2f m tall", domain.unit_name(source.skeleton.unit_meters, context.temp_allocator), domain.model_height(source.skeleton, source.meshes))
	}
	return fmt.tprintf(
		"%s, %s, %s up, %s, %s, %s",
		format_name(source.kind),
		plural(len(source.skeleton.bones), "bone", "bones"),
		up_axis_name(source.skeleton.up_axis),
		units,
		plural(len(source.meshes), "mesh", "meshes"),
		plural(len(source.clips), "clip", "clips"),
	)
}

bone_name :: proc(skeleton: domain.Skeleton, bone: int) -> string {
	return bone >= 0 && bone < len(skeleton.bones) ? skeleton.bones[bone].name : "-"
}

// Role, bone and confidence for every core role, and the fingers that are mapped.
mapping_rows :: proc(skeleton: domain.Skeleton, mapping: domain.Bone_Mapping) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("role", "bone", "confidence"))
	for role in domain.Role {
		bone := mapping.bones[role]
		if !domain.role_is_core(role) && bone < 0 {
			continue
		}
		confidence := bone >= 0 ? fmt.tprintf("%.2f", mapping.confidence[role]) : mapping.confidence[role] >= 1 ? "absent" : "unmapped"
		append(&rows, row(domain.ROLE_NAMES[role], bone_name(skeleton, bone), confidence))
	}
	return rows[:]
}

chain_text :: proc(skeleton: domain.Skeleton, bones: []int) -> string {
	names := make([]string, len(bones), context.temp_allocator)
	for b, i in bones {
		names[i] = bone_name(skeleton, b)
	}
	return strings.join(names, " > ", context.temp_allocator)
}

// The body profile: kind, trunk segments and each limb with its slot.
profile_text :: proc(skeleton: domain.Skeleton, profile: domain.Body_Profile) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "body     %s, %s, %.3g units tall", rig_kind_name(profile.kind), plural(len(profile.limbs), "limb", "limbs"), profile.height)
	if profile.creature != .None {
		fmt.sbprintfln(&b, "creature %s", domain.CREATURE_IDS[profile.creature])
	}
	segments := make([]string, len(profile.trunk), context.temp_allocator)
	for seg, i in profile.trunk {
		segments[i] = chain_text(skeleton, seg.bones)
	}
	fmt.sbprintfln(&b, "trunk    %s", strings.join(segments, " | ", context.temp_allocator))
	rows := make([dynamic][]string, context.temp_allocator)
	for limb in profile.limbs {
		chain := chain_text(skeleton, limb.chain.bones)
		if limb.contact_bone >= 0 {
			chain = fmt.tprintf("%s (contact %s)", chain, bone_name(skeleton, limb.contact_bone))
		}
		append(&rows, row(domain.limb_role_name(limb.role), limb.slot, chain))
	}
	strings.write_string(&b, format_table(rows[:], "  "))
	return strings.to_string(b)
}

compatibility_text :: proc(c: domain.Compatibility) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "verdict  %s", domain.verdict_name(c.verdict))
	for reason in c.reasons {
		fmt.sbprintfln(&b, "  %s", reason)
	}
	return strings.to_string(b)
}

// The mapping, profile and (with a target) compatibility as JSON.
retarget_json :: proc(source: usecases.Retarget_Source, mapping: domain.Bone_Mapping, preset: string, profile: domain.Body_Profile, compatibility: Maybe(domain.Compatibility)) -> string {
	context.allocator = context.temp_allocator
	o := make(jsondoc.Object)
	jsondoc.set(&o, "file", source.path)
	jsondoc.set(&o, "format", format_name(source.kind))
	jsondoc.set(&o, "bones", number(len(source.skeleton.bones)))
	jsondoc.set(&o, "up_axis", up_axis_name(source.skeleton.up_axis))
	jsondoc.set(&o, "preset", preset)
	roles := make(jsondoc.Object)
	for role in domain.Role {
		bone := mapping.bones[role]
		if bone < 0 && !domain.role_is_core(role) {
			continue
		}
		entry := make(jsondoc.Object)
		jsondoc.set(&entry, "bone", bone >= 0 ? jsondoc.Value(source.skeleton.bones[bone].name) : nil)
		jsondoc.set(&entry, "confidence", jsondoc.Number(fmt.tprintf("%.2f", mapping.confidence[role])))
		jsondoc.set(&roles, domain.ROLE_NAMES[role], entry)
	}
	jsondoc.set(&o, "mapping", roles)
	p := make(jsondoc.Object)
	jsondoc.set(&p, "kind", rig_kind_name(profile.kind))
	if profile.creature != .None {
		jsondoc.set(&p, "creature", domain.CREATURE_IDS[profile.creature])
	}
	jsondoc.set(&p, "height", jsondoc.Number(fmt.tprintf("%g", profile.height)))
	trunk := make(jsondoc.Array)
	for seg in profile.trunk {
		append(&trunk, names_array(source.skeleton, seg.bones))
	}
	jsondoc.set(&p, "trunk", trunk)
	limbs := make(jsondoc.Array)
	for limb in profile.limbs {
		l := make(jsondoc.Object)
		jsondoc.set(&l, "role", domain.limb_role_name(limb.role))
		jsondoc.set(&l, "slot", limb.slot)
		jsondoc.set(&l, "bones", names_array(source.skeleton, limb.chain.bones))
		if limb.contact_bone >= 0 {
			jsondoc.set(&l, "contact", bone_name(source.skeleton, limb.contact_bone))
		}
		append(&limbs, l)
	}
	jsondoc.set(&p, "limbs", limbs)
	jsondoc.set(&o, "profile", p)
	if c, has := compatibility.?; has {
		j := make(jsondoc.Object)
		jsondoc.set(&j, "verdict", domain.verdict_name(c.verdict))
		reasons := make(jsondoc.Array)
		for r in c.reasons {
			append(&reasons, r)
		}
		affected := make(jsondoc.Array)
		for a in c.affected {
			append(&affected, a)
		}
		jsondoc.set(&j, "reasons", reasons)
		jsondoc.set(&j, "affected", affected)
		jsondoc.set(&o, "compatibility", j)
	}
	return jsondoc.to_string(o)
}

@(private = "file")
number :: proc(n: int) -> jsondoc.Value {
	return jsondoc.Number(fmt.tprint(n))
}

@(private = "file")
names_array :: proc(skeleton: domain.Skeleton, bones: []int) -> jsondoc.Array {
	a := make(jsondoc.Array)
	for b in bones {
		append(&a, bone_name(skeleton, b))
	}
	return a
}
