package usecases

import "core:fmt"

import "../domain"
import "../jsondoc"
import "../version"

// An empty release without an error means the installed copy is up to date.
toolgun_check :: proc(s: Services, current: string) -> (release: domain.Toolgun_Release, error: string) {
	if !version.valid(current) {
		return {}, "unknown Toolgun version; install a release from GitHub"
	}
	response := s.http.get_all({domain.TOOLGUN_LATEST_URL}, context.temp_allocator)[0]
	if response.error != "" {
		return {}, "could not check GitHub for Toolgun updates; try again later"
	}
	value, _, ok := jsondoc.parse(string(response.body), context.temp_allocator)
	if !ok {
		return {}, "could not read the Toolgun release from GitHub; try again later"
	}
	return domain.parse_toolgun_release(value, current, fmt.tprint(ODIN_OS), fmt.tprint(ODIN_ARCH))
}
