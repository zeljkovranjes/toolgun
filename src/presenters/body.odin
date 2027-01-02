package presenters

import "core:fmt"
import "core:strings"

import "../jsondoc"
import "../usecases"

// A full body in the words the command line uses.

body_rows :: proc(limbs: []usecases.Body_Limb, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("limb", "role", "from", "length", "mass", "bodies", "comes off as"))
	for l in limbs {
		role := l.stands ? strings.concatenate({l.role, ", stands"}) : l.role
		append(&rows, row(l.name, role, l.bone, strings.clone(gibs_inches(l.inches)), l.kilos > 0 ? strings.clone(gibs_kilograms(l.kilos)) : "-", fmt.aprintf("%d", len(l.bodies)), l.piece != "" ? gibs_part_name(l.piece) : "-"))
	}
	return rows[:]
}

// "5 limbs · 14 bodies · 13 joints · 6 pieces · 42 kg"
body_summary :: proc(r: usecases.Body_Result) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s, %s, %s", plural(len(r.limbs), "limb", "limbs"), plural(r.bodies, "body", "bodies"), plural(r.joints, "joint", "joints"))
	if r.pieces > 0 {
		fmt.sbprintf(&b, ", %s", plural(r.pieces, "piece", "pieces"))
	}
	if r.swayed > 0 {
		fmt.sbprintf(&b, ", %s", plural(r.swayed, "chain that sways", "chains that sway"))
	}
	if r.kilos > 0 {
		fmt.sbprintf(&b, ", %s", gibs_kilograms(r.kilos))
	}
	return strings.to_string(b)
}

body_json :: proc(r: usecases.Body_Result, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	list :: proc(texts: []string) -> jsondoc.Array {
		out := make(jsondoc.Array)
		for t in texts {
			append(&out, t)
		}
		return out
	}
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", r.model_file)
	jsondoc.set(&root, "limbs_file", r.limbs_file)
	jsondoc.set(&root, "humanoid", r.humanoid)
	jsondoc.set(&root, "bodies", num(f64(r.bodies)))
	jsondoc.set(&root, "joints", num(f64(r.joints)))
	jsondoc.set(&root, "pieces", num(f64(r.pieces)))
	jsondoc.set(&root, "swayed", num(f64(r.swayed)))
	jsondoc.set(&root, "mass_kg", num(f64(r.kilos)))
	limbs := make(jsondoc.Array)
	for l in r.limbs {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "name", l.name)
		jsondoc.set(&o, "role", l.role)
		jsondoc.set(&o, "side", usecases.LIMB_SIDE_NAMES[l.side])
		jsondoc.set(&o, "bone", l.bone)
		jsondoc.set(&o, "end_bone", l.end)
		jsondoc.set(&o, "bones", list(l.bones))
		jsondoc.set(&o, "length_in", num(f64(l.inches)))
		jsondoc.set(&o, "mass_kg", num(f64(l.kilos)))
		jsondoc.set(&o, "stands", l.stands)
		jsondoc.set(&o, "gib_part", l.piece)
		jsondoc.set(&o, "gib_groups", list(l.groups))
		jsondoc.set(&o, "bodies", list(l.bodies))
		append(&limbs, o)
	}
	jsondoc.set(&root, "limbs", limbs)
	files := make(jsondoc.Array)
	for f in r.files {
		append(&files, f.path)
	}
	jsondoc.set(&root, "files", files)
	jsondoc.set(&root, "removed", list(r.removed))
	jsondoc.set(&root, "written", r.written)
	jsondoc.set(&root, "unchanged", r.unchanged)
	jsondoc.set(&root, "notes", list(r.notes))
	t := make(jsondoc.Object)
	for name, i in ([4]string{"ragdoll", "gibs", "sway", "total"}) {
		jsondoc.set(&t, name, num(r.seconds[i]))
	}
	jsondoc.set(&root, "seconds", t)
	return jsondoc.to_string(root, allocator)
}
