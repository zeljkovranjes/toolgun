package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/usecases"

@(test)
a_new_project_is_made_as_the_launcher_makes_it :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	// Recent projects would go to the user's own settings.
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}

	engine := join(root, "engine")
	templates := join(engine, "templates")
	put_file(t, join(engine, "sbox"), "")
	put_file(t, join(templates, "template.gitignore"), "obj\n")
	put_file(t, join(templates, "addon.minimal", "$ident.sbproj"), `{"Title": "Addon", "Metadata": {"ProjectTemplate": {"Order": 100}}}`)
	put_file(t, join(templates, "game.minimal", "$ident.sbproj"), `{
  "Title": "Game - Empty",
  "Type": "game",
  "Ident": "game.minimal",
  "Schema": 1,
  "Metadata": {
    "ProjectTemplate": {
      "Order": -10
    }
  }
}`)
	put_file(t, join(templates, "game.minimal", "Code", "$ident.cs"), "// $title ($ident)\n")
	put_file(t, join(templates, "game.minimal", ".hidden", "skip.txt"), "")

	sbproj, _, error, ok := usecases.create_project(s, engine, " My Cool Game! ", "", root)
	testing.expect(t, ok, error)
	project := join(root, "my_cool_game")
	testing.expect_value(t, sbproj, join(project, "my_cool_game.sbproj"))
	testing.expect_value(t, read_text(sbproj), `{
  "Title": "My Cool Game!",
  "Type": "game",
  "Ident": "my_cool_game",
  "Schema": 1,
  "Metadata": {},
  "Org": "local"
}`)
	testing.expect_value(t, read_text(join(project, "Code", "my_cool_game.cs")), "// My Cool Game! (my_cool_game)\n")
	testing.expect_value(t, read_text(join(project, ".gitignore")), "obj\n")
	testing.expect(t, !os.exists(join(project, ".hidden")))

	_, _, error, ok = usecases.create_project(s, engine, "Other", "nope", root)
	testing.expect_value(t, error, "no template named 'nope'; use one of: game.minimal, addon.minimal")
}
