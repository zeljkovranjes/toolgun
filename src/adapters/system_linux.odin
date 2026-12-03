package adapters

import "core:fmt"
import "core:os"
import "core:strings"

// GPUs from the kernel's DRM devices: the driver and PCI vendor:device id of
// each card, read from sysfs without spawning lspci.
@(private)
gpus :: proc() -> []string {
	list: [dynamic]string
	for i in 0 ..< 16 {
		path := fmt.tprintf("/sys/class/drm/card%d/device/uevent", i)
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			continue
		}
		driver, pci_id: string
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			key, _, value := strings.partition(line, "=")
			switch key {
			case "DRIVER":
				driver = value
			case "PCI_ID":
				pci_id = value
			}
		}
		append(&list, fmt.aprintf("%s %s", driver, pci_id))
	}
	return list[:]
}

foreign import libc "system:c"

@(default_calling_convention = "c", private = "file")
foreign libc {
	mallopt :: proc(param, value: i32) -> i32 ---
}

// Lets freed large blocks go back to the system. glibc raises its mmap
// threshold up to 32 MB as large blocks are freed, after which such blocks
// come from heaps that keep their pages; the rigger allocates and frees
// arrays of that size in every pass, and a fixed threshold cuts its
// resident peak by a third. Call once at startup.
memory_return_freed :: proc() {
	M_TRIM_THRESHOLD :: -1
	M_MMAP_THRESHOLD :: -3
	mallopt(M_MMAP_THRESHOLD, 256 << 10)
	mallopt(M_TRIM_THRESHOLD, 4 << 20)
}
