package main

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// toolgun retarget stock [--search TEXT] [--graph TEXT] [--folder TEXT]
// [--loop on|off] [--additive on|off] [--only LIST] [--exclude LIST]
// [--duplicates] [--dedupe] [--root DIR,...] [--engine DIR]: lists the stock
// AnimGraph2 animations the install's .ag graphs play, as the Retargeter's
// picker does, with what each duplicates.
retarget_stock_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"search", "graph", "folder", "loop", "additive", "only", "exclude", "root", "engine"}, 0, {"duplicates", "dedupe"})
	if !ok {
		return usage_error(error)
	}
	only, exclude, choice_error := choice_flags(s, parsed)
	if choice_error != "" {
		return usage_error(choice_error)
	}
	filter := usecases.Stock_Filter {
		search = parsed.flags["search"] or_else "",
		graph  = parsed.flags["graph"] or_else "",
		folder = parsed.flags["folder"] or_else "",
		choice = {only, exclude},
	}
	for key in ([?]string{"loop", "additive"}) {
		value, has := parsed.flags[key]
		if !has {
			continue
		}
		on: bool
		switch value {
		case "on":
			on = true
		case "off":
			on = false
		case:
			return usage_error(fmt.tprintf("--%s is on or off, not %s", key, value))
		}
		if key == "loop" {
			filter.looping = on
		} else {
			filter.additive = on
		}
	}
	_, filter.dedupe = parsed.flags["dedupe"]
	_, duplicates := parsed.flags["duplicates"]
	options := usecases.Stock_Options {
		engine     = engine_for(s, parsed),
		duplicates = duplicates || filter.dedupe,
	}
	if roots, has := parsed.flags["root"]; has {
		options.roots = strings.split(roots, ",")
	}
	catalog, stock_error := usecases.stock_animations(s, options)
	if stock_error != "" {
		return failure(stock_error)
	}
	shown := usecases.stock_filter(catalog, filter)
	fmt.printfln("%d stock animations in %d graphs, %d shown", len(catalog.animations), len(catalog.graphs), len(shown))
	for i in shown {
		a := catalog.animations[i]
		kind := a.additive ? (a.looping ? "loop, additive" : "additive") : (a.looping ? "loop" : "")
		length := a.error != "" ? "?" : fmt.tprintf("%.2f s", a.seconds)
		fmt.printfln("  %-44s %8s  %-15s %s", a.name, length, kind, a.path)
		fmt.printfln("  %-44s graph %s%s", "", a.graphs[0], len(a.graphs) > 1 ? fmt.tprintf(" (+%d more)", len(a.graphs) - 1) : "")
		if a.source != "" {
			fmt.printfln("  %-44s take %s", "", a.source)
		}
	}
	if options.duplicates {
		counts: [domain.Dup_Kind]int
		for d in catalog.duplicates {
			counts[d.kind] += 1
		}
		fmt.printfln("duplicates: %d exact, %d near, %d mirrored", counts[.Exact], counts[.Near], counts[.Mirrored])
		for d in catalog.duplicates {
			a, b := catalog.animations[d.a], catalog.animations[d.b]
			extra := d.kind == .Exact ? "" : fmt.tprintf(" (within %.1f degrees, %.2f units)", d.degrees, d.units)
			fmt.printfln("warning: %s is a %s of %s%s", b.path, domain.DUP_KIND_TEXT[d.kind], a.path, extra)
		}
	}
	for n in catalog.notes {
		fmt.printfln("note: %s", n)
	}
	return EXIT_OK
}

// --only and --exclude: comma lists, or @FILE with one name or pattern a line.
choice_flags :: proc(s: usecases.Services, parsed: Arguments) -> (only, exclude: []string, error: string) {
	read :: proc(s: usecases.Services, value: string) -> (list: []string, error: string) {
		if strings.has_prefix(value, "@") {
			data, ok := s.files.read_file(value[1:], context.temp_allocator)
			if !ok {
				return nil, fmt.tprintf("cannot read %s", value[1:])
			}
			return domain.choice_list(string(data)), ""
		}
		return domain.choice_list(value), ""
	}
	if value, has := parsed.flags["only"]; has {
		if only, error = read(s, value); error != "" {
			return
		}
	}
	if value, has := parsed.flags["exclude"]; has {
		exclude, error = read(s, value)
	}
	return
}
