package assetcheck

import "core:fmt"
import "core:strings"

import "../../jsondoc"

// A contract describes the public surface the consumer uses. Extra entries
// in a model are fine. Optional entries, when present, obey the same rules.
Contract_Rule :: struct {
	name:     string,
	required: bool,
	// Parameters only: any one of these transports is accepted.
	types:    []string,
}

Model_Contract :: struct {
	parameters, attachments, attributes: [dynamic]Contract_Rule,
	bounds, collision, materials, obsolete_nodes: bool,
}

// Keep file order for reproducible diagnostics. Reject misspelled or repeated
// checks rather than silently passing a contract we did not apply.
parse_contract :: proc(text: string) -> (rules: Model_Contract, error: string) {
	value, why, parsed := jsondoc.parse(text)
	if !parsed {
		return {}, why
	}
	root, ok := value.(jsondoc.Object)
	if !ok {
		return {}, "expected a model contract object"
	}
	for m, i in root {
		for previous in root[:i] {
			if previous.key == m.key {
				return {}, fmt.aprintf("duplicate contract key '%s'", m.key)
			}
		}
		switch m.key {
		case "parameters", "attachments", "attributes":
			target := m.key == "parameters" ? &rules.parameters : m.key == "attachments" ? &rules.attachments : &rules.attributes
			if problem := parse_contract_section(m, target); problem != "" {
				return {}, problem
			}
		case "bounds", "collision", "materials", "obsolete_nodes":
			on, valid := m.value.(bool)
			if !valid {
				return {}, fmt.aprintf("%s must be true or false", m.key)
			}
			switch m.key {
			case "bounds": rules.bounds = on
			case "collision": rules.collision = on
			case "materials": rules.materials = on
			case "obsolete_nodes": rules.obsolete_nodes = on
			}
		case:
			return {}, fmt.aprintf("unknown contract key '%s'", m.key)
		}
	}
	if len(rules.parameters) + len(rules.attachments) + len(rules.attributes) == 0 && !rules.bounds && !rules.collision && !rules.materials && !rules.obsolete_nodes {
		return {}, "the model contract enables no checks"
	}
	return
}

@(private = "file")
parse_contract_section :: proc(section: jsondoc.Member, rules: ^[dynamic]Contract_Rule) -> string {
	groups, ok := section.value.(jsondoc.Object)
	if !ok {
		return fmt.aprintf("%s must be an object with required or optional entries", section.key)
	}
	seen := make(map[string]bool, context.temp_allocator)
	for group, i in groups {
		if group.key != "required" && group.key != "optional" {
			return fmt.aprintf("unknown contract key '%s.%s'", section.key, group.key)
		}
		for prev in groups[:i] {
			if prev.key == group.key {
				return fmt.aprintf("duplicate contract key '%s.%s'", section.key, group.key)
			}
		}
		required := group.key == "required"
		if section.key == "parameters" {
			entries, valid := group.value.(jsondoc.Object)
			if !valid {
				return fmt.aprintf("parameters.%s must map parameter names to types", group.key)
			}
			for entry in entries {
				types := make([dynamic]string)
				if list, many := entry.value.(jsondoc.Array); many {
					for v in list {
						name, _ := v.(string)
						append(&types, strings.to_lower(name))
					}
				} else {
					name, _ := entry.value.(string)
					append(&types, strings.to_lower(name))
				}
				if len(types) == 0 {
					return fmt.aprintf("parameter '%s' needs at least one type", entry.key)
				}
				for name in types {
					switch name {
					case "float", "bool", "id", "int", "vector", "target", "bonemask":
					case:
						return fmt.aprintf("parameter '%s' has an invalid type '%s'", entry.key, name)
					}
				}
				append(rules, Contract_Rule{entry.key, required, types[:]})
			}
		} else {
			entries, valid := group.value.(jsondoc.Array)
			if !valid {
				return fmt.aprintf("%s.%s must be an array of names", section.key, group.key)
			}
			for entry in entries {
				name, _ := entry.(string)
				append(rules, Contract_Rule{name, required, nil})
			}
		}
	}
	for r in rules^ {
		if r.name == "" || strings.trim_space(r.name) != r.name {
			return fmt.aprintf("%s: expected non-empty names without leading or trailing spaces", section.key)
		}
		if seen[r.name] {
			return fmt.aprintf("%s: duplicate name '%s'", section.key, r.name)
		}
		seen[r.name] = true
	}
	return ""
}

Contract_Review :: struct {
	rules:       Model_Contract,
	model:       string,
	findings:    [dynamic]Finding,
	notes:       [dynamic]string,
	bones:       map[string]bool,
	attributes:  map[string]bool,
	attachments: [dynamic]Contract_Attachment,
	render, collision, from_render: bool,
}

contract_issue :: proc(c: ^Contract_Review, kind: Kind, file, ref, format: string, args: ..any) {
	append(&c.findings, Finding{kind = kind, severity = KINDS[kind].severity, file = file, absolute = file, ref = ref, reason = fmt.aprintf(format, ..args)})
}

// Only root parameters are writable. A ParameterNode, a virtual parameter,
// a graph variation or a matching string in a comment is not an exposed input.
contract_graph :: proc(c: ^Contract_Review, file, text: string) {
	parameters: jsondoc.Array
	if file != "" {
		value, why, parsed := jsondoc.parse(text)
		root, object := value.(jsondoc.Object)
		if !parsed || !object {
			contract_issue(c, .Parse_Error, file, "", "Invalid .ag graph: %s", parsed ? "expected an object" : why)
			return
		}
		if v, found := jsondoc.get(root, "parameters"); found {
			list, ok := v.(jsondoc.Array)
			if !ok {
				contract_issue(c, .Parse_Error, file, "parameters", "Expected a parameters array in the .ag graph")
				return
			}
			parameters = list
		}
	}
	for rule in c.rules.parameters {
		count := 0
		actual := ""
		for p in parameters {
			obj, _ := p.(jsondoc.Object)
			n, _ := jsondoc.get(obj, "Name")
			name, _ := n.(string)
			if name == rule.name {
				count += 1
				t, _ := jsondoc.get(obj, "Type")
				actual, _ = t.(string)
			}
		}
		if count == 0 {
			if rule.required {
				contract_issue(c, .Contract_Parameter, file != "" ? file : c.model, rule.name, "Missing exposed .ag parameter '%s' (%s)%s", rule.name, strings.join(rule.types, " or ", context.temp_allocator), file == "" ? ": no animation_graph_name" : "")
			}
			continue
		}
		if count > 1 {
			contract_issue(c, .Contract_Parameter, file, rule.name, "Duplicate exposed parameter '%s'", rule.name)
			continue
		}
		matched := false
		for expected in rule.types {
			matched ||= strings.equal_fold(expected, actual)
		}
		if !matched {
			contract_issue(c, .Contract_Parameter, file, rule.name, "Parameter '%s' is %s; expected %s", rule.name, actual != "" ? actual : "untyped", strings.join(rule.types, " or ", context.temp_allocator))
		}
	}
}
