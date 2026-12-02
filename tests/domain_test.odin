package tests

import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/jsondoc"

// Cases from the engine's own PackageIdentTest.
@(test)
package_idents_parse_as_the_engine_parses_them :: proc(t: ^testing.T) {
	for ident in ([]string{"asset_party", "asset.party#local", "asset.party#0.234", "https://www.google.com/"}) {
		_, ok := domain.parse_package_ident(ident)
		testing.expectf(t, !ok, "%q was read", ident)
	}
	parsed, ok := domain.parse_package_ident("https://asset.party/facepunch/sandbox/#45366")
	testing.expect(t, ok)
	testing.expect_value(t, parsed, domain.Package_Ident{"facepunch", "sandbox", 45366})
}

@(test)
a_broken_project_has_each_problem_found :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	value, _, _ := jsondoc.parse(`{
		"Title": "Go", "Type": "mod", "Ident": "My Game", "Schema": 1, "IsStandaloneOnly": null,
		"PackageReferences": ["facepunch.libsdf", "Facepunch.LibSdf"]
	}`)
	expected := []string {
		"IsStandaloneOnly is not true or false",
		"Title \"Go\" is not 3 to 64",
		"Type \"mod\" is not one of",
		"Org is missing",
		"Ident \"My Game\" is not 2 to 64",
		"\"Facepunch.LibSdf\" is listed more than once",
	}
	findings := domain.check_config(value.(jsondoc.Object))
	testing.expectf(t, len(findings) == len(expected), "%v", findings)
	for says, i in expected {
		testing.expectf(t, i < len(findings) && strings.contains(findings[i].message, says), "finding %d does not say %q: %v", i, says, findings)
	}
}
