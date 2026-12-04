package domain

import "core:mem"
import "core:slice"
import "core:sync"

// Fitted bodies kept per rig, so a rig's proxies, sensors and samples are
// fitted once however many clips and previews use it. Safe to share between
// threads; a body is never changed once in the cache.
Body_Cache :: struct {
	mutex:     sync.Mutex,
	allocator: mem.Allocator,
	entries:   [dynamic]Body_Cache_Entry,
	// Retarget Guard's characters of the rig (retarget_guard_pass.odin).
	guards:    [dynamic]Guard_Cache_Entry,
}

@(private = "file")
Body_Cache_Entry :: struct {
	// What the body was fitted from: the skeleton's and meshes' arrays.
	bones:        rawptr,
	meshes:       rawptr,
	limb_spheres: int,
	options:      Body_Options,
	body:         Contact_Body,
}

body_cache_make :: proc(allocator := context.allocator) -> ^Body_Cache {
	cache := new(Body_Cache, allocator)
	cache.allocator = allocator
	cache.entries = make([dynamic]Body_Cache_Entry, allocator)
	return cache
}

// The body of a rig from the cache, fitted into it on first use; without a
// cache, fitted into allocator.
body_cached :: proc(cache: ^Body_Cache, skeleton: Skeleton, profile: Body_Profile, meshes: []Mesh, options: Body_Options, limb_spheres: int, allocator := context.allocator) -> Contact_Body {
	if cache == nil {
		return contact_body(skeleton, profile, meshes, options, limb_spheres, allocator)
	}
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	bones, mesh_data := raw_data(skeleton.bones), raw_data(meshes)
	for e in cache.entries {
		if e.bones == bones && e.meshes == mesh_data && e.limb_spheres == limb_spheres && e.options == options {
			return e.body
		}
	}
	body := contact_body(skeleton, profile, meshes, options, limb_spheres, cache.allocator)
	append(&cache.entries, Body_Cache_Entry{bones, mesh_data, limb_spheres, options, body})
	return body
}

// A body whose surface (segments, spheres, sensors, sample marks) may be
// changed without touching the original's, as body_borrow does.
body_own_surface :: proc(body: Contact_Body, allocator := context.allocator) -> Contact_Body {
	out := body
	out.segments = slice.clone(body.segments, allocator)
	out.spheres = slice.clone(body.spheres, allocator)
	out.sensors = slice.clone(body.sensors, allocator)
	out.sample_skip = slice.clone(body.sample_skip, allocator)
	return out
}
