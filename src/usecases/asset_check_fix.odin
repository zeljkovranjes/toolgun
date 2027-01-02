package usecases

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../domain"
import ac "../domain/assetcheck"
import mat "../domain/material"
import "../formats/model"
import "../formats/texture"

// Asset check's fixes, the engine's compiler, and undoing a fix run. Every
// change goes into a journal under <project>/.toolgun/asset-check/<time>:
// a copy of each file before it was changed, each file moved to the
// quarantine, each file made. Undo plays it backwards.

// ---- the compiler -------------------------------------------------------------------------

Compile_Outcome :: struct {
	file:   string,
	result: ac.Compile_Result,
}

// One of an install's own programs (sbox-cli, contentworker ...): the native
// build's, else the Windows build's through a Wine.
@(private)
engine_program :: proc(s: Services, engine, name: string) -> (command: []string, wine: bool, problem: string) {
	managed := join({engine, "bin", "managed"}, context.temp_allocator)
	if ODIN_OS != .Windows && s.files.kind(join({engine, "sbox"}, context.temp_allocator)) == .File {
		if native := join({managed, name}, context.temp_allocator); s.files.kind(native) == .File {
			return slice.clone([]string{native}, context.temp_allocator), false, ""
		}
		assembly := join({managed, strings.concatenate({name, ".dll"}, context.temp_allocator)}, context.temp_allocator)
		if s.files.kind(assembly) != .File {
			return nil, false, fmt.tprintf("%s has no %s", engine, name)
		}
		dotnet := dotnet_muxer(s, engine)
		if dotnet == "" {
			return nil, false, fmt.tprintf("%s.dll of %s runs with a dotnet, and there is none: install the .NET runtime or SDK", name, engine)
		}
		return slice.clone([]string{dotnet, assembly}, context.temp_allocator), false, ""
	}
	exe := join({managed, strings.concatenate({name, ".exe"}, context.temp_allocator)}, context.temp_allocator)
	if s.files.kind(exe) != .File {
		return nil, false, fmt.tprintf("%s has no %s", engine, name)
	}
	if ODIN_OS == .Windows {
		return slice.clone([]string{exe}, context.temp_allocator), false, ""
	}
	w, found, why := install_wine(s, engine)
	if !found {
		return nil, false, why
	}
	return domain.wine_program_command(w, exe, context.temp_allocator), true, ""
}

// Compiles assets (absolute files) with the engine: through the editor
// when it has the project open (its MCP, through sbox-cli), else with the
// install's content worker, several at once. Steam's native build ships them
// as .NET assemblies, run with a dotnet. The Windows build's programs run in
// toolgun's Wine on a Mac and in the editor's Proton prefix on Linux, with
// paths in Windows form. compiler names the one used; error says why none
// could run.
asset_compile :: proc(s: Services, engine, project_dir: string, settings: domain.Project_Settings, roots: []ac.Root, files: []string, threads: int, progress: ^Progress) -> (compiler: string, results: []Compile_Outcome, error: string) {
	if engine == "" {
		return "", nil, "no s&box install: nothing to compile with"
	}
	if pid := editor_with_project(s, project_dir); pid > 0 {
		if cli, wine, problem := engine_program(s, engine, "sbox-cli"); problem == "" {
			if out, ok := compile_in_editor(s, cli, wine, pid, project_dir, files, progress); ok {
				return "editor", out, ""
			}
		}
	}
	// A project shader is a Slang module, not a Source 2 asset. The
	// offline compiler discovers its imports and builds a folder at a time.
	regular := files
	shaders: []Compile_Outcome
	if s.files.kind(join({engine, "core", "shaders", "sbox", "surface.slang"}, context.temp_allocator)) == .File {
		for file in files {
			if !strings.equal_fold(filepath.ext(file), ".shader") {
				continue
			}
			cmd, wine, problem := engine_program(s, engine, "ShaderCompiler")
			if problem != "" {
				return "", nil, strings.clone(problem)
			}
			regular, shaders = compile_slang(s, cmd, wine, engine, files, progress)
			if len(regular) == 0 {
				return "ShaderCompiler", shaders, ""
			}
			break
		}
	}
	worker, wine, problem := engine_program(s, engine, "contentworker")
	if problem != "" {
		return "", nil, strings.clone(problem)
	}
	// AnimGraph2's .ag compiler is an editor assembly, not one of the
	// worker's native compilers. Build the install's tools, never project
	// code, and load them in this batch only.
	compilers := ""
	defer if compilers != "" {
		s.files.remove_tree(compilers)
	}
	for path in files {
		if !strings.equal_fold(filepath.ext(path), ".ag") {
			continue
		}
		id: [8]byte
		crypto.rand_bytes(id[:])
		folder := join({project_dir, ".toolgun", fmt.tprintf("compilers-%x", transmute(u64)id)}, context.temp_allocator)
		if s.files.kind(folder) != .Missing || !s.files.make_directory(folder) {
			return "", nil, fmt.aprintf("cannot create %s for the engine's graph compiler", folder)
		}
		compilers = folder
		target := wine ? domain.wine_path(folder, context.temp_allocator) : folder
		cmd := make([dynamic]string, 0, len(worker) + 2, context.temp_allocator)
		append(&cmd, ..worker)
		append(&cmd, "-compileprojects", target)
		line: string
		on_line :: proc(data: rawptr, line: string) {
			reason := (^string)(data)
			if !strings.contains(reason^, "Error |") && strings.trim_space(line) != "" && !strings.contains(line, "Shutdown") {
				reason^ = strings.clone(strip_log_prefix(line), context.temp_allocator)
			}
		}
		code, run_error := s.processes.run(cmd[:], engine, {on_line, &line}, progress)
		if code != 0 || run_error != "" {
			return "", nil, fmt.aprintf("could not prepare the s&box graph compiler (exit %d): %s", code, run_error != "" ? run_error : line)
		}
		cmd[len(worker)] = "-compilers"
		worker = cmd[:]
		break
	}
	// The textures a scene's own resources generate go to the project's
	// transient folder, which the editor makes when it first opens it.
	roots := roots
	transient := forward(join({project_dir, ".sbox", "transient"}, context.temp_allocator))
	mounted := false
	for r in roots {
		mounted ||= r.folder == transient
	}
	if !mounted && s.files.make_directory(transient) {
		all := make([]ac.Root, len(roots) + 1, context.temp_allocator)
		copy(all, roots)
		all[len(roots)] = {.Cloud, "transient", transient}
		roots = all
	}
	pending, materials, issue := compile_library_materials(s, worker, wine, engine, project_dir, settings, roots, regular, progress)
	if issue != "" {
		return "", nil, issue
	}
	assets: []Compile_Outcome
	if len(pending) > 0 {
		assets = compile_with_worker(s, worker, wine, engine, settings, roots, pending, threads, progress)
	}
	if len(shaders) + len(materials) == 0 {
		return "contentworker", assets, ""
	}
	results = make([]Compile_Outcome, len(files))
	at := copy(results, shaders)
	at += copy(results[at:], materials)
	copy(results[at:], assets)
	return len(shaders) > 0 ? "ShaderCompiler + contentworker" : "contentworker", results, ""
}

@(private = "file")
compile_slang :: proc(s: Services, base: []string, wine: bool, engine: string, files: []string, progress: ^Progress) -> ([]string, []Compile_Outcome) {
	regular := make([dynamic]string, context.temp_allocator)
	shaders := make([dynamic]Compile_Outcome)
	folders := make(map[string]ac.Compile_Result, context.temp_allocator)
	cmd := make([]string, len(base) + 3, context.temp_allocator)
	copy(cmd, base)
	cmd[len(base)], cmd[len(base)+1] = "-slang", "-assets"
	for file in files {
		if !strings.equal_fold(filepath.ext(file), ".shader") {
			append(&regular, file)
			continue
		}
		folder := filepath.dir(file)
		result, known := folders[folder]
		if !known {
			cmd[len(cmd)-1] = wine ? domain.wine_path(folder, context.temp_allocator) : folder
			on_line :: proc(data: rawptr, line: string) {
				message := (^string)(data)
				if !strings.contains(message^, "error:") && strings.trim_space(line) != "" {
					message^ = strings.clone(line, context.temp_allocator)
				}
			}
			message: string
			exit, error := s.processes.run(cmd, engine, {on_line, &message}, progress)
			result = {compiler = "ShaderCompiler", ok = exit == 0 && error == ""}
			if !result.ok {
				result.message = fmt.aprintf("ShaderCompiler exited %d: %s", exit, error != "" ? error : message)
			}
			folders[folder] = result
		}
		if result.ok && s.files.kind(strings.concatenate({file, "_c"}, context.temp_allocator)) != .File {
			result.ok, result.message = false, "ShaderCompiler produced no compiled shader"
		}
		append(&shaders, Compile_Outcome{file = file, result = result})
		progress_step(progress)
	}
	return regular[:], shaders[:]
}

// The Wine the install's Windows build runs in: toolgun's on a Mac (the
// install in its prefix), the editor's Proton prefix elsewhere (Steam's
// install, once the editor has run there).
@(private = "file")
install_wine :: proc(s: Services, engine: string) -> (wine: domain.Wine, found: bool, problem: string) {
	if ODIN_OS == .Darwin {
		wine = toolgun_wine(s, context.temp_allocator)
		if !domain.in_wine_prefix(wine, forward(engine)) {
			return {}, false, fmt.tprintf("s&box's Windows build compiles on a Mac only in toolgun's Wine, from its Steam in %s", wine.steam)
		}
		return wine, true, ""
	}
	at := strings.index(forward(engine), "/steamapps/common/")
	if at < 0 {
		return {}, false, "the install is s&box's Windows build outside Steam: there is no Proton prefix to compile in; open the project in the editor, or check with a native install"
	}
	compatdata := strings.concatenate({forward(engine)[:at], "/steamapps/compatdata/", domain.STEAM_EDITOR_APP_ID}, context.temp_allocator)
	info, ok := s.files.read_file(join({compatdata, "config_info"}, context.temp_allocator), context.temp_allocator)
	if !ok {
		return {}, false, "the s&box editor has not run under Proton yet (no compatdata/2129370): start it once through Steam"
	}
	if wine, found = domain.proton_wine(compatdata, string(info), context.temp_allocator); !found || s.files.kind(wine.wine) != .File {
		return {}, false, fmt.tprintf("the Proton in %s/config_info is gone: start the editor once through Steam", compatdata)
	}
	return wine, true, ""
}

// A dotnet to run an install's .NET assemblies with: the one it carries, which
// is of the version they need, else on the PATH, in DOTNET_ROOT or ~/.dotnet.
@(private = "file")
dotnet_muxer :: proc(s: Services, engine: string) -> string {
	if own := join({engine, "bin", "dotnet", "dotnet"}, context.temp_allocator); s.files.kind(own) == .File {
		return own
	}
	if found := find_program(s, "dotnet", context.temp_allocator); found != "" {
		return found
	}
	for name in ([]string{"DOTNET_ROOT", "HOME"}) {
		folder, _ := s.env.get(name, context.temp_allocator)
		if folder == "" {
			continue
		}
		candidate := name == "HOME" ? join({folder, ".dotnet", "dotnet"}, context.temp_allocator) : join({folder, "dotnet"}, context.temp_allocator)
		if s.files.kind(candidate) == .File {
			return candidate
		}
	}
	return ""
}

// The editor (sbox-dev) that has this project open, by its command line
// (under Wine or Proton, with the project's path in Windows form).
@(private)
editor_with_project :: proc(s: Services, project_dir: string) -> int {
	pids := editors_with_project(s, project_dir)
	return len(pids) > 0 ? pids[0] : 0
}

// The same with everything that started it (Proton names the editor in its own
// command lines).
@(private)
editors_with_project :: proc(s: Services, project_dir: string) -> []int {
	if s.processes.list == nil {
		return nil
	}
	context.allocator = context.temp_allocator
	folder := strings.trim_right(forward(project_dir), "/")
	windows := strings.to_lower(forward(domain.wine_path(folder, context.temp_allocator)), context.temp_allocator)
	pids := make([dynamic]int, context.temp_allocator)
	for p in s.processes.list(context.temp_allocator) {
		if !is_editor(p) {
			continue
		}
		line := forward(p.command_line)
		lower := strings.to_lower(line, context.temp_allocator)
		ours := false
		if named, wine := project_named(line); named != "" {
			// Not one in a folder inside.
			ours = named == folder || (wine || ODIN_OS == .Windows) && strings.equal_fold(named, folder) || s.files.same != nil && s.files.same(named, folder)
		} else {
			ours = names_folder(line, folder) || names_folder(lower, windows) || ODIN_OS == .Windows && names_folder(lower, strings.to_lower(folder, context.temp_allocator))
		}
		if ours {
			append(&pids, p.pid)
		}
	}
	return pids[:]
}

// The folder of the .sbproj a command line names, which may be written through a
// link, and whether that is Wine's path to it; "" without one.
@(private = "file")
project_named :: proc(line: string) -> (folder: string, wine: bool) {
	FLAG :: " -project"
	at := strings.index(line, FLAG)
	if at < 0 {
		return
	}
	path := strings.trim_left(line[at + len(FLAG):], " =\"")
	if ODIN_OS != .Windows {
		// Wine's name for the whole disk.
		whole := len(path)
		path = strings.trim_prefix(strings.trim_prefix(path, "Z:"), "z:")
		wine = len(path) < whole
	}
	end := strings.index(path, domain.PROJECT_EXTENSION)
	return end < 0 ? "" : forward(filepath.dir(path[:end])), wine
}

// Whether a command line has a path to folder or into it: my_game is not in
// my_game2, "my game 2" or backup/my_game.
@(private = "file")
names_folder :: proc(line, folder: string) -> bool {
	for from := 0; folder != ""; {
		at := strings.index(line[from:], folder)
		if at < 0 {
			return false
		}
		at += from
		from = at + len(folder)
		if at > 0 && !strings.contains_rune(" \"'=", rune(line[at - 1])) {
			continue
		}
		rest := line[from:]
		if rest == "" || rest[0] == '/' || rest[0] == '"' {
			return true
		}
		// A space ends it only before the next option.
		next := strings.trim_left(rest, " ")
		option := len(next) > 1 && (next[0] == '-' || next[0] == '+') && next[1] != ' '
		if len(next) < len(rest) && (next == "" || option) {
			return true
		}
	}
	return false
}

// Whether any s&box editor runs.
editor_running :: proc(s: Services) -> bool {
	if s.processes.list == nil {
		return false
	}
	for p in s.processes.list(context.temp_allocator) {
		if is_editor(p) {
			return true
		}
	}
	return false
}

// Under Wine the program is wine's preloader; its command line names sbox-dev.exe.
@(private = "file")
is_editor :: proc(p: Running_Program) -> bool {
	base := strings.to_lower(filepath.base(forward(p.executable)), context.temp_allocator)
	return base == "sbox-dev" || base == "sbox-dev.exe" || strings.contains(strings.to_lower(p.command_line, context.temp_allocator), "sbox-dev.exe")
}

@(private = "file")
Worker_Job :: struct {
	file:   string,
	lines:  [dynamic]string,
	exit:   int,
	error:  string,
}

@(private = "file")
Worker_Run :: struct {
	s:        Services,
	command:  []string,
	engine:   string,
	jobs:     []Worker_Job,
	next:     int,
	progress: ^Progress,
	// The worker runs under Wine: its file arguments in Windows form.
	wine:     bool,
}

@(private)
compile_with_worker :: proc(s: Services, worker: []string, wine: bool, engine: string, settings: domain.Project_Settings, roots: []ac.Root, files: []string, threads: int, progress: ^Progress) -> []Compile_Outcome {
	// Mounts as the editor has them: the engine's content first, the
	// project last; in Windows form for a worker under Wine.
	mounts := make([dynamic]string, context.temp_allocator)
	#reverse for root in roots {
		name := root.name
		if root.kind == .Project {
			name = settings.ident != "" ? settings.ident : "project"
		}
		append(&mounts, fmt.tprintf("%s|%s", name, wine ? domain.wine_path(root.folder, context.temp_allocator) : root.folder))
	}
	search := strings.join(mounts[:], ";", context.temp_allocator)
	command := make([dynamic]string, 0, len(worker) + 6, context.temp_allocator)
	append(&command, ..worker)
	append(&command, "-testmode", "-ignorecontentasserts", "-searchpaths", search, "-compile", "")
	run := Worker_Run {
		s        = s,
		command  = command[:],
		wine     = wine,
		engine   = engine,
		jobs     = make([]Worker_Job, len(files)),
		progress = progress,
	}
	for f, i in files {
		run.jobs[i] = {file = f, lines = make([dynamic]string)}
	}
	n := threads
	if n <= 0 {
		// Each worker runs its own threads: a few at once fill the machine.
		n = max(1, (s.system.threads != nil ? s.system.threads() : 4) / 4)
	}
	n = clamp(n, 1, min(8, len(files)))
	work :: proc(run: ^Worker_Run) {
		for {
			if progress_cancelled(run.progress) {
				return
			}
			i := sync.atomic_add(&run.next, 1)
			if i >= len(run.jobs) {
				return
			}
			job := &run.jobs[i]
			command := slice.clone(run.command, context.temp_allocator)
			command[len(command) - 1] = run.wine ? domain.wine_path(job.file, context.temp_allocator) : job.file
			on_line :: proc(data: rawptr, line: string) {
				job := (^Worker_Job)(data)
				append(&job.lines, strings.clone(line))
			}
			job.exit, job.error = run.s.processes.run(command, run.engine, {on_line, job}, run.progress)
			progress_step(run.progress)
		}
	}
	pool := make([]^thread.Thread, n, context.temp_allocator)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(&run, work, context)
	}
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
	out := make([]Compile_Outcome, len(files))
	for job, i in run.jobs {
		out[i] = {file = job.file, result = worker_result(s, job, roots)}
	}
	return out
}

// What a content worker's log says: an error line, its line number.
@(private = "file")
worker_result :: proc(s: Services, job: Worker_Job, roots: []ac.Root) -> ac.Compile_Result {
	r := ac.Compile_Result{compiler = "contentworker"}
	if job.error != "" {
		r.message = job.error
		return r
	}
	problems := make([dynamic]string, context.temp_allocator)
	for raw in job.lines {
		line := strings.trim_space(raw)
		if line == "" || strings.contains(line, "Source2Shutdown") || strings.contains(line, "ShutdownSource2Logging") || strings.has_suffix(line, "[FAIL]") {
			continue
		}
		message := strip_log_prefix(line)
		// .NET's own words when the worker's runtime is not installed: the
		// version it names says what to do, the link after it does not.
		framework :: "Framework: "
		if strings.has_prefix(message, framework) {
			r.message = fmt.aprintf("the install's compiler needs %s, which .NET does not have here: install that .NET runtime", message[len(framework):])
			return r
		}
		lower := strings.to_lower(message, context.temp_allocator)
		// The Windows worker can print this at startup, even on a successful
		// compile. Keep it as a note, not an asset error or a substitute for
		// the real failure below. Wine can emit the same diagnostic.
		startup := strings.trim_prefix(lower, "warning: ")
		if strings.trim_right(startup, ".!") == "couldn't patch amsi" {
			r.message = message
			continue
		}
		// ModelDoc requests its generated textures before it writes them.
		// Only clear the warning once the referenced output actually exists.
		prefix :: "WARNING: RESOURCE_TYPE_TEXTURE resource '"
		if strings.has_prefix(message, prefix) && strings.contains(message, "requested but is not in the system") {
			if end := strings.index_byte(message[len(prefix):], '\''); end > 0 {
				name := strings.concatenate({message[len(prefix):][:end], "_c"}, context.temp_allocator)
				found := false
				for root in roots {
					if s.files.kind(join({root.folder, name}, context.temp_allocator)) == .File {
						found = true
						break
					}
				}
				if found {
					continue
				}
			}
		}
		if strings.contains(lower, "0 error") || strings.contains(lower, "0 warning") {
			continue
		}
		for word in ([?]string{"error", "fail", "couldn't", "cannot", "can't", "unable", "missing", "invalid", "does not exist"}) {
			if strings.contains(lower, word) {
				append(&problems, message)
				break
			}
		}
	}
	compiled := s.files.kind(strings.concatenate({job.file, "_c"}, context.temp_allocator)) == .File
	r.ok = job.exit == 0 && compiled && len(problems) == 0
	if !r.ok {
		switch {
		case len(problems) > 0:
			// The engine's own words, the most specific first: the last line
			// repeats the first's outcome.
			r.message = strings.clone(problems[0])
			if len(problems) > 1 && strings.has_prefix(problems[0], "Warning!") {
				r.message = strings.clone(problems[1])
			}
		case !compiled:
			r.message = fmt.aprintf("it wrote no compiled file (exit code %d)", job.exit)
		case:
			r.message = fmt.aprintf("exit code %d", job.exit)
		}
		for p in problems {
			if n := line_number(p); n > 0 {
				r.line = n
				break
			}
		}
	}
	return r
}

// "03:51:22 engine/R Error during compile: ..." -> "Error during compile: ...".
@(private = "file")
strip_log_prefix :: proc(line: string) -> string {
	l := line
	if len(l) > 9 && l[2] == ':' && l[5] == ':' && l[8] == ' ' {
		l = l[9:]
		if space := strings.index_byte(l, ' '); space > 0 && space < 24 && !strings.contains(l[:space], ":") {
			l = strings.trim_left_space(l[space:])
		}
	}
	return l
}

@(private = "file")
line_number :: proc(text: string) -> int {
	lower := strings.to_lower(text, context.temp_allocator)
	i := strings.index(lower, "line ")
	if i < 0 {
		return 0
	}
	rest := lower[i + 5:]
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end += 1
	}
	n, _ := strconv.parse_int(rest[:end])
	return n
}

// Compiles through the editor that has the project open: run_csharp
// compiles each asset as the editor's asset browser does and says how it
// went; a failure's message is read from the editor's console. Under Wine
// sbox-cli finds the editor by the project's Windows path (Wine's process
// ids are not the host's) and the files go in Windows form.
@(private = "file")
compile_in_editor :: proc(s: Services, cli: []string, wine: bool, pid: int, project_dir: string, files: []string, progress: ^Progress) -> (out: []Compile_Outcome, ok: bool) {
	host := make(map[string]string, len(files), context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "var sb = new System.Text.StringBuilder(); foreach ( var p in new string[] {")
	for f, i in files {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		name := wine ? domain.wine_path(f, context.temp_allocator) : f
		host[name] = f
		strings.write_string(&b, "@\"")
		escaped, _ := strings.replace_all(name, "\"", "\"\"", context.temp_allocator)
		strings.write_string(&b, escaped)
		strings.write_string(&b, "\"")
	}
	strings.write_string(&b, "} ) { var a = Editor.AssetSystem.FindByPath( p ); if ( a == null ) { sb.Append( \"TGASSET|\" + p + \"|missing|\" ); continue; } var ok = a.Compile( true ); sb.Append( \"TGASSET|\" + p + \"|\" + (ok && !a.IsCompileFailed ? \"ok\" : \"failed\") + \"|\" ); } return sb.ToString();")
	arguments := fmt.tprintf("{{\"code\": %s}}", json_quote(strings.to_string(b)))
	lines := make([dynamic]string, context.temp_allocator)
	on_line :: proc(data: rawptr, line: string) {
		append((^[dynamic]string)(data), strings.clone(line, context.temp_allocator))
	}
	target := wine ? domain.wine_path(project_dir, context.temp_allocator) : fmt.tprintf("%d", pid)
	command := make([dynamic]string, 0, len(cli) + 7, context.temp_allocator)
	append(&command, ..cli)
	append(&command, "--connect", target, "--request-timeout", "1800", "--call", "run_csharp", arguments)
	code, error := s.processes.run(command[:], project_dir, {on_line, &lines}, progress)
	if error != "" || code != 0 {
		return nil, false
	}
	text := strings.join(lines[:], "\n", context.temp_allocator)
	results := make([dynamic]Compile_Outcome)
	for part in strings.split(text, "TGASSET|", context.temp_allocator)[1:] {
		fields := strings.split_n(part, "|", 3, context.temp_allocator)
		if len(fields) < 2 {
			continue
		}
		file, _ := strings.replace_all(fields[0], "\\\\", "\\", context.temp_allocator)
		if f, known := host[file]; known {
			file = f
		}
		r := ac.Compile_Result{compiler = "editor", ok = fields[1] == "ok"}
		if fields[1] == "missing" {
			r.message = "the editor has no asset at this path"
		} else if !r.ok {
			r.message = editor_console_error(s, cli, target, project_dir, filepath.base(forward(file)))
		}
		append(&results, Compile_Outcome{file = strings.clone(file), result = r})
	}
	return results[:], len(results) > 0
}

// The editor console's last error naming a file.
@(private = "file")
editor_console_error :: proc(s: Services, cli: []string, target: string, project_dir, name: string) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	on_line :: proc(data: rawptr, line: string) {
		append((^[dynamic]string)(data), strings.clone(line, context.temp_allocator))
	}
	arguments := fmt.tprintf("{{\"limit\": 20, \"minimumLevel\": \"Warn\", \"filter\": %s}}", json_quote(name))
	command := make([dynamic]string, 0, len(cli) + 5, context.temp_allocator)
	append(&command, ..cli)
	append(&command, "--connect", target, "--call", "read_console", arguments)
	_, _ = s.processes.run(command[:], project_dir, {on_line, &lines}, nil)
	#reverse for l in lines {
		lower := strings.to_lower(l, context.temp_allocator)
		if strings.contains(lower, "error") || strings.contains(lower, "fail") || strings.contains(lower, "missing") {
			return strings.clone(strings.trim_space(l))
		}
	}
	return "the editor says it failed; its console has the details"
}

@(private = "file")
json_quote :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for c in transmute([]byte)s {
		switch c {
		case '"':
			strings.write_string(&b, "\\\"")
		case '\\':
			strings.write_string(&b, "\\\\")
		case '\n':
			strings.write_string(&b, "\\n")
		case '\t':
			strings.write_string(&b, "\\t")
		case:
			strings.write_byte(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// ---- fixes --------------------------------------------------------------------------------

Asset_Fix_Request :: struct {
	// Indices into the report's findings; their fixes are applied.
	findings: []int,
	engine:   string,
	dry_run:  bool,
	threads:  int,
}

Asset_Fix_Result :: struct {
	// What was done, one line each, and what could not be.
	done:       [dynamic]string,
	errors:     [dynamic]string,
	journal:    string,
	quarantine: string,
	edits:      int,
	moved:      int,
	downscaled: int,
	lods:       int,
	compiled:   []Compile_Outcome,
	seconds:    f64,
}

// Images we cannot encode in place become PNGs. Gather their editable
// references in one pass, while the report still owns all the file facts.
@(private)
plan_image_references :: proc(report: ^Asset_Check_Report) {
	pending := make(map[string][dynamic]ac.Text_Edit, context.temp_allocator)
	for f in report.findings {
		if f.fix.kind == .Downscale && ac.extension_of(f.absolute) != "png" && ac.extension_of(f.absolute) != "tga" {
			pending[f.absolute] = make([dynamic]ac.Text_Edit)
		}
	}
	if len(pending) == 0 {
		return
	}
	add :: proc(index: ^ac.Index, pending: ^map[string][dynamic]ac.Text_Edit, file: string, facts: ^ac.File_Facts) {
		if facts == nil {
			return
		}
		for ref in facts.refs {
			_, key := ac.normalize_reference(ref.text)
			i, found := index.by_key[key]
			if !found {
				continue
			}
			image := index.assets[i].file
			edits, needed := &pending^[image]
			if !needed {
				continue
			}
			if ref.offset < 0 {
				delete_key(pending, image)
				continue
			}
			append(edits, ac.Text_Edit{file = file, offset = ref.offset, length = ref.length, old = ref.text, new = ac.with_extension(index.assets[i].path, "png", context.allocator)})
		}
	}
	for a in report.index.assets {
		add(report.index, &pending, a.file, a.facts)
	}
	for c in report.index.code {
		add(report.index, &pending, c.file, c.facts)
	}
	for &f in report.findings {
		if f.fix.kind != .Downscale || ac.extension_of(f.absolute) == "png" || ac.extension_of(f.absolute) == "tga" {
			continue
		}
		edits := pending[f.absolute]
		if len(edits) == 0 || report.index.shared != "" && !report.quarantine_shared {
			// A path assembled dynamically or used by other projects cannot
			// safely be retired.
			f.fix = {}
			continue
		}
		f.fix.edits = edits[:]
		f.fix.description = fmt.aprintf("%s as PNG, repoint %d references and quarantine the original", f.fix.description, len(edits))
	}
}

// The fixes a list of findings would make, as the confirmation lists them.
asset_fix_plan :: proc(report: ^Asset_Check_Report, findings: []int, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for i in findings {
		if i < 0 || i >= len(report.findings) {
			continue
		}
		f := report.findings[i]
		if f.fix.kind != .None && f.fix.description != "" {
			append(&out, f.fix.description)
		}
	}
	return out[:]
}

// How many files the fixes of these findings touch, each counted once: those
// that change, those that are compiled, and those that are put away.
Asset_Fix_Files :: struct {
	all, changed, compiled, away: int,
}

asset_fix_files :: proc(report: ^Asset_Check_Report, findings: []int) -> (n: Asset_Fix_Files) {
	What :: enum u8 {
		Compiled,
		Changed,
		Away,
	}
	files := make(map[string]What, context.temp_allocator)
	for i in findings {
		fix := report.findings[i].fix
		for e in fix.edits {
			files[e.file] = max(files[e.file], What.Changed)
		}
		what := fix.kind == .Quarantine ? What.Away : fix.kind == .Compile ? .Compiled : .Changed
		for file in fix.files {
			files[file] = max(files[file], what)
		}
	}
	for _, what in files {
		switch what {
		case .Changed:
			n.changed += 1
		case .Compiled:
			n.compiled += 1
		case .Away:
			n.away += 1
		}
	}
	n.all = len(files)
	return
}

// Applies the fixes of the findings chosen, journaled for undo.
asset_check_fix :: proc(s: Services, report: ^Asset_Check_Report, request: Asset_Fix_Request, progress: ^Progress = nil) -> (result: Asset_Fix_Result, error: string) {
	start := time.tick_now()
	result.done = make([dynamic]string)
	result.errors = make([dynamic]string)
	stamp := backup_stamp()
	base := join({report.project_dir, ".toolgun", "asset-check", stamp})
	for n := 2; s.files.kind(base) != .Missing; n += 1 {
		base = join({report.project_dir, ".toolgun", "asset-check", fmt.tprintf("%s-%d", stamp, n)})
	}
	j := Journal{s = s, folder = base, lines = make([dynamic]string), dry_run = request.dry_run}
	result.journal = base
	result.quarantine = join({base, "quarantine"})

	fixes := make([dynamic]ac.Fix, context.temp_allocator)
	for i in request.findings {
		if i >= 0 && i < len(report.findings) && report.findings[i].fix.kind != .None {
			append(&fixes, report.findings[i].fix)
		}
	}
	if len(fixes) == 0 {
		return result, "nothing to fix: none of the findings chosen has a fix"
	}
	for f in fixes {
		for file in f.files {
			if !journal_path_ok(s, report.project_dir, file) {
				return result, fmt.aprintf("not a regular project file: %s", file)
			}
		}
		for e in f.edits {
			if !journal_path_ok(s, report.project_dir, e.file) {
				return result, fmt.aprintf("not a regular project file: %s", e.file)
			}
		}
	}
	if !request.dry_run && (!journal_path_ok(s, report.project_dir, join({base, JOURNAL_FILE})) || !s.files.make_directory(base)) {
		return result, fmt.aprintf("cannot make %s", base)
	}

	// Publish the PNG before pointing any references at it. Only retire
	// originals once all reference edits have succeeded.
	edits := make([dynamic]ac.Text_Edit, context.temp_allocator)
	for &f in fixes {
		if f.kind == .Downscale {
			before := len(result.errors)
			downscale(&j, f, &result)
			if len(result.errors) != before {
				continue
			}
			if len(f.edits) > 0 {
				f.kind = .Quarantine
			}
		}
		append(&edits, ..f.edits)
	}
	before_edits := len(result.errors)
	apply_edits(&j, edits[:], &result)
	if len(result.errors) != before_edits {
		// A stale or unwritable reference may still need any of the
		// original files, including files chosen as duplicates.
		result.seconds = time.duration_seconds(time.tick_since(start))
		return result, ""
	}

	// Levels of detail and collision, one run of the LOD tool per model.
	Lod_Ask :: struct {
		levels, collision: bool,
	}
	lods := make(map[string]Lod_Ask, 8, context.temp_allocator)
	for f in fixes {
		if f.kind == .Lod && len(f.files) > 0 {
			ask := lods[f.files[0]]
			ask.levels ||= f.levels
			ask.collision ||= f.collision
			lods[f.files[0]] = ask
		}
	}
	for model_file, ask in lods {
		make_lods(&j, model_file, ask.levels, ask.collision, request.engine, &result)
	}

	// Files moved aside, after everything that read them.
	for f in fixes {
		if f.kind != .Quarantine {
			continue
		}
		before := len(result.errors)
		for file in f.files {
			if s.files.kind(file) == .Missing {
				continue
			}
			rel := file
			if prefix := strings.concatenate({report.project_dir, "/"}, context.temp_allocator); strings.has_prefix(forward(file), prefix) {
				rel = forward(file)[len(prefix):]
			}
			to := join({result.quarantine, rel})
			if journal_move(&j, file, to) {
				result.moved += 1
			} else {
				append(&result.errors, fmt.aprintf("cannot move %s to %s", file, to))
			}
		}
		// The result outlives the report (a window checks again after a fix).
		if len(result.errors) == before {
			append(&result.done, strings.clone(f.description))
		}
	}

	// Compiles last: what was asked and is still there (another fix may have
	// moved it to the quarantine), and every edited file that compiles.
	compile_files := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	for f in fixes {
		if f.kind == .Compile {
			for file in f.files {
				if !seen[file] && s.files.kind(file) == .File {
					seen[file] = true
					append(&compile_files, file)
				}
			}
		}
	}
	for e in edits {
		info, known := ac.extension_info(ac.extension_of(e.file))
		if known && info.compiles && !seen[e.file] && s.files.kind(e.file) == .File {
			seen[e.file] = true
			append(&compile_files, e.file)
		}
	}
	if len(compile_files) > 0 && !request.dry_run {
		project, _, _ := load_project(s, report.sbproj, context.temp_allocator)
		settings := domain.project_settings(project, context.temp_allocator)
		// Undo puts the compiled files back as they were: each one the
		// compiler will replace backed up, each one it makes (textures
		// generated from images, anywhere in the project) removed.
		compiled_before := compiled_files(s, report.project_dir)
		for file in compile_files {
			// Written as the list has it, for Windows.
			out := join({strings.concatenate({file, "_c"}, context.temp_allocator)}, context.temp_allocator)
			if compiled_before[out] && !journal_backup(&j, out) {
				return result, fmt.aprintf("cannot back up %s; compilation was skipped", out)
			}
		}
		compiler, outcomes, compile_error := asset_compile(s, request.engine, report.project_dir, settings, report.index.roots, compile_files[:], request.threads, progress)
		for file in compiled_files(s, report.project_dir) {
			if !compiled_before[file] && !journal_create(&j, file) {
				append(&result.errors, fmt.aprintf("cannot journal new compiled file %s", file))
			}
		}
		if compile_error != "" {
			append(&result.errors, compile_error)
		}
		for &o in outcomes {
			o.file = strings.clone(o.file)
		}
		result.compiled = outcomes
		ok := 0
		for o in outcomes {
			if o.result.ok {
				ok += 1
			} else {
				append(&result.errors, fmt.aprintf("%s: %s", filepath.base(o.file), o.result.message))
			}
		}
		if len(outcomes) > 0 {
			append(&result.done, fmt.aprintf("Compiled %d of %d with %s", ok, len(outcomes), compiler))
		}
	}
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

// Every compiled file (name ending _c) under a project, but toolgun's own
// folder and the editor's caches.
@(private)
compiled_files :: proc(s: Services, project_dir: string) -> map[string]bool {
	found := make(map[string]bool, 1024, context.temp_allocator)
	walk :: proc(s: Services, folder: string, found: ^map[string]bool) {
		entries, _ := s.files.list_directory(folder, context.temp_allocator)
		for e in entries {
			path := join({folder, e.name}, context.temp_allocator)
			switch {
			case e.kind == .Directory && !e.link && e.name != ".toolgun" && e.name != ".git" && e.name != ".vs" && e.name != "obj" && e.name != "bin":
				walk(s, path, found)
			case e.kind == .File && strings.has_suffix(e.name, "_c"):
				found[path] = true
			}
		}
	}
	walk(s, project_dir, &found)
	return found
}

// The changes of one fix run, written as it goes: edit FILE BACKUP, move
// FROM TO, create FILE.
@(private = "file")
Journal :: struct {
	s:       Services,
	folder:  string,
	lines:   [dynamic]string,
	backups: int,
	dry_run: bool,
}

@(private = "file")
JOURNAL_FILE :: "journal.tsv"

// Journal rows are disk data, not permission to touch arbitrary paths.
// Reject parent traversal, redirected ancestors, folders and malformed TSV.
@(private)
journal_path_ok :: proc(s: Services, root, file: string) -> bool {
	if !filepath.is_abs(file) || strings.contains_any(file, "\t\r\n") {
		return false
	}
	path, _ := strings.replace_all(file, "\\", "/", context.temp_allocator)
	prefix := strings.concatenate({forward(root), "/"}, context.temp_allocator)
	if !strings.has_prefix(path, prefix) {
		return false
	}
	at := root
	parts := strings.split(path[len(prefix):], "/", context.temp_allocator)
	for part, i in parts {
		if part == "" || part == "." || part == ".." {
			return false
		}
		at = join({at, part}, context.temp_allocator)
		if entry, exists := s.files.stat(at, context.temp_allocator); exists {
			expected := i == len(parts) - 1 ? domain.Tree_Kind.File : domain.Tree_Kind.Directory
			if entry.kind != expected {
				return false
			}
		}
	}
	return true
}

@(private = "file")
journal_backup :: proc(j: ^Journal, file: string) -> bool {
	if j.dry_run {
		return true
	}
	j.backups += 1
	backup := join({j.folder, "backup", fmt.tprintf("%d-%s", j.backups, filepath.base(file))})
	if !j.s.files.make_directory(filepath.dir(backup)) {
		return false
	}
	// The original itself goes to the backup, so undo puts it back with its
	// own modification time (a compiled file older than its source would
	// otherwise read as stale); a copy takes its place to be changed.
	if !j.s.files.rename(file, backup) {
		return false
	}
	if !j.s.files.copy_file(backup, file) {
		_ = j.s.files.rename(backup, file)
		return false
	}
	return journal_record(j, fmt.aprintf("edit\t%s\t%s", file, backup))
}

@(private = "file")
journal_move :: proc(j: ^Journal, from, to: string) -> bool {
	if j.dry_run {
		return true
	}
	if j.s.files.kind(to) != .Missing || !j.s.files.make_directory(filepath.dir(to)) || !j.s.files.rename(from, to) {
		return false
	}
	if !journal_record(j, fmt.aprintf("move\t%s\t%s", from, to)) {
		_ = j.s.files.rename(to, from)
		return false
	}
	return true
}

@(private = "file")
journal_create :: proc(j: ^Journal, file: string) -> bool {
	return j.dry_run || journal_record(j, fmt.aprintf("create\t%s", file))
}

@(private = "file")
journal_record :: proc(j: ^Journal, line: string) -> bool {
	append(&j.lines, line)
	if !journal_save(j.s, j.folder, j.lines[:]) {
		_ = pop(&j.lines)
		return false
	}
	return true
}

@(private = "file")
journal_save :: proc(s: Services, folder: string, lines: []string) -> bool {
	text := strings.concatenate({strings.join(lines, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	tmp := join({folder, "journal.tmp"}, context.temp_allocator)
	return s.files.write_file(tmp, transmute([]byte)text) && s.files.rename(tmp, join({folder, JOURNAL_FILE}, context.temp_allocator))
}

@(private = "file")
apply_edits :: proc(j: ^Journal, edits: []ac.Text_Edit, result: ^Asset_Fix_Result) {
	s := j.s
	by_file := make(map[string][dynamic]ac.Text_Edit, 16, context.temp_allocator)
	for e in edits {
		list, has := &by_file[e.file]
		if !has {
			by_file[e.file] = make([dynamic]ac.Text_Edit, context.temp_allocator)
			list = &by_file[e.file]
		}
		duplicate := false
		for other in list {
			if other.offset == e.offset && other.length == e.length {
				if other.old != e.old || other.new != e.new {
					append(&result.errors, fmt.aprintf("conflicting changes to %s: run the fixes separately", e.file))
					return
				}
				duplicate = true
				break
			}
		}
		if !duplicate {
			append(list, e)
		}
	}
	files := make([dynamic]string, context.temp_allocator)
	for f in by_file {
		append(&files, f)
	}
	slice.sort(files[:])
	for file in files {
		list := by_file[file]
		slice.sort_by(list[:], proc(a, b: ac.Text_Edit) -> bool {return a.offset > b.offset})
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			append(&result.errors, fmt.aprintf("cannot read %s", file))
			continue
		}
		text := string(data)
		b := strings.builder_make(0, len(text) + 256, context.temp_allocator)
		out := text
		changed := 0
		previous := len(text) + 1
		for e in list {
			if e.offset < 0 || e.length < 0 || e.offset > min(len(out), previous) - e.length {
				append(&result.errors, fmt.aprintf("%s changed since the check: %s was not replaced", filepath.base(file), e.old))
				continue
			}
			current := out[e.offset:][:e.length]
			unescaped, _ := strings.replace_all(current, "\\\\", "\\", context.temp_allocator)
			if current != e.old && unescaped != e.old {
				append(&result.errors, fmt.aprintf("%s changed since the check: line with %s differs", filepath.base(file), e.old))
				continue
			}
			strings.builder_reset(&b)
			strings.write_string(&b, out[:e.offset])
			strings.write_string(&b, e.new)
			strings.write_string(&b, out[e.offset + e.length:])
			out = strings.clone(strings.to_string(b), context.temp_allocator)
			previous = e.offset
			changed += 1
		}
		if changed == 0 {
			continue
		}
		if !journal_backup(j, file) {
			append(&result.errors, fmt.aprintf("cannot back up %s, so it was left as it was", file))
			continue
		}
		if !j.dry_run && !s.files.write_file(file, transmute([]byte)out) {
			append(&result.errors, fmt.aprintf("cannot write %s", file))
			continue
		}
		result.edits += changed
		append(&result.done, fmt.aprintf("Edited %s (%d %s)", filepath.base(file), changed, changed == 1 ? "change" : "changes"))
	}
}

// Writes an image at a smaller size: PNG and TGA in place, other formats
// as a PNG beside them (the fix's edits point the references at it, and
// the original goes to the quarantine).
@(private = "file")
downscale :: proc(j: ^Journal, f: ac.Fix, result: ^Asset_Fix_Result) {
	s := j.s
	if len(f.files) == 0 {
		return
	}
	file := f.files[0]
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		append(&result.errors, fmt.aprintf("cannot read %s", file))
		return
	}
	img, decoded := texture.decode(data, file, 1 << 16, context.temp_allocator)
	if !decoded {
		img, decoded = texture.decode_more(data, file, context.temp_allocator)
	}
	if !decoded {
		append(&result.errors, fmt.aprintf("cannot decode %s to downscale it", filepath.base(file)))
		return
	}
	mat.init_tables()
	w, h := mat.fitted_size(img.width, img.height, f.size)
	kind := mat.Pixel_Kind.Srgb
	switch f.pixels {
	case "normal":
		kind = .Normal
	case "linear":
		kind = .Linear
	}
	small := mat.resize(img, w, h, kind, context.temp_allocator)
	ext := strings.to_lower(filepath.ext(file), context.temp_allocator)
	out := file
	bytes: []byte
	switch ext {
	case ".tga":
		bytes = texture.encode_tga(small, context.temp_allocator)
	case ".png":
		bytes = texture.encode_png(small, allocator = context.temp_allocator)
	case:
		out = strings.concatenate({strings.trim_suffix(file, filepath.ext(file)), ".png"})
		bytes = texture.encode_png(small, allocator = context.temp_allocator)
	}
	if out == file {
		if !journal_backup(j, file) {
			append(&result.errors, fmt.aprintf("cannot back up %s, so it was left as it was", file))
			return
		}
	} else if len(f.edits) == 0 || s.files.kind(out) != .Missing || !journal_create(j, out) {
		append(&result.errors, fmt.aprintf("cannot safely create %s: %s was not written smaller", out, filepath.base(file)))
		return
	}
	if !j.dry_run && !s.files.write_file(out, bytes) {
		append(&result.errors, fmt.aprintf("cannot write %s", out))
		return
	}
	result.downscaled += 1
	append(&result.done, fmt.aprintf("Wrote %s at %d x %d (was %d x %d)", filepath.base(out), w, h, img.width, img.height))
}

// The LOD tool on a model, written into it (journaled: the model's text
// and every file the tool makes).
@(private = "file")
make_lods :: proc(j: ^Journal, model_file: string, levels, collision: bool, engine: string, result: ^Asset_Fix_Result) {
	s := j.s
	session, open_error := lod_open(s, model_file, engine, allocator = context.temp_allocator)
	if open_error != "" {
		append(&result.errors, fmt.aprintf("%s: %s", filepath.base(model_file), open_error))
		return
	}
	options: Lod_Options
	options.no_lods = !levels
	options.max_error = LOD_MAX_ERROR
	options.collision = domain.COLLISION_DEFAULTS
	problem := collision ? lod_collision_problem(session) : ""
	if collision && problem == "" && session.bodies.shapes > 0 {
		// The compiled model is older than the collision in it.
		problem = fmt.aprintf("%s already has collision: compile it", filepath.base(model_file))
	}
	if !collision || problem != "" {
		options.collision.mode = .None
	}
	if options.no_lods && options.collision.mode == .None {
		append(&result.errors, problem)
		return
	}
	built := lod_build(session, options, context.temp_allocator)
	planned, plan_error := lod_write(s, session, built, {dry_run = true, no_backup = true}, engine, context.temp_allocator)
	if plan_error != "" {
		append(&result.errors, fmt.aprintf("%s: %s", filepath.base(model_file), plan_error))
		return
	}
	if !j.dry_run {
		if !journal_backup(j, model_file) {
			append(&result.errors, fmt.aprintf("cannot back up %s, so it was left as it was", model_file))
			return
		}
		for out in planned.files {
			if out.kind == .Mesh && !journal_create(j, out.path) {
				append(&result.errors, fmt.aprintf("cannot journal %s; levels were not written", out.path))
				return
			}
		}
		if _, write_error := lod_write(s, session, built, {no_backup = true}, engine, context.temp_allocator); write_error != "" {
			append(&result.errors, fmt.aprintf("%s: %s", filepath.base(model_file), write_error))
			return
		}
	}
	result.lods += 1
	append(&result.done, fmt.aprintf("Made %s%s%s for %s", levels ? fmt.tprintf("%d levels of detail", len(built.levels)) : "", levels && options.collision.mode != .None ? " and " : "", options.collision.mode != .None ? fmt.tprintf("%d collision shapes", len(built.shapes)) : "", filepath.base(model_file)))
}

// ---- undo ---------------------------------------------------------------------------------

Asset_Undo_Result :: struct {
	journal:  string,
	restored: int,
	errors:   [dynamic]string,
}

// The last fix run of a project that is not undone: its folder, "" for none,
// and how many changes it made to files.
asset_check_last_fix :: proc(s: Services, path: string, allocator := context.allocator) -> (run: string, changes: int) {
	sbproj, _, found := find_project(s, path, context.temp_allocator)
	if !found {
		return
	}
	if run = last_fix(s, fixes_folder(sbproj, context.temp_allocator), allocator); run != "" {
		journal, _ := s.files.read_file(join({run, JOURNAL_FILE}, context.temp_allocator), context.temp_allocator)
		changes = len(strings.split_lines(strings.trim_right(string(journal), "\r\n"), context.temp_allocator))
	}
	return
}

@(private = "file")
fixes_folder :: proc(sbproj: string, allocator := context.allocator) -> string {
	return join({forward(filepath.dir(sbproj)), ".toolgun", "asset-check"}, allocator)
}

@(private = "file")
last_fix :: proc(s: Services, folder: string, allocator := context.allocator) -> string {
	entries, _ := s.files.list_directory(folder, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for e in entries {
		if e.kind == .Directory && !e.link && !strings.has_suffix(e.name, ".undone") && s.files.kind(join({folder, e.name, JOURNAL_FILE}, context.temp_allocator)) == .File {
			append(&names, e.name)
		}
	}
	if len(names) == 0 {
		return ""
	}
	slice.sort(names[:])
	return join({folder, names[len(names) - 1]}, allocator)
}

// Undoes the last fix run of a project: its edits restored, its moved files
// put back, the files it made removed. The run's folder is kept, marked
// undone. only names the run that is meant: another one since is not undone in
// its place.
asset_check_undo :: proc(s: Services, path: string, only := "") -> (result: Asset_Undo_Result, error: string) {
	sbproj, find_error, found := find_project(s, path)
	if !found {
		return result, find_error
	}
	folder := fixes_folder(sbproj)
	run := last_fix(s, folder)
	switch {
	case run == "":
		return result, fmt.aprintf("no asset check fix to undo in %s", folder)
	case only != "" && run != only:
		return result, strings.clone("Another fix was made since. Nothing was undone.")
	}
	result.journal = run
	result.errors = make([dynamic]string)
	journal := join({run, JOURNAL_FILE}, context.temp_allocator)
	if !journal_path_ok(s, filepath.dir(sbproj), journal) || !journal_path_ok(s, filepath.dir(sbproj), join({run, "journal.tmp"}, context.temp_allocator)) {
		return result, fmt.aprintf("invalid asset check journal path %s", journal)
	}
	data, ok := s.files.read_file(journal, context.temp_allocator)
	if !ok {
		return result, fmt.aprintf("%s has no journal", run)
	}
	project := filepath.dir(sbproj)
	lines := strings.split_lines(strings.trim_right(string(data), "\r\n"), context.temp_allocator)
	#reverse for line, i in lines {
		fields := strings.split(line, "\t", context.temp_allocator)
		created := len(fields) == 2 && fields[0] == "create"
		moved := len(fields) == 3 && fields[0] == "move"
		edited := len(fields) == 3 && fields[0] == "edit"
		if !created && !moved && !edited || !journal_path_ok(s, project, fields[1]) || strings.has_prefix(forward(fields[1]), strings.concatenate({forward(folder), "/"}, context.temp_allocator)) {
			append(&result.errors, fmt.aprintf("invalid asset check journal row %d in %s", i + 1, run))
			break
		}
		file := fields[1]
		if !created {
			backup_root := join({run, moved ? "quarantine" : "backup"}, context.temp_allocator)
			if !journal_path_ok(s, project, fields[2]) || !journal_path_ok(s, backup_root, fields[2]) || s.files.kind(fields[2]) != .File {
				append(&result.errors, fmt.aprintf("cannot restore %s: missing or invalid backup %s", file, fields[2]))
				break
			}
		}
		// Never recursively delete a path, or overwrite a file restored by
		// the user. Keep later edits in the run alongside its journal.
		saved := ""
		if s.files.kind(file) != .Missing {
			if moved {
				append(&result.errors, fmt.aprintf("cannot put %s back: another file is there", file))
				break
			}
			saved = join({run, "replaced", fmt.tprintf("%d-%s", i, filepath.base(file))}, context.temp_allocator)
			if !journal_path_ok(s, project, saved) || s.files.kind(saved) != .Missing || !s.files.make_directory(filepath.dir(saved)) || !s.files.rename(file, saved) {
				append(&result.errors, fmt.aprintf("cannot set aside %s for undo", file))
				break
			}
		}
		if !created && (!s.files.make_directory(filepath.dir(file)) || !s.files.rename(fields[2], file)) {
			if saved != "" {
				_ = s.files.rename(saved, file)
			}
			append(&result.errors, fmt.aprintf("cannot restore %s from %s", file, fields[2]))
			break
		}
		result.restored += 1
	}
	if len(result.errors) > 0 {
		if result.restored > 0 && !journal_save(s, run, lines[:len(lines) - result.restored]) {
			append(&result.errors, fmt.aprintf("cannot update the remaining changes in %s", run))
		}
	} else if !s.files.rename(run, strings.concatenate({run, ".undone"}, context.temp_allocator)) {
		append(&result.errors, fmt.aprintf("cannot mark %s undone", run))
	}
	return result, ""
}

// The thumbnail of a finding's asset: the editor's picture of a model or the
// model drawn, a material's colour texture, the image itself.
asset_check_preview :: proc(s: Services, report: ^Asset_Check_Report, file: string, size: int, allocator := context.allocator) -> (img: model.Image, kind: Preview_Kind, p: Preview_Model, ok: bool) {
	session: Material_Session
	ext := ac.extension_of(file)
	info, _ := ac.extension_info(ext)
	#partial switch info.type {
	case .Image:
		img, ok = material_preview_image(s, &session, file, size, allocator)
		return img, .Image, {}, ok
	case .Model:
		if report.index != nil {
			for r in report.index.roots {
				if !domain.path_inside(file, r.folder) {
					continue
				}
				asset := strings.trim_suffix(forward(file)[len(r.folder) + 1:], "_c")
				if editor := editor_thumbnail(s, report.project_dir, asset, file); editor != "" {
					if img, ok = material_preview_image(s, &session, editor, size, allocator); ok {
						return img, .Image, {}, true
					}
				}
				break
			}
		}
		source, error := retarget_open(s, file, allocator, report.index != nil ? engine_of(report.index) : "", true, static_meshes = true)
		if error != "" || len(source.meshes) == 0 {
			return {}, .None, {}, false
		}
		return {}, .Model, preview_of_source(source, allocator), true
	case .Material:
		data, read := s.files.read_file(file, context.temp_allocator)
		if !read {
			return
		}
		facts: ac.File_Facts
		ac.read_text_facts(string(data), .Kv1, "vmat", {}, &facts, context.temp_allocator)
		// Its colour texture, else the first image it names (a custom
		// shader's slots have names of their own).
		chosen := -1
		for ref, r in facts.refs {
			ref_info, _ := ac.extension_info(ac.extension_of(ref.text))
			if ref_info.type != .Image {
				continue
			}
			if strings.equal_fold(ref.key, "TextureColor") || strings.equal_fold(ref.key, "g_tColor") {
				chosen = r
				break
			}
			if chosen < 0 {
				chosen = r
			}
		}
		if chosen >= 0 {
			_, key := ac.normalize_reference(facts.refs[chosen].text)
			if i, has := report.index.by_key[key]; has {
				img, ok = material_preview_image(s, &session, report.index.assets[i].file, size, allocator)
			} else if hit := report.index.lookup.find(report.index.lookup.data, key); hit.found {
				img, ok = material_preview_image(s, &session, hit.file, size, allocator)
			}
			return img, .Image, {}, ok
		}
	}
	return
}

Preview_Kind :: enum u8 {
	None,
	Image,
	Model,
}

// The install a report's mounts are in: the folder above core.
@(private = "file")
engine_of :: proc(index: ^ac.Index) -> string {
	for r in index.roots {
		if r.kind == .Engine && r.name == "core" {
			return filepath.dir(r.folder)
		}
	}
	return ""
}

// A model read by the retargeter's reader, as the importers' thumbnails
// draw one: its meshes and each material's colour texture.
@(private)
preview_of_source :: proc(source: Retarget_Source, allocator: runtime.Allocator) -> Preview_Model {
	context.allocator = allocator
	material_image := make([]int, len(source.materials))
	material_color := make([][4]f32, len(source.materials))
	for m, i in source.materials {
		material_image[i] = m.texture
		material_color[i] = m.base_color
	}
	return {meshes = source.meshes, images = source.images, material_image = material_image, material_color = material_color, up = source.skeleton.up_axis}
}
