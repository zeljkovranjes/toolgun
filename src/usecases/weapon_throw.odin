package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import weapon "../domain/weapon"
import "../jsondoc"

// The prefabs of a throwable: what leaves the hand, and the fire one that
// burns leaves where it lands.

@(private = "file")
FIRE_PREFAB := #load("weapon_fire.prefab", string)

// A prefab the user chose for an effect, as s&box names it: a path under
// Assets as it is, a file of the project's made one. "" when it is neither.
@(private)
effect_prefab :: proc(b: ^Bake, kind: weapon.Effect_Kind) -> string {
	effect := b.session.setup.effects[kind]
	path, _ := strings.replace_all(strings.trim_space(effect.prefab), "\\", "/")
	if effect.use != .Own || path == "" {
		return ""
	}
	if !filepath.is_abs(path) {
		return strings.to_lower(path)
	}
	inside := relative_to_assets(b.assets, path)
	if filepath.is_abs(inside) || strings.has_prefix(inside, "..") {
		append(&b.result.notes, fmt.aprintf("%s: %s is not in this project's Assets, so s&box's own is used.", weapon.EFFECT_KEYS[kind][1], path))
		return ""
	}
	return strings.to_lower(inside)
}

// What leaves the hand, and flies, bounces, bursts or sticks.
@(private)
thrown_prefab :: proc(b: ^Bake, prefab: string) -> string {
	setup := &b.session.setup
	s := weapon.setup_stats(setup)
	number :: proc(v: f32) -> jsondoc.Value {return jsondoc.Number(num(v))}
	KINDS := [weapon.Throw_Kind]string{.Explode = "Explode", .Burn = "Burn", .Stick = "Stick"}
	c := component(guid(prefab, "thrown"), "ToolgunThrown")
	jsondoc.set(&c, "Kind", KINDS[setup.throw_kind])
	jsondoc.set(&c, "Damage", number(s[.Damage]))
	jsondoc.set(&c, "Radius", number(s[.Blast]))
	// A gun's push is the measure: s&box's own of it is a blast's own.
	jsondoc.set(&c, "Force", number(s[.Force] / 300))
	jsondoc.set(&c, "Tip", number(b.session.analysis.weapon_bounds.max.x))
	for part in ([2]struct {
			key:    string,
			action: weapon.Sound_Action,
		}{{"BounceSound", .Bounce}, {"BlastSound", .Blast}}) {
		if b.sounds[part.action] != "" {
			jsondoc.set(&c, part.key, b.sounds[part.action])
		}
	}
	#partial switch setup.throw_kind {
	case .Explode:
		blast := "prefabs/engine/explosion_med.prefab"
		if own := effect_prefab(b, .Blast); own != "" {
			blast = own
		}
		jsondoc.set(&c, "Effect", setup.effects[.Blast].use == .Off ? nil : prefab_reference(blast))
	case .Burn:
		if own := effect_prefab(b, .Blast); own != "" {
			jsondoc.set(&c, "Effect", prefab_reference(own))
		}
		fire := strings.concatenate({strings.trim_suffix(prefab, "_thrown.prefab"), "_fire.prefab"})
		put_text(b, fire, fire_prefab(s))
		jsondoc.set(&c, "Fire", prefab_reference(fire))
	}
	components := make(jsondoc.Array)
	append(&components, c)
	if setup.throw_kind != .Stick {
		collider := component(guid(prefab, "collider"), "Sandbox.ModelCollider")
		jsondoc.set(&collider, "Model", b.result.model)
		jsondoc.set(&collider, "Elasticity", number(s[.Bounce] / 100))
		// Else it rolls on across a flat floor as a ball would.
		jsondoc.set(&collider, "Friction", number(0.8))
		jsondoc.set(&collider, "RollingResistance", number(0.4))
		body := component(guid(prefab, "body"), "Sandbox.Rigidbody")
		jsondoc.set(&body, "EnhancedCcd", true)
		jsondoc.set(&body, "AngularDamping", number(2))
		append(&components, collider, body)
	}
	model := make(jsondoc.Array)
	append(&model, renderer(guid(prefab, "model renderer"), b.result.model, {}))
	children := make(jsondoc.Array)
	append(&children, game_object(guid(prefab, "model"), "model", weapon.XFORM_IDENTITY, model, make(jsondoc.Array)))
	return prefab_document(game_object(guid(prefab, "root"), strings.concatenate({b.name, "_thrown"}), weapon.XFORM_IDENTITY, components, children))
}

@(private = "file")
fire_prefab :: proc(s: weapon.Weapon_Stats) -> string {
	value, _, _ := jsondoc.parse(FIRE_PREFAB)
	document := value.(jsondoc.Object)
	root_value, _ := jsondoc.get(document, "RootObject")
	root := root_value.(jsondoc.Object)
	list, _ := jsondoc.get(root, "Components")
	components := list.(jsondoc.Array)
	fire := components[0].(jsondoc.Object)
	jsondoc.set(&fire, "Damage", jsondoc.Number(num(s[.Damage])))
	jsondoc.set(&fire, "Radius", jsondoc.Number(num(s[.Blast])))
	jsondoc.set(&fire, "Lasts", jsondoc.Number(num(s[.Burn_Time])))
	components[0] = fire
	jsondoc.set(&root, "Components", components)
	jsondoc.set(&document, "RootObject", root)
	return jsondoc.to_string(document)
}

// What a throwable's component has besides a weapon's: the prefab it throws
// and the clips that ready and throw it.
@(private)
throwable_set :: proc(b: ^Bake, c: ^jsondoc.Object, thrown: string) {
	setup := &b.session.setup
	s := weapon.setup_stats(setup)
	number :: proc(v: f32) -> jsondoc.Value {return jsondoc.Number(num(v))}
	KINDS := [weapon.Throw_Kind]string{.Explode = "Explode", .Burn = "Burn", .Stick = "Stick"}
	jsondoc.set(c, "Kind", KINDS[setup.throw_kind])
	jsondoc.set(c, "Thrown", prefab_reference(thrown))
	jsondoc.set(c, "Speed", number(s[.Speed]))
	jsondoc.set(c, "Fuse", number(setup.throw_kind == .Explode ? s[.Fuse] : 0))
	if b.sounds[.Pin] != "" {
		jsondoc.set(c, "PinSound", b.sounds[.Pin])
	}
	animations, asset := setup.weapon_animations, &b.session.analysis.asset
	if arms := b.session.arms; arms != nil {
		animations, asset = arms.animations, &arms.rig.asset
	}
	ready := .Block in animations ? "b_block" : .Use_Start in animations || .Use_Loop in animations ? "b_use" : ""
	role := weapon.Animation_Role.Fire
	if .Fire not_in animations && .Throw in animations {
		role = .Throw
	}
	seconds, leaves := f32(0.5), f32(0.1)
	if clip := weapon.find_clip(asset, animations[role].clip); clip != nil {
		seconds = weapon.duration(clip^)
		leaves = b.session.arms != nil ? weapon.THROW_LEAVES : min(seconds * 0.3, 0.4)
	}
	jsondoc.set(c, "ReadyParameter", ready)
	jsondoc.set(c, "ThrowParameter", string(role == .Throw ? "b_throw" : "b_attack"))
	jsondoc.set(c, "LeavesAfter", number(leaves))
	jsondoc.set(c, "ThrowTime", number(max(seconds, leaves + 0.05)))
}
