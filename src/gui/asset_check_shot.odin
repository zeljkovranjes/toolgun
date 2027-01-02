package main

import "core:strconv"
import "core:strings"

import ac "../domain/assetcheck"

// The Asset check window in shot mode (toolgun-gui --screenshot … --window
// check): a project checked, the list filtered, a fix asked for and applied,
// and the last fix undone, so each state is shot without anyone at the window.
//
//   --check-project PATH    the project checked
//   --check-hide LIST       severities hidden: error, warning, info (',' between)
//   --check-fix all|N       Fix all, or the Fix of finding N (from 0): the confirmation
//   --check-apply on        Apply the changes asked
//   --check-undo on         Undo last fix, after everything above
@(private = "file")
check_shot: struct {
	project, model, contract, hide, fix, apply, undo: string,
	// 0 waiting for the check; 1 the fix asked; 2 waiting for the fix and
	// the check after it; 3 waiting for the undo and its check; 4 waiting
	// for thumbnails; 5 done.
	phase: int,
	quiet: int,
}

asset_check_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--check-project":
		check_shot.project = value
	case "--check-model":
		check_shot.model = value
	case "--check-contract":
		check_shot.contract = value
	case "--check-hide":
		check_shot.hide = value
	case "--check-fix":
		check_shot.fix = value
	case "--check-apply":
		check_shot.apply = value
	case "--check-undo":
		check_shot.undo = value
	}
}

asset_check_shot_start :: proc() {
	if shot.window != .Asset_Check {
		return
	}
	asset_check_open_window()
	s := &app.asset_check
	for word in strings.split(check_shot.hide, ",", context.temp_allocator) {
		for name, severity in ac.SEVERITY_NAMES {
			if name != "" && name == strings.trim_space(word) {
				s.hidden += {severity}
			}
		}
	}
	if check_shot.model != "" && check_shot.contract != "" {
		asset_check_mode(true)
		field_set(&s.model, check_shot.model)
		field_set(&s.contract, check_shot.contract)
		asset_check_scan()
	} else if check_shot.project != "" {
		field_set(&s.project, check_shot.project)
		asset_check_scan()
	} else if shot.project != "" {
		field_set(&s.project, shot.project)
		asset_check_scan()
	} else {
		check_shot.phase = 5
	}
}

asset_check_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.asked == .Asset_Check && check_shot.phase < 5
}

asset_check_shot_drive :: proc() {
	if !asset_check_shot_pending() {
		return
	}
	s := &app.asset_check
	windows[.Asset_Check].again = true
	if s.scanning != nil || s.fixing != nil || s.undoing != nil || (app.install.lookup != nil && !job_done(app.install.lookup)) {
		check_shot.quiet = 0
		return
	}
	switch check_shot.phase {
	case 0:
		if s.scanned != nil && s.ordered != s.scanned.serial {
			// Its list is made in this frame.
			ui.again = true
			return
		}
		check_shot.phase = 1
		if report := asset_check_report(); report != nil && check_shot.fix != "" {
			if check_shot.fix == "all" {
				fixable, _ := asset_check_fixable()
				asset_check_ask(fixable)
			} else if n, ok := strconv.parse_int(check_shot.fix); ok && n >= 0 && n < len(report.findings) {
				asset_check_ask({n})
			}
		}
	case 1:
		check_shot.phase = 2
		if check_shot.apply == "on" {
			asset_check_fix_start()
		}
	case 2:
		check_shot.phase = 3
		if check_shot.undo == "on" {
			asset_check_undo_start()
		}
	case 3:
		check_shot.phase = 4
	case 4:
		if s.thumbing != nil || len(s.wanted) > 0 {
			check_shot.quiet = 0
		} else {
			check_shot.quiet += 1
		}
		if check_shot.quiet >= 3 {
			check_shot.phase = 5
		}
	}
}
