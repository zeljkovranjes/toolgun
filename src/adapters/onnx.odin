// The hand model on ONNX Runtime: its pinned files downloaded and checked on
// first use, and a binding to the small part of ONNX Runtime's C API that runs
// it. The library is loaded at run time, so toolgun runs without it.
package adapters

import "core:archive/zip"
import "core:crypto/sha2"
import "core:dynlib"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:unicode/utf16"

import "../domain"

// Wide paths for CreateSession on Windows.
_ :: utf16

// Downloads what is missing into folder, checks every file's SHA-256 and
// opens the model. error says why there is no model.
@(private)
load_hand_model :: proc(folder: string) -> (model: domain.Hand_Landmark_Model, error: string) {
	asset, pinned := domain.ort_asset(fmt.tprint(ODIN_OS), fmt.tprint(ODIN_ARCH))
	if !pinned {
		return {}, fmt.aprintf("no ONNX Runtime is pinned for %v %v", ODIN_OS, ODIN_ARCH)
	}
	if os.make_directory_all(folder) != nil && !os.is_dir(folder) {
		return {}, fmt.aprintf("cannot make %s", folder)
	}
	model_path := join_path(folder, domain.HAND_MODEL_FILE)
	runtime_path := join_path(folder, asset.library)
	if e := download_checked(domain.HAND_MODEL_URL, model_path, domain.HAND_MODEL_SHA256); e != "" {
		return {}, e
	}
	if !file_has_sha256(runtime_path, asset.library_sha256) {
		archive := join_path(folder, asset.archive)
		if e := download_checked(asset.url, archive, asset.archive_sha256); e != "" {
			return {}, e
		}
		e := unpack_runtime(archive, folder, asset)
		_ = os.remove(archive)
		if e != "" {
			return {}, e
		}
	}
	if !file_has_sha256(runtime_path, asset.library_sha256) || !file_has_sha256(model_path, domain.HAND_MODEL_SHA256) {
		return {}, "hand inference asset checksum mismatch"
	}
	return open_hand_model(runtime_path, model_path)
}

@(private = "file")
join_path :: proc(folder, name: string) -> string {
	path, _ := os.join_path({folder, name}, context.temp_allocator)
	return path
}

// A file next to path that no other download or toolgun writes.
@(private = "file")
temporary_path :: proc(path: string) -> string {
	@(static) counter: int
	return fmt.tprintf("%s.%d-%d.tmp", path, os.get_pid(), sync.atomic_add(&counter, 1))
}

// Whether the file at path exists with this SHA-256, read in blocks.
@(private)
file_has_sha256 :: proc(path, expected: string) -> bool {
	file, err := os.open(path)
	if err != nil {
		return false
	}
	defer os.close(file)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	block := make([]byte, 1 << 20, context.temp_allocator)
	for {
		n, read_err := os.read(file, block)
		if n > 0 {
			sha2.update(&ctx, block[:n])
		}
		if read_err == .EOF || (read_err == nil && n == 0) {
			break
		}
		if read_err != nil {
			return false
		}
	}
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.final(&ctx, digest[:])
	text := hex.encode(digest[:], context.temp_allocator)
	return strings.equal_fold(string(text), expected)
}

// Downloads url to path through curl unless path already has the hash; the
// file only takes path's place once its hash matches. A download that moves
// under 1 kB/s for 30 s stops; a slow one that keeps moving does not.
@(private = "file")
download_checked :: proc(url, path, sha256: string) -> (error: string) {
	if file_has_sha256(path, sha256) {
		return ""
	}
	temporary := temporary_path(path)
	defer _ = os.remove(temporary)
	stderr_r, stderr_w, pipe_err := os.pipe()
	if pipe_err != nil {
		return fmt.aprintf("could not start curl: %s", os.error_string(pipe_err))
	}
	command := []string{"curl", "--silent", "--show-error", "--fail", "--location", "--connect-timeout", "30", "--speed-limit", "1024", "--speed-time", "30", "--max-time", "1800", "--header", "User-Agent: toolgun", "--output", temporary, url}
	process, start_err := os.process_start({command = command, stderr = stderr_w})
	os.close(stderr_w)
	if start_err != nil {
		os.close(stderr_r)
		return fmt.aprintf("could not start curl: %s", os.error_string(start_err))
	}
	message, _ := os.read_entire_file(stderr_r, context.temp_allocator)
	os.close(stderr_r)
	state, wait_err := os.process_wait(process)
	if wait_err != nil || !state.success {
		text := strings.trim_space(string(message))
		if text == "" {
			text = fmt.tprintf("curl exited with %d", state.exit_code)
		}
		return fmt.aprintf("downloading %s: %s", url, text)
	}
	if !file_has_sha256(temporary, sha256) {
		return fmt.aprintf("hand inference download checksum mismatch: %s", url)
	}
	if os.rename(temporary, path) != nil {
		return fmt.aprintf("cannot write %s", path)
	}
	return ""
}

// Unpacks the library, its licence and notices from the wheel into folder;
// the library only takes its place once its hash matches.
@(private = "file")
unpack_runtime :: proc(archive, folder: string, asset: domain.Ort_Asset) -> (error: string) {
	r: zip.Reader
	if err := zip.open(&r, archive, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("cannot open %s: %v", archive, err)
	}
	defer zip.close(&r)
	members := [3]string{asset.member, asset.license, asset.notices}
	names := [3]string{asset.library, "LICENSE", "ThirdPartyNotices.txt"}
	for member, i in members {
		fi, find_err := zip.find(&r, member)
		if find_err != nil {
			return "missing runtime asset"
		}
		destination := join_path(folder, names[i])
		temporary := temporary_path(destination)
		file, open_err := os.open(temporary, {.Write, .Create, .Trunc}, os.Permissions_Default_File)
		if open_err != nil {
			return fmt.aprintf("cannot write %s", temporary)
		}
		err := zip.extract(&r, fi.handle, os.to_stream(file))
		os.close(file)
		ok := err == nil && (i != 0 || file_has_sha256(temporary, asset.library_sha256))
		if ok && os.rename(temporary, destination) != nil {
			ok = false
		}
		if !ok {
			_ = os.remove(temporary)
			return err != nil ? fmt.aprintf("cannot unpack %s: %v", member, err) : "runtime checksum mismatch"
		}
	}
	return ""
}

// ONNX Runtime's C API: offsets of the OrtApi function table, API version 23
// (onnxruntime_c_api.h of v1.23.2), checked against the library's own table.
@(private = "file")
Ort :: enum {
	GetErrorMessage                = 2,
	CreateEnv                      = 3,
	DisableTelemetryEvents         = 6,
	CreateSession                  = 7,
	Run                            = 9,
	CreateSessionOptions           = 10,
	SetIntraOpNumThreads           = 24,
	SessionGetInputCount           = 30,
	SessionGetOutputCount          = 31,
	SessionGetInputName            = 36,
	SessionGetOutputName           = 37,
	CreateTensorWithDataAsOrtValue = 49,
	GetTensorMutableData           = 51,
	GetTensorShapeElementCount     = 64,
	GetTensorTypeAndShape          = 65,
	CreateCpuMemoryInfo            = 69,
	AllocatorFree                  = 76,
	GetAllocatorWithDefaultOptions = 78,
	ReleaseEnv                     = 92,
	ReleaseStatus                  = 93,
	ReleaseMemoryInfo              = 94,
	ReleaseSession                 = 95,
	ReleaseValue                   = 96,
	ReleaseTensorTypeAndShapeInfo  = 99,
	ReleaseSessionOptions          = 100,
}

@(private = "file")
Status :: rawptr

@(private = "file")
Ort_Api_Base :: struct {
	get_api:     proc "system" (version: u32) -> [^]rawptr,
	get_version: proc "system" () -> cstring,
}

@(private = "file")
Get_Error_Message :: proc "system" (status: Status) -> cstring
@(private = "file")
Create_Env :: proc "system" (level: i32, name: cstring, env: ^rawptr) -> Status
@(private = "file")
Unary :: proc "system" (value: rawptr) -> Status
@(private = "file")
Create :: proc "system" (value: ^rawptr) -> Status
@(private = "file")
Set_Int :: proc "system" (value: rawptr, number: i32) -> Status
@(private = "file")
New_Session :: proc "system" (env: rawptr, path: rawptr, options: rawptr, session: ^rawptr) -> Status
@(private = "file")
Count :: proc "system" (value: rawptr, count: ^uint) -> Status
@(private = "file")
Name :: proc "system" (session: rawptr, index: uint, allocator: rawptr, name: ^cstring) -> Status
@(private = "file")
Free :: proc "system" (allocator: rawptr, memory: rawptr) -> Status
@(private = "file")
Memory_Info :: proc "system" (allocator, kind: i32, value: ^rawptr) -> Status
@(private = "file")
Tensor :: proc "system" (info: rawptr, data: rawptr, length: uint, shape: [^]i64, dimensions: uint, type: i32, value: ^rawptr) -> Status
@(private = "file")
Run :: proc "system" (session, options: rawptr, names: [^]cstring, values: [^]rawptr, count: uint, outputs: [^]cstring, output_count: uint, results: [^]rawptr) -> Status
@(private = "file")
Get_Pointer :: proc "system" (value: rawptr, pointer: ^rawptr) -> Status
@(private = "file")
Release :: proc "system" (value: rawptr)

@(private = "file")
ORT_LOGGING_LEVEL_ERROR :: 3
@(private = "file")
ORT_ARENA_ALLOCATOR :: 1
@(private = "file")
ORT_MEM_TYPE_DEFAULT :: 0
@(private = "file")
ONNX_FLOAT :: 1

// An open hand model: one session that several threads run at once.
@(private = "file")
Native_Hand_Model :: struct {
	library:      dynlib.Library,
	api:          [^]rawptr,
	env:          rawptr,
	session:      rawptr,
	memory_info:  rawptr,
	input_names:  [1]cstring,
	output_names: [4]cstring,
}

@(private = "file")
fn :: #force_inline proc(m: ^Native_Hand_Model, $T: typeid, index: Ort) -> T {
	return cast(T)m.api[int(index)]
}

// The status's message, released; "" for success.
@(private = "file")
check :: proc(m: ^Native_Hand_Model, status: Status) -> string {
	if status == nil {
		return ""
	}
	message := fn(m, Get_Error_Message, .GetErrorMessage)(status)
	text := message == nil ? "native inference failed" : strings.clone_from_cstring(message)
	fn(m, Release, .ReleaseStatus)(status)
	return text
}

// Opens the model at model_path with the ONNX Runtime library at library_path.
@(private)
open_hand_model :: proc(library_path, model_path: string) -> (model: domain.Hand_Landmark_Model, error: string) {
	when size_of(rawptr) != 8 {
		return {}, "the hand model needs a 64-bit toolgun"
	}
	m := new(Native_Hand_Model)
	defer if error != "" {
		release_native(m)
	}
	library, loaded := dynlib.load_library(library_path)
	if !loaded {
		return {}, fmt.aprintf("cannot load %s: %s", library_path, dynlib.last_error())
	}
	m.library = library
	base_proc, found := dynlib.symbol_address(library, "OrtGetApiBase")
	if !found {
		return {}, "not an ONNX Runtime library"
	}
	base := (cast(proc "system" () -> ^Ort_Api_Base)base_proc)()
	m.api = base.get_api(domain.ORT_API_VERSION)
	if m.api == nil {
		return {}, "unsupported ONNX Runtime API"
	}
	if e := check(m, fn(m, Create_Env, .CreateEnv)(ORT_LOGGING_LEVEL_ERROR, "toolgun", &m.env)); e != "" {
		return {}, e
	}
	if e := check(m, fn(m, Unary, .DisableTelemetryEvents)(m.env)); e != "" {
		return {}, e
	}
	options: rawptr
	if e := check(m, fn(m, Create, .CreateSessionOptions)(&options)); e != "" {
		return {}, e
	}
	// One thread per run: the rigger runs every view at once instead.
	e := check(m, fn(m, Set_Int, .SetIntraOpNumThreads)(options, 1))
	if e == "" {
		path: rawptr
		when ODIN_OS == .Windows {
			wide := make([]u16, len(model_path) + 1, context.temp_allocator)
			wide[utf16.encode_string(wide, model_path)] = 0
			path = raw_data(wide)
		} else {
			path = rawptr(strings.clone_to_cstring(model_path, context.temp_allocator))
		}
		e = check(m, fn(m, New_Session, .CreateSession)(m.env, path, options, &m.session))
	}
	fn(m, Release, .ReleaseSessionOptions)(options)
	if e != "" {
		return {}, e
	}
	if e = check(m, fn(m, Memory_Info, .CreateCpuMemoryInfo)(ORT_ARENA_ALLOCATOR, ORT_MEM_TYPE_DEFAULT, &m.memory_info)); e != "" {
		return {}, e
	}
	if e = read_names(m, true); e != "" {
		return {}, e
	}
	if e = read_names(m, false); e != "" {
		return {}, e
	}
	return {predict = predict_hand, data = m}, ""
}

// The session's input or output names, copied; the model has one input and
// four outputs (landmarks, presence, handedness, world landmarks).
@(private = "file")
read_names :: proc(m: ^Native_Hand_Model, input: bool) -> string {
	allocator: rawptr
	if e := check(m, fn(m, Create, .GetAllocatorWithDefaultOptions)(&allocator)); e != "" {
		return e
	}
	count: uint
	if e := check(m, fn(m, Count, input ? .SessionGetInputCount : .SessionGetOutputCount)(m.session, &count)); e != "" {
		return e
	}
	names := input ? m.input_names[:] : m.output_names[:]
	if int(count) != len(names) {
		return "unexpected hand model inputs or outputs"
	}
	for i in 0 ..< count {
		name: cstring
		if e := check(m, fn(m, Name, input ? .SessionGetInputName : .SessionGetOutputName)(m.session, i, allocator, &name)); e != "" {
			return e
		}
		names[i] = strings.clone_to_cstring(string(name))
		if e := check(m, fn(m, Free, .AllocatorFree)(allocator, rawptr(name))); e != "" {
			return e
		}
	}
	return ""
}

@(private = "file")
predict_hand :: proc(data: rawptr, rgb: []f32) -> (prediction: domain.Hand_Prediction, error: string) {
	m := cast(^Native_Hand_Model)data
	R :: domain.HAND_VIEW_RESOLUTION
	if len(rgb) != R * R * 3 {
		return {}, "expected 224 × 224 RGB values in [0, 1]"
	}
	for v in rgb {
		if !(v >= 0 && v <= 1) {
			return {}, "expected 224 × 224 RGB values in [0, 1]"
		}
	}
	shape := [4]i64{1, R, R, 3}
	tensor: rawptr
	outputs: [4]rawptr
	defer {
		for value in outputs {
			if value != nil {
				fn(m, Release, .ReleaseValue)(value)
			}
		}
		if tensor != nil {
			fn(m, Release, .ReleaseValue)(tensor)
		}
	}
	if e := check(m, fn(m, Tensor, .CreateTensorWithDataAsOrtValue)(m.memory_info, raw_data(rgb), uint(len(rgb) * size_of(f32)), &shape[0], 4, ONNX_FLOAT, &tensor)); e != "" {
		return {}, e
	}
	if e := check(m, fn(m, Run, .Run)(m.session, nil, &m.input_names[0], &tensor, 1, &m.output_names[0], 4, &outputs[0])); e != "" {
		return {}, e
	}
	values: [4][]f32
	for output, i in outputs {
		e: string
		if values[i], e = read_tensor(m, output); e != "" {
			return {}, e
		}
	}
	if len(values[0]) != 63 || len(values[1]) != 1 || len(values[2]) != 1 || len(values[3]) != 63 {
		return {}, "unexpected hand model output shapes"
	}
	for i in 0 ..< domain.HAND_LANDMARKS {
		prediction.pixels[i] = {values[0][i * 3], values[0][i * 3 + 1], values[0][i * 3 + 2]}
	}
	prediction.presence = values[1][0]
	prediction.handedness = values[2][0]
	return
}

// The tensor's floats, in the tensor's own memory (alive until it is released).
@(private = "file")
read_tensor :: proc(m: ^Native_Hand_Model, tensor: rawptr) -> (values: []f32, error: string) {
	shape: rawptr
	if e := check(m, fn(m, Get_Pointer, .GetTensorTypeAndShape)(tensor, &shape)); e != "" {
		return nil, e
	}
	defer fn(m, Release, .ReleaseTensorTypeAndShapeInfo)(shape)
	count: uint
	if e := check(m, fn(m, Count, .GetTensorShapeElementCount)(shape, &count)); e != "" {
		return nil, e
	}
	if count > 1024 {
		return nil, "unexpected hand model output size"
	}
	data: rawptr
	if e := check(m, fn(m, Get_Pointer, .GetTensorMutableData)(tensor, &data)); e != "" {
		return nil, e
	}
	return ([^]f32)(data)[:count], ""
}

@(private)
release_hand_model :: proc(model: domain.Hand_Landmark_Model) {
	if model.data != nil {
		release_native(cast(^Native_Hand_Model)model.data)
	}
}

@(private = "file")
release_native :: proc(m: ^Native_Hand_Model) {
	if m.api != nil {
		for name in m.input_names {
			delete(name)
		}
		for name in m.output_names {
			delete(name)
		}
		if m.session != nil {
			fn(m, Release, .ReleaseSession)(m.session)
		}
		if m.memory_info != nil {
			fn(m, Release, .ReleaseMemoryInfo)(m.memory_info)
		}
		if m.env != nil {
			fn(m, Release, .ReleaseEnv)(m.env)
		}
	}
	if m.library != nil {
		dynlib.unload_library(m.library)
	}
	free(m)
}
