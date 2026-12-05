#+build !linux
package adapters

import "core:fmt"
import si "core:sys/info"

// GPUs from core:sys/info, which reads them from the registry on Windows and
// lists none elsewhere yet.
@(private)
gpus :: proc() -> []string {
	list: [dynamic]string
	it: si.GPU_Iterator
	for gpu in si.iterate_gpus(&it) {
		append(&list, fmt.aprintf("%s (driver %s, %.1f GiB)", gpu.model, gpu.driver, f64(gpu.vram) / (1 << 30)))
	}
	return list[:]
}

// Lets freed large blocks go back to the system: the allocators elsewhere
// already do.
memory_return_freed :: proc() {}

// The memory this process can still take: Windows' available physical
// memory; macOS reports only its total, of which half is taken as free.
@(private)
available_memory :: proc() -> u64 {
	total, free, _, _, ok := si.ram_stats()
	if !ok {
		return 0
	}
	if free > 0 {
		return u64(free)
	}
	return u64(max(total, 0)) / 2
}
