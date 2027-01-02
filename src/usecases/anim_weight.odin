// What a body carries while its clips are weighed, as the user says it.
package usecases

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"

// A weight as the user says it: KG, held in a hand, or KG@BONE.
anim_load :: proc(session: Anim_Session, text: string, allocator := context.allocator) -> (load: domain.Anim_Load, error: string) {
	context.allocator = allocator
	body := session.body
	kilos, _, name := strings.partition(text, "@")
	ok: bool
	load.kilos, ok = strconv.parse_f32(strings.trim_suffix(strings.trim_space(kilos), "kg"))
	if !ok || !(load.kilos > 0 && load.kilos <= 1e6) {
		return {}, fmt.aprintf("--load is a weight in kilograms, as 5 or 5@hand_R, not %s", text)
	}
	load.bone = -1
	if name == "" {
		for hand in body.hands {
			if load.bone < 0 || strings.equal_fold(hand.slot, "right") {
				load.bone = hand.bone
			}
		}
		if load.bone < 0 {
			return {}, fmt.aprintf("the model has no hand: say what carries it, as --load %s@BONE", kilos)
		}
	} else {
		for bone, i in body.skeleton.bones {
			if strings.equal_fold(bone.name, name) {
				load.bone = i
			}
		}
		if load.bone < 0 {
			names := make([]string, len(body.skeleton.bones), context.temp_allocator)
			for bone, i in body.skeleton.bones {
				names[i] = bone.name
			}
			return {}, fmt.aprintf("no bone named %s: the model has %s", name, strings.join(names, ", ", context.temp_allocator))
		}
	}
	load.at = domain.anim_palm(body, load.bone)
	return
}

// What is put behind a clip's name where the drawn one is beside it.
ANIM_BALANCED :: "_balanced"
