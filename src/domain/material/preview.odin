package material

import "core:math"

// The maps a preview shades with, decoded small. Any may be empty.
Preview_Maps :: struct {
	color:     Image,
	normal:    Image,
	roughness: Image,
	metalness: Image,
	occlusion: Image,
	emissive:  Image,
	specular:  Image,
}

// A material on a ball, as s&box would light it once converted: the normal
// map read green up (OpenGL) after flip_y, one key light from light (toward
// it, view space: x right, y up, z to the viewer) and a dim fill. RGBA8,
// see-through around the ball, its edge antialiased. Images in maps are the
// source's; m says which channel each map reads.
preview_ball :: proc(m: Material, maps: Preview_Maps, flip_y: bool, size: int, light: [3]f32, allocator := context.allocator) -> Image {
	init_tables()
	out := new_image(size, size, allocator)
	l := normalize3(light)
	for y in 0 ..< size {
		for x in 0 ..< size {
			px := (f32(x) + 0.5) / f32(size) * 2 - 1
			py := 1 - (f32(y) + 0.5) / f32(size) * 2
			r2 := px * px + py * py
			// Coverage of the pixel by the disc, over about one pixel's width.
			edge := clamp((1 - math.sqrt(r2)) * f32(size) * 0.5 + 0.5, 0, 1)
			if edge <= 0 {
				continue
			}
			n := [3]f32{px, py, math.sqrt(max(0, 1 - r2))}
			// The visible half of the ball takes the texture once across.
			lon := math.atan2(n.x, n.z)
			lat := math.asin(clamp(n.y, -1, 1))
			u := lon / math.PI + 0.5
			v := 0.5 - lat / math.PI
			tangent := [3]f32{math.cos(lon), 0, -math.sin(lon)}
			// Up the texture: toward the north pole along the surface.
			bitangent := [3]f32{-math.sin(lon) * math.sin(lat), math.cos(lat), -math.cos(lon) * math.sin(lat)}

			albedo := [3]f32{1, 1, 1}
			alpha: f32 = 1
			if has(m.color) && maps.color.width > 0 {
				p := sample(maps.color, u, v)
				albedo = {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]]}
			}
			albedo *= m.color_factor.rgb
			specular := [3]f32{0.04, 0.04, 0.04}
			if m.spec_gloss {
				specular = m.specular_factor
				if has(m.specular) && maps.specular.width > 0 {
					p := sample(maps.specular, u, v)
					specular *= {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]]}
				}
			}
			rough := m.roughness_factor
			if has(m.roughness) && maps.roughness.width > 0 {
				rough *= map_value(m.roughness, sample(maps.roughness, u, v))
			}
			metal := m.metalness_factor
			if has(m.metalness) && maps.metalness.width > 0 {
				metal *= map_value(m.metalness, sample(maps.metalness, u, v))
			}
			ao: f32 = 1
			if has(m.occlusion) && maps.occlusion.width > 0 {
				ao = 1 - m.occlusion_strength * (1 - map_value(m.occlusion, sample(maps.occlusion, u, v)))
			}
			if has(m.opacity) && maps.color.width > 0 && m.opacity.file == m.color.file && m.blend != .Opaque {
				alpha = map_value(m.opacity, sample(maps.color, u, v))
				if m.blend == .Mask {
					alpha = alpha >= m.alpha_cutoff ? 1 : 0
				}
			}
			shading := n
			if has(m.normal) && maps.normal.width > 0 {
				p := sample(maps.normal, u, v)
				t := [3]f32{f32(p[0]) / 127.5 - 1, f32(p[1]) / 127.5 - 1, f32(p[2]) / 127.5 - 1}
				if flip_y {
					t.y = -t.y
				}
				t.xy *= m.normal_scale
				if p[2] == 0 || t.z < 0 {
					t.z = math.sqrt(max(0, 1 - t.x * t.x - t.y * t.y))
				}
				shading = normalize3(tangent * t.x + bitangent * t.y + n * t.z)
			}
			rough = clamp(rough, 0.04, 1)
			metal = clamp(metal, 0, 1)
			ndl := max(0, dot3(shading, l))
			h := normalize3(l + {0, 0, 1})
			ndh := max(0, dot3(shading, h))
			exponent := 2 / max(rough * rough * rough * rough, 1e-4) - 2
			f0 := specular * (1 - metal) + albedo * metal
			spec := f0 * ((exponent + 8) / (8 * math.PI) * math.pow(ndh, exponent) * ndl)
			diffuse := albedo * (1 - metal) * ndl
			fill := max(0, shading.y * 0.5 + 0.5)
			ambient := (albedo * (1 - metal) + f0 * (1 - rough * 0.7)) * (0.08 + 0.14 * fill) * ao
			c := (diffuse + spec) * 1.1 + ambient
			emission := m.emissive_color * m.emissive_strength
			if has(m.emissive) && maps.emissive.width > 0 {
				p := sample(maps.emissive, u, v)
				if m.emissive_gamma {
					emission *= {f32(p[0]), f32(p[1]), f32(p[2])} / 255
				} else {
					emission *= {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]]}
				}
			} else if has(m.emissive) {
				emission = {}
			}
			if m.emissive_gamma {
				emission = gamma_emission({linear_to_srgb(albedo.r), linear_to_srgb(albedo.g), linear_to_srgb(albedo.b)}, emission)
			}
			c += emission
			// Highlights roll off above a knee on the brightest channel, which
			// keeps their hue.
			peak := max(c.r, c.g, c.b)
			if peak > 0.8 {
				c *= (0.8 + 0.2 * (1 - math.exp(-(peak - 0.8) / 0.2))) / peak
			}
			a := edge * alpha
			o := out.pixels[(y * size + x) * 4:][:4]
			o[0], o[1], o[2] = to_srgb_byte(c.r), to_srgb_byte(c.g), to_srgb_byte(c.b)
			o[3] = to_byte(a)
		}
	}
	return out
}

@(private = "file")
sample :: #force_inline proc(img: Image, u, v: f32) -> []u8 {
	x := int(math.floor(u * f32(img.width))) %% img.width
	y := int(math.floor(v * f32(img.height))) %% img.height
	return img.pixels[(y * img.width + x) * 4:][:4]
}

@(private = "file")
dot3 :: #force_inline proc(a, b: [3]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

@(private = "file")
normalize3 :: #force_inline proc(a: [3]f32) -> [3]f32 {
	length := math.sqrt(dot3(a, a))
	return length > 1e-8 ? a / length : {0, 0, 1}
}
