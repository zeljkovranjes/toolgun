package material

// How sure a measurement must be to overrule what the source says its
// normal maps are (glTF and Unity say OpenGL, Unreal DirectX), and to be
// taken at all when the source says nothing. On 80 Poly Haven maps (40
// nor_gl, 40 nor_dx) the measurement was right 78 times; the one wrong
// OpenGL map measured 0.52, so overruling a source takes more than that.
NORMAL_OVERRULE :: 0.6
NORMAL_TRUST :: 0.12

// Whether a normal map's green is flipped for s&box, and what was measured.
normal_flip :: proc(j: Job, img: Image) -> (flip: bool, detected: Normal_Convention, confidence: f32) {
	if j.normal_mode == .Auto {
		detected, confidence = detect_normal_convention(img)
	}
	return flip_decision(j.normal_mode, j.convention, detected, confidence), detected, confidence
}

// The flip for a normal mode, what the source says the map is, and what
// its pixels measured (used by Auto only).
flip_decision :: proc(mode: Normal_Mode, source: Normal_Convention, detected: Normal_Convention, confidence: f32) -> bool {
	source := source
	switch mode {
	case .Keep:
		return false
	case .Flip:
		return true
	case .OpenGL:
		return SBOX_NORMAL != .OpenGL
	case .DirectX:
		return SBOX_NORMAL != .DirectX
	case .Auto:
		switch {
		case source == .Unknown && confidence >= NORMAL_TRUST:
			source = detected
		case source != .Unknown && detected != .Unknown && detected != source && confidence >= NORMAL_OVERRULE:
			source = detected
		}
	}
	return source != .Unknown && source != SBOX_NORMAL
}

// What a slot's pixels hold, for resizing.
pixel_kind :: proc(slot: Slot) -> Pixel_Kind {
	#partial switch slot {
	case .Color, .Emissive:
		return .Srgb
	case .Normal:
		return .Normal
	}
	return .Linear
}

// Whether a slot is written as a grey image.
is_grey_slot :: proc(slot: Slot) -> bool {
	#partial switch slot {
	case .Roughness, .Metalness, .Occlusion, .Height, .Translucency:
		return true
	}
	return false
}

// A job's texture from its decoded inputs (an empty Image for each missing
// one), at the size the job asks for. The result is allocator's; the
// inputs are left as they are.
make_texture :: proc(j: ^Job, inputs: [3]Image, allocator := context.allocator) -> Image {
	built: Image
	switch j.slot {
	case .Color:
		if j.spec_gloss {
			color, metal := make_spec_gloss(inputs[0], inputs[1], {color_factor = j.factor, specular_factor = j.specular_factor}, context.temp_allocator)
			delete(metal.pixels, context.temp_allocator)
			built = color
			if !j.keep_alpha {
				for i := 3; i < len(built.pixels); i += 4 {
					built.pixels[i] = 255
				}
			}
		} else {
			factor := j.bake_tint ? j.factor : [4]f32{1, 1, 1, j.factor.a}
			opacity := inputs[1]
			opacity_map := j.maps[1]
			if j.keep_alpha && opacity.pixels == nil {
				opacity, opacity_map = inputs[0], {file = j.inputs[0], channel = .A, high = 1}
			}
			built = make_color(inputs[0], j.maps[0], factor, opacity, opacity_map, j.keep_alpha, context.temp_allocator)
		}
	case .Emissive:
		if j.gamma_scale > 0 {
			built = make_gamma_emission(inputs[0], inputs[1], j.factor.rgb, j.gamma_emission, j.gamma_scale, context.temp_allocator)
		} else {
			built = make_color(inputs[0], j.maps[0], 1, {}, {}, false, context.temp_allocator)
		}
	case .Normal:
		flip, detected, confidence := normal_flip(j^, inputs[0])
		j.result.detected, j.result.confidence, j.result.flipped = detected, confidence, flip
		built = make_normal(inputs[0], flip, j.strength, j.bump && is_grey(inputs[0]), context.temp_allocator)
	case .Metalness:
		if j.spec_gloss {
			color, metal := make_spec_gloss(inputs[0], inputs[1], {color_factor = j.factor, specular_factor = j.specular_factor}, context.temp_allocator)
			delete(color.pixels, context.temp_allocator)
			built = metal
		} else {
			built = make_grey(inputs[0], j.maps[0], j.factor[0], 1, context.temp_allocator)
		}
	case .Roughness, .Height, .Translucency:
		built = make_grey(inputs[0], j.maps[0], j.factor[0], 1, context.temp_allocator)
	case .Occlusion:
		built = make_grey(inputs[0], j.maps[0], 1, j.strength, context.temp_allocator)
	case .Rma:
		built = make_rma(inputs[0], j.maps[0], j.factor[0], inputs[1], j.maps[1], j.factor[1], inputs[2], j.maps[2], j.strength, context.temp_allocator)
	}
	w, h := fitted_size(built.width, built.height, j.size)
	out := resize(built, w, h, pixel_kind(j.slot), allocator)
	if out.pixels == nil || raw_data(out.pixels) == raw_data(built.pixels) {
		out = Image {
			width  = built.width,
			height = built.height,
			pixels = make([]u8, len(built.pixels), allocator),
		}
		copy(out.pixels, built.pixels)
	}
	delete(built.pixels, context.temp_allocator)
	if j.flatten {
		if j.slot == .Normal {
			flatten_slopes(out)
		} else {
			flatten_patches(out)
		}
	}
	j.result.width, j.result.height = out.width, out.height
	return out
}
