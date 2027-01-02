package main

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:sync"

import sdl "vendor:sdl3"

import "../adapters"
import "../usecases"
import clay "../vendor/clay"

// One worker for the open recording. The job publishes immutable timing data,
// then hands its buffer to the window until the next request. No request queue:
// a drag during decoding needs just the most recent playhead position.
Mocap_Stream :: struct {
	window: sdl.WindowID,
	loaded, ready: bool,
	request: sync.Sema,
	frame: i32,
	times: []f64,
	width, height, limit: int,
	pixels: []u8,
	parents: []i32,
	pose, shown_pose: [][3]f32,
}

@(private = "file")
mocap_read :: proc(pipe: ^os.File, data: []u8) -> bool {
	for offset := 0; offset < len(data); {
		n, err := os.read(pipe, data[offset:])
		if err != nil || n <= 0 {
			return false
		}
		offset += n
	}
	return true
}

@(private = "file")
mocap_packet :: proc(pipe: ^os.File) -> (size: int, problem: string) {
	n: i32
	if !mocap_read(pipe, mem.ptr_to_bytes(&n)) {
		return 0, "The program that reads videos stopped. Try again."
	}
	if n < 0 && n >= -65536 {
		message := make([]u8, -int(n))
		if mocap_read(pipe, message) {
			return 0, string(message)
		}
	}
	if n <= 0 {
		return 0, "The program that reads videos gave nothing usable. Install Toolgun again."
	}
	return int(n), ""
}

mocap_stream_run :: proc(job: ^Job, s: usecases.Services) -> string {
	exe, problem := usecases.mocap_worker(s)
	if problem != "" {
		return problem
	}
	read, output, out_err := adapters.child_pipe(child_reads = false)
	if out_err != nil {
		return os.error_string(out_err)
	}
	defer os.close(read)
	input, write, in_err := adapters.child_pipe(child_reads = true)
	if in_err != nil {
		os.close(output)
		return os.error_string(in_err)
	}
	defer os.close(write)
	child, err := os.process_start({command = {exe, "preview", job.path}, stdin = input, stdout = output})
	os.close(input)
	os.close(output)
	if err != nil {
		return fmt.aprintf("The video could not be opened: %s", os.error_string(err))
	}
	defer {
		_, _ = os.process_wait(child)
	}
	n, issue := mocap_packet(read)
	if issue != "" {
		return issue
	}
	stream := job.mocap_stream
	header: [3]i32
	if !mocap_read(read, mem.slice_to_bytes(header[:])) || n > 10_000_000 ||
	   header.x < 0 || header.x > 960 || header.y < 1 || header.y > 1024 {
		_ = os.process_kill(child)
		return "The program that reads videos does not fit this Toolgun. Install Toolgun again."
	}
	stream.width, stream.height, stream.limit = int(header.x), int(header.y), int(header.z)
	stream.times = make([]f64, n + 1)
	if !mocap_read(read, mem.slice_to_bytes(stream.times)) {
		return "The times of the recording's frames could not be read."
	}
	if stream.width == 0 {
		stream.parents = make([]i32, stream.height)
		if !mocap_read(read, mem.slice_to_bytes(stream.parents)) {
			return "The bones in the recording could not be read."
		}
		stream.pose = make([][3]f32, stream.height)
		stream.shown_pose = make([][3]f32, stream.height)
	} else {
		stream.pixels = make([]u8, stream.width * stream.height * 4)
	}
	for timestamp, i in stream.times {
		if math.is_nan(timestamp) || math.is_inf(timestamp) || timestamp < 0 || i > 0 && timestamp <= stream.times[i - 1] {
			_ = os.process_kill(child)
			return "The times of the recording's frames go backwards. Save the video again in another program."
		}
	}
	event: sdl.Event
	event.type = .WINDOW_EXPOSED
	event.window.windowID = stream.window
	sync.atomic_store(&stream.loaded, true)
	_ = sdl.PushEvent(&event)
	for !usecases.progress_cancelled(&job.progress) {
		if _, write_err := os.write(write, mem.ptr_to_bytes(&stream.frame)); write_err != nil {
			return "The program that reads videos is gone. Try again."
		}
		size, error := mocap_packet(read)
		if error != "" {
			return error
		}
		bytes := stream.pixels
		if stream.width == 0 {
			bytes = mem.slice_to_bytes(stream.pose)
		}
		if size != len(bytes) || !mocap_read(read, bytes) {
			_ = os.process_kill(child)
			return "A picture of the video came in half. Try again."
		}
		sync.atomic_store(&stream.ready, true)
		_ = sdl.PushEvent(&event)
		sync.sema_wait(&stream.request)
	}
	stop: i32 = -1
	_, _ = os.write(write, mem.ptr_to_bytes(&stop))
	return ""
}

mocap_preview_drop :: proc() {
	c := &mocap_panel.clip
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
	}
	if c.job != nil {
		usecases.progress_cancel(&c.job.progress)
		sync.sema_post(&c.job.mocap_stream.request)
		job_drop(&c.job)
	}
	c^ = {}
}

mocap_preview_open :: proc(path: string) {
	mocap_preview_drop()
	if path == "" {
		return
	}
	job := job_new(.Mocap_Preview)
	job.path = job_text(job, path)
	job.mocap_stream = new(Mocap_Stream, job_allocator(job))
	job.mocap_stream.window = windows[.Retarget].id
	mocap_panel.clip = {job = job_go(job), shown = -1}
}

// The buffer can be reused once the texture is updated (or the pose swapped).
mocap_preview_take :: proc(c: ^Mocap_Clip) {
	s := c.job.mocap_stream
	if !sync.atomic_load(&s.ready) {
		return
	}
	if c.shown != int(s.frame) {
		if s.width == 0 {
			s.pose, s.shown_pose = s.shown_pose, s.pose
		} else {
			if c.texture == nil {
				c.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(s.width), i32(s.height))
			}
			if c.texture == nil || !sdl.UpdateTexture(c.texture, nil, raw_data(s.pixels), i32(s.width * 4)) {
				c.error = "Could not display the video frame."
				return
			}
		}
		c.shown = int(s.frame)
	}
}

mocap_preview_request :: proc(c: ^Mocap_Clip) {
	s := c.job.mocap_stream
	if c.shown != c.frame && sync.atomic_load(&s.ready) && c.shown == int(s.frame) {
		s.frame = i32(c.frame)
		sync.atomic_store(&s.ready, false)
		sync.sema_post(&s.request)
	}
}

Mocap_Draw :: struct {}

mocap_draw :: proc(box: clay.BoundingBox) {
	c := &mocap_panel.clip
	if c.job == nil || c.shown < 0 || box.width <= 0 || box.height <= 0 {
		return
	}
	s := c.job.mocap_stream
	if s.width > 0 {
		factor := min(box.width / f32(s.width), box.height / f32(s.height))
		w, h := factor * f32(s.width), factor * f32(s.height)
		to := sdl.FRect{box.x + (box.width - w) / 2, box.y + (box.height - h) / 2, w, h}
		_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &to)
		return
	}
	// Saved motion needs no video, FFmpeg, models or inference. Show the actual
	// world-space pose from two angles with a common scale and vertical centre.
	low, high := s.shown_pose[0], s.shown_pose[0]
	for p in s.shown_pose {
		for axis in 0 ..< 3 {
			low[axis], high[axis] = min(low[axis], p[axis]), max(high[axis], p[axis])
		}
	}
	centre := (low + high) * 0.5
	if c.pose_scale == 0 {
		c.pose_scale = max(0.5, high.y - low.y, high.x - low.x, high.z - low.z)
	}
	span := max(c.pose_scale, high.y - low.y, high.x - low.x, high.z - low.z)
	scale := 0.86 * min(box.width / 2, box.height) / span
	for axis, view in ([2]int{0, 2}) {
		x := box.x + box.width * (0.25 + f32(view) * 0.5)
		y := box.y + box.height * 0.5
		ink := to_fcolor(view == 0 ? ui.theme.accent_text : ui.theme.text)
		for parent, j in s.parents {
			if parent < 0 {
				continue
			}
			a, b := (s.shown_pose[parent] - centre) * scale, (s.shown_pose[j] - centre) * scale
			line({x + a[axis], y - a.y}, {x + b[axis], y - b.y}, px(3), ink)
		}
	}
}
