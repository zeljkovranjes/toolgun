package adapters

import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../usecases"

// AssetRipper (github.com/AssetRipper/AssetRipper), run headless as the
// Unity importer's reader of built games and asset bundles. Its release for
// this system is downloaded once into the tool folder; it serves its web
// API on a free local port, loads the input and exports it as a Unity
// project, then is stopped. Requests go through curl, as toolgun's other
// web calls do, and the archive is unpacked with the system's tar.

@(private = "file")
ASSETRIPPER_VERSION :: "2.0.0"

@(private = "file")
NULL_DEVICE :: "NUL" when ODIN_OS == .Windows else "/dev/null"

@(private = "file")
assetripper_archive :: proc() -> (name: string, ok: bool) {
	arch := ODIN_ARCH == .arm64 ? "arm64" : "x64"
	when ODIN_OS == .Windows {
		return fmt.tprintf("AssetRipper_win_%s.zip", arch), true
	} else when ODIN_OS == .Darwin {
		return fmt.tprintf("AssetRipper_mac_%s.tar.xz", arch), true
	} else when ODIN_OS == .Linux {
		return fmt.tprintf("AssetRipper_linux_%s.tar.xz", arch), true
	}
	return "", false
}

@(private = "file")
assetripper_program :: proc(folder: string) -> string {
	when ODIN_OS == .Windows {
		path, _ := filepath.join({folder, "AssetRipper.GUI.Free.exe"}, context.temp_allocator)
		return path
	} else {
		path, _ := filepath.join({folder, "AssetRipper.GUI.Free"}, context.temp_allocator)
		return path
	}
}

// Runs a command to its end; its output (both streams) and whether it worked.
@(private = "file")
run_quiet :: proc(command: []string) -> (output: string, ok: bool) {
	r, w, err := os.pipe()
	if err != nil {
		return os.error_string(err), false
	}
	process, start_err := os.process_start({command = command, stdout = w, stderr = w})
	os.close(w)
	if start_err != nil {
		os.close(r)
		return os.error_string(start_err), false
	}
	data, _ := os.read_entire_file(r, context.temp_allocator)
	os.close(r)
	state, wait_err := os.process_wait(process)
	return string(data), wait_err == nil && state.success
}

@(private = "file")
install_assetripper :: proc(folder: string) -> (program: string, error: string) {
	program = assetripper_program(folder)
	if os.exists(program) {
		return program, ""
	}
	archive, ok := assetripper_archive()
	if !ok {
		return "", "AssetRipper has no release for this system"
	}
	_ = os.make_directory_all(folder)
	url := fmt.tprintf("https://github.com/AssetRipper/AssetRipper/releases/download/%s/%s", ASSETRIPPER_VERSION, archive)
	file, _ := filepath.join({folder, archive}, context.temp_allocator)
	if output, done := run_quiet({"curl", "--silent", "--show-error", "--fail", "--location", "--connect-timeout", "30", "--max-time", "1800", "--header", "User-Agent: toolgun", "--output", file, url}); !done {
		return "", fmt.aprintf("downloading AssetRipper from %s: %s", url, strings.trim_space(output))
	}
	defer _ = os.remove(file)
	if output, done := run_quiet({"tar", "-xf", file, "-C", folder}); !done {
		return "", fmt.aprintf("unpacking %s: %s", file, strings.trim_space(output))
	}
	if !os.exists(program) {
		return "", fmt.aprintf("AssetRipper's archive has no %s", filepath.base(program))
	}
	return program, ""
}

// A port no one listens on, for AssetRipper's server.
@(private = "file")
free_port :: proc() -> int {
	socket, err := net.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		return 38400 + os.get_pid() % 1000
	}
	defer net.close(socket)
	endpoint, info_err := net.bound_endpoint(socket)
	if info_err != nil {
		return 38400 + os.get_pid() % 1000
	}
	return endpoint.port
}

// POSTs form fields; the HTTP status ("302" when AssetRipper redirects
// after a command).
@(private = "file")
post_form :: proc(url: string, fields: []string, max_seconds: int) -> (status: string, ok: bool) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, "curl", "--silent", "--output", NULL_DEVICE, "--write-out", "%{http_code}", "--max-time", fmt.tprint(max_seconds), "-X", "POST")
	for f in fields {
		append(&command, "--data-urlencode", f)
	}
	append(&command, url)
	output, done := run_quiet(command[:])
	return strings.trim_space(output), done
}

@(private)
assetripper_export :: proc(tool_folder: string, inputs: []string, out: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (error: string) {
	say :: proc(on_line: usecases.Line_Handler, text: string) {
		if on_line.procedure != nil {
			on_line.procedure(on_line.data, text)
		}
	}
	program, install_error := install_assetripper(tool_folder)
	if install_error != "" {
		return install_error
	}
	_ = os.make_directory_all(out)
	port := free_port()
	log, _ := filepath.join({out, "assetripper.log"}, context.temp_allocator)
	process, start_err := os.process_start({command = {program, "--headless", "--port", fmt.tprint(port), "--log-path", log}, working_dir = tool_folder})
	if start_err != nil {
		return fmt.aprintf("could not start AssetRipper: %s", os.error_string(start_err))
	}
	defer {
		_ = os.process_kill(process)
		_, _ = os.process_wait(process, 5 * time.Second)
	}
	base := fmt.tprintf("http://127.0.0.1:%d", port)
	ready := false
	for _ in 0 ..< 300 {
		if usecases.progress_cancelled(progress) {
			return "Cancelled"
		}
		if output, done := run_quiet({"curl", "--silent", "--output", NULL_DEVICE, "--max-time", "2", base}); done {
			_ = output
			ready = true
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	if !ready {
		return "AssetRipper did not start (its server never answered)"
	}
	say(on_line, fmt.tprintf("AssetRipper %s on port %d", ASSETRIPPER_VERSION, port))
	// Settings: no scripts (only names are needed), prefabs rebuilt from
	// scenes, static batches split back into meshes, PNG images. Its booleans
	// are on when present.
	settings := []string{"ScriptContentLevel=Level0", "ScriptExportMode=DllExportWithoutRenaming", "EnablePrefabOutlining=on", "EnableStaticMeshSeparation=on", "ImageExportFormat=Png", "ShaderExportMode=Dummy", "BundledAssetsExportMode=DirectExport"}
	if _, done := post_form(strings.concatenate({base, "/Settings/Update"}, context.temp_allocator), settings, 30); !done {
		return "AssetRipper refused its settings"
	}
	for input in inputs {
		command := os.is_dir(input) ? "/LoadFolder" : "/LoadFile"
		say(on_line, fmt.tprintf("loading %s", input))
		status, done := post_form(strings.concatenate({base, command}, context.temp_allocator), {strings.concatenate({"Path=", input}, context.temp_allocator)}, 3600)
		if !done || (status != "302" && status != "200") {
			return fmt.aprintf("AssetRipper could not load %s (HTTP %s); see %s", input, status, log)
		}
	}
	say(on_line, "exporting a Unity project")
	status, done := post_form(strings.concatenate({base, "/Export/UnityProject"}, context.temp_allocator), {strings.concatenate({"Path=", out}, context.temp_allocator), "CreateSubfolder=false"}, 3600)
	if !done || (status != "302" && status != "200") {
		return fmt.aprintf("AssetRipper could not export (HTTP %s); see %s", status, log)
	}
	if text, read_err := os.read_entire_file(log, context.temp_allocator); read_err == nil {
		rest := string(text)
		for line in strings.split_lines_iterator(&rest) {
			if strings.contains(line, "Error") || strings.contains(line, "Finished") {
				say(on_line, line)
			}
		}
	}
	return ""
}
