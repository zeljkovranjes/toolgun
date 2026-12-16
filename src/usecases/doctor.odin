package usecases

import "core:path/filepath"
import "core:strings"

import "../domain"
import "../jsondoc"

// Gathers a report on the machine, the s&box install and how the install
// compares to upstream. The caller picks the install, as picking one may mean
// asking the user; looked are the places the lookup passed over. offline
// leaves the network alone.
doctor :: proc(s: Services, chosen: Maybe(domain.Engine), looked: []domain.Engine_Candidate, offline: bool, allocator := context.allocator) -> (report: domain.Report) {
	context.allocator = allocator
	report.system = s.system.read(context.allocator)
	report.looked = looked
	report.engine = chosen
	engine, found := chosen.?
	if !found {
		return
	}
	report.built, _ = s.files.modified(join({engine.path, "bin", "managed", "Sandbox.Engine.dll"}, context.temp_allocator))
	report.setup = setup_problems(s, engine)

	if data, ok := s.files.read_file(join({engine.path, domain.ENGINE_VERSION_FILE}, context.temp_allocator), context.temp_allocator); ok {
		if version, parsed := domain.parse_engine_version(string(data)); parsed {
			report.version = version
		}
	}

	// A Steam install lives in <library>/steamapps/common/<installdir>.
	manifest := domain.steam_manifest_path(engine.path, context.temp_allocator)
	if app, has_manifest := read_steam_app(s, manifest, engine_path = engine.path); has_manifest {
		report.steam = app
	} else if checkout, ok := engine_checkout(s, engine.path); ok {
		report.checkout = checkout
	}

	if !offline {
		report.upstream, report.upstream_error = read_upstream(s, report.checkout)
	}
	return
}

@(private = "file")
read_upstream :: proc(s: Services, checkout: Maybe(domain.Checkout)) -> (upstream: Maybe(domain.Upstream), error: string) {
	urls := make([dynamic]string, context.temp_allocator)
	append(&urls, domain.UPSTREAM_TAGS_URL, domain.UPSTREAM_MASTER_URL)
	if c, ok := checkout.?; ok && c.commit != "" {
		append(&urls, domain.upstream_compare_url(c.commit, context.temp_allocator))
	}

	responses := s.http.get_all(urls[:], context.temp_allocator)
	values := make([]jsondoc.Value, len(responses), context.temp_allocator)
	for response, i in responses {
		if response.error != "" {
			if error == "" {
				error = strings.clone(response.error)
			}
			continue
		}
		values[i], _, _ = jsondoc.parse(string(response.body))
	}

	result: domain.Upstream
	result.releases = domain.parse_upstream_releases(values[0])
	has_master := domain.parse_upstream_master(values[1], &result)
	if len(values) > 2 {
		if behind, ok := domain.parse_upstream_behind(values[2]); ok {
			result.behind_by = behind
		}
	}
	if len(result.releases) == 0 && !has_master {
		return nil, error != "" ? error : "GitHub answered with nothing toolgun could read"
	}
	return result, error
}

// A source build lives in <checkout>/game. An install copied beside other
// files in an unrelated repository must not offer to update that repository.
@(private)
engine_checkout :: proc(s: Services, engine_path: string) -> (checkout: domain.Checkout, ok: bool) {
	if filepath.base(engine_path) != "game" {
		return
	}
	return read_checkout(s, filepath.dir(engine_path))
}

// The branch and commit of a git checkout, read from its files.
@(private)
read_checkout :: proc(s: Services, path: string) -> (checkout: domain.Checkout, ok: bool) {
	git := join({path, ".git"}, context.temp_allocator)
	switch s.files.kind(git) {
	case .Directory:
	case .File:
		// A worktree: .git names the real folder.
		data := s.files.read_file(git, context.temp_allocator) or_return
		target := strings.trim_space(strings.trim_prefix(string(data), "gitdir:"))
		git = filepath.is_abs(target) ? target : join({path, target}, context.temp_allocator)
	case .Missing, .Other:
		return
	}

	head := s.files.read_file(join({git, "HEAD"}, context.temp_allocator), context.temp_allocator) or_return
	ref := strings.trim_space(string(head))
	checkout.path = strings.clone(path)
	if !strings.has_prefix(ref, "ref: ") {
		checkout.commit = strings.clone(ref)
		return checkout, true
	}
	ref = ref[len("ref: "):]
	checkout.branch = strings.clone(strings.trim_prefix(ref, "refs/heads/"))

	// A linked worktree has its own HEAD, but shares loose and packed branch
	// refs with the main checkout. commondir is relative to the worktree gitdir.
	if data, shared := s.files.read_file(join({git, "commondir"}, context.temp_allocator), context.temp_allocator); shared {
		common := strings.trim_space(string(data))
		git = filepath.is_abs(common) ? common : join({git, common}, context.temp_allocator)
	}

	if data, loose := s.files.read_file(join({git, ref}, context.temp_allocator), context.temp_allocator); loose {
		checkout.commit = strings.clone(strings.trim_space(string(data)))
		return checkout, true
	}
	packed, has_packed := s.files.read_file(join({git, "packed-refs"}, context.temp_allocator), context.temp_allocator)
	if has_packed {
		text := string(packed)
		for line in strings.split_lines_iterator(&text) {
			if commit, _, name := strings.partition(line, " "); name == ref {
				checkout.commit = strings.clone(commit)
				break
			}
		}
	}
	return checkout, true
}
