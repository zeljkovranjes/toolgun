package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"

// The mounts of this process's view, from /proc/self/mountinfo; none off Linux.
@(private)
read_mounts :: proc(s: Services, allocator := context.allocator) -> []domain.Mount {
	when ODIN_OS != .Linux {
		return nil
	}
	data, ok := s.files.read_file("/proc/self/mountinfo", context.temp_allocator)
	if !ok {
		return nil
	}
	return domain.parse_mountinfo(string(data), allocator)
}

// What udev knows of a mount's block device: its file system, UUID and label.
@(private)
mount_volume :: proc(s: Services, mount: domain.Mount, allocator := context.allocator) -> domain.Volume {
	data, ok := s.files.read_file(strings.concatenate({"/run/udev/data/b", mount.device}, context.temp_allocator), allocator)
	if !ok {
		return {}
	}
	return domain.parse_udev_data(string(data))
}

// The mount a path is on, and whether it is a slow (ntfs-3g) one.
@(private)
path_mount :: proc(s: Services, mounts: []domain.Mount, fstab: []domain.Fstab_Entry, path: string) -> (mount: domain.Mount, slow: bool, found: bool) {
	real := s.files.absolute_path(path, context.temp_allocator)
	mount, found = domain.mount_of(mounts, real)
	if !found {
		return
	}
	volume := mount_volume(s, mount, context.temp_allocator)
	entry, in_fstab := domain.fstab_entry_for(fstab, mount, volume)
	return mount, domain.mount_is_slow_ntfs(mount, volume, in_fstab ? entry.type : ""), true
}

// The ntfs-3g mounts the install and toolgun's recent projects are on, what
// each holds and who holds it, and what the ntfs3 fix needs to know.
@(private)
slow_mount_facts :: proc(s: Services, f: ^domain.Setup_Facts) {
	mounts := read_mounts(s)
	if len(mounts) == 0 {
		return
	}
	fstab_data, _ := s.files.read_file("/etc/fstab", context.temp_allocator)
	fstab := domain.parse_fstab(string(fstab_data))

	Known :: struct {
		path:    string,
		text:    string,
		project: bool,
	}
	known := make([dynamic]Known, context.temp_allocator)
	if engine, has := f.engine.?; has {
		append(&known, Known{engine.path, fmt.aprintf("the s&box install (%s)", engine.path), false})
	}
	for sbproj in recent_projects(s, context.temp_allocator) {
		folder := strings.clone(filepath.dir(sbproj))
		if s.files.kind(folder) != .Directory {
			continue
		}
		append(&known, Known{folder, fmt.aprintf("the project %s (%s)", filepath.base(folder), folder), true})
	}

	slow := make([dynamic]domain.Slow_Mount)
	holds := make([dynamic][dynamic]string, context.temp_allocator)
	projects := make([dynamic][dynamic]string, context.temp_allocator)
	outer: for k in known {
		real := s.files.absolute_path(k.path, context.temp_allocator)
		mount, found := domain.mount_of(mounts, real)
		if !found {
			continue
		}
		index := -1
		for m, i in slow {
			if m.mount.mountpoint == mount.mountpoint {
				index = i
			}
		}
		if index < 0 {
			volume := mount_volume(s, mount)
			entry, in_fstab := domain.fstab_entry_for(fstab, mount, volume)
			if !domain.mount_is_slow_ntfs(mount, volume, in_fstab ? entry.type : "") {
				continue outer
			}
			append(&slow, domain.Slow_Mount{mount = mount, volume = volume, fstab = entry, in_fstab = in_fstab})
			append(&holds, make([dynamic]string, context.temp_allocator))
			append(&projects, make([dynamic]string, context.temp_allocator))
			index = len(slow) - 1
		}
		append(&holds[index], k.text)
		if k.project {
			append(&projects[index], k.path)
		}
	}
	if len(slow) == 0 {
		return
	}
	for &m, i in slow {
		m.holds = clone_list(holds[i][:])
		m.projects = clone_list(projects[i][:])
		m.holders, _ = s.processes.holders({m.mount.mountpoint}, context.allocator)
		m.hiberfile = s.files.kind(join({m.mount.mountpoint, "hiberfil.sys"}, context.temp_allocator)) == .File
	}
	f.slow_mounts = slow[:]

	release_data, _ := s.files.read_file("/proc/sys/kernel/osrelease", context.temp_allocator)
	release := strings.trim_space(string(release_data))
	filesystems, _ := s.files.read_file("/proc/filesystems", context.temp_allocator)
	// Built in or loaded shows in /proc/filesystems; a module not yet loaded
	// is in the release's modules folder, and mount loads it.
	f.ntfs3 = domain.kernel_has_filesystem(string(filesystems), "ntfs3") || s.files.kind(join({"/lib/modules", release, "kernel", "fs", "ntfs3"}, context.temp_allocator)) == .Directory
	f.windows_names = domain.kernel_at_least(release, 6, 2)
	if pkexec := find_program(s, "pkexec"); pkexec != "" {
		_, x11 := s.env.get("DISPLAY", context.temp_allocator)
		_, wayland := s.env.get("WAYLAND_DISPLAY", context.temp_allocator)
		if x11 || wayland {
			f.root_program = pkexec
		}
	}
	f.stamp = domain.file_stamp(time.now())
}

@(private = "file")
clone_list :: proc(list: []string) -> []string {
	out := make([]string, len(list))
	copy(out, list)
	return out
}
