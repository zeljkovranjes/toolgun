package adapters

import "base:runtime"
import "core:fmt"
import "core:strings"
import si "core:sys/info"

import "../domain"

@(private)
read_system :: proc(allocator: runtime.Allocator) -> (system: domain.System) {
	context.allocator = allocator
	system.arch = fmt.aprint(ODIN_ARCH)
	if version, ok := si.os_version(allocator); ok {
		system.os = version.full
		system.os_release = version.release
		system.kernel = fmt.aprintf("%d.%d.%d", version.kernel.major, version.kernel.minor, version.kernel.patch)
	} else {
		system.os = fmt.aprint(ODIN_OS)
	}
	system.cpu = strings.clone(strings.trim_space(si.cpu_name()))
	system.cores, system.threads, _ = si.cpu_core_count()
	system.ram, _, _, _, _ = si.ram_stats()
	system.ram_free = i64(available_memory())
	system.gpus = gpus()
	return
}

@(private)
system_threads :: proc() -> int {
	_, threads, ok := si.cpu_core_count()
	return ok ? threads : 1
}
