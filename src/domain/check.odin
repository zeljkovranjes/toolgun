package domain

import "core:fmt"
import "core:strings"

import "../jsondoc"

TITLE_MIN :: 3
TITLE_MAX :: 64

Severity :: enum {
	Error,
	Warning,
}

// A problem with a project. field names the setting, as Metadata.StartupScene
// for one inside Metadata.
Finding :: struct {
	severity: Severity,
	field:    string,
	message:  string,
}

@(private = "file")
Field_Kind :: enum {
	String,
	Bool,
	Integer,
	String_List,
	Object,
}

@(private = "file")
Field :: struct {
	name: string,
	kind: Field_Kind,
}

// ProjectConfig's settings and the JSON each must hold for the engine to read
// the file. Strings, lists and objects may be null; bools and integers may not.
@(private = "file", rodata)
FIELDS := [?]Field {
	{"Title", .String},
	{"Type", .String},
	{"Org", .String},
	{"OrgTitle", .String},
	{"Ident", .String},
	{"Schema", .Integer},
	{"IncludeSourceFiles", .Bool},
	{"Resources", .String},
	{"PublishUsedAssetsOnly", .Bool},
	{"PackageReferences", .String_List},
	{"EditorReferences", .String_List},
	{"Mounts", .String_List},
	{"IsStandaloneOnly", .Bool},
	{"AI", .Object},
	{"Metadata", .Object},
}

// Checks a project's settings against the rules the engine declares for them in
// ProjectConfig and applies when it loads one. Files the settings point to are
// not looked at here.
check_config :: proc(config: jsondoc.Object, allocator := context.allocator) -> []Finding {
	context.allocator = allocator
	findings: [dynamic]Finding
	add :: proc(findings: ^[dynamic]Finding, severity: Severity, field: string, format: string, args: ..any) {
		append(findings, Finding{severity, field, fmt.aprintf(format, ..args)})
	}

	for field in FIELDS {
		value, found := jsondoc.get(config, field.name)
		if !found {
			continue
		}
		if problem := kind_problem(field.kind, value); problem != "" {
			add(&findings, .Error, field.name, "%s %s", field.name, problem)
		}
	}

	title, has_title := non_null_member(config, "Title")
	if !has_title {
		add(&findings, .Error, "Title", "Title is missing")
	} else if s, ok := title.(string); ok {
		if problem := title_problem(s); problem != "" {
			append(&findings, Finding{.Error, "Title", problem})
		}
	}

	type, has_type := non_null_member(config, "Type")
	metadata := object_member(config, "Metadata")
	if !has_type {
		add(&findings, .Error, "Type", "Type is missing; it is one of %s", type_list())
	} else if s, ok := type.(string); ok {
		if !is_project_type(s) {
			add(&findings, .Error, "Type", "Type \"%s\" is not one of %s", s, type_list())
		} else if s == "map" && strings.trim_space(string_member(metadata, "PrimaryAsset")) == "" {
			add(&findings, .Warning, "Type", "a map without Metadata.PrimaryAsset loads as content")
		}
	}

	org, has_org := non_null_member(config, "Org")
	if !has_org {
		add(&findings, .Warning, "Org", "Org is missing; the engine uses local")
	} else if s, ok := org.(string); ok && strings.trim_space(s) == "" {
		add(&findings, .Error, "Org", "Org is empty")
	}

	ident, has_ident := non_null_member(config, "Ident")
	if !has_ident {
		add(&findings, .Warning, "Ident", "Ident is missing; the engine uses the folder's name")
	} else if s, ok := ident.(string); ok && !is_valid_project_ident(s) {
		add(&findings, .Error, "Ident", "Ident \"%s\" is not %d to %d lower case letters, numbers, dashes and underscores", s, IDENT_MIN, IDENT_MAX)
	}

	schema, has_schema := jsondoc.get(config, "Schema")
	number, _ := schema.(jsondoc.Number)
	switch {
	case !has_schema:
		add(&findings, .Warning, "Schema", "Schema is missing; the engine upgrades the project on load and makes it a game")
	case !is_integer(string(number)) || number == "1":
	// A value that is not a whole number is reported with the other kinds above.
	case number == "0" || strings.has_prefix(string(number), "-"):
		add(&findings, .Warning, "Schema", "Schema is %s; the engine upgrades the project on load and makes it a game", number)
	case:
		add(&findings, .Warning, "Schema", "Schema %s is newer than the 1 toolgun knows", number)
	}

	for list in ([]string{"PackageReferences", "EditorReferences"}) {
		check_references(&findings, config, list)
	}

	parent := string_member(metadata, "ParentPackage")
	if parent != "" {
		if _, ok := parse_package_ident(parent); !ok {
			add(&findings, .Error, "Metadata.ParentPackage", "ParentPackage \"%s\" is not a package ident such as facepunch.sandbox, so the addon is not compiled against its parent", parent)
		}
	}

	return findings[:]
}

@(private = "file")
check_references :: proc(findings: ^[dynamic]Finding, config: jsondoc.Object, list: string) {
	value, _ := jsondoc.get(config, list)
	references, _ := value.(jsondoc.Array)
	for reference, i in references {
		s, is_string := reference.(string)
		if !is_string {
			continue
		}
		if _, ok := parse_package_ident(s); !ok {
			append(findings, Finding{.Error, list, fmt.aprintf("\"%s\" is not a package ident such as facepunch.libsdf", s)})
			continue
		}
		for earlier in references[:i] {
			if e, ok := earlier.(string); ok && strings.equal_fold(e, s) {
				append(findings, Finding{.Warning, list, fmt.aprintf("\"%s\" is listed more than once", s)})
				break
			}
		}
	}
}

@(private = "file")
kind_problem :: proc(kind: Field_Kind, value: jsondoc.Value) -> string {
	switch kind {
	case .String:
		if _, ok := value.(string); !ok && value != nil {
			return "is not a string"
		}
	case .Bool:
		if _, ok := value.(bool); !ok {
			return "is not true or false"
		}
	case .Integer:
		number, ok := value.(jsondoc.Number)
		if !ok || !is_integer(string(number)) {
			return "is not a whole number"
		}
	case .String_List:
		if value == nil {
			return ""
		}
		array, ok := value.(jsondoc.Array)
		if !ok {
			return "is not a list of strings"
		}
		for item in array {
			if _, is_string := item.(string); !is_string {
				return "is not a list of strings"
			}
		}
	case .Object:
		if _, ok := value.(jsondoc.Object); !ok && value != nil {
			return "is not an object"
		}
	}
	return ""
}

@(private = "file")
is_integer :: proc(text: string) -> bool {
	s := strings.trim_prefix(text, "-")
	if s == "" {
		return false
	}
	for c in transmute([]byte)s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

@(private = "file")
type_list :: proc() -> string {
	types := PROJECT_TYPES
	return strings.join(types[:], ", ", context.temp_allocator)
}

// Why a title cannot be a project's, or "": the engine's ProjectConfig.Title takes
// 3 to 64 characters.
title_problem :: proc(title: string, allocator := context.allocator) -> string {
	// ProjectConfig validates .NET String.Length, measured in UTF-16 units.
	length := 0
	for r in strings.trim_space(title) {
		length += r > 0xFFFF ? 2 : 1
	}
	if length < TITLE_MIN || length > TITLE_MAX {
		return fmt.aprintf("Title \"%s\" is not %d to %d characters long", title, TITLE_MIN, TITLE_MAX, allocator = allocator)
	}
	return ""
}
