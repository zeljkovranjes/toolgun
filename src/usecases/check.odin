package usecases

import "core:fmt"

import "../domain"

// Checks a project's settings, and that the startup scene they name is in the
// project's Assets folder.
check_project :: proc(s: Services, project: domain.Project, allocator := context.allocator) -> []domain.Finding {
	context.allocator = allocator
	findings := make([dynamic]domain.Finding)
	append(&findings, ..domain.check_config(project.config))

	settings := domain.project_settings(project, context.temp_allocator)
	if scene := settings.startup_scene; scene != "" && s.files.kind(join({project.directory, "Assets", scene})) != .File {
		append(&findings, domain.Finding{.Warning, "Metadata.StartupScene", fmt.aprintf("StartupScene %s is not in Assets", scene)})
	}
	return findings[:]
}
