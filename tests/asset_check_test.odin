package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import ac "../src/domain/assetcheck"
import "../src/formats/texture"
import "../src/presenters"
import "../src/usecases"

// A small game: a scene naming a moved material, one with the wrong case
// and a sound through its .vsnd; an unused material with its sidecar.
@(private = "file")
broken_project :: proc(t: ^testing.T) -> string {
	dir := temp_folder(t)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Broken", "Type": "game", "Org": "local", "Ident": "broken", "Metadata": {"StartupScene": "scenes/main.scene"}}`)
	put_file(t, join(dir, "Assets", "scenes", "main.scene"), `{
  "__guid": "a",
  "GameObjects": [
    {"__guid": "b", "Name": "wall.vmat", "Components": [
      {"__type": "Sandbox.ModelRenderer", "MaterialOverride": "materials/wall.vmat"},
      {"__type": "Sandbox.ModelRenderer", "MaterialOverride": "Materials/Floor.vmat"},
      {"__type": "Sandbox.SoundPointComponent", "SoundEvent": "sounds/hit.sound"}
    ]}
  ]
}`)
	vmat := "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n"
	put_file(t, join(dir, "Assets", "materials", "walls", "wall.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "floor.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "old.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "old.vmat.meta"), "{}")
	put_file(t, join(dir, "Assets", "sounds", "hit.sound"), `{"Sounds": ["sounds/hit.vsnd"], "__version": 2}`)
	put_file(t, join(dir, "Assets", "sounds", "hit.wav"), "RIFF")
	put_file(t, join(dir, "Assets", "sounds", "hit.vsnd_c"), "compiled")
	return dir
}

@(private = "file")
find :: proc(report: ^usecases.Asset_Check_Report, kind: ac.Kind, file: string) -> int {
	for f, i in report.findings {
		if f.kind == kind && f.file == file {
			return i
		}
	}
	return -1
}

@(test)
asset_check_finds_and_fixes_and_undoes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	scene := join(dir, "Assets", "scenes", "main.scene")
	before := read_text(scene)

	report, error := usecases.asset_check(s, {path = dir, no_cache = true})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	missing := find(&report, .Missing_Reference, "Assets/scenes/main.scene")
	wrong_case := find(&report, .Case_Mismatch, "Assets/scenes/main.scene")
	unused := find(&report, .Unused, "Assets/materials/old.vmat")
	testing.expect(t, missing >= 0, "the moved material is missing")
	testing.expect(t, wrong_case >= 0, "the wrong case is found")
	testing.expect(t, unused >= 0, "the unused material is found")
	// The GameObject named after a material is no reference; the sound's
	// .vsnd reaches the .wav it is made from.
	testing.expect_value(t, find(&report, .Unused, "Assets/sounds/hit.wav"), -1)
	testing.expect_value(t, find(&report, .Unused, "Assets/materials/walls/wall.vmat"), -1)
	if missing < 0 || wrong_case < 0 || unused < 0 {
		return
	}

	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {missing, wrong_case, unused}})
	testing.expect_value(t, fix_error, "")
	// Nothing else goes wrong; with no install the edited scene is not compiled.
	for e in fixed.errors {
		testing.expect_value(t, e, "no s&box install: nothing to compile with")
	}
	after := read_text(scene)
	testing.expect(t, strings.contains(after, `"materials/walls/wall.vmat"`), "repointed to the file found")
	testing.expect(t, strings.contains(after, `"materials/floor.vmat"`), "repointed to the file's own case")
	testing.expect(t, !os.exists(join(dir, "Assets", "materials", "old.vmat")), "moved to the quarantine")
	testing.expect(t, !os.exists(join(dir, "Assets", "materials", "old.vmat.meta")), "its sidecar moved too")

	undone, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect_value(t, len(undone.errors), 0)
	testing.expect_value(t, read_text(scene), before)
	testing.expect_value(t, read_text(join(dir, "Assets", "materials", "old.vmat")), "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n")
	testing.expect_value(t, read_text(join(dir, "Assets", "materials", "old.vmat.meta")), "{}")
}

// Two pairs of duplicates: icons code finds by name ("/ui/actions/" + icon
// + ".svg"), which no edit can repoint, and a logo named by whole paths in a
// style and in code.
@(test)
asset_check_duplicates_keep_what_code_loads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Icons", "Type": "game", "Org": "local", "Ident": "icons"}`)
	star := strings.repeat(`<path d="M12 2l3 7h7l-6 4 2 7-6-4-6 4 2-7-6-4h7z"/>`, 8)
	logo := strings.repeat(`<circle cx="12" cy="12" r="10"/>`, 12)
	put_file(t, join(dir, "Assets", "ui", "actions", "star.svg"), star)
	put_file(t, join(dir, "Assets", "ui", "actions", "star-outline.svg"), star)
	put_file(t, join(dir, "Assets", "ui", "branding", "logo.svg"), logo)
	put_file(t, join(dir, "Assets", "ui", "branding", "logo-copy.svg"), logo)
	put_file(t, join(dir, "Code", "Icons.cs"), "public static class Icons\n{\n\tpublic static string Path( string icon ) => \"/ui/actions/\" + icon + \".svg\";\n\tpublic static string Star => Path( \"star-outline\" );\n}\n")
	header := join(dir, "Code", "Header.cs")
	header_before := "public class Header\n{\n\tpublic string Logo = \"ui/branding/logo-copy.svg\";\n}\n"
	put_file(t, header, header_before)
	put_file(t, join(dir, "Code", "Brand.scss"), ".a { background-image: url( \"ui/branding/logo.svg\" ); }\n.b { background-image: url( \"ui/branding/logo.svg\" ); }\n")
	s := adapters.os_services()

	report, error := usecases.asset_check(s, {path = dir, no_cache = true, options = {only = {.Duplicate}}})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	icons, logos := 0, -1
	for f, i in report.findings {
		if f.kind != .Duplicate {
			continue
		}
		if strings.contains(f.file, "ui/actions/") {
			icons += 1
			testing.expect_value(t, f.fix.kind, ac.Fix_Kind.None)
		} else {
			logos = i
		}
	}
	testing.expect_value(t, icons, 1)
	testing.expect(t, logos >= 0, "the logo's copy is a duplicate")
	if logos < 0 {
		return
	}
	f := report.findings[logos]
	testing.expect_value(t, f.file, "Assets/ui/branding/logo-copy.svg")
	testing.expect_value(t, f.fix.kind, ac.Fix_Kind.Quarantine)
	testing.expect_value(t, len(f.fix.edits), 1)

	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {logos}})
	testing.expect_value(t, fix_error, "")
	for e in fixed.errors {
		testing.expect_value(t, e, "no s&box install: nothing to compile with")
	}
	testing.expect_value(t, read_text(header), "public class Header\n{\n\tpublic string Logo = \"ui/branding/logo.svg\";\n}\n")
	testing.expect(t, !os.exists(join(dir, "Assets", "ui", "branding", "logo-copy.svg")), "the copy moved to the quarantine")
	testing.expect(t, os.exists(join(dir, "Assets", "ui", "branding", "logo.svg")), "the referenced copy stays")
	testing.expect(t, os.exists(join(dir, "Assets", "ui", "actions", "star.svg")) && os.exists(join(dir, "Assets", "ui", "actions", "star-outline.svg")), "the icons stay")

	undone, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect_value(t, len(undone.errors), 0)
	testing.expect_value(t, read_text(header), header_before)
	testing.expect_value(t, read_text(join(dir, "Assets", "ui", "branding", "logo-copy.svg")), logo)

	// The editor has changed the line since the scan. The same failed
	// repoint must not remove the duplicate that the code still loads.
	put_file(t, header, strings.concatenate({"// changed\n", header_before}))
	stale, stale_error := usecases.asset_check_fix(s, &report, {findings = {logos}})
	testing.expect_value(t, stale_error, "")
	testing.expect(t, len(stale.errors) > 0, "stale byte offsets must be reported")
	testing.expect_value(t, read_text(join(dir, "Assets", "ui", "branding", "logo-copy.svg")), logo)
}

@(test)
asset_check_undo_protects_recreated_files_and_retries :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	report, error := usecases.asset_check(s, {path = dir, no_cache = true})
	defer usecases.asset_check_free(&report)
	if !testing.expect_value(t, error, "") {
		return
	}
	index := find(&report, .Unused, "Assets/materials/old.vmat")
	if !testing.expect(t, index >= 0, "the unused material has a quarantine action") {
		return
	}
	file := join(dir, "Assets", "materials", "old.vmat")
	original := read_text(file)
	_, dry_error := usecases.asset_check_fix(s, &report, {findings = {index}, dry_run = true})
	testing.expect_value(t, dry_error, "")
	testing.expect_value(t, read_text(file), original)
	testing.expect(t, !os.exists(join(dir, ".toolgun")), "a preview does not create a journal")
	_, fix_error := usecases.asset_check_fix(s, &report, {findings = {index}})
	if !testing.expect_value(t, fix_error, "") {
		return
	}
	put_file(t, file, "new material")
	blocked, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect(t, len(blocked.errors) > 0, "undo cannot replace newer work")
	testing.expect_value(t, read_text(file), "new material")
	testing.expect(t, s.files.rename(file, join(dir, "new.vmat")), "move the newer file aside")
	retried, retry_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, retry_error, "")
	testing.expect_value(t, len(retried.errors), 0)
	testing.expect_value(t, read_text(file), original)
	testing.expect_value(t, read_text(strings.concatenate({file, ".meta"})), "{}")
}

@(test)
asset_check_undo_rejects_invalid_paths_and_missing_backups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	dir := join(root, "game")
	put_file(t, join(dir, "game.sbproj"), `{"Title":"Game","Type":"game","Ident":"game","Org":"local"}`)
	file := join(dir, "Assets", "edited.txt")
	external := join(root, "other.txt")
	put_file(t, file, "still here")
	put_file(t, external, "not in this project")
	run := join(dir, ".toolgun", "asset-check", "20200101-121212")
	for line in ([]string{
		strings.concatenate({"edit\t", file, "\t", join(run, "backup", "missing")}),
		strings.concatenate({"create\t", external}),
		strings.concatenate({"create\t", join(dir, "Assets")}),
	}) {
		put_file(t, join(run, "journal.tsv"), line)
		undo, err := usecases.asset_check_undo(adapters.os_services(), dir)
		testing.expect_value(t, err, "")
		testing.expect(t, len(undo.errors) > 0, "an invalid restoration must stop undo")
		testing.expect_value(t, read_text(file), "still here")
		testing.expect_value(t, read_text(external), "not in this project")
	}
}

@(test)
asset_check_png_repoints_the_ui_and_undo_restores_the_bitmap :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), `{"Title":"Game","Type":"game","Ident":"game","Org":"local"}`)
	// A valid uncompressed 1024 x 4, 24-bit BMP, four 3072-byte rows.
	bmp := make([]byte, 54 + 12288)
	bmp[0], bmp[1], bmp[2], bmp[3], bmp[10] = 'B', 'M', 54, 48, 54
	bmp[14], bmp[19], bmp[22], bmp[26], bmp[28], bmp[35] = 40, 4, 4, 1, 24, 48
	original := join(dir, "Assets", "ui", "icon.bmp")
	out := join(dir, "Assets", "ui", "icon.png")
	style := join(dir, "Code", "Hud.scss")
	put_file(t, original, string(bmp))
	put_file(t, style, `.a { background-image: url("ui/icon.bmp"); }`)
	s := adapters.os_services()
	report, err := usecases.asset_check(s, {path = dir, no_cache = true})
	defer usecases.asset_check_free(&report)
	if !testing.expect_value(t, err, "") {
		return
	}
	index := find(&report, .Oversized_Texture, "Assets/ui/icon.bmp")
	if !testing.expect(t, index >= 0, "the oversized icon is identified") {
		return
	}
	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {index}})
	testing.expect_value(t, fix_error, "")
	testing.expect_value(t, fixed.edits, 1)
	testing.expect_value(t, fixed.downscaled, 1)
	testing.expect_value(t, read_text(style), `.a { background-image: url("ui/icon.png"); }`)
	testing.expect(t, !os.exists(original), "only the original is quarantined")
	w, h, ok := texture.image_size(transmute([]byte)read_text(out))
	testing.expect(t, ok && w == 512 && h == 2, "the PNG has the requested size")
	undone, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect_value(t, len(undone.errors), 0)
	testing.expect_value(t, read_text(original), string(bmp))
	testing.expect_value(t, read_text(style), `.a { background-image: url("ui/icon.bmp"); }`)
	testing.expect(t, !os.exists(out), "undo removed the generated PNG")
}

// Materials name shaders as the engine reads them: by bare name, by the old
// .vfx extension, and by the names standard.shader had before.
@(test)
asset_check_knows_the_shaders_materials_name :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine, game := join(dir, "sbox"), join(dir, "game")
	put_file(t, join(engine, "core", "shaders", "standard.shader"), "")
	put_file(t, join(engine, "core", "shaders", "glass.shader"), "")
	put_file(t, join(game, "game.sbproj"), `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game"}`)
	names := [?]struct {
		shader: string,
		found:  bool,
	}{{"shaders/complex.shader", true}, {"shaders/complex.shader_c", true}, {"complex.vfx", true}, {"standard.vfx", true}, {"glass.shader", true}, {"Shaders/Glass.shader", true}, {"shaders/gone.shader", false}, {"mine/complex.shader", false}}
	for n, i in names {
		put_file(t, join(game, "Assets", "materials", fmt.tprintf("m%d.vmat", i)), fmt.tprintf("Layer0\n{{\n\tshader \"%s\"\n}}\n", n.shader))
	}
	report, error := usecases.asset_check(adapters.os_services(), {path = game, engine = engine, no_cache = true})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	for n, i in names {
		missing := find(&report, .Missing_Shader, fmt.tprintf("Assets/materials/m%d.vmat", i))
		testing.expectf(t, (missing < 0) == n.found, "%s", n.shader)
	}
}

// A glTF's own files are named from its folder, as URIs: found there, and one
// that moved is not repointed to an asset path, which no glTF reader takes.
@(test)
asset_check_reads_gltf_uris_from_its_folder :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game"}`)
	raw := join(dir, "Assets", "models", "raw")
	put_file(t, join(raw, "fox.gltf"), `{"asset": {"version": "2.0"}, "images": [{"uri": "../tex/red%20fur.png"}, {"uri": "moved.png"}]}`)
	put_file(t, join(dir, "Assets", "models", "tex", "red fur.png"), "")
	put_file(t, join(dir, "Assets", "moved.png"), "")
	report, error := usecases.asset_check(adapters.os_services(), {path = dir, no_cache = true, options = {only = {.Missing_Reference}}})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	if testing.expect_value(t, len(report.findings), 1) {
		testing.expect_value(t, report.findings[0].ref, "moved.png")
		testing.expect_value(t, report.findings[0].fix.kind, ac.Fix_Kind.None)
	}
}

// Fixing everything at once moves unused assets away: what went to the
// quarantine is not compiled after.
@(test)
asset_check_compiles_only_what_stays :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	engine := join(dir, "sbox")
	when ODIN_OS == .Windows {
		put_file(t, join(engine, "bin", "managed", "contentworker.exe"), "")
	} else {
		put_file(t, join(engine, "sbox"), "")
		put_file(t, join(engine, "bin", "managed", "contentworker"), "")
	}
	put_file(t, join(engine, "core", "shaders", "standard.shader"), "")
	s := adapters.os_services()
	s.processes.list = nil
	s.processes.run = proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (int, string) {
		file := command[len(command) - 1]
		return os.exists(file) && os.write_entire_file(strings.concatenate({file, "_c"}, context.temp_allocator), "compiled") == nil ? 0 : 1, ""
	}
	report, error := usecases.asset_check(s, {path = dir, engine = engine, no_cache = true})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	all := make([dynamic]int)
	for f, i in report.findings {
		if f.fix.kind != .None {
			append(&all, i)
		}
	}
	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = all[:], engine = engine})
	testing.expect_value(t, fix_error, "")
	testing.expect(t, fixed.moved > 0, "the unused material went to the quarantine")
	testing.expect(t, len(fixed.compiled) > 0, "what stayed was compiled")
	for e in fixed.errors {
		testing.expect_value(t, e, "")
	}
}

// A compiled file the compiler replaced is put back by undo, and one it made
// is removed.
@(test)
asset_check_undo_puts_compiled_files_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	engine := join(dir, "sbox")
	when ODIN_OS == .Windows {
		put_file(t, join(engine, "bin", "managed", "contentworker.exe"), "")
	} else {
		put_file(t, join(engine, "sbox"), "")
		put_file(t, join(engine, "bin", "managed", "contentworker"), "")
	}
	put_file(t, join(engine, "core", "shaders", "standard.shader"), "")
	scene := join(dir, "Assets", "scenes", "main.scene_c")
	floor := join(dir, "Assets", "materials", "floor.vmat_c")
	put_file(t, scene, "compiled before")
	s := adapters.os_services()
	s.processes.list = nil
	s.processes.run = proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (int, string) {
		file := command[len(command) - 1]
		return os.exists(file) && os.write_entire_file(strings.concatenate({file, "_c"}, context.temp_allocator), "compiled now") == nil ? 0 : 1, ""
	}
	report, error := usecases.asset_check(s, {path = dir, engine = engine, no_cache = true})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	all := make([dynamic]int)
	for f, i in report.findings {
		if f.fix.kind != .None {
			append(&all, i)
		}
	}
	_, fix_error := usecases.asset_check_fix(s, &report, {findings = all[:], engine = engine})
	testing.expect_value(t, fix_error, "")
	testing.expect_value(t, read_text(scene), "compiled now")
	testing.expect(t, os.exists(floor))
	undone, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect_value(t, len(undone.errors), 0)
	testing.expect_value(t, read_text(scene), "compiled before")
	testing.expect(t, !os.exists(floor))
}

// An addon with no parent game is mounted by others: its unused files are
// listed, but go to the quarantine only when asked.
@(test)
asset_check_shared_project_keeps_its_files :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "pack.sbproj"), `{"Title": "Pack", "Type": "addon", "Org": "local", "Ident": "pack"}`)
	put_file(t, join(dir, "Assets", "materials", "old.vmat"), "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n")
	s := adapters.os_services()
	for asked in ([2]bool{false, true}) {
		report, error := usecases.asset_check(s, {path = dir, no_cache = true, options = {only = {.Unused}, quarantine_shared = asked}})
		testing.expect_value(t, error, "")
		testing.expect(t, report.index != nil && report.index.shared != "", "an addon with no parent game is shared")
		unused := find(&report, .Unused, "Assets/materials/old.vmat")
		testing.expect(t, unused >= 0, "the unused material is listed")
		if unused >= 0 {
			testing.expect_value(t, report.findings[unused].fix.kind, asked ? ac.Fix_Kind.Quarantine : ac.Fix_Kind.None)
		}
		usecases.asset_check_free(&report)
	}
}

// A window asks about a fix by its time and undoes that one only.
@(test)
asset_check_undo_takes_the_run_it_was_asked_for :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	run, changes := usecases.asset_check_last_fix(s, dir)
	testing.expect(t, run == "" && changes == 0)
	fix :: proc(t: ^testing.T, s: usecases.Services, dir: string, kind: ac.Kind, file: string) -> string {
		report, error := usecases.asset_check(s, {path = dir, no_cache = true})
		testing.expect_value(t, error, "")
		defer usecases.asset_check_free(&report)
		at := find(&report, kind, file)
		if !testing.expect(t, at >= 0) {
			return ""
		}
		fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {at}})
		testing.expect_value(t, fix_error, "")
		return fixed.journal
	}
	old := join(dir, "Assets", "materials", "old.vmat")
	first := fix(t, s, dir, .Unused, "Assets/materials/old.vmat")
	run, changes = usecases.asset_check_last_fix(s, dir)
	testing.expect_value(t, run, first)
	testing.expect(t, changes > 0)
	second := fix(t, s, dir, .Case_Mismatch, "Assets/scenes/main.scene")
	_, error := usecases.asset_check_undo(s, dir, first)
	testing.expect(t, error != "" && !os.exists(old), "another run was undone in its place")
	_, error = usecases.asset_check_undo(s, dir, second)
	testing.expect_value(t, error, "")
	_, error = usecases.asset_check_undo(s, dir, first)
	testing.expect(t, error == "" && os.exists(old), error)

	testing.expect_value(t, presenters.asset_fix_question("20270102-130346", nil, 3), "Undo the fix of 2 January 2027, 13:03? It is from before this window was opened, and made 3 changes to files.")
	testing.expect_value(t, presenters.asset_fix_files_text({all = 4, changed = 1, compiled = 0, away = 3}), "1 file changes, 3 files are put away in the project's .toolgun/asset-check.")
}
