package main

import "core:fmt"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun doctor [--engine DIR] [--offline] [--json]: the machine, the s&box
// install, how it compares to upstream, and what needs attention.
doctor_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 0, {"offline", "json"})
	if !ok {
		return usage_error(error)
	}
	_, offline := parsed.flags["offline"]
	_, as_json := parsed.flags["json"]
	engine, lookup, found := resolve_engine(s, parsed.flags["engine"], interactive = !as_json, report_missing = false)
	report := usecases.doctor(s, found ? engine : nil, lookup.looked, offline, context.temp_allocator)
	problems := domain.report_problems(report, context.temp_allocator)

	if as_json {
		fmt.println(jsondoc.to_string(presenters.report_json(report, problems), context.temp_allocator))
	} else {
		fmt.print(presenters.report_text(report, problems))
	}
	return EXIT_OK
}
