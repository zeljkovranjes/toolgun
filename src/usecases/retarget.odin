// The retargeter: opens rigs and clips, maps their bones to the canonical
// humanoid, builds their body profiles and keeps presets.
package usecases

import "../domain"

// An animation a file holds.
Clip_Info :: struct {
	name:   string,
	frames: int,
	fps:    f32,
}

// A rig or clip file, read for mapping and preview.
Retarget_Source :: struct {
	path:      string,
	kind:      domain.Model_Format,
	skeleton:  domain.Skeleton,
	clips:     []Clip_Info,
	// Empty when the file has no mesh, as a BVH.
	meshes:    []domain.Mesh,
	materials: []domain.Material,
	images:    []domain.Image,
}

// An s&box armature to retarget onto: a model in the install, opened with
// retarget_open(path).
Retarget_Target :: struct {
	name: string,
	path: string,
}
