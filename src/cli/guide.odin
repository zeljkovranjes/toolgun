package main

import "core:fmt"

import "../usecases"

// toolgun guide [creature|person]: prints a guide, or which there are.
guide_command :: proc(args: []string) -> int {
	if len(args) == 0 {
		for g in usecases.GUIDES {
			fmt.printfln("toolgun guide %-9s %s", g.name, g.about)
		}
		return EXIT_OK
	}
	guide, ok := usecases.guide_find(args[0])
	if !ok || len(args) > 1 {
		return usage_error(fmt.tprintf("no guide named '%s': choose creature or person", args[len(args) - 1]))
	}
	fmt.println(guide.text)
	return EXIT_OK
}
