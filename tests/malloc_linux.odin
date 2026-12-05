package tests

import "core:c"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	mallopt :: proc(param: c.int, value: c.int) -> c.int ---
}

// glibc's M_MMAP_THRESHOLD.
@(private = "file")
M_MMAP_THRESHOLD :: -3

// The test runner runs a test per core, and glibc keeps what a thread frees
// in that thread's arena: once a big buffer (an image, a mesh, a clip) is
// freed, glibc raises its mmap threshold past it, so the next ones come from
// the arenas and stay there. Sixteen threads then held 7 GB at the peak, at
// the VM's 8 GB job limit; with the threshold fixed at glibc's default (big
// buffers mapped, and given back when freed) the suite peaks at 4.5 GB in
// the same time.
@(init, private = "file")
map_big_buffers :: proc "contextless" () {
	mallopt(M_MMAP_THRESHOLD, 128 * 1024)
}
