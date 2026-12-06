package main

// Smart Port in shot mode (toolgun-gui --screenshot … --window retarget):
// its window open over the retargeter with the models, graph, mode and output
// filled in, and the port run, so each state is shot without anyone at the
// window.
//
//   --smartport-source PATH   the model with the animations
//   --smartport-graph PATH    its graph (an AnimGraph2 .ag or a .vanmgrph)
//   --smartport-target PATH   the character
//   --smartport-mode M        setup or add
//   --smartport-folder DIR    the output folder in Assets
//   --smartport-name NAME     the new model's name
//   --smartport-go on         Smart Port pressed
@(private = "file")
smartport_shot: struct {
	source, graph, target, mode, folder, name, go: string,
	// Smart Port is pressed once the install lookup is done.
	pending:                                       bool,
}

smartport_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--smartport-source":
		smartport_shot.source = value
	case "--smartport-graph":
		smartport_shot.graph = value
	case "--smartport-target":
		smartport_shot.target = value
	case "--smartport-mode":
		smartport_shot.mode = value
	case "--smartport-folder":
		smartport_shot.folder = value
	case "--smartport-name":
		smartport_shot.name = value
	case "--smartport-go":
		smartport_shot.go = value
	}
}

smartport_shot_start :: proc() {
	s := smartport_shot
	if shot.window != .Retarget || s.source == "" && s.target == "" && s.graph == "" {
		return
	}
	p := &smart_port
	if s.source != "" {
		field_set(&p.fields[.Source], s.source)
	}
	if s.graph != "" {
		field_set(&p.fields[.Graph], s.graph)
	}
	if s.target != "" {
		field_set(&p.fields[.Target], s.target)
	}
	if s.folder != "" {
		field_set(&p.fields[.Folder], s.folder)
	}
	if s.name != "" {
		field_set(&p.fields[.Name], s.name)
	}
	p.mode = s.mode == "add" ? 1 : 0
	smartport_start()
	smartport_shot.pending = s.go == "on"
}

// Presses Smart Port for the shot once the install is known (the port reads
// assets through it); true while the press or the port is still to come.
smartport_shot_busy :: proc() -> bool {
	if smartport_shot.pending && (app.install.lookup == nil || job_done(app.install.lookup)) {
		smartport_shot.pending = false
		smartport_go()
	}
	return smartport_shot.pending || smart_port.job != nil && !job_done(smart_port.job)
}
