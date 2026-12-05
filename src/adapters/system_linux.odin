package adapters

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import si "core:sys/info"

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

// The memory this process can still take: MemAvailable, or less where a
// cgroup on the way up from this process's own (a container, a systemd
// scope's MemoryMax) has less room under its limit. A cgroup's usage counts
// its page cache, so its inactive file pages (reclaimed first) are left out,
// as container runtimes do.
@(private)
available_memory :: proc() -> u64 {
	total, free, _, _, ok := si.ram_stats()
	if !ok || free <= 0 {
		return 0
	}
	room := u64(free)
	data, err := os.read_entire_file("/proc/self/cgroup", context.temp_allocator)
	if err != nil {
		return room
	}
	number :: proc(path: string) -> (n: u64, ok: bool) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			return 0, false
		}
		return strconv.parse_u64(strings.trim_space(string(data)))
	}
	inactive_file :: proc(stat_path, key: string) -> u64 {
		data, err := os.read_entire_file(stat_path, context.temp_allocator)
		if err != nil {
			return 0
		}
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			name, _, value := strings.partition(line, " ")
			if name == key {
				n, _ := strconv.parse_u64(value)
				return n
			}
		}
		return 0
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		// "0::/path" (v2) or "N:memory,...:/path" (v1).
		id, _, rest := strings.partition(line, ":")
		controllers, _, path := strings.partition(rest, ":")
		v2 := id == "0" && controllers == ""
		v1 := false
		for c in strings.split(controllers, ",", context.temp_allocator) {
			if c == "memory" {
				v1 = true
			}
		}
		if !v2 && !v1 {
			continue
		}
		root := v2 ? "/sys/fs/cgroup" : "/sys/fs/cgroup/memory"
		limit_file := v2 ? "memory.max" : "memory.limit_in_bytes"
		usage_file := v2 ? "memory.current" : "memory.usage_in_bytes"
		inactive_key := v2 ? "inactive_file" : "total_inactive_file"
		p := path
		for {
			dir := strings.concatenate({root, p == "/" ? "" : p}, context.temp_allocator)
			// "max" (no limit) does not parse; a v1 group without one says
			// a number past the machine's memory.
			if limit, has := number(fmt.tprintf("%s/%s", dir, limit_file)); has && limit < u64(total) {
				usage, _ := number(fmt.tprintf("%s/%s", dir, usage_file))
				usage -= min(usage, inactive_file(fmt.tprintf("%s/memory.stat", dir), inactive_key))
				room = min(room, limit - min(limit, usage))
			}
			if p == "/" || p == "" {
				break
			}
			slash := strings.last_index_byte(p, '/')
			p = slash <= 0 ? "/" : p[:slash]
		}
	}
	return room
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
