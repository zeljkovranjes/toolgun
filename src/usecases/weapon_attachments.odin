package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import weapon "../domain/weapon"
import "../formats/model"
import "../formats/vmdl"
import "../jsondoc"

// A gun's attachments: the models of its setup's list, read or made to fit
// their places, and baked beside the gun for its weapon component to fit in
// the game.

Weapon_Attachment :: struct {
	// What it was read for: the same file fits another place another way.
	source:  string,
	slot:    weapon.Attach_Slot,
	model:   weapon.Attach_Model,
	// The file it came from with its materials; a ready-made part's own.
	session: Weapon_Session,
	// A sight's own lens: the round one, or the file's; and its reticle's
	// picture, width 0 without one. An error says why a file was not taken.
	lens_file, image_file, ramp_file:    string,
	lens:                                weapon.Lens_Model,
	image, ramp:                         weapon.Picture,
	lens_error, image_error, ramp_error: string,
	// Why it could not be read; "" when it was.
	error:   string,
}

// The places on the gun and the models of its attachments.
@(private)
weapon_attachments_load :: proc(s: Services, session: ^Weapon_Session) {
	session.mounts = weapon.attach_mounts(session.analysis, &session.setup)
	session.attachments = weapon_attachments_read(s, session.setup.attachments[:], session.mounts)
}

// The models of a list of attachments, on a gun with these places.
weapon_attachments_read :: proc(s: Services, list: []weapon.Attachment, mounts: weapon.Attach_Mounts, allocator := context.allocator) -> []Weapon_Attachment {
	out := make([]Weapon_Attachment, len(list), allocator)
	for part, i in list {
		out[i] = weapon_attachment_read(s, part, mounts[part.slot], allocator)
	}
	return out
}

// The model read for an attachment, or nil; whole when its lens and reticle
// are the ones it has now.
weapon_attachment_of :: proc(read: []Weapon_Attachment, part: weapon.Attachment) -> (found: ^Weapon_Attachment, whole: bool) {
	for &a in read {
		if a.slot == part.slot && a.source == part.source {
			if a.lens_file == part.lens_file && a.image_file == part.look.image && a.ramp_file == part.night.image {
				return &a, true
			}
			found = &a
		}
	}
	return
}

@(private = "file")
weapon_attachment_read :: proc(s: Services, part: weapon.Attachment, mount: weapon.Attach_Mount, allocator := context.allocator) -> (out: Weapon_Attachment) {
	context.allocator = allocator
	out.source, out.slot = strings.clone(part.source), part.slot
	out.lens_file, out.image_file = strings.clone(part.lens_file), strings.clone(part.look.image)
	out.ramp_file = strings.clone(part.night.image)
	if part.slot == .Sight {
		if part.night.image != "" {
			image, error := weapon_thumbnail_image(s, part.night.image)
			out.ramp, out.ramp_error = {image.width, image.height, image.pixels}, error
		}
		if part.lens_file != "" {
			if file, error := weapon_read(s, part.lens_file); error != "" {
				out.lens_error = error
			} else {
				out.lens, out.lens_error = weapon.lens_from_mesh(file.asset.mesh)
			}
		}
		if part.lens_file == "" || out.lens_error != "" {
			out.lens = weapon.lens_disc()
		}
		if part.look.image != "" {
			image, error := weapon_thumbnail_image(s, part.look.image)
			out.image, out.image_error = {image.width, image.height, image.pixels}, error
		}
	}
	if _, made := weapon.attach_made(part.source); made {
		out.model, _ = weapon.attach_make(part.source, mount)
		materials := out.model.mesh.materials
		sources := make([]model.Source_Material, len(materials))
		out.session.source_of = make([]int, len(materials))
		for m, k in materials {
			sources[k] = model.SOURCE_MATERIAL_DEFAULT
			sources[k].name = m.name
			sources[k].color_factor = m.base_color.xyz
			sources[k].roughness_factor, sources[k].metallic_factor = m.roughness, m.metalness
			out.session.source_of[k] = k
		}
		out.session.materials = {name = part.source, materials = sources}
	} else {
		read, error := weapon_read(s, part.source)
		if error != "" {
			out.error = error
			return
		}
		// A reticle's picture that lies beside the model is not its paint.
		for &m in read.materials.materials {
			if part.look.image != "" && strings.equal_fold(weapon.file_name_of(m.color_texture), weapon.file_name_of(part.look.image)) {
				m.color_texture = ""
			}
		}
		out.session = read
		out.model = weapon.attach_fit(read.asset.mesh, part.slot)
	}
	return
}

// What an attachment is looked through at, in the gun's space.
weapon_sight_point :: proc(session: ^Weapon_Session, part: weapon.Attachment, model: ^weapon.Attach_Model) -> weapon.Vec3 {
	place := weapon.attach_place(session.mounts[part.slot], part)
	return weapon.transform_point(place, weapon.attach_aim(model, part) + {0, 0, part.aim})
}

// Where the lens of a sight looked through its own is, in the gun's space.
weapon_lens :: proc(session: ^Weapon_Session, part: weapon.Attachment, model: ^weapon.Attach_Model) -> (at: weapon.Vec3, radius: f32) {
	lens := weapon.attach_lens(model, part)
	return weapon.transform_point(weapon.attach_place(session.mounts[part.slot], part), lens.at), lens.radius
}

// How far from the eye a sight is held while aiming: a scope close, the rest
// where the gun is, a little nearer.
weapon_sight_distance :: proc(session: ^Weapon_Session, point: weapon.Vec3, effect: weapon.Attach_Effect) -> f32 {
	if effect == .Cross {
		return 3.2
	}
	eye, _, _ := weapon_eye(session)
	return clamp(weapon.transform_point(weapon.inverse(eye), point).x * 0.85, 6, 18)
}

// The points of the gun its attachments hang from, on a rig's bones. named
// gives the rig's own name of a bone of the file.
@(private)
weapon_attachment_points :: proc(session: ^Weapon_Session, skeleton: ^weapon.Skeleton, root: string, renamed: map[string]string, magazine: string, out: ^[dynamic]vmdl.Weapon_Model_Attachment) {
	used: bit_set[weapon.Attach_Slot]
	for part in session.setup.attachments {
		used += {part.slot}
	}
	for info, slot in weapon.ATTACH_SLOTS {
		mount := session.mounts[slot]
		if slot not_in used || !mount.found {
			continue
		}
		bone := renamed[mount.bone] or_else mount.bone
		if slot == .Magazine && magazine != "" {
			bone = magazine
		}
		at := weapon.index_of(skeleton^, bone)
		if at < 0 {
			bone = root
			at = weapon.index_of(skeleton^, bone)
		}
		if at < 0 {
			continue
		}
		local := weapon.to_local(skeleton.rest_world[at], {mount.at, mount.rot})
		append(out, vmdl.Weapon_Model_Attachment{info.point, weapon.engine_bone(bone), local.pos, quat_of(local.rot)})
	}
}

// Writes each attachment's model and materials into the weapon's folder.
// Returns their paths, "" for one that could not be read.
@(private)
weapon_attachments_bake :: proc(b: ^Bake) -> []string {
	setup := &b.session.setup
	paths := make([]string, len(setup.attachments))
	taken := make(map[string]bool, 8, context.temp_allocator)
	for part, i in setup.attachments {
		a := &b.session.attachments[i]
		if a.error != "" {
			append(&b.result.notes, fmt.aprintf("%s is left out: %s", part.name, a.error))
			continue
		}
		name := weapon.engine_sequence(part.name)
		for n := 2; taken[name]; n += 1 {
			name = fmt.aprintf("%s_%d", weapon.engine_sequence(part.name), n)
		}
		taken[name] = true
		folder := strings.concatenate({b.folder, "/attachments"})
		// The ready-made parts share their materials; a file's are its own.
		_, made := weapon.attach_made(part.source)
		sub := Bake{b.s, &a.session, b.assets, folder, name, {}, b.result, nil}
		if len(a.session.vmdl_remaps) > 0 {
			for m, k in a.session.materials.materials {
				for r in a.session.vmdl_remaps {
					if strings.equal_fold(strings.trim_suffix(filepath.base(r.from), ".vmat"), strings.trim_suffix(m.name, ".vmat")) {
						sub.vmats[k] = r.to
					}
				}
			}
		} else if materials, error := export_materials(b.s, &a.session.materials, join({b.assets, folder, "materials", made ? "" : name}), b.assets); error != "" {
			append(&b.result.notes, fmt.aprintf("%s's materials: %s", part.name, error))
		} else {
			sub.vmats = materials.vmats
			for o in materials.outputs {
				arm_put(&b.files, o.path, o.data)
			}
		}
		skeleton, _ := weapon.skeleton_create({{"root", "", weapon.XFORM_IDENTITY}})
		mesh := a.model.mesh
		mesh.positions = make([]weapon.Vec3, len(a.model.mesh.positions), context.temp_allocator)
		for p, v in a.model.mesh.positions {
			mesh.positions[v] = p * part.scale
		}
		mesh.vertex_bone = make([]i32, len(mesh.positions), context.temp_allocator)
		mesh.joints, mesh.weights = nil, nil
		asset := weapon.Weapon_Asset{name = name, skeleton = skeleton, mesh = mesh}
		triangles := make([]int, weapon.triangle_count(mesh), context.temp_allocator)
		for &t, k in triangles {
			t = k
		}
		file := strings.concatenate({folder, "/generated/", name, ".dmx"})
		put_bytes(b, file, mesh_dmx(&sub, &asset, triangles, name))
		paths[i] = strings.concatenate({folder, "/", name, ".vmdl"})
		put_text(b, paths[i], vmdl.write_weapon_model({mesh_file = file, keep_bones = {"root"}}))
	}
	return paths
}

// Copies each attachment's shot sound into the weapon's folder, with the
// sound event the component plays. Returns the events' paths, "" for none.
@(private)
weapon_attachment_sounds_bake :: proc(b: ^Bake, paths: []string) -> []string {
	setup := &b.session.setup
	events := make([]string, len(setup.attachments))
	for part, i in setup.attachments {
		if part.sound == "" || paths[i] == "" {
			continue
		}
		data, ok := b.s.files.read_file(part.sound, context.allocator)
		if !ok || len(data) == 0 {
			append(&b.result.notes, fmt.aprintf("%s keeps the gun's own shot sound: %s could not be read", part.name, part.sound))
			continue
		}
		stem := strings.concatenate({b.folder, "/attachments/sounds/", strings.trim_suffix(filepath.base(paths[i]), ".vmdl"), "_shot"})
		put_bytes(b, strings.concatenate({stem, strings.to_lower(filepath.ext(part.sound), context.temp_allocator)}), data)
		event := make(jsondoc.Object)
		jsondoc.set(&event, "UI", false)
		volume, distance := weapon.attach_loudness(part.effect)
		jsondoc.set(&event, "Volume", num(volume))
		jsondoc.set(&event, "Pitch", string("1"))
		jsondoc.set(&event, "Decibels", jsondoc.Number("70"))
		jsondoc.set(&event, "SelectionMode", string("Random"))
		files := make(jsondoc.Array)
		append(&files, strings.concatenate({stem, ".vsnd"}))
		jsondoc.set(&event, "Sounds", files)
		jsondoc.set(&event, "Occlusion", true)
		jsondoc.set(&event, "AirAbsorption", true)
		jsondoc.set(&event, "Transmission", true)
		jsondoc.set(&event, "DistanceAttenuation", true)
		jsondoc.set(&event, "Distance", jsondoc.Number(num(distance)))
		jsondoc.set(&event, "__references", make(jsondoc.Array))
		jsondoc.set(&event, "__version", jsondoc.Number("1"))
		events[i] = strings.concatenate({stem, ".sound"})
		put_text(b, events[i], jsondoc.to_string(event))
	}
	return events
}

// The glass each sight's magnified picture is shown on, with the scope
// shader: a disc that sights share, or a sight's own model. "" for the others.
@(private)
weapon_lens_bake :: proc(b: ^Bake, paths: []string) -> []string {
	SHADER :: "shaders/toolgun_scope.shader"
	lenses := make([]string, len(paths))
	folder := strings.concatenate({b.folder, "/attachments"})
	material := strings.concatenate({folder, "/materials/scope_lens.vmat"})
	written := false
	for part, i in b.session.setup.attachments {
		a := &b.session.attachments[i]
		if paths[i] == "" || !weapon.attach_through_lens(part) {
			continue
		}
		if !written {
			written = true
			put_text(b, SHADER, SCOPE_SHADER)
			put_text(b, material, fmt.tprintf("// Written by toolgun\n\nLayer0\n{{\n\tshader \"%s\"\n\n\tTextureColor \"[0.010000 0.012000 0.018000 0.000000]\"\n}}\n", SHADER))
		}
		if a.lens_error != "" {
			append(&b.result.notes, fmt.aprintf("%s has the round lens: %s could not be used, %s", part.name, part.lens_file, a.lens_error))
		}
		name := "lens_round"
		if part.lens_file != "" && a.lens_error == "" {
			name = strings.concatenate({strings.trim_suffix(filepath.base(paths[i]), ".vmdl"), "_lens"})
		}
		lenses[i] = strings.concatenate({folder, "/", name, ".vmdl"})
		session := new(Weapon_Session, context.temp_allocator)
		session.source_of = make([]int, 1, context.temp_allocator)
		sources := make([]model.Source_Material, 1, context.temp_allocator)
		sources[0] = model.SOURCE_MATERIAL_DEFAULT
		sources[0].name = "scope_lens"
		session.materials.materials = sources
		sub := Bake{b.s, session, b.assets, folder, name, {}, b.result, nil}
		sub.vmats = make(map[int]string, 1, context.temp_allocator)
		sub.vmats[0] = material
		skeleton, _ := weapon.skeleton_create({{"root", "", weapon.XFORM_IDENTITY}})
		asset := weapon.Weapon_Asset{name = name, skeleton = skeleton, mesh = a.lens.mesh}
		triangles := make([]int, weapon.triangle_count(a.lens.mesh), context.temp_allocator)
		for &t, k in triangles {
			t = k
		}
		file := strings.concatenate({folder, "/generated/", name, ".dmx"})
		put_bytes(b, file, mesh_dmx(&sub, &asset, triangles, name))
		put_text(b, lenses[i], vmdl.write_weapon_model({mesh_file = file, keep_bones = {"root"}}))
	}
	return lenses
}

// The pictures of each lens in the project: its own reticle and its night
// vision's ramp, "" for none.
@(private)
Lens_Images :: struct {
	reticle, ramp: string,
}

@(private)
weapon_lens_images_bake :: proc(b: ^Bake, paths, lenses: []string) -> []Lens_Images {
	copied :: proc(b: ^Bake, name, model_path, file, error, kind, missing: string) -> string {
		data: []byte
		read := file != "" && error == ""
		if read {
			data, read = b.s.files.read_file(file, context.allocator)
		}
		if !read {
			append(&b.result.notes, fmt.aprintf("%s %s: %s", name, missing, error != "" ? error : "no picture was chosen for it"))
			return ""
		}
		path := strings.concatenate({b.folder, "/attachments/materials/", strings.trim_suffix(filepath.base(model_path), ".vmdl"), "_", kind, strings.to_lower(filepath.ext(file), context.temp_allocator)})
		put_bytes(b, path, data)
		return path
	}
	images := make([]Lens_Images, len(paths))
	for part, i in b.session.setup.attachments {
		if lenses[i] == "" {
			continue
		}
		a := &b.session.attachments[i]
		if part.look.reticle == .Image {
			images[i].reticle = copied(b, part.name, paths[i], part.look.image, a.image_error, "reticle", "has no reticle")
		}
		if part.night.style == .Image {
			images[i].ramp = copied(b, part.name, paths[i], part.night.image, a.ramp_error, "night", "has night vision in one colour")
		}
	}
	return images
}

// A picture as a texture property: the engine's own image compiler makes it.
@(private = "file")
image_texture :: proc(path: string) -> jsondoc.Object {
	data := make(jsondoc.Object)
	jsondoc.set(&data, "FilePath", path)
	jsondoc.set(&data, "MaxSize", jsondoc.Number("2048"))
	texture := make(jsondoc.Object)
	jsondoc.set(&texture, "$compiler", string("texture"))
	jsondoc.set(&texture, "$source", string("imagefile"))
	jsondoc.set(&texture, "data", data)
	jsondoc.set(&texture, "compiled", nil)
	return texture
}

// The lens: what the sight's own camera sees, with the reticle over it, dark
// towards the rim and where the eye is off its middle. Dark glass while the
// sight is not looked through. Its values come from ToolgunGun.
@(private = "file")
SCOPE_SHADER :: `// Written by toolgun: the lens of a scope that shows its own magnified picture.
import sbox.surface.v1;

public struct ToolgunScope : ISurface
{
	[Sampler( Filter.Trilinear, Address.Clamp )] SamplerState PictureClamp;

	[Attribute( "ScopePicture" )] Texture2D g_tPicture;
	[Attribute( "ScopeImage" )] Texture2D g_tImage;
	[Attribute( "ScopeOn" )] float g_flOn = 0.0;

	// Which reticle: 0 none, 1 posts, 2 a dot, 3 a fine cross, 4 mil dots, 5 a circle, 6 a chevron, 7 the image
	[Attribute( "ScopeReticle" )] float g_flReticle = 1.0;
	[Attribute( "ScopeSize" )] float g_flSize = 1.0;
	[Attribute( "ScopeLine" )] float g_flLine = 1.0;
	[Attribute( "ScopeRim" )] float g_flRim = 1.0;
	[Attribute( "ScopeColor" )] float3 g_vColor = float3( 1, 0.06, 0.04 );
	[Attribute( "ScopeTint" )] float3 g_vTint = float3( 1, 1, 1 );
	[Attribute( "ScopeShift" )] float2 g_vShift = float2( 0, 0 );

	// The lens's half width and height, and how square it is
	[Attribute( "ScopeShape" )] float3 g_vShape = float3( 1, 1, 2 );

	// A pixel of the screen, in the lens's radii
	[Attribute( "ScopePixel" )] float g_flPixel = 0.008;

	// Night vision: 0 off, 1 in one colour, 2 along the ramp from dark to bright
	[Attribute( "NightVision" )] float g_flNight = 0.0;
	[Attribute( "NightColor" )] float3 g_vNightColor = float3( 0.22, 1, 0.3 );
	[Attribute( "NightBrightness" )] float g_flNightBrightness = 24.0;
	[Attribute( "NightContrast" )] float g_flNightContrast = 1.0;
	[Attribute( "NightGrain" )] float g_flNightGrain = 0.0;
	[Attribute( "NightRamp" )] Texture2D g_tNightRamp;

	static float Hash( float2 p )
	{
		float3 p3 = frac( float3( p.xyx ) * 0.1031 );
		p3 += dot( p3, p3.yzx + 33.33 );
		return frac( ( p3.x + p3.y ) * p3.z );
	}

	// The picture's light raised, and drawn in one colour or along the ramp
	float3 Night( float3 color, float2 p, float pixel, float time )
	{
		float lit = max( dot( color, float3( 0.2126, 0.7152, 0.0722 ) ), 0.0 ) * g_flNightBrightness;
		float v = sqrt( lit / ( 1.0 + lit ) );
		v = saturate( ( v - 0.5 ) * g_flNightContrast + 0.5 );
		float2 cell = floor( ( p + 2.0 ) / ( pixel * 1.5 ) );
		float noise = Hash( cell + frac( floor( time * 30.0 ) * 0.618 ) * 517.0 ) - 0.5;
		v = saturate( v + noise * g_flNightGrain );
		if ( g_flNight < 1.5 )
			return g_vNightColor * v * v;

		float2 size;
		g_tNightRamp.GetDimensions( size.x, size.y );
		float2 at = size.x >= size.y ? float2( v, 0.5 ) : float2( 0.5, 1.0 - v );
		return g_tNightRamp.SampleLevel( PictureClamp, at, 0 ).rgb;
	}

	float Out( float2 p )
	{
		float2 a = max( abs( p ) / g_vShape.xy, 0.00001 );
		return pow( pow( a.x, g_vShape.z ) + pow( a.y, g_vShape.z ), 1.0 / g_vShape.z );
	}

	static float Edge( float wide, float away, float pixel )
	{
		return saturate( ( wide - away ) / pixel + 0.5 );
	}

	public void Evaluate( SurfaceInput i, inout SurfaceOutput o )
	{
		o.Unlit = true;
	}

	public float4 Composite( float4 shaded, SurfaceOutput m, SurfaceInput i )
	{
		float2 p = i.Uv * 2.0 - 1.0;
		float3 glass = float3( 0.010, 0.012, 0.018 ) * g_vTint;
		if ( g_flOn <= 0.0 )
			return float4( glass, 1 );

		float pixel = max( g_flPixel, 0.0005 );
		float3 color = g_tPicture.SampleLevel( PictureClamp, i.Uv, 0 ).rgb;
		if ( g_flNight > 0.5 )
			color = Night( color, p, pixel, i.Time );
		color *= g_vTint;

		float size = max( g_flSize, 0.01 );
		float thin = max( 0.0035 * g_flLine, pixel * 0.5 );
		float post = max( 0.014 * g_flLine, pixel * 0.5 );
		float2 a = abs( p );
		float along = max( a.x, a.y );
		float across = min( a.x, a.y );
		float away = length( p );
		int style = int( g_flReticle + 0.5 );
		float black = 0;
		float lit = 0;
		if ( style == 1 )
		{
			black = Edge( along > 0.5 * size ? post : thin, across, pixel );
		}
		else if ( style == 3 )
		{
			black = Edge( thin, across, pixel );
		}
		else if ( style == 4 )
		{
			black = Edge( along > 0.55 * size ? post : thin, across, pixel );
		}
		else if ( style == 5 )
		{
			lit = Edge( max( 0.008 * g_flLine, pixel * 0.5 ), abs( away - 0.35 * size ), pixel );
		}
		else if ( style == 6 && p.y > -0.02 * size && p.y < 0.17 * size )
		{
			lit = Edge( max( 0.011 * g_flLine, pixel * 0.5 ), abs( a.x - p.y ) * 0.7071, pixel );
		}
		else if ( style == 7 )
		{
			float2 at = p / size * 0.5 + 0.5;
			if ( all( at >= 0.0 ) && all( at < 1.0 ) )
			{
				float2 texels;
				g_tImage.GetDimensions( texels.x, texels.y );
				float lod = max( log2( max( texels.x, texels.y ) * pixel / size * 0.5 ), 0.0 );
				float4 image = g_tImage.SampleLevel( PictureClamp, at, lod );
				color = lerp( color, image.rgb, image.a );
			}
		}

		black *= step( 0.03 * size, along );
		if ( style == 4 )
		{
			float mark = round( along / ( 0.1 * size ) );
			if ( mark >= 1.0 && mark <= 5.0 )
				black = max( black, Edge( max( 0.012 * g_flLine, pixel ), length( float2( along - mark * 0.1 * size, across ) ), pixel ) );
		}

		if ( style >= 1 && style <= 5 )
			lit = max( lit, Edge( max( 0.014 * size, pixel ), away, pixel ) );

		color = lerp( color, float3( 0, 0, 0 ), black * 0.95 );
		color = lerp( color, g_vColor, lit );

		// The edge of what the eye sees, closing in as it leaves the middle
		float closer = saturate( g_flRim - 1.0 ) * 0.45;
		float shade = 1.0 - smoothstep( 0.84 - closer, 0.98 - closer * 0.7, Out( p ) );
		shade *= 1.0 - smoothstep( 0.75 - closer, 1.0 - closer * 0.7, Out( p + g_vShift ) );
		color *= 1.0 - ( 1.0 - shade ) * saturate( g_flRim );
		return float4( lerp( glass, color, saturate( g_flOn ) ), 1 );
	}
}
`

// The list as the weapon component takes it.
@(private)
weapon_attachments_json :: proc(session: ^Weapon_Session, paths, sounds, lenses: []string, images: []Lens_Images) -> jsondoc.Array {
	list := make(jsondoc.Array)
	number :: proc(v: f32) -> jsondoc.Value {return jsondoc.Number(num(v))}
	three :: proc(v: weapon.Vec3) -> string {return strings.concatenate({num(v.x), ",", num(v.y), ",", num(v.z)})}
	SLOTS := [weapon.Attach_Slot]string{.Sight = "Sight", .Muzzle = "Muzzle", .Underbarrel = "Underbarrel", .Side = "Side", .Magazine = "Magazine"}
	EFFECTS := [weapon.Attach_Effect]string{.None = "None", .Dot = "Dot", .Cross = "Cross", .Silencer = "Silencer", .Laser = "Laser", .Flashlight = "Flashlight"}
	for part, i in session.setup.attachments {
		if i >= len(paths) || paths[i] == "" || !session.mounts[part.slot].found {
			continue
		}
		a := &session.attachments[i]
		o := make(jsondoc.Object)
		jsondoc.set(&o, "Name", part.name)
		jsondoc.set(&o, "Slot", SLOTS[part.slot])
		jsondoc.set(&o, "Effect", EFFECTS[part.effect])
		jsondoc.set(&o, "Fitted", part.fitted)
		jsondoc.set(&o, "Model", paths[i])
		jsondoc.set(&o, "Position", three(part.offset))
		jsondoc.set(&o, "Angles", three(part.angles))
		jsondoc.set(&o, "Front", three(a.model.front * part.scale))
		if part.slot == .Sight {
			point := weapon_sight_point(session, part, &a.model)
			jsondoc.set(&o, "SightPoint", three(point))
			away := weapon_sight_distance(session, point, part.effect)
			if weapon.attach_through_lens(part) {
				lens := weapon.attach_lens(&a.model, part)
				away = weapon.lens_distance(lens.radius)
				RETICLE_NAMES := [weapon.Reticle]string{.Standard = "Standard", .Dot = "Dot", .Cross = "Cross", .Mil_Dots = "MilDots", .Circle = "Circle", .Chevron = "Chevron", .Image = "Image"}
				look := part.look
				jsondoc.set(&o, "Lens", lenses[i])
				jsondoc.set(&o, "LensShape", three({a.lens.shape.half.x, a.lens.shape.half.y, a.lens.shape.square}))
				jsondoc.set(&o, "Reticle", RETICLE_NAMES[look.reticle])
				if images[i].reticle != "" {
					jsondoc.set(&o, "ReticleImage", image_texture(images[i].reticle))
				}
				if night := part.night; night.style != .Off {
					jsondoc.set(&o, "NightVision", true)
					jsondoc.set(&o, "NightColor", strings.concatenate({num(night.color.x), ",", num(night.color.y), ",", num(night.color.z), ",1"}))
					jsondoc.set(&o, "NightBrightness", number(night.brightness))
					jsondoc.set(&o, "NightContrast", number(night.contrast))
					jsondoc.set(&o, "NightGrain", number(night.grain))
					if images[i].ramp != "" {
						jsondoc.set(&o, "NightImage", image_texture(images[i].ramp))
					}
				}
				jsondoc.set(&o, "ReticleSize", number(look.size))
				jsondoc.set(&o, "ReticleLine", number(look.line))
				jsondoc.set(&o, "RimDarkness", number(look.rim))
				jsondoc.set(&o, "GlassTint", strings.concatenate({num(look.tint.x), ",", num(look.tint.y), ",", num(look.tint.z), ",1"}))
				jsondoc.set(&o, "LensPosition", three(lens.at))
				jsondoc.set(&o, "LensRadius", number(lens.radius))
			}
			jsondoc.set(&o, "SightDistance", number(away))
		}
		jsondoc.set(&o, "Color", strings.concatenate({num(part.color.x), ",", num(part.color.y), ",", num(part.color.z), ",1"}))
		if sounds[i] != "" {
			jsondoc.set(&o, "ShotSound", sounds[i])
		}
		jsondoc.set(&o, "Zoom", number(max(part.stats[.Zoom], 1)))
		KEYS := [weapon.Attach_Stat]string{.Zoom = "", .Damage = "Damage", .Range = "Range", .Spread = "Spread", .Bloom = "Bloom", .Delay = "Delay", .Clip = "Clip", .Reload = "Reload", .Deploy = "Deploy"}
		for key, stat in KEYS {
			if key != "" {
				jsondoc.set(&o, key, number(1 + part.stats[stat] / 100))
			}
		}
		append(&list, o)
	}
	return list
}
