package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// A step's state in a word: ok, todo (toolgun does it), you (the user does
// it), no (nobody can yet), warn (cannot tell) or note.
setup_step_word :: proc(step: domain.Setup_Step) -> string {
	switch step.check {
	case .Pass:
		return "ok"
	case .Info:
		return "note"
	case .Unknown:
		return "warn"
	case .Fail:
		switch step.actor {
		case .Toolgun:
			return "todo"
		case .User:
			return "you"
		case .Nobody:
			return "no"
		}
	}
	return ""
}

// What toolgun setup --dry-run prints: the plan, step by step, with what each
// check found, what is done about it and the command run.
setup_plan_text :: proc(plan: domain.Setup_Plan) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "%s (%v)", plan.title, plan.host)
	if plan.note != "" {
		fmt.sbprintfln(&b, "%s", plan.note)
	}
	strings.write_byte(&b, '\n')
	for step, i in plan.steps {
		fmt.sbprintfln(&b, "%2d. [%s] %s", i + 1, setup_step_word(step), step.title)
		if step.check == .Info {
			fmt.sbprintfln(&b, "      %s", step.detail)
			continue
		}
		if step.finding != "" {
			fmt.sbprintfln(&b, "      found:  %s", step.finding)
		}
		if step.check == .Fail || step.check == .Unknown {
			if step.action != "" && step.actor != .Nobody {
				fmt.sbprintfln(&b, "      %s %s", step.actor == .User ? "you:   " : "does:  ", step.action)
			}
			if len(step.command) > 0 {
				fmt.sbprintfln(&b, "      %s %s", step.actor == .User ? "run:   " : "runs:  ", command_line(step.command))
			}
		}
		fmt.sbprintfln(&b, "      checks: %s", step.checks)
	}
	strings.write_byte(&b, '\n')
	switch {
	case !domain.setup_needed(plan):
		strings.write_string(&b, "Nothing to do: every check passes.\n")
	case:
		for step in plan.steps {
			if step.check == .Fail && step.actor != .Toolgun {
				fmt.sbprintfln(&b, "The setup stops at \"%s\" until you do it.", step.title)
				break
			}
		}
	}
	return strings.to_string(b)
}

// What a route is called on the button that picks it.
setup_route_text :: proc(route: domain.Setup_Route) -> string {
	switch route {
	case .Steam:
		return "Install through Steam"
	case .Source:
		return "Build from source"
	case .Fix:
		return "Fix my setup"
	}
	return ""
}

// How a setup step went, in a few words, with the state of the one running.
setup_outcome_text :: proc(outcome: usecases.Setup_Outcome, state: usecases.Update_State, permille: int) -> string {
	switch outcome {
	case .Pending:
		return "Waiting"
	case .Running:
		#partial switch state {
		case .Starting:
			return "Checking"
		case .Done:
			return "Checking again"
		}
		return update_state_text(state, permille)
	case .Done:
		return "Done"
	case .Warning:
		return "Not checked"
	case .Failed:
		return "Stopped"
	}
	return ""
}
