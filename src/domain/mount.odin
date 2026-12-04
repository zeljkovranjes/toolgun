package domain

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

// A mount, from a line of /proc/self/mountinfo.
Mount :: struct {
	// The device's major:minor, which names its udev record (/run/udev/data/b<device>).
	device:     string,
	mountpoint: string,
	fstype:     string,
	source:     string,
	options:    string,
}

// The mounts of /proc/self/mountinfo, in its order: a later mount on the same
// point hides an earlier one. Spaces and other characters come escaped (\040).
parse_mountinfo :: proc(text: string, allocator := context.allocator) -> []Mount {
	mounts := make([dynamic]Mount, allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.fields(line, context.temp_allocator)
		// id parent major:minor root mountpoint options [optional...] - type source super
		dash := -1
		for field, i in fields {
			if i >= 6 && field == "-" {
				dash = i
				break
			}
		}
		if dash < 0 || len(fields) < dash + 3 {
			continue
		}
		append(&mounts, Mount{device = strings.clone(fields[2], allocator), mountpoint = unescape_octal(fields[4], allocator), fstype = strings.clone(fields[dash + 1], allocator), source = unescape_octal(fields[dash + 2], allocator), options = strings.clone(fields[dash + 3] if len(fields) > dash + 3 else "", allocator)})
	}
	return mounts[:]
}

// \040, \011, \012 and \134 as the characters they stand for: how mountinfo
// and fstab write spaces, tabs, newlines and backslashes.
@(private = "file")
unescape_octal :: proc(text: string, allocator := context.allocator) -> string {
	if strings.index_byte(text, '\\') < 0 {
		return strings.clone(text, allocator)
	}
	b := strings.builder_make(allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\\' && i + 3 < len(text) && is_octal(text[i + 1]) && is_octal(text[i + 2]) && is_octal(text[i + 3]) {
			strings.write_byte(&b, (text[i + 1] - '0') * 64 + (text[i + 2] - '0') * 8 + (text[i + 3] - '0'))
			i += 3
			continue
		}
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

@(private = "file")
is_octal :: proc(c: u8) -> bool {
	return c >= '0' && c <= '7'
}

// The mount a path (with its links resolved) is on: the one with the longest
// mountpoint that holds it, the latest of those on the same point.
mount_of :: proc(mounts: []Mount, path: string) -> (mount: Mount, found: bool) {
	best := -1
	for m in mounts {
		holds := m.mountpoint == "/" || path == m.mountpoint || strings.has_prefix(path, m.mountpoint) && len(path) > len(m.mountpoint) && path[len(m.mountpoint)] == '/'
		if holds && len(m.mountpoint) >= best {
			mount, best = m, len(m.mountpoint)
		}
	}
	return mount, best >= 0
}

// What udev knows of a block device, from /run/udev/data/b<major:minor>.
Volume :: struct {
	fs_type: string,
	uuid:    string,
	label:   string,
}

parse_udev_data :: proc(text: string) -> (volume: Volume) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		switch {
		case strings.has_prefix(line, "E:ID_FS_TYPE="):
			volume.fs_type = line[len("E:ID_FS_TYPE="):]
		case strings.has_prefix(line, "E:ID_FS_UUID="):
			volume.uuid = line[len("E:ID_FS_UUID="):]
		case strings.has_prefix(line, "E:ID_FS_LABEL="):
			volume.label = line[len("E:ID_FS_LABEL="):]
		}
	}
	return
}

// An NTFS volume mounted with ntfs-3g: a FUSE file system, served by one
// program, which Wine's many small file operations make 10–30 times slower
// than the kernel's ntfs3 driver. ntfs-3g mounts as fuseblk (fuse.ntfs-3g
// when not on a block device); fuseblk is also exFAT's FUSE driver, so its
// volume type decides, or failing that the fstab line's type.
mount_is_slow_ntfs :: proc(mount: Mount, volume: Volume, fstab_type: string) -> bool {
	switch mount.fstype {
	case "fuse.ntfs-3g", "fuse.ntfs":
		return true
	case "fuseblk":
		if volume.fs_type != "" {
			return volume.fs_type == "ntfs"
		}
		return fstab_type == "ntfs-3g" || fstab_type == "ntfs" || fstab_type == "ntfs3"
	}
	return false
}

// Whether /proc/filesystems lists a file system the kernel has loaded or built in.
kernel_has_filesystem :: proc(proc_filesystems: string, name: string) -> bool {
	rest := proc_filesystems
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) > 0 && fields[len(fields) - 1] == name {
			return true
		}
	}
	return false
}

// Whether a kernel release (7.3.4-1-cachyos) is major.minor or newer.
kernel_at_least :: proc(release: string, major, minor: int) -> bool {
	parts := strings.split_n(release, ".", 3, context.temp_allocator)
	if len(parts) < 2 {
		return false
	}
	have_major, ok_major := strconv.parse_int(parts[0])
	digits := parts[1]
	for c, i in digits {
		if c < '0' || c > '9' {
			digits = digits[:i]
			break
		}
	}
	have_minor, ok_minor := strconv.parse_int(digits)
	if !ok_major || !ok_minor {
		return false
	}
	return have_major > major || have_major == major && have_minor >= minor
}

// A line of /etc/fstab: its number from 1, its text, and its fields.
Fstab_Entry :: struct {
	line:       int,
	text:       string,
	spec:       string,
	mountpoint: string,
	type:       string,
	options:    string,
}

parse_fstab :: proc(text: string, allocator := context.allocator) -> []Fstab_Entry {
	entries := make([dynamic]Fstab_Entry, allocator)
	rest := text
	number := 0
	for line in strings.split_lines_iterator(&rest) {
		number += 1
		trimmed := strings.trim_space(line)
		if trimmed == "" || trimmed[0] == '#' {
			continue
		}
		fields := strings.fields(trimmed, context.temp_allocator)
		if len(fields) < 3 {
			continue
		}
		append(&entries, Fstab_Entry{line = number, text = strings.clone(line, allocator), spec = unescape_octal(fields[0], allocator), mountpoint = unescape_octal(fields[1], allocator), type = strings.clone(fields[2], allocator), options = strings.clone(len(fields) > 3 ? fields[3] : "defaults", allocator)})
	}
	return entries[:]
}

// The fstab line of a mount: the one for its mountpoint, else one naming its
// volume by UUID, LABEL or device.
fstab_entry_for :: proc(entries: []Fstab_Entry, mount: Mount, volume: Volume) -> (entry: Fstab_Entry, found: bool) {
	for e in entries {
		if e.mountpoint == mount.mountpoint {
			return e, true
		}
	}
	for e in entries {
		switch {
		case volume.uuid != "" && strings.has_prefix(e.spec, "UUID=") && strings.equal_fold(e.spec[len("UUID="):], volume.uuid):
			return e, true
		case volume.uuid != "" && strings.has_prefix(e.spec, "/dev/disk/by-uuid/") && e.spec[len("/dev/disk/by-uuid/"):] == volume.uuid:
			return e, true
		case volume.label != "" && strings.has_prefix(e.spec, "LABEL=") && e.spec[len("LABEL="):] == volume.label:
			return e, true
		case volume.label != "" && strings.has_prefix(e.spec, "/dev/disk/by-label/") && e.spec[len("/dev/disk/by-label/"):] == volume.label:
			return e, true
		case e.spec == mount.source:
			return e, true
		}
	}
	return
}

// Mount options that are not the driver's: the kernel's and mount's own,
// which ntfs3 takes as ntfs-3g did.
@(private = "file")
GENERIC_OPTIONS :: [?]string{"defaults", "ro", "rw", "auto", "noauto", "user", "nouser", "users", "owner", "group", "exec", "noexec", "suid", "nosuid", "dev", "nodev", "sync", "async", "atime", "noatime", "relatime", "norelatime", "strictatime", "nostrictatime", "lazytime", "nolazytime", "diratime", "nodiratime", "dirsync", "nofail", "_netdev", "silent", "loud"}

// ntfs3's own options (Documentation/filesystems/ntfs3.rst) that take no value.
@(private = "file")
NTFS3_FLAGS :: [?]string{"discard", "sparse", "showmeta", "prealloc", "acl", "hide_dot_files", "nohidden", "sys_immutable", "nocase"}

// ntfs3's options that take a value, kept as they are.
@(private = "file")
NTFS3_VALUES :: [?]string{"uid", "gid", "umask", "fmask", "dmask", "iocharset"}

// An fstab line's options as ntfs3 takes them: the generic ones and those
// both drivers have kept, ntfs-3g's mapped to ntfs3's where it has the same
// (hide_hid_files is nohidden, locale is not needed with iocharset=utf8,
// windows_names is ntfs3's from Linux 6.2), and the rest dropped, each with
// why. windows_names: the kernel takes it.
ntfs3_options :: proc(options: string, windows_names: bool, allocator := context.allocator) -> (mapped: string, dropped: []string) {
	context.allocator = allocator
	kept := make([dynamic]string, context.temp_allocator)
	notes := make([dynamic]string)
	keep :: proc(kept: ^[dynamic]string, option: string) {
		if !slice.contains(kept[:], option) {
			append(kept, option)
		}
	}
	generic := GENERIC_OPTIONS
	flags := NTFS3_FLAGS
	values := NTFS3_VALUES
	rest := options
	for option in strings.split_iterator(&rest, ",") {
		if option == "" {
			continue
		}
		name, _, value := strings.partition(option, "=")
		switch {
		case slice.contains(generic[:], option), strings.has_prefix(option, "x-"), slice.contains([]string{"comment", "context", "fscontext", "defcontext", "rootcontext"}, name):
			keep(&kept, option)
		case slice.contains(flags[:], option), slice.contains(values[:], name) && value != "":
			keep(&kept, option)
		case option == "windows_names":
			if windows_names {
				keep(&kept, option)
			} else {
				append(&notes, "windows_names (ntfs3 has it from Linux 6.2)")
			}
		case option == "hide_hid_files":
			keep(&kept, "nohidden")
		case name == "nls" && value != "":
			keep(&kept, fmt.aprintf("iocharset=%s", value, allocator = context.temp_allocator))
		case option == "utf8":
			keep(&kept, "iocharset=utf8")
		case option == "big_writes":
			append(&notes, "big_writes (ntfs3 writes in large blocks anyway)")
		case name == "locale":
			append(&notes, fmt.aprintf("%s (ntfs3 names files in UTF-8)", option))
		case option == "remove_hiberfile":
			append(&notes, "remove_hiberfile (ntfs3 never deletes Windows' hibernation file: turn Fast Startup off in Windows)")
		case option == "permissions", option == "inherit":
			append(&notes, fmt.aprintf("%s (ntfs3 gives files the uid, gid and masks of the line; its acl option keeps POSIX ACLs)", option))
		case:
			append(&notes, fmt.aprintf("%s (an ntfs-3g option ntfs3 does not have)", option))
		}
	}
	if len(kept) == 0 {
		return "defaults", notes[:]
	}
	return strings.join(kept[:], ","), notes[:]
}

// An fstab line with its type and options replaced, the rest (fields, spacing,
// a comment after them) as it was.
fstab_line_with :: proc(entry: Fstab_Entry, type, options: string, allocator := context.allocator) -> string {
	starts: [dynamic]int
	ends: [dynamic]int
	starts.allocator = context.temp_allocator
	ends.allocator = context.temp_allocator
	text := entry.text
	for i := 0; i < len(text); {
		for i < len(text) && (text[i] == ' ' || text[i] == '\t') {
			i += 1
		}
		if i >= len(text) {
			break
		}
		append(&starts, i)
		for i < len(text) && text[i] != ' ' && text[i] != '\t' {
			i += 1
		}
		append(&ends, i)
	}
	if len(starts) < 3 {
		return strings.clone(text, allocator)
	}
	if len(starts) == 3 {
		return strings.concatenate({text[:starts[2]], type, " ", options, text[ends[2]:]}, allocator)
	}
	return strings.concatenate({text[:starts[2]], type, text[ends[2]:starts[3]], options, text[ends[3]:]}, allocator)
}

// A program that has a file or folder open under a path: an open file, its
// working folder, or a file it maps (a library, under Wine a DLL).
Holder :: struct {
	pid:     int,
	program: string,
	path:    string,
}

// The programs holding paths, by program: "sbox-dev.exe (pid 4242, 312
// files), fish (pid 77, 1 file)", the busiest first, at most limit of them.
holders_text :: proc(holders: []Holder, limit := 8, allocator := context.allocator) -> string {
	Count :: struct {
		pid:     int,
		program: string,
		files:   int,
	}
	counts := make([dynamic]Count, context.temp_allocator)
	outer: for h in holders {
		for &c in counts {
			if c.pid == h.pid {
				c.files += 1
				continue outer
			}
		}
		append(&counts, Count{h.pid, h.program, 1})
	}
	slice.sort_by(counts[:], proc(a, b: Count) -> bool {return a.files > b.files || a.files == b.files && a.pid < b.pid})
	b := strings.builder_make(allocator)
	for c, i in counts {
		if i == limit {
			fmt.sbprintf(&b, " and %d more", len(counts) - limit)
			break
		}
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%s (pid %d, %d %s)", c.program, c.pid, c.files, c.files == 1 ? "file" : "files")
	}
	return strings.to_string(b)
}

// Whether a path is a folder or inside it.
path_within :: proc(path, folder: string) -> bool {
	if folder == "/" {
		return strings.has_prefix(path, "/")
	}
	return path == folder || strings.has_prefix(path, folder) && len(path) > len(folder) && path[len(folder)] == '/'
}

// An ntfs-3g mount that holds s&box or projects toolgun knows.
Slow_Mount :: struct {
	mount:     Mount,
	volume:    Volume,
	// What is on it: "the s&box install (/x)", "the project bullshido (/y)".
	holds:     []string,
	// The project folders on it, which toolgun project move takes.
	projects:  []string,
	fstab:     Fstab_Entry,
	in_fstab:  bool,
	// Programs with files open under its mountpoint.
	holders:   []Holder,
	// Windows' hibernation file is at its root: Fast Startup or hibernation is on.
	hiberfile: bool,
}

// What the ntfs3 fix does: fstab lines rewritten, the volumes checked clean
// first, and the mountpoints mounted again now (nothing holds them).
Ntfs3_Fix :: struct {
	edits:     []Fstab_Edit,
	devices:   []string,
	remounts:  []string,
	// The device of each of remounts, for mounting it with ntfs-3g again
	// when ntfs3 cannot.
	sources:   []string,
	// What it says, one sentence a mount.
	text:      []string,
	// Mounts whose fstab line says ntfs3 already, held by programs.
	waiting:   []string,
	// Mounts it cannot fix: not in fstab, or no ntfs3 in the kernel.
	unfixable: []string,
}

Fstab_Edit :: struct {
	line: int,
	old:  string,
	new:  string,
}

// The fix for the slow mounts: each fstab line given type ntfs3 and options
// ntfs3 takes, and each mount nothing holds mounted again with it.
ntfs3_fix :: proc(mounts: []Slow_Mount, ntfs3: bool, windows_names: bool, backup: string, allocator := context.allocator) -> (fix: Ntfs3_Fix) {
	context.allocator = allocator
	edits := make([dynamic]Fstab_Edit)
	devices := make([dynamic]string)
	remounts := make([dynamic]string)
	sources := make([dynamic]string)
	text := make([dynamic]string)
	waiting := make([dynamic]string)
	unfixable := make([dynamic]string)
	for m in mounts {
		mp := m.mount.mountpoint
		switch {
		case !m.in_fstab:
			append(&unfixable, fmt.aprintf("%s is not in /etc/fstab (the desktop mounted it): add a line for it with type ntfs3, or move the projects", mp))
			continue
		case !ntfs3:
			append(&unfixable, fmt.aprintf("this kernel has no ntfs3 driver for %s", mp))
			continue
		}
		held := len(m.holders) > 0
		if m.fstab.type != "ntfs3" {
			options, dropped := ntfs3_options(m.fstab.options, windows_names)
			line := fstab_line_with(m.fstab, "ntfs3", options)
			append(&edits, Fstab_Edit{m.fstab.line, m.fstab.text, line})
			append(&devices, m.mount.source)
			sentence := fmt.aprintf("Change /etc/fstab line %d from \"%s\" to \"%s\" (backup %s)", m.fstab.line, m.fstab.text, line, backup)
			if len(dropped) > 0 {
				sentence = fmt.aprintf("%s, dropping %s", sentence, strings.join(dropped, "; ", context.temp_allocator))
			}
			if held {
				sentence = fmt.aprintf("%s; %s stays on ntfs-3g until the next boot, or until it is mounted again once nothing holds it (now: %s)", sentence, mp, holders_text(m.holders, 4, context.temp_allocator))
			} else {
				append(&remounts, mp)
				append(&sources, m.mount.source)
				sentence = fmt.aprintf("%s, then mount %s again with ntfs3", sentence, mp)
			}
			append(&text, sentence)
			continue
		}
		if held {
			append(&waiting, fmt.aprintf("/etc/fstab line %d already says ntfs3, but %s is still mounted with ntfs-3g until it is mounted again (the next boot); holding it: %s", m.fstab.line, mp, holders_text(m.holders, 8, context.temp_allocator)))
			continue
		}
		append(&devices, m.mount.source)
		append(&remounts, mp)
		append(&sources, m.mount.source)
		append(&text, fmt.aprintf("Mount %s again: /etc/fstab line %d says ntfs3 already and nothing holds it now", mp, m.fstab.line))
	}
	return {edits[:], devices[:], remounts[:], sources[:], text[:], waiting[:], unfixable[:]}
}

// The root script of the ntfs3 fix, run by sh -c with: the fstab path, the
// backup path, the number of edits, each edit's line, old and new text, the
// number of devices, each device, then each mountpoint to mount again with
// its device. It checks every fstab line is still what toolgun read and every
// volume is clean (ntfsinfo -m -f, read-only) before it changes anything; it
// backs fstab up and rewrites the lines in place. umount refuses a busy mount,
// which then waits for the next boot. A mountpoint it unmounts that ntfs3
// cannot mount, or mounts only read-only (a dirty volume), gets the old fstab
// and ntfs-3g back.
NTFS3_SCRIPT :: `set -eu
fstab=$1 backup=$2 edits=$3
shift 3
reload() { if [ "$(id -u)" = 0 ] && command -v systemctl >/dev/null 2>&1; then systemctl daemon-reload || true; fi; }
work=$(mktemp)
trap 'rm -f "$work" "$work.new"' EXIT
cat "$fstab" >"$work"
i=0
while [ "$i" -lt "$edits" ]; do
	if [ "$(sed -n "$1p" "$fstab")" != "$2" ]; then
		echo "toolgun: $fstab line $1 is no longer what toolgun read; nothing changed" >&2
		exit 1
	fi
	N=$1 L=$3 awk 'NR == ENVIRON["N"] + 0 { print ENVIRON["L"]; next } { print }' "$work" >"$work.new"
	cat "$work.new" >"$work"
	shift 3
	i=$((i + 1))
done
devices=$1
shift
i=0
while [ "$i" -lt "$devices" ]; do
	if command -v ntfsinfo >/dev/null 2>&1; then
		flags=$(ntfsinfo -m -f "$1" 2>/dev/null | grep -i 'volume flags' | head -n 1 || true)
		hex=$(printf '%s\n' "$flags" | grep -o '0x[0-9a-fA-F]*' | head -n 1 || true)
		case $flags in *DIRTY* | *dirty*) hex=0x1 ;; esac
		if [ -n "$hex" ] && [ $((hex & 1)) -ne 0 ]; then
			echo "toolgun: $1 is marked dirty ($flags): ntfs3 would mount it read-only. Start Windows and shut it down fully with Fast Startup off, or run ntfsfix -d $1; nothing changed" >&2
			exit 1
		fi
	else
		echo "toolgun: no ntfsinfo to check that $1 is clean; if ntfs3 mounts it read-only, it is dirty"
	fi
	shift
	i=$((i + 1))
done
if [ "$edits" -gt 0 ]; then
	cp -p "$fstab" "$backup"
	cat "$work" >"$fstab"
	echo "toolgun: changed $fstab; the old one is $backup"
	reload
fi
while [ "$#" -ge 2 ]; do
	mp=$1 dev=$2
	shift 2
	if ! umount "$mp"; then
		echo "toolgun: $mp is in use, so it stays on ntfs-3g until the next boot"
		continue
	fi
	if mount "$mp" && ! grep -q "^[^ ]* $mp [^ ]* ro[, ]" /proc/self/mounts; then
		echo "toolgun: $mp is mounted with ntfs3"
		continue
	fi
	echo "toolgun: ntfs3 did not mount $mp read-write (the volume may be dirty); putting ntfs-3g back" >&2
	umount "$mp" 2>/dev/null || true
	if [ "$edits" -gt 0 ]; then
		cat "$backup" >"$fstab"
		reload
		mount "$mp" || true
	else
		mount -t ntfs-3g -o "$(findmnt -s -n -o OPTIONS --target "$mp" 2>/dev/null || echo defaults)" "$dev" "$mp" || mount -t ntfs-3g "$dev" "$mp" || true
	fi
	exit 1
done
`

// The command that applies a fix as root: through pkexec, which asks for the
// password in the desktop's own dialog, or for the user to run with sudo.
ntfs3_fix_command :: proc(fix: Ntfs3_Fix, backup: string, root_program: string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	command := make([dynamic]string)
	append(&command, root_program, "/bin/sh", "-c", NTFS3_SCRIPT, "toolgun-ntfs3", "/etc/fstab", backup, fmt.aprint(len(fix.edits)))
	for edit in fix.edits {
		append(&command, fmt.aprint(edit.line), edit.old, edit.new)
	}
	append(&command, fmt.aprint(len(fix.devices)))
	append(&command, ..fix.devices)
	for mp, i in fix.remounts {
		append(&command, mp, fix.sources[i])
	}
	return command[:]
}

// Where the fstab backup goes: /etc/fstab.toolgun.<stamp>.bak.
fstab_backup_path :: proc(stamp: string, allocator := context.allocator) -> string {
	return strings.concatenate({"/etc/fstab.toolgun.", stamp, ".bak"}, allocator)
}
