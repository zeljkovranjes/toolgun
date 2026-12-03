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
