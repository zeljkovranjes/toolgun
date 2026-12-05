package unityimport

import "core:strings"

import uf "../../formats/unity"

// A scene or prefab resolved the way Unity's prefab system does it: every
// GameObject with its components, prefab instances expanded from their
// source prefabs (or models) with their property modifications applied by
// path and removed components dropped, nested instances keyed by Unity's
// XOR of the instance's and the source object's file ids, and stripped
// placeholders standing for the instance objects they name. Both prefab
// layouts are read: PrefabInstance (2018.3 on) and Prefab (before).

Component :: struct {
	class_id: int,
	body:     ^uf.Node,
	// The file instantiation its references are read in (Graph.scopes).
	scope:    int,
}

Game_Object :: struct {
	name:       string,
	body:       ^uf.Node,
	// The Transform's (or RectTransform's) body.
	transform:  ^uf.Node,
	parent:     int,
	children:   [dynamic]int,
	components: [dynamic]Component,
	// The source object this one was made from: a prefab's or a model's
	// (guid, file id), for finding a model's root and bones.
	source:     uf.Ref,
	// Sibling order (m_RootOrder or the parent's m_Children).
	order:      int,
	scope:      int,
}

Graph :: struct {
	objects: [dynamic]Game_Object,
	// Per file instantiation, its objects by file id.
	scopes:  [dynamic]map[i64]Target,
	notes:   [dynamic]string,
}

// Gives the file a guid names: a prefab, or a model as a prefab. nil when
// the source does not have it.
Loader :: struct {
	procedure: proc(data: rawptr, guid: string) -> ^uf.Yaml_File,
	data:      rawptr,
}

Target :: struct {
	object:    int,
	// -1 for the GameObject itself.
	component: int,
}

@(private = "file")
Resolve :: struct {
	g:      ^Graph,
	loader: Loader,
	depth:  int,
}

FILE_ID_MASK :: i64(0x7FFF_FFFF_FFFF_FFFF)

// Resolves a scene or prefab file; roots are its top objects in order, and
// every object's children are listed in sibling order.
resolve :: proc(file: ^uf.Yaml_File, loader: Loader, allocator := context.allocator) -> (g: Graph, roots: []int) {
	context.allocator = allocator
	g.objects = make([dynamic]Game_Object, 0, len(file.docs) / 2 + 8)
	g.notes = make([dynamic]string)
	r := Resolve{&g, loader, 0}
	_, roots = instantiate(&r, file, "")
	link_children(&g)
	return g, roots
}

// The instantiated objects of a file by file id, and its root objects.
@(private = "file")
instantiate :: proc(r: ^Resolve, file: ^uf.Yaml_File, guid: string) -> (targets: map[i64]Target, roots: []int) {
	targets = make(map[i64]Target, len(file.docs))
	g := r.g
	first := len(g.objects)
	scope := len(g.scopes)
	append(&g.scopes, nil)
	defer g.scopes[scope] = targets
	// Instance roots and what they hang from.
	Pending_Parent :: struct {
		object: int,
		parent: i64,
	}
	pending := make([dynamic]Pending_Parent, context.temp_allocator)
	instances := make(map[i64]map[i64]Target, 8, context.temp_allocator)

	// GameObjects.
	for &d in file.docs {
		if d.class_id != uf.CLASS_GAME_OBJECT || d.stripped {
			continue
		}
		body := uf.clone_node(d.body)
		source := source_of(body)
		if guid != "" && source.guid == "" {
			source = {file_id = d.file_id, guid = guid}
		}
		targets[d.file_id] = Target{len(g.objects), -1}
		append(&g.objects, Game_Object{name = uf.text_of(body, "m_Name"), body = body, parent = -1, source = source, scope = scope})
	}

	// Old scenes may keep an instance's objects in full (each naming the
	// instance in m_PrefabInternal): those are read as they are.
	serialized := make(map[i64]bool, 8, context.temp_allocator)
	for &d in file.docs {
		if !d.stripped && d.class_id != uf.CLASS_PREFAB_INSTANCE {
			if internal := uf.ref_of(d.body, "m_PrefabInternal").file_id; internal != 0 {
				serialized[internal] = true
			}
		}
	}

	// Prefab instances.
	if r.depth < 16 {
		for &d in file.docs {
			if d.class_id != uf.CLASS_PREFAB_INSTANCE || d.stripped {
				continue
			}
			mod := uf.get(d.body, "m_Modification")
			source_ref := uf.ref_of(d.body, "m_SourcePrefab")
			if source_ref.guid == "" {
				source_ref = uf.ref_of(d.body, "m_ParentPrefab")
			}
			if source_ref.guid == "" || uf.bool_of(d.body, "m_IsPrefabParent") || uf.bool_of(d.body, "m_IsPrefabAsset") || serialized[d.file_id] {
				// An old prefab asset's own record, not an instance.
				continue
			}
			source := r.loader.procedure(r.loader.data, source_ref.guid)
			if source == nil {
				append(&g.notes, strings.concatenate({"a prefab instance's source (guid ", source_ref.guid, ") is not in the source"}))
				continue
			}
			r.depth += 1
			sub, sub_roots := instantiate(r, source, source_ref.guid)
			r.depth -= 1
			// Modifications, in order.
			for m in uf.items_of(mod, "m_Modifications") {
				target := uf.ref_of(m, "target")
				t, found := sub[target.file_id]
				if !found {
					continue
				}
				path := uf.text_of(m, "propertyPath")
				value: ^uf.Node
				reference := uf.ref_of(m, "objectReference")
				if reference.file_id != 0 || reference.guid != "" {
					value = uf.ref_node(reference)
				} else {
					value = uf.scalar_node(uf.text_of(m, "value"))
				}
				body := t.component < 0 ? g.objects[t.object].body : g.objects[t.object].components[t.component].body
				uf.set_path(body, path, value)
				if t.component < 0 && path == "m_Name" {
					g.objects[t.object].name = uf.text_of(body, "m_Name")
				}
			}
			// Removed components (by the source's file id).
			removed := uf.items_of(mod, "m_RemovedComponents")
			if len(removed) == 0 {
				removed = uf.items_of(d.body, "m_RemovedComponents")
			}
			for rc in removed {
				t, found := sub[uf.as_ref(rc).file_id]
				if found && t.component >= 0 {
					g.objects[t.object].components[t.component].class_id = -1
				}
			}
			for key, t in sub {
				targets[(d.file_id ~ key) & FILE_ID_MASK] = t
			}
			instances[d.file_id] = sub
			parent := uf.ref_of(mod, "m_TransformParent").file_id
			for root in sub_roots {
				append(&pending, Pending_Parent{root, parent})
			}
		}
	}

	// Stripped placeholders name an instance's object.
	for &d in file.docs {
		if !d.stripped {
			continue
		}
		source := uf.ref_of(d.body, "m_CorrespondingSourceObject")
		if source.file_id == 0 {
			source = uf.ref_of(d.body, "m_PrefabParentObject")
		}
		instance := uf.ref_of(d.body, "m_PrefabInstance").file_id
		if instance == 0 {
			instance = uf.ref_of(d.body, "m_PrefabInternal").file_id
		}
		if sub, ok := instances[instance]; ok {
			if t, found := sub[source.file_id]; found {
				targets[d.file_id] = t
			}
		}
	}

	// Components, on their GameObjects.
	for &d in file.docs {
		if d.stripped || d.class_id == uf.CLASS_GAME_OBJECT || d.class_id == uf.CLASS_PREFAB_INSTANCE {
			continue
		}
		owner := uf.ref_of(d.body, "m_GameObject").file_id
		t, found := targets[owner]
		if owner == 0 || !found || t.component >= 0 {
			continue
		}
		o := &g.objects[t.object]
		body := uf.clone_node(d.body)
		targets[d.file_id] = Target{t.object, len(o.components)}
		append(&o.components, Component{d.class_id, body, scope})
		if d.class_id == uf.CLASS_TRANSFORM || d.class_id == uf.CLASS_RECT_TRANSFORM {
			o.transform = body
		}
	}

	// Parents: this file's transforms name theirs; instance roots hang
	// from their m_TransformParent.
	for i in first ..< len(g.objects) {
		o := &g.objects[i]
		if o.transform == nil || o.parent >= 0 {
			continue
		}
		father := uf.ref_of(o.transform, "m_Father").file_id
		if father == 0 {
			continue
		}
		if t, found := targets[father]; found && t.object != i {
			o.parent = t.object
		}
	}
	for p in pending {
		if p.parent == 0 {
			continue
		}
		if t, found := targets[p.parent]; found && t.object != p.object {
			g.objects[p.object].parent = t.object
		}
	}
	// Sibling order: m_RootOrder when written, else the order found.
	for i in first ..< len(g.objects) {
		o := &g.objects[i]
		o.order = uf.int_of(o.transform, "m_RootOrder", i - first)
	}
	top := make([dynamic]int)
	for i in first ..< len(g.objects) {
		if g.objects[i].parent < 0 {
			append(&top, i)
		}
	}
	return targets, top[:]
}

// The object an object came from: its prefab's or model's (guid, file id).
@(private = "file")
source_of :: proc(body: ^uf.Node) -> uf.Ref {
	r := uf.ref_of(body, "m_CorrespondingSourceObject")
	if r.guid == "" {
		r = uf.ref_of(body, "m_PrefabParentObject")
	}
	return r
}

// Children lists in sibling order, made once every parent is known.
@(private = "file")
link_children :: proc(g: ^Graph) {
	for &o in g.objects {
		clear(&o.children)
	}
	for o, i in g.objects {
		if o.parent >= 0 {
			append(&g.objects[o.parent].children, i)
		}
	}
	for &o in g.objects {
		// Insertion sort: few children each.
		for a in 1 ..< len(o.children) {
			for b := a; b > 0 && g.objects[o.children[b]].order < g.objects[o.children[b - 1]].order; b -= 1 {
				o.children[b], o.children[b - 1] = o.children[b - 1], o.children[b]
			}
		}
	}
}

// The object (and component, -1 for none) a reference in a scope names;
// object -1 when it names none there.
ref_target :: proc(g: ^Graph, scope: int, r: uf.Ref) -> (object, component: int) {
	if r.file_id == 0 || r.guid != "" || scope < 0 || scope >= len(g.scopes) {
		return -1, -1
	}
	if t, found := g.scopes[scope][r.file_id]; found {
		return t.object, t.component
	}
	return -1, -1
}

// The live components of a class on an object.
component_of :: proc(o: Game_Object, class_id: int) -> ^uf.Node {
	for c in o.components {
		if c.class_id == class_id {
			return c.body
		}
	}
	return nil
}

// A Unity local transform: position, rotation (x, y, z, w) and scale.
Local :: struct {
	position: [3]f32,
	rotation: [4]f32,
	scale:    [3]f32,
}

local_of :: proc(o: Game_Object) -> Local {
	if o.transform == nil {
		return {rotation = {0, 0, 0, 1}, scale = {1, 1, 1}}
	}
	return {uf.vec3_of(o.transform, "m_LocalPosition"), uf.quat_of(o.transform, "m_LocalRotation"), uf.vec3_of(o.transform, "m_LocalScale", {1, 1, 1})}
}

// An object's world matrix in Unity's space.
world_of :: proc(g: ^Graph, index: int) -> matrix[4, 4]f32 {
	l := local_of(g.objects[index])
	m := unity_matrix(l.position, l.rotation, l.scale)
	if p := g.objects[index].parent; p >= 0 {
		return world_of(g, p) * m
	}
	return m
}

is_active :: proc(o: Game_Object) -> bool {
	return uf.bool_of(o.body, "m_IsActive", true)
}
