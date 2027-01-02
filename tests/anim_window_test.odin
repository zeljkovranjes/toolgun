package tests

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
changed :: proc(t: ^testing.T, text: string, change: usecases.Anim_Change) -> (out: string, contract: domain.Anim_Contract) {
	error: string
	out, error = usecases.anim_contract_change(text, change)
	testing.expect_value(t, error, "")
	contract, error = usecases.anim_contract_read(out)
	testing.expect_value(t, error, "")
	return
}

// A window changes one thing in the user's file, and the rest of it stays: what
// it does not know, and the order it is in.
@(test)
anim_contract_changes_one_thing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	OWN :: `{"note": "mine", "clips": {"Walk": {"loops": true, "ignore": ["slide"]}}, "feet": ["foot_L", "foot_R"]}`
	text, contract := changed(t, OWN, usecases.Anim_Meant{"walk", .Through, true})
	testing.expect_value(t, len(contract.clips), 1)
	testing.expect_value(t, contract.clips[0].ignore, bit_set[domain.Anim_Kind]{.Slide, .Through})
	testing.expect_value(t, contract.clips[0].loops, true)
	text, contract = changed(t, text, usecases.Anim_Meant{"Walk", .Through, false})
	testing.expect_value(t, contract.clips[0].ignore, bit_set[domain.Anim_Kind]{.Slide})
	back, _ := usecases.anim_contract_change(OWN, usecases.Anim_Meant{"Walk", .Jolt, false})
	testing.expect_value(t, text, back)

	// One bone names a limb, and in one list only.
	_, contract = changed(t, text, usecases.Anim_Limb_Use{"foot_L", {"thigh_L", "shin_L", "foot_L"}, .Holds})
	testing.expect(t, slice.equal(contract.feet, []string{"foot_R"}) && slice.equal(contract.hands, []string{"foot_L"}))
	_, contract = changed(t, text, usecases.Anim_Limb_Use{"foot_L", {"thigh_L", "shin_L", "foot_L"}, .Neither})
	testing.expect(t, slice.equal(contract.feet, []string{"foot_R"}) && slice.equal(contract.neither, []string{"foot_L"}))

	_, contract = changed(t, "", usecases.Anim_Limit{.Slide, 12.5})
	testing.expect_value(t, contract.limits.slide, 12.5)
	testing.expect_value(t, contract.limits.float, 0)
}

// A file in which nothing is left to say is not there.
@(test)
anim_contract_goes_when_empty :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	path := join(folder, "dog.anim.json")
	text, _ := usecases.anim_contract_change("", usecases.Anim_Kilos(30))
	testing.expect_value(t, usecases.anim_contract_write(s, path, text), "")
	testing.expect(t, s.files.kind(path) == .File)
	text, _ = usecases.anim_contract_change(text, usecases.Anim_Kilos(0))
	testing.expect_value(t, usecases.anim_contract_write(s, path, text), "")
	testing.expect(t, s.files.kind(path) == .Missing)
}

// What a finding names is found on the body again, and a limb that does neither
// stands no more.
@(test)
anim_findings_lie_on_the_body :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	foot := body.feet[1]
	marked, at := domain.anim_finding_bones(body, {kind = .Slide, part = foot.slot})
	testing.expect_value(t, at, foot.bone)
	for b in foot.chain {
		testing.expect(t, marked[b])
	}
	testing.expect(t, !marked[0] && !marked[body.feet[0].bone])

	name := domain.anim_limb_name(body.profile.limbs[foot.limb])
	marked, at = domain.anim_finding_bones(body, {kind = .Through, part = strings.concatenate({name, " in trunk"})})
	testing.expect(t, marked[0] && marked[foot.bone] && !marked[body.feet[0].bone])
	testing.expect_value(t, at, foot.bone)
	marked, at = domain.anim_finding_bones(body, {kind = .Floor, part = "head"})
	testing.expect_value(t, at, domain.find_bone(body.skeleton, "head"))

	skeleton, meshes := made_body(2)
	mapping, _ := domain.detect_mapping(skeleton, nil)
	other := domain.anim_body(skeleton, {}, meshes, domain.build_profile(skeleton, mapping), 0, {}, {feet = {"foot_1_L", "foot_1_R", "foot_2_R"}, neither = {"foot_2_L"}})
	for end in other.feet {
		testing.expect(t, skeleton.bones[end.bone].name != "foot_2_L")
	}
	testing.expect_value(t, len(other.feet), 3)
}

// A leg whose lowest joint is its first one, as on a body whose knees are over
// its hips, still stands on its end.
@(test)
anim_leg_stands_on_its_end :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, meshes := made_body(1)
	mapping, _ := domain.detect_mapping(skeleton, nil)
	body := domain.anim_body(skeleton, {}, meshes, domain.build_profile(skeleton, mapping), 0, {}, {feet = {"thigh_1_L", "thigh_1_R"}})
	testing.expect_value(t, len(body.feet), 2)
	for foot in body.feet {
		testing.expect(t, strings.has_prefix(skeleton.bones[foot.bone].name, "foot_"))
		testing.expect(t, len(foot.chain) == 3 && len(foot.soles) > 0)
	}
}
