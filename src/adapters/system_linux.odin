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
