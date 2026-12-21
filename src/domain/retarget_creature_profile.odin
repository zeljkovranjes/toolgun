package domain

import "core:math/linalg"
import "core:slice"
import "core:strings"

// Creature body-profile inference, external bone-naming recognition, and
// Creature_Kind classification on top of Body_Profile.

@(private)
Creature_Part :: enum u8 {
	None,
	Hips,
	Spine,
	Neck,
	Head,
	Ear,
	Jaw,
	Leg,
	Arm,
	Wing,
	Tail,
	Antenna,
	Horn,
	Fin,
	Tentacle,
	Hair,
	Branch,
}

@(private)
Creature_Tier :: enum u8 {
	None,
	Front,
	Mid,
	Back,
}

@(private)
Creature_Name :: struct {
	part:           Creature_Part,
	side:           Side,
	tier:           Creature_Tier,
	number:         int,
	helper:         bool,
	anatomical_tip: bool,
	face_only:      bool,
	words:          string,
}

@(private)
CREATURE_NOISE :: [?]string {
	"mixamorig",
	"valve",
	"biped",
	"bip",
	"catrig",
	"def",
	"j",
	"cc",
	"base",
	"jnt",
	"bn",
	"sk",
	"skl",
	"avg",
	"rig",
	"org",
	"mch",
	"drv",
	"arp",
	"bone",
	"joint",
	"c",
	"b",
	"m",
	"f",
}

@(private)
CREATURE_HELPER :: [?]string {
	"twist",
	"roll",
	"helper",
	"ik",
	"target",
	"pole",
	"nub",
	"end",
	"tip",
	"top",
	"attach",
	"hold",
	"ikrule",
	"aim",
	"matrix",
	"corrective",
	"jiggle",
	"dyn",
	"prop",
	"weapon",
	"ctrl",
	"control",
	"socket",
	"marker",
	"locator",
	"effector",
}

@(private)
CREATURE_HARD_HELPER :: [?]string {
	"twist",
	"roll",
	"helper",
	"ik",
	"target",
	"pole",
	"nub",
	"attach",
	"hold",
	"ikrule",
	"aim",
	"matrix",
	"corrective",
	"jiggle",
	"dyn",
	"prop",
	"weapon",
	"ctrl",
	"control",
	"socket",
	"marker",
	"locator",
	"effector",
	"top",
}

@(private)
CREATURE_ANATOMICAL_TIPS :: [?]string {
	"wingtip",
	"tailtip",
	"antennatip",
	"abdomenend",
	"headend",
	"beaktip",
	"snouttip",
	"tentacletip",
	"fintip",
}

@(private)
CREATURE_FACE_WORDS :: [?]string {
	"eye",
	"eyes",
	"eyeball",
	"eyelid",
	"eyelids",
	"eyelash",
	"eyebrow",
	"brow",
	"brows",
	"pupil",
	"iris",
	"lid",
	"lids",
	"lash",
	"cheek",
	"cheeks",
	"lip",
	"lips",
	"nostril",
	"nose",
	"nasal",
	"eyelidupper",
	"eyelidlower",
	"upperlid",
	"lowerlid",
	"smile",
	"frown",
	"squint",
}

@(private)
Creature_Exact_Rule :: struct {
	token: string,
	part:  Creature_Part,
	tier:  Creature_Tier,
}

// Word-boundary matches: checked in priority order (Hair > Wing > Antenna >
// Tail > Horn > Ear > Jaw > Fin > Tentacle > Branch > Leg > Arm > Hips >
// Head > Neck > Spine) so compound names never let low-priority tokens win.
@(private)
CREATURE_EXACT_RULES := [?]Creature_Exact_Rule {
	// Hair / cloth / accessories
	{"hair", .Hair, .None},
	{"mane", .Hair, .None},
	{"skirt", .Hair, .None},
	{"cape", .Hair, .None},
	{"earring", .Hair, .None},
	// Wings
	{"wing", .Wing, .None},
	{"wings", .Wing, .None},
	{"ala", .Wing, .None},
	{"alae", .Wing, .None},
	{"aile", .Wing, .None},
	{"ailes", .Wing, .None},
	{"hane", .Wing, .None},
	{"alula", .Wing, .None},
	{"pinion", .Wing, .None},
	{"halter", .Wing, .None},
	{"haltere", .Wing, .None},
	// Antennae
	{"antenna", .Antenna, .None},
	{"antennae", .Antenna, .None},
	{"antenne", .Antenna, .None},
	{"antennen", .Antenna, .None},
	{"feeler", .Antenna, .None},
	{"feelers", .Antenna, .None},
	{"fuhler", .Antenna, .None},
	{"fuehler", .Antenna, .None},
	{"hige", .Antenna, .None},
	{"shokaku", .Antenna, .None},
	// Tails
	{"tail", .Tail, .None},
	{"tails", .Tail, .None},
	{"cola", .Tail, .None},
	{"queue", .Tail, .None},
	{"telson", .Tail, .None},
	{"fluke", .Tail, .None},
	{"rectrices", .Tail, .None},
	// Horns & antlers
	{"horn", .Horn, .None},
	{"horns", .Horn, .None},
	{"antler", .Horn, .None},
	{"antlers", .Horn, .None},
	// Ears
	{"ear", .Ear, .None},
	{"ears", .Ear, .None},
	{"pinna", .Ear, .None},
	{"mimi", .Ear, .None},
	// Jaws & beaks
	{"jaw", .Jaw, .None},
	{"jaws", .Jaw, .None},
	{"chin", .Jaw, .None},
	{"beak", .Jaw, .None},
	{"bill", .Jaw, .None},
	{"snout", .Jaw, .None},
	{"muzzle", .Jaw, .None},
	{"tongue", .Jaw, .None},
	{"fang", .Jaw, .None},
	{"fangs", .Jaw, .None},
	{"tusk", .Jaw, .None},
	{"tusks", .Jaw, .None},
	{"ago", .Jaw, .None},
	// Fins
	{"fin", .Fin, .None},
	{"fins", .Fin, .None},
	// Tentacles
	{"tentacle", .Tentacle, .None},
	{"tentacles", .Tentacle, .None},
	// Legs & feet
	{"leg", .Leg, .None},
	{"legs", .Leg, .None},
	{"paw", .Leg, .None},
	{"paws", .Leg, .None},
	{"hoof", .Leg, .None},
	{"hooves", .Leg, .None},
	{"hock", .Leg, .None},
	{"hocks", .Leg, .None},
	{"shin", .Leg, .None},
	{"calf", .Leg, .None},
	{"thigh", .Leg, .None},
	{"femur", .Leg, .None},
	{"tibia", .Leg, .None},
	{"fibula", .Leg, .None},
	{"patella", .Leg, .None},
	{"coxa", .Leg, .None},
	{"tarsus", .Leg, .None},
	{"pretarsus", .Leg, .None},
	{"crus", .Leg, .None},
	{"unguis", .Leg, .None},
	{"foot", .Leg, .None},
	{"feet", .Leg, .None},
	{"toe", .Leg, .None},
	{"toes", .Leg, .None},
	{"claw", .Leg, .None},
	{"claws", .Leg, .None},
	{"talon", .Leg, .None},
	{"talons", .Leg, .None},
	{"stifle", .Leg, .None},
	{"gaskin", .Leg, .None},
	{"pastern", .Leg, .None},
	{"fetlock", .Leg, .None},
	{"cannon", .Leg, .None},
	{"pes", .Leg, .None},
	{"pad", .Leg, .None},
	{"heel", .Leg, .None},
	{"knee", .Leg, .None},
	{"knees", .Leg, .None},
	{"ankle", .Leg, .None},
	{"metatarsal", .Leg, .None},
	// Arms & hands
	{"arm", .Arm, .None},
	{"arms", .Arm, .None},
	{"hand", .Arm, .None},
	{"hands", .Arm, .None},
	{"wrist", .Arm, .None},
	{"palm", .Arm, .None},
	{"elbow", .Arm, .None},
	{"ulna", .Arm, .None},
	{"radius", .Arm, .None},
	{"carpus", .Arm, .None},
	{"manus", .Arm, .None},
	{"palp", .Arm, .None},
	{"palps", .Arm, .None},
	{"chela", .Arm, .None},
	// Trunk
	{"hip", .Hips, .None},
	{"hips", .Hips, .None},
	{"pelvis", .Hips, .None},
	{"croup", .Hips, .None},
	{"rump", .Hips, .None},
	{"sacrum", .Hips, .None},
	{"ilium", .Hips, .None},
	{"pedicel", .Hips, .None},
	{"petiole", .Hips, .None},
	{"koshi", .Hips, .None},
	{"head", .Head, .None},
	{"skull", .Head, .None},
	{"cranium", .Head, .None},
	{"crest", .Head, .None},
	{"atama", .Head, .None},
	{"neck", .Neck, .None},
	{"nape", .Neck, .None},
	{"throat", .Neck, .None},
	{"kubi", .Neck, .None},
	{"spine", .Spine, .None},
	{"chest", .Spine, .None},
	{"torso", .Spine, .None},
	{"thorax", .Spine, .None},
	{"abdomen", .Spine, .None},
	{"gaster", .Spine, .None},
	{"waist", .Spine, .None},
	{"withers", .Spine, .None},
	{"lumbar", .Spine, .None},
	{"sternum", .Spine, .None},
	{"breast", .Spine, .None},
	{"rib", .Spine, .None},
	{"ribs", .Spine, .None},
	{"body", .Spine, .None},
	{"dou", .Spine, .None},
}

@(private)
Creature_Word_Rule :: struct {
	needle: string,
	part:   Creature_Part,
	tier:   Creature_Tier,
}

// Ordered from most specific to general so hair/wings/compound leg names
// never collide with generic finger/arm/tail substrings.
@(private)
CREATURE_WORD_RULES := [?]Creature_Word_Rule {
	// Hair / cloth / mane (must precede tail & wing)
	{"hair", .Hair, .None},
	{"mane", .Hair, .None},
	{"braid", .Hair, .None},
	{"ponytail", .Hair, .None},
	{"pigtail", .Hair, .None},
	{"twintail", .Hair, .None},
	{"skirt", .Hair, .None},
	{"cape", .Hair, .None},
	{"cloak", .Hair, .None},
	{"scarf", .Hair, .None},
	{"ribbon", .Hair, .None},
	{"cloth", .Hair, .None},
	{"tassel", .Hair, .None},
	{"tabard", .Hair, .None},
	{"apron", .Hair, .None},
	{"earring", .Hair, .None},
	// Wings (must precede finger/arm/hand substrings so bat/dragon wing digits stay .Wing)
	{"wing", .Wing, .None},
	{"pinion", .Wing, .None},
	{"feather", .Wing, .None},
	{"plume", .Wing, .None},
	{"plumage", .Wing, .None},
	{"primaries", .Wing, .None},
	{"secondaries", .Wing, .None},
	{"tertials", .Wing, .None},
	{"alula", .Wing, .None},
	{"covert", .Wing, .None},
	{"remiges", .Wing, .None},
	{"patagium", .Wing, .None},
	{"propatagium", .Wing, .None},
	{"wingmembrane", .Wing, .None},
	{"membrane", .Wing, .None},
	{"elytra", .Wing, .None},
	{"elytron", .Wing, .None},
	{"haltere", .Wing, .None},
	{"halter", .Wing, .None},
	{"fluegel", .Wing, .None},
	{"flugel", .Wing, .None},
	{"tsubasa", .Wing, .None},
	{"flight", .Wing, .None},
	// Antennae & feelers
	{"antenna", .Antenna, .None},
	{"antennule", .Antenna, .None},
	{"antenne", .Antenna, .None},
	{"feeler", .Antenna, .None},
	{"fuhler", .Antenna, .None},
	{"fuehler", .Antenna, .None},
	{"whisker", .Antenna, .None},
	{"barbel", .Antenna, .None},
	{"shokaku", .Antenna, .None},
	{"shokkaku", .Antenna, .None},
	// Tails (must precede general spine/fin)
	{"tail", .Tail, .None},
	{"caudal", .Tail, .None},
	{"coccyx", .Tail, .None},
	{"urostyle", .Tail, .None},
	{"pygostyle", .Tail, .None},
	{"rectrices", .Tail, .None},
	{"fluke", .Tail, .None},
	{"rattle", .Tail, .None},
	{"stinger", .Tail, .None},
	{"telson", .Tail, .None},
	{"shippo", .Tail, .None},
	{"schwanz", .Tail, .None},
	// Ears, horns, jaws
	{"earl", .Ear, .None},
	{"earr", .Ear, .None},
	{"earbase", .Ear, .None},
	{"eartip", .Ear, .None},
	{"pinna", .Ear, .None},
	{"horn", .Horn, .None},
	{"antler", .Horn, .None},
	{"browtine", .Horn, .None},
	{"jaw", .Jaw, .None},
	{"mandible", .Jaw, .None},
	{"maxilla", .Jaw, .None},
	{"mouth", .Jaw, .None},
	{"tongue", .Jaw, .None},
	{"snout", .Jaw, .None},
	{"muzzle", .Jaw, .None},
	{"beak", .Jaw, .None},
	{"rostrum", .Jaw, .None},
	// Tentacles & fins
	{"tentacle", .Tentacle, .None},
	{"proboscis", .Tentacle, .None},
	{"dorsalfin", .Fin, .None},
	{"pectoralfin", .Fin, .None},
	{"pelvicfin", .Fin, .None},
	{"analfin", .Fin, .None},
	{"ventralfin", .Fin, .None},
	{"caudalfin", .Fin, .None},
	{"adiposefin", .Fin, .None},
	{"flipper", .Fin, .None},
	// Explicit front/fore legs (must precede forearm/arm checks!)
	{"foreleg", .Leg, .Front},
	{"forelimb", .Leg, .Front},
	{"frontleg", .Leg, .Front},
	{"frontlimb", .Leg, .Front},
	{"frontupperleg", .Leg, .Front},
	{"frontlowerleg", .Leg, .Front},
	{"frontlegupper", .Leg, .Front},
	{"frontleglower", .Leg, .Front},
	{"frontthigh", .Leg, .Front},
	{"forethigh", .Leg, .Front},
	{"frontshin", .Leg, .Front},
	{"foreshin", .Leg, .Front},
	{"frontcalf", .Leg, .Front},
	{"forecalf", .Leg, .Front},
	{"fronthock", .Leg, .Front},
	{"forehock", .Leg, .Front},
	{"frontpaw", .Leg, .Front},
	{"forepaw", .Leg, .Front},
	{"frontfoot", .Leg, .Front},
	{"forefoot", .Leg, .Front},
	{"fronthoof", .Leg, .Front},
	{"forehoof", .Leg, .Front},
	{"fronttoe", .Leg, .Front},
	{"foretoe", .Leg, .Front},
	{"frontclaw", .Leg, .Front},
	{"foreclaw", .Leg, .Front},
	{"frontankle", .Leg, .Front},
	{"foreankle", .Leg, .Front},
	{"frontknee", .Leg, .Front},
	{"foreknee", .Leg, .Front},
	{"frontcannon", .Leg, .Front},
	{"frontpastern", .Leg, .Front},
	{"maeashi", .Leg, .Front},
	// Explicit hind/back/rear legs
	{"hindleg", .Leg, .Back},
	{"hindlimb", .Leg, .Back},
	{"backleg", .Leg, .Back},
	{"backlimb", .Leg, .Back},
	{"rearleg", .Leg, .Back},
	{"rearlimb", .Leg, .Back},
	{"hindupperleg", .Leg, .Back},
	{"hindlowerleg", .Leg, .Back},
	{"backupperleg", .Leg, .Back},
	{"backlowerleg", .Leg, .Back},
	{"rearupperleg", .Leg, .Back},
	{"rearlowerleg", .Leg, .Back},
	{"hindthigh", .Leg, .Back},
	{"backthigh", .Leg, .Back},
	{"rearthigh", .Leg, .Back},
	{"hindshin", .Leg, .Back},
	{"backshin", .Leg, .Back},
	{"rearshin", .Leg, .Back},
	{"hindcalf", .Leg, .Back},
	{"backcalf", .Leg, .Back},
	{"rearcalf", .Leg, .Back},
	{"hindhock", .Leg, .Back},
	{"backhock", .Leg, .Back},
	{"rearhock", .Leg, .Back},
	{"hindpaw", .Leg, .Back},
	{"backpaw", .Leg, .Back},
	{"rearpaw", .Leg, .Back},
	{"hindfoot", .Leg, .Back},
	{"backfoot", .Leg, .Back},
	{"rearfoot", .Leg, .Back},
	{"hindhoof", .Leg, .Back},
	{"backhoof", .Leg, .Back},
	{"rearhoof", .Leg, .Back},
	{"hindtoe", .Leg, .Back},
	{"backtoe", .Leg, .Back},
	{"reartoe", .Leg, .Back},
	{"hindclaw", .Leg, .Back},
	{"backclaw", .Leg, .Back},
	{"rearclaw", .Leg, .Back},
	{"hindankle", .Leg, .Back},
	{"backankle", .Leg, .Back},
	{"rearankle", .Leg, .Back},
	{"hindknee", .Leg, .Back},
	{"backknee", .Leg, .Back},
	{"rearknee", .Leg, .Back},
	{"hindcannon", .Leg, .Back},
	{"hindpastern", .Leg, .Back},
	{"ushiroashi", .Leg, .Back},
	// Mid & multiped/arthropod legs
	{"midleg", .Leg, .Mid},
	{"midlimb", .Leg, .Mid},
	{"middleleg", .Leg, .Mid},
	{"centerleg", .Leg, .Mid},
	{"spiderleg", .Leg, .None},
	{"insectleg", .Leg, .None},
	{"walkleg", .Leg, .None},
	{"proleg", .Leg, .None},
	{"pleopod", .Leg, .None},
	{"pereiopod", .Leg, .None},
	{"coxa", .Leg, .None},
	{"trochanter", .Leg, .None},
	{"patella", .Leg, .None},
	{"tarsomere", .Leg, .None},
	{"metatarsus", .Leg, .None},
	{"metatarsal", .Leg, .None},
	{"pretarsus", .Leg, .None},
	{"tarsus", .Leg, .None},
	{"calcaneus", .Leg, .None},
	{"thigh", .Leg, .None},
	{"upleg", .Leg, .None},
	{"upperleg", .Leg, .None},
	{"legupper", .Leg, .None},
	{"femur", .Leg, .None},
	{"calf", .Leg, .None},
	{"lowerleg", .Leg, .None},
	{"leglower", .Leg, .None},
	{"shin", .Leg, .None},
	{"tibia", .Leg, .None},
	{"fibula", .Leg, .None},
	{"stifle", .Leg, .None},
	{"gaskin", .Leg, .None},
	{"hock", .Leg, .None},
	{"cannon", .Leg, .None},
	{"pastern", .Leg, .None},
	{"fetlock", .Leg, .None},
	{"hoof", .Leg, .None},
	{"paw", .Leg, .None},
	{"talon", .Leg, .None},
	{"toephalanx", .Leg, .None},
	{"toedigit", .Leg, .None},
	{"toeball", .Leg, .None},
	{"foot", .Leg, .None},
	{"ankle", .Leg, .None},
	{"toe", .Leg, .None},
	{"legknee", .Leg, .None},
	// Arms & claws/pincers
	{"forearm", .Arm, .None},
	{"lowerarm", .Arm, .None},
	{"armlower", .Arm, .None},
	{"forarm", .Arm, .None},
	{"upperarm", .Arm, .None},
	{"armupper", .Arm, .None},
	{"humerus", .Arm, .None},
	{"clavicle", .Arm, .None},
	{"collar", .Arm, .None},
	{"shoulder", .Arm, .None},
	{"scapula", .Arm, .None},
	{"carpus", .Arm, .None},
	{"metacarpus", .Arm, .None},
	{"manus", .Arm, .None},
	{"hand", .Arm, .None},
	{"wrist", .Arm, .None},
	{"palm", .Arm, .None},
	{"pincer", .Arm, .None},
	{"chelicera", .Arm, .None},
	{"pedipalp", .Arm, .None},
	{"thumb", .Arm, .None},
	{"pollex", .Arm, .None},
	{"index", .Arm, .None},
	{"pointer", .Arm, .None},
	{"ring", .Arm, .None},
	{"pinky", .Arm, .None},
	{"pinkie", .Arm, .None},
	{"finger", .Arm, .None},
	// Trunk
	{"thorax", .Spine, .None},
	{"prothorax", .Spine, .None},
	{"mesothorax", .Spine, .None},
	{"metathorax", .Spine, .None},
	{"pronotum", .Spine, .None},
	{"mesonotum", .Spine, .None},
	{"metanotum", .Spine, .None},
	{"cephalothorax", .Spine, .None},
	{"prosoma", .Spine, .None},
	{"abdomen", .Spine, .None},
	{"metasoma", .Spine, .None},
	{"opisthosoma", .Spine, .None},
	{"gaster", .Spine, .None},
	{"spine", .Spine, .None},
	{"chest", .Spine, .None},
	{"torso", .Spine, .None},
	{"waist", .Spine, .None},
	{"lumbar", .Spine, .None},
	{"thoracic", .Spine, .None},
	{"dorsal", .Spine, .None},
	{"ribcage", .Spine, .None},
	{"sternum", .Spine, .None},
	{"withers", .Spine, .None},
	{"pelvis", .Hips, .None},
	{"hips", .Hips, .None},
	{"croup", .Hips, .None},
	{"sacrum", .Hips, .None},
	{"ilium", .Hips, .None},
	{"ischium", .Hips, .None},
	{"pedicel", .Hips, .None},
	{"petiole", .Hips, .None},
	{"neck", .Neck, .None},
	{"cervical", .Neck, .None},
	{"head", .Head, .None},
	{"skull", .Head, .None},
	{"cranium", .Head, .None},
	// Procedural medial branches
	{"branch", .Branch, .None},
}

// Parses a bone name for creature anatomical role, side, front/mid/back tier,
// and whether it is a structural terminal tip rather than a control/IK helper.
@(private)
creature_read_name :: proc(full: string) -> (cn: Creature_Name) {
	text := full
	if i := strings.last_index_any(text, ":|"); i >= 0 {
		text = text[i + 1:]
	}
	words: [16]string
	count := split_words(text, words[:])
	kept := make([dynamic]string, 0, count, context.temp_allocator)
	buffer: [96]byte
	used := 0
	after_noise := false
	number_found := false
	hard_helper := false
	soft_tip := false
	has_front := false
	has_fore := false

	for w in words[:count] {
		if is_number(w) {
			if after_noise {
				continue
			}
			if !number_found {
				cn.number = parse_small(w)
				number_found = true
			}
		} else {
			after_noise = false
			if s, t, front_tok, fore_tok, matched := creature_side_tier_token(w); matched {
				if s != .None && cn.side == .None {
					cn.side = s
				}
				if t != .None && cn.tier == .None {
					cn.tier = t
				}
				has_front ||= front_tok
				has_fore ||= fore_tok
				continue
			}
			noise := false
			for n in CREATURE_NOISE {
				if equal_fold(w, n) {
					noise = true
					break
				}
			}
			if noise {
				after_noise = true
				continue
			}
			for h in CREATURE_HELPER {
				if equal_fold(w, h) {
					cn.helper = true
					if equal_fold(w, "tip") || equal_fold(w, "end") {
						soft_tip = true
					}
					break
				}
			}
			for hh in CREATURE_HARD_HELPER {
				if equal_fold(w, hh) {
					hard_helper = true
					break
				}
			}
		}
		append(&kept, w)
		for c in transmute([]byte)w {
			if used < len(buffer) {
				buffer[used] = to_lower(c)
				used += 1
			}
		}
	}

	cn.words = strings.clone(string(buffer[:used]), context.temp_allocator)
	cn.helper ||= strings.contains(text, "ＩＫ")
	if cn.side == .None {
		switch {
		case strings.has_prefix(text, "左"):
			cn.side = .Left
		case strings.has_prefix(text, "右"):
			cn.side = .Right
		}
	}

	// Kanji / full-width creature cues.
	switch {
	case strings.contains(text, "尻尾") || strings.contains(text, "しっぽ"):
		cn.part = .Tail
	case strings.contains(text, "翼") || strings.contains(text, "羽根") || (strings.has_suffix(text, "羽") && !strings.contains(text, "羽織")):
		cn.part = .Wing
	case strings.contains(text, "触角"):
		cn.part = .Antenna
	case strings.contains(text, "前足") || strings.contains(text, "前脚"):
		cn.part, cn.tier = .Leg, .Front
	case strings.contains(text, "後足") || strings.contains(text, "後脚"):
		cn.part, cn.tier = .Leg, .Back
	case strings.contains(text, "耳"):
		cn.part = .Ear
	case strings.contains(text, "顎"):
		cn.part = .Jaw
	}

	if cn.part == .None {
		cn.part, cn.tier = creature_classify_words(cn.words, kept[:], cn.side, cn.tier, has_front, has_fore)
	}
	for fw in CREATURE_FACE_WORDS {
		for k in kept {
			if equal_fold(k, fw) {
				cn.face_only = true
				break
			}
		}
	}
	if cn.face_only && cn.part == .Leg {
		cn.part = .None
	}
	if !hard_helper && !cn.face_only && (cn.part == .None || (cn.part == .Leg && cn.tier == .None)) {
		if key := creature_bone_key(full, context.temp_allocator); key != "" {
			if cn.tier == .None {
				switch {
				case strings.has_prefix(key, "front_"):
					cn.tier = .Front
				case strings.has_prefix(key, "back_"):
					cn.tier = .Back
				case strings.has_prefix(key, "mid_"):
					cn.tier = .Mid
				}
			}
			if cn.part == .None {
				switch {
				case strings.has_prefix(key, "wing") || key == "elytra" || strings.has_prefix(key, "elytra_") || strings.has_prefix(key, "front_wing") || strings.has_prefix(key, "back_wing"):
					cn.part = .Wing
				case strings.has_prefix(key, "antenna"):
					cn.part = .Antenna
				case strings.has_prefix(key, "tail"):
					cn.part = .Tail
				case strings.has_prefix(key, "tentacle"):
					cn.part = .Tentacle
				case strings.has_prefix(key, "flipper") || strings.has_prefix(key, "front_flipper") || strings.has_prefix(key, "back_flipper") || strings.has_prefix(key, "fin") || strings.contains(key, "_fin"):
					cn.part = .Fin
				case strings.has_prefix(key, "pedipalp") || strings.has_prefix(key, "chelicera"):
					cn.part = .Arm
				case strings.has_prefix(key, "ear"):
					cn.part = .Ear
				case strings.has_prefix(key, "horn") || strings.has_prefix(key, "antler"):
					cn.part = .Horn
				case strings.has_prefix(key, "jaw") || key == "upper_jaw" || strings.has_prefix(key, "snout") || strings.has_prefix(key, "tongue") || strings.has_prefix(key, "fang"):
					cn.part = .Jaw
				case strings.has_prefix(key, "front_") || strings.has_prefix(key, "back_") || strings.has_prefix(key, "mid_") || strings.has_prefix(key, "leg_") || strings.has_prefix(key, "thigh") || strings.has_prefix(key, "calf") || strings.has_prefix(key, "hock") || strings.has_prefix(key, "pastern") || strings.has_prefix(key, "foot") || strings.has_prefix(key, "toe"):
					cn.part = .Leg
				case key == "hips":
					cn.part = .Hips
				case strings.has_prefix(key, "neck"):
					cn.part = .Neck
				case strings.has_prefix(key, "head"):
					cn.part = .Head
				case strings.has_prefix(key, "spine") || strings.has_prefix(key, "chest") || strings.has_prefix(key, "upper_chest") || strings.has_prefix(key, "thorax") || strings.has_prefix(key, "abdomen") || strings.has_prefix(key, "lumbar"):
					cn.part = .Spine
				}
			}
		}
	}
	if !hard_helper && soft_tip {
		for tip in CREATURE_ANATOMICAL_TIPS {
			if strings.contains(cn.words, tip) {
				cn.anatomical_tip = true
				cn.helper = false
				break
			}
		}
		if !cn.anatomical_tip && !cn.face_only {
			#partial switch cn.part {
			case .Wing, .Tail, .Antenna, .Head, .Tentacle, .Fin, .Jaw:
				cn.anatomical_tip = true
				cn.helper = false
			case .Spine:
				if strings.contains(cn.words, "abdomen") || strings.contains(cn.words, "thorax") || strings.contains(cn.words, "gaster") {
					cn.anatomical_tip = true
					cn.helper = false
				}
			}
		}
	}
	return
}

@(private)
creature_side_tier_token :: proc(w: string) -> (side: Side, tier: Creature_Tier, is_front: bool, is_fore: bool, ok: bool) {
	switch {
	case equal_fold(w, "l") || equal_fold(w, "left") || equal_fold(w, "lf") || equal_fold(w, "lft") || equal_fold(w, "links") || equal_fold(w, "gauche") || equal_fold(w, "izq") || equal_fold(w, "izquierda") || equal_fold(w, "sinistra") || equal_fold(w, "sx") || equal_fold(w, "hidari"):
		return .Left, .None, false, false, true
	case equal_fold(w, "r") || equal_fold(w, "right") || equal_fold(w, "rt") || equal_fold(w, "rgt") || equal_fold(w, "rechts") || equal_fold(w, "droite") || equal_fold(w, "der") || equal_fold(w, "derecha") || equal_fold(w, "destra") || equal_fold(w, "dx") || equal_fold(w, "migi"):
		return .Right, .None, false, false, true
	case equal_fold(w, "fl") || equal_fold(w, "frontleft") || equal_fold(w, "leftfront"):
		return .Left, .Front, true, false, true
	case equal_fold(w, "fr") || equal_fold(w, "frontright") || equal_fold(w, "rightfront"):
		return .Right, .Front, true, false, true
	case equal_fold(w, "foreleft") || equal_fold(w, "leftfore"):
		return .Left, .Front, false, true, true
	case equal_fold(w, "foreright") || equal_fold(w, "rightfore"):
		return .Right, .Front, false, true, true
	case equal_fold(w, "ml") || equal_fold(w, "lm") || equal_fold(w, "midleft") || equal_fold(w, "leftmid") || equal_fold(w, "middleleft") || equal_fold(w, "leftmiddle"):
		return .Left, .Mid, false, false, true
	case equal_fold(w, "mr") || equal_fold(w, "rm") || equal_fold(w, "midright") || equal_fold(w, "rightmid") || equal_fold(w, "middleright") || equal_fold(w, "rightmiddle"):
		return .Right, .Mid, false, false, true
	case equal_fold(w, "bl") || equal_fold(w, "lb") || equal_fold(w, "hl") || equal_fold(w, "lh") || equal_fold(w, "rl") || equal_fold(w, "backleft") || equal_fold(w, "leftback") || equal_fold(w, "hindleft") || equal_fold(w, "lefthind") || equal_fold(w, "rearleft") || equal_fold(w, "leftrear"):
		return .Left, .Back, false, false, true
	case equal_fold(w, "br") || equal_fold(w, "rb") || equal_fold(w, "hr") || equal_fold(w, "rh") || equal_fold(w, "rr") || equal_fold(w, "backright") || equal_fold(w, "rightback") || equal_fold(w, "hindright") || equal_fold(w, "righthind") || equal_fold(w, "rearright") || equal_fold(w, "rightrear"):
		return .Right, .Back, false, false, true
	case equal_fold(w, "front") || equal_fold(w, "anterior") || equal_fold(w, "frontmost") || equal_fold(w, "mae"):
		return .None, .Front, true, false, true
	case equal_fold(w, "fore"):
		return .None, .None, false, true, true
	case equal_fold(w, "hind") || equal_fold(w, "back") || equal_fold(w, "rear") || equal_fold(w, "posterior") || equal_fold(w, "backmost") || equal_fold(w, "ushiro"):
		return .None, .Back, false, false, true
	}
	return .None, .None, false, false, false
}

@(private)
creature_classify_words :: proc(words: string, kept: []string, side: Side, in_tier: Creature_Tier, has_front, has_fore: bool) -> (part: Creature_Part, tier: Creature_Tier) {
	tier = in_tier
	for k in kept {
		if equal_fold(k, "middle") || equal_fold(k, "mid") {
			if tier == .None {
				tier = .Mid
			}
		}
	}
	// Check exact rules in priority order so higher-precedence anatomical words
	// win over generic ones anywhere in the bone name.
	for r in CREATURE_EXACT_RULES {
		for k in kept {
			if equal_fold(k, r.token) {
				part = r.part
				if r.tier != .None && tier == .None {
					tier = r.tier
				}
				if part == .Hips && side != .None && equal_fold(k, "hip") {
					part = .Leg
				}
				if part == .Arm {
					is_human_arm_word := equal_fold(k, "arm") || equal_fold(k, "arms") || equal_fold(k, "hand") || equal_fold(k, "hands") || equal_fold(k, "wrist") || equal_fold(k, "palm") || equal_fold(k, "elbow")
					if has_front || (has_fore && !is_human_arm_word) {
						part = .Leg
						tier = .Front
					}
				} else if has_fore && tier == .None && (part == .Leg || part == .Wing) {
					tier = .Front
				}
				return
			}
		}
	}
	for r in CREATURE_WORD_RULES {
		if strings.contains(words, r.needle) {
			part = r.part
			if r.tier != .None && tier == .None {
				tier = r.tier
			}
			if part == .Arm {
				is_human_arm_sub := r.needle == "forearm" || r.needle == "forarm" || r.needle == "lowerarm" || r.needle == "armlower" || r.needle == "upperarm" || r.needle == "armupper" || r.needle == "hand" || r.needle == "wrist" || r.needle == "palm"
				if has_front || (has_fore && !is_human_arm_sub) {
					part = .Leg
					tier = .Front
				}
			} else if has_fore && tier == .None && (part == .Leg || part == .Wing) {
				tier = .Front
			}
			return
		}
	}
	// Side-tagged "ball_L" / "ball_R" (exact token "ball") is the foot's ball.
	if side != .None {
		for k in kept {
			if equal_fold(k, "ball") {
				return .Leg, tier
			}
		}
	}
	return .None, tier
}

@(private)
creature_analyze_skeleton :: proc(skeleton: Skeleton, allocator := context.temp_allocator) -> []Creature_Name {
	cnames := make([]Creature_Name, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		cnames[i] = creature_read_name(b.name)
	}
	return cnames
}

// Whether a sibling reflects across the middle line, tolerating different chain lengths.
@(private)
creature_has_mirror :: proc(rig: Rig, cnames: []Creature_Name, bone: int) -> bool {
	if has_mirror(rig, bone) {
		return true
	}
	parent := rig.skeleton.bones[bone].parent
	a := across(rig, bone)
	if parent < 0 || abs(a) < 0.02 * rig.height {
		return false
	}
	reflected := rig.position[bone] - 2 * a * rig.lateral
	reach_b := creature_subtree_reach(rig, bone)
	cb := cnames[bone]
	for c in rig.children[parent] {
		if c == bone || rig.names[c].helper || cnames[c].helper {
			continue
		}
		if linalg.length(rig.position[c] - reflected) >= 0.30 * abs(a) {
			continue
		}
		reach_c := creature_subtree_reach(rig, c)
		if max(reach_b, reach_c) > 2.5 * min(reach_b, reach_c) + 0.05 * rig.height {
			continue
		}
		cc := cnames[c]
		if cb.part != .None && cc.part != .None && cb.part != cc.part {
			continue
		}
		return true
	}
	return false
}

@(private)
creature_strip_ns :: proc(name: string) -> string {
	if i := strings.last_index_any(name, ":|"); i >= 0 {
		return name[i + 1:]
	}
	return name
}

@(private)
creature_has_prefix_fold :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && equal_fold(s[:len(prefix)], prefix)
}

@(private)
creature_is_rigify_mech :: proc(name: string) -> bool {
	base := creature_strip_ns(name)
	for pfx in ([?]string{"org-", "org_", "mch-", "mch_", "wgt-", "wgt_", "ctrl-", "ctrl_", "ik-", "ik_", "tgt-", "tgt_", "vis-", "vis_"}) {
		if creature_has_prefix_fold(base, pfx) {
			return true
		}
	}
	return false
}

@(private)
creature_subtree_reach :: proc(rig: Rig, root: int) -> f32 {
	best: f32
	origin := rig.position[root]
	for i in root ..< len(rig.position) {
		if i == root || is_ancestor(rig.skeleton, root, i) {
			best = max(best, linalg.length(rig.position[i] - origin))
		}
	}
	return best
}

// Refines a non-humanoid Rig: restores anatomical terminal tips (wing_tip,
// abdomen_end, etc.), propagates external side names (FL/FR/BL/BR), and
// recovers left/forward axes when asymmetric chain lengths hid mirror pairs.
@(private)
creature_refine_rig :: proc(rig: ^Rig, cnames: []Creature_Name, known: bool) {
	has_rigify_mech := false
	for b in rig.skeleton.bones {
		base := creature_strip_ns(b.name)
		for pfx in ([?]string{"org-", "org_", "mch-", "mch_", "wgt-", "wgt_", "ctrl-", "ctrl_"}) {
			if creature_has_prefix_fold(base, pfx) {
				has_rigify_mech = true
				break
			}
		}
		if has_rigify_mech {
			break
		}
	}
	for i in 0 ..< len(rig.names) {
		if cnames[i].anatomical_tip {
			rig.names[i].helper = false
		}
		if rig.names[i].side == .None && cnames[i].side != .None {
			rig.names[i].side = cnames[i].side
		}
		base := creature_strip_ns(rig.skeleton.bones[i].name)
		is_def := strings.has_prefix(base, "DEF-")
		if !known && !cnames[i].helper && !creature_is_rigify_mech(rig.skeleton.bones[i].name) && (!has_rigify_mech || is_def) {
			#partial switch cnames[i].part {
			case .Leg, .Wing, .Antenna, .Tail, .Branch, .Arm, .Hips, .Spine, .Neck, .Head:
				rig.names[i].helper = false
			}
		}
	}
	if known || len(rig.position) < 2 {
		return
	}

	// Re-evaluate mirrored pairs allowing unequal chain bone counts.
	reach := make([]f32, len(rig.position), context.temp_allocator)
	for i in 0 ..< len(rig.position) {
		for p := rig.skeleton.bones[i].parent; p >= 0; p = rig.skeleton.bones[p].parent {
			reach[p] = max(reach[p], linalg.length(rig.position[i] - rig.position[p]))
		}
	}
	has_equal_pairs := false
	for list in rig.children {
		for a in 0 ..< len(list) {
			for b in a + 1 ..< len(list) {
				ca, cb := list[a], list[b]
				if rig.names[ca].helper || rig.names[cb].helper || cnames[ca].face_only || cnames[cb].face_only {
					continue
				}
				na, nb := cnames[ca], cnames[cb]
				if na.side != .None && nb.side != .None && na.side == nb.side {
					continue
				}
				if (na.side != .None) != (nb.side != .None) {
					continue
				}
				if na.part == .Tail || na.part == .Hair || na.part == .Ear || na.part == .Jaw || na.part == .Horn || nb.part == .Tail || nb.part == .Hair || nb.part == .Ear || nb.part == .Jaw || nb.part == .Horn {
					continue
				}
				if na.part != .None && nb.part != .None && na.part != nb.part {
					continue
				}
				if rig.count[ca] < 2 || rig.count[ca] != rig.count[cb] {
					continue
				}
				if max(reach[ca], reach[cb]) > 2 * min(reach[ca], reach[cb]) + 0.01 * rig.height {
					continue
				}
				d := rig.position[ca] - rig.position[cb]
				d -= rig.up * linalg.dot(d, rig.up)
				if linalg.length(d) >= 0.02 * rig.height {
					has_equal_pairs = true
					break
				}
			}
			if has_equal_pairs {
				break
			}
		}
		if has_equal_pairs {
			break
		}
	}
	Pair :: struct {
		d, mid: [3]f32,
		weight: f32,
	}
	if !has_equal_pairs {
		pairs := make([dynamic]Pair, context.temp_allocator)
		for list in rig.children {
			for a in 0 ..< len(list) {
				for b in a + 1 ..< len(list) {
					ca, cb := list[a], list[b]
					if rig.names[ca].helper || rig.names[cb].helper || cnames[ca].face_only || cnames[cb].face_only {
						continue
					}
					na, nb := cnames[ca], cnames[cb]
					if na.side != .None && nb.side != .None && na.side == nb.side {
						continue
					}
					if (na.side != .None) != (nb.side != .None) {
						continue
					}
					if na.part == .Tail || na.part == .Hair || na.part == .Ear || na.part == .Jaw || na.part == .Horn || nb.part == .Tail || nb.part == .Hair || nb.part == .Ear || nb.part == .Jaw || nb.part == .Horn {
						continue
					}
					if na.part != .None && nb.part != .None && na.part != nb.part {
						continue
					}
					if min(rig.count[ca], rig.count[cb]) < 2 {
						continue
					}
					if max(reach[ca], reach[cb]) > 2.5 * min(reach[ca], reach[cb]) + 0.02 * rig.height {
						continue
					}
					d := rig.position[ca] - rig.position[cb]
					d -= rig.up * linalg.dot(d, rig.up)
					if linalg.length(d) < 0.02 * rig.height {
						continue
					}
					named := na.side != .None && nb.side != .None && na.side != nb.side && na.tier == nb.tier && na.number == nb.number && (na.part == nb.part || na.words == nb.words)
					weight := f32(min(rig.count[ca], rig.count[cb])) * (named ? 10 : 1)
					append(&pairs, Pair{linalg.normalize(d), 0.5 * (rig.position[ca] + rig.position[cb]), weight})
				}
			}
		}
		if len(pairs) > 0 {
			best: [3]f32
			best_score: f32
			for candidate in pairs {
				score: f32
				for p in pairs {
					if abs(linalg.dot(p.d, candidate.d)) > 0.9 {
						score += p.weight
					}
				}
				if score > best_score {
					best_score, best = score, candidate.d
				}
			}
			sum: [3]f32
			for p in pairs {
				if c := linalg.dot(p.d, best); abs(c) > 0.9 {
					sum += p.d * (c > 0 ? p.weight : -p.weight)
				}
			}
			if linalg.length(sum) > 0 {
				rig.lateral = linalg.normalize(sum)
				mid_sum, mid_weight: f32
				for p in pairs {
					if abs(linalg.dot(p.d, rig.lateral)) > 0.9 {
						mid_sum += p.weight * linalg.dot(p.mid, rig.lateral)
						mid_weight += p.weight
					}
				}
				if mid_weight > 0 {
					rig.center = mid_sum / mid_weight
				}
				if len(rig.subtree_span) == len(rig.position) {
					for i in 0 ..< len(rig.position) {
						a := across(rig^, i)
						rig.subtree_span[i] = {a, a}
					}
					for i := len(rig.position) - 1; i >= 0; i -= 1 {
						if p := rig.skeleton.bones[i].parent; p >= 0 {
							rig.subtree_span[p] = {min(rig.subtree_span[p][0], rig.subtree_span[i][0]), max(rig.subtree_span[p][1], rig.subtree_span[i][1])}
						}
					}
				}
			}
		}
	}

	// Vote left from both read_name and creature_read_name sides, then forward
	// from toes, front-vs-back limbs, or head-vs-pelvis/tail.
	votes: f32
	for i in 0 ..< len(rig.names) {
		side := rig.names[i].side != .None ? rig.names[i].side : cnames[i].side
		a := across(rig^, i)
		if side == .None || abs(a) < 0.04 * rig.height {
			continue
		}
		votes += side == .Left ? (a > 0 ? 1 : -1) : (a > 0 ? -1 : 1)
	}
	if votes == 0 {
		toward := creature_forward_hint(rig^, cnames)
		if linalg.length(toward) > 1e-6 {
			votes = linalg.dot(linalg.cross(rig.up, toward), rig.lateral)
		} else {
			convention := rig.skeleton.up_axis == .Y ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
			votes = linalg.dot(convention, rig.lateral)
		}
	}
	rig.left = votes >= 0 ? rig.lateral : -rig.lateral
	rig.forward = linalg.normalize(linalg.cross(rig.left, rig.up))
}

@(private)
creature_forward_hint :: proc(rig: Rig, cnames: []Creature_Name) -> [3]f32 {
	toward: [3]f32
	for name, i in rig.names {
		p := rig.skeleton.bones[i].parent
		if p >= 0 && (name.kind == .Toe || (len(rig.children[i]) == 0 && rig.names[p].kind == .Foot)) {
			toward += rig.position[i] - rig.position[p]
		}
	}
	toward -= rig.up * linalg.dot(toward, rig.up)
	if linalg.length(toward) > 1e-6 {
		return toward
	}
	front_pos, back_pos: [3]f32
	front_n, back_n := 0, 0
	for cn, i in cnames {
		switch cn.tier {
		case .Front:
			front_pos += rig.position[i]
			front_n += 1
		case .Back:
			back_pos += rig.position[i]
			back_n += 1
		case .None, .Mid:
		}
	}
	if front_n > 0 && back_n > 0 {
		d := front_pos / f32(front_n) - back_pos / f32(back_n)
		d -= rig.up * linalg.dot(d, rig.up)
		if linalg.length(d) > 0.05 * rig.height {
			return d
		}
	}
	head_pos, rear_pos: [3]f32
	head_n, rear_n := 0, 0
	for cn, i in cnames {
		if cn.part == .Head {
			head_pos += rig.position[i]
			head_n += 1
		} else if cn.part == .Hips || cn.part == .Tail {
			rear_pos += rig.position[i]
			rear_n += 1
		}
	}
	if head_n > 0 && rear_n > 0 {
		d := head_pos / f32(head_n) - rear_pos / f32(rear_n)
		d -= rig.up * linalg.dot(d, rig.up)
		if linalg.length(d) > 0.05 * rig.height {
			return d
		}
	}
	return head_direction(rig)
}

// Picks the creature trunk root when find_hips landed on a chest or thorax
// below a central pelvis or arthropod pedicel root.
@(private)
creature_pick_hips :: proc(rig: Rig, cnames: []Creature_Name, hips: int) -> int {
	best := hips
	if best < 0 {
		for cn, i in cnames {
			if cn.part == .Hips {
				return i
			}
		}
		return 0
	}
	// Arthropod thorax carrying legs below a root pedicel that also holds abdomen.
	if p := rig.skeleton.bones[best].parent; p >= 0 && is_central(rig, p) {
		has_rear_abdomen := false
		for c in rig.children[p] {
			if c != best && (cnames[c].part == .Spine || cnames[c].part == .Tail) && is_central(rig, c) {
				has_rear_abdomen = true
			}
		}
		if has_rear_abdomen && cnames[best].part == .Spine && cnames[p].part != .Spine {
			best = p
		}
	}
	// Quadruped/dragon whose front legs were found first on chest while pelvis lies below.
	for p := rig.skeleton.bones[best].parent; p >= 0 && is_central(rig, p); p = rig.skeleton.bones[p].parent {
		if cnames[p].part == .Hips {
			best = p
		}
	}
	return best
}

// Creature-aware trunk path: extends past unnamed/non-spine medial segments on
// snakes or creatures while avoiding tails and jaws.
@(private)
creature_trunk_path :: proc(rig: Rig, cnames: []Creature_Name, hips: int, allocator := context.temp_allocator) -> []int {
	path := trunk_path(rig, hips, allocator)
	if len(path) == 0 {
		return path
	}
	// If trunk_path stopped early at a head/bone whose only continuation is a
	// non-tail spine chain (e.g. head -> body_0 -> body_1 -> ...), extend it.
	at := path[len(path) - 1]
	if cnames[at].part == .Head && len(path) > 1 {
		return path
	}
	out := make([dynamic]int, len(path), allocator)
	copy(out[:], path)
	for {
		next, best := -1, 0
		for c in rig.children[at] {
			if !is_central(rig, c) || rig.names[c].helper || slice.contains(out[:], c) {
				continue
			}
			cn := cnames[c]
			if cn.part == .Tail || cn.part == .Jaw || cn.part == .Ear || cn.part == .Horn || cn.part == .Hair {
				continue
			}
			if rig.names[c].kind == .Tail || rig.names[c].kind == .Jaw {
				continue
			}
			if rig.count[c] > best {
				next, best = c, rig.count[c]
			}
		}
		if next < 0 {
			break
		}
		append(&out, next)
		if cnames[next].part == .Head || rig.names[next].kind == .Head {
			break
		}
		at = next
	}
	return out[:]
}

@(private)
creature_is_arthropod_abdomen :: proc(rig: Rig, cnames: []Creature_Name, bone: int) -> bool {
	return strings.contains(cnames[bone].words, "abdomen") || strings.contains(cnames[bone].words, "gaster") || strings.contains(cnames[bone].words, "opisthosoma") || strings.contains(cnames[bone].words, "metasoma")
}

// Whether non-humanoid mapped arms are actually creature wings or quadruped forelegs
// rather than human arms, so a bird's upright neck never sets standing = true.
@(private)
creature_arms_are_nonhuman :: proc(rig: Rig, cnames: []Creature_Name, mapping: Bone_Mapping, trunk: []int, split: int) -> bool {
	for role in ([2]Role{.Upper_Arm_L, .Upper_Arm_R}) {
		b := mapping.bones[role]
		if b < 0 {
			continue
		}
		for cur := b; cur >= 0 && !slice.contains(trunk, cur); cur = rig.skeleton.bones[cur].parent {
			cn := cnames[cur]
			if cn.part == .Wing || cn.part == .Leg || cn.part == .Fin || cn.part == .Tentacle {
				return true
			}
		}
		if kind_below(rig, b, .Wing) {
			return true
		}
	}
	// On a horizontal body segment, mapped arms whose name says nothing of arms
	// when wings, tails, or quadruped legs exist are creature limbs, not human arms.
	if !is_upright(rig, trunk[:split]) {
		explicit_arm := false
		for role in ([2]Role{.Upper_Arm_L, .Upper_Arm_R}) {
			if b := mapping.bones[role]; b >= 0 && cnames[b].part == .Arm {
				explicit_arm = true
			}
		}
		if explicit_arm {
			return false
		}
		has_wing_or_leg := 0
		for cn in cnames {
			if cn.part == .Wing || cn.part == .Tail {
				return true
			}
			if cn.part == .Leg && (cn.tier == .Front || cn.tier == .Back) {
				has_wing_or_leg += 1
			}
		}
		if has_wing_or_leg >= 2 {
			return true
		}
	}
	return false
}

// Overrides or refines a limb's role from creature naming families when !known.
@(private)
creature_limb_role :: proc(rig: Rig, cnames: []Creature_Name, from, at, head_at: int, chain: []int, upright: bool, base_role: Limb_Role) -> Limb_Role {
	off_head := at > 0 && at == head_at
	has_leg_name := false
	has_arm_name := false
	has_front_or_hind := false
	for b in chain {
		cn := cnames[b]
		#partial switch cn.part {
		case .Hair, .Ear, .Jaw, .Horn:
			return .Other
		case .Wing:
			return .Wing
		case .Antenna:
			return .Antenna
		case .Tail:
			return off_head ? .Other : .Tail
		case .Fin, .Tentacle, .Branch:
			return .Other
		case .Leg:
			has_leg_name = true
			if cn.tier == .Front || cn.tier == .Back || cn.tier == .Mid {
				has_front_or_hind = true
			}
		case .Arm:
			has_arm_name = true
		}
	}
	if off_head {
		return .Other
	}
	// An arthropod abdomen hanging backward from root/pedicel is the rear body segment (.Tail).
	if len(chain) > 0 && creature_is_arthropod_abdomen(rig, cnames, chain[0]) && linalg.dot(rig.position[chain[len(chain) - 1]] - rig.position[from], rig.forward) <= 0.1 * rig.height {
		return .Tail
	}
	// Explicit creature leg names on a non-upright body (or hind/mid/front legs
	// off pelvis/thorax, even when slightly folded or raised in rest pose).
	if has_leg_name && (!upright || has_front_or_hind || at == 0) {
		return .Leg
	}
	if base_role == .Arm && has_arm_name {
		return .Arm
	}
	return base_role
}

// On a quadruped/dragon (!upright with 4 legs), an extra pair of side limbs
// off the upper trunk that spread out or upward rather than to the ground are wings.
@(private)
creature_find_dragon_wings :: proc(rig: Rig, cnames: []Creature_Name, limbs: []Limb, upright: bool) {
	if upright {
		return
	}
	legs := 0
	for limb in limbs {
		legs += int(limb.role == .Leg)
	}
	if legs != 4 {
		return
	}
	candidates := make([dynamic]int, context.temp_allocator)
	left_n, right_n := 0, 0
	for limb, i in limbs {
		if limb.role != .Arm && limb.role != .Other {
			continue
		}
		bones := limb.chain.bones
		if len(bones) < 3 || is_central(rig, bones[0]) || creature_is_arthropod_abdomen(rig, cnames, bones[0]) {
			continue
		}
		parent := rig.skeleton.bones[bones[0]].parent
		if parent >= 0 && (cnames[parent].part == .Head || cnames[parent].part == .Hips) {
			continue
		}
		skip := false
		for b in bones {
			#partial switch cnames[b].part {
			case .Hair, .Ear, .Jaw, .Horn, .Fin, .Tentacle, .Branch, .Leg, .Tail, .Antenna:
				skip = true
			}
			if rig.names[b].kind == .Tail {
				skip = true
			}
		}
		if skip {
			continue
		}
		tip := bones[len(bones) - 1]
		low := rig.lowest[bones[0]] - rig.ground
		if low >= GROUND_TOUCH * rig.height && (max_across(rig, bones) > 0.20 * rig.height || height_of(rig, tip) >= height_of(rig, bones[0]) - 0.1 * rig.height) {
			if limb.role == .Arm || creature_has_mirror(rig, cnames, bones[0]) {
				append(&candidates, i)
				s := side_of(rig, tip)
				if s == .None {
					s = rig.names[bones[0]].side != .None ? rig.names[bones[0]].side : cnames[bones[0]].side
				}
				left_n += int(s == .Left)
				right_n += int(s == .Right)
			}
		}
	}
	if len(candidates) >= 2 && left_n > 0 && right_n > 0 {
		for i in candidates {
			limbs[i].role = .Wing
		}
	}
}

// Keeps left/right paired limbs consistent across different chain lengths: if
// one side of a bilateral mirror pair is a Leg/Wing/Antenna and its twin on
// the opposite side landed on Arm/Other due to chain-length or height variance,
// harmonize both to the functional role.
@(private)
creature_harmonize_pairs :: proc(rig: Rig, cnames: []Creature_Name, limbs: []Limb, upright: bool) {
	side_of_limb :: proc(rig: Rig, cnames: []Creature_Name, limb: Limb) -> Side {
		bones := limb.chain.bones
		if len(bones) == 0 || limb.role == .Tail {
			return .None
		}
		if is_central(rig, bones[0]) && rig.names[bones[0]].side == .None && cnames[bones[0]].side == .None {
			return .None
		}
		if creature_is_arthropod_abdomen(rig, cnames, bones[0]) {
			return .None
		}
		if s := side_of(rig, bones[len(bones) - 1]); s != .None {
			return s
		}
		if s := rig.names[bones[0]].side; s != .None {
			return s
		}
		return cnames[bones[0]].side
	}
	can_upgrade :: proc(rig: Rig, cnames: []Creature_Name, target_role: Limb_Role, limb: Limb) -> bool {
		if limb.role != .Arm && limb.role != .Other {
			return false
		}
		if len(limb.chain.bones) == 0 || creature_is_arthropod_abdomen(rig, cnames, limb.chain.bones[0]) {
			return false
		}
		for idx in limb.chain.bones {
			if rig.names[idx].kind == .Tail {
				return false
			}
			#partial switch cnames[idx].part {
			case .Hair, .Ear, .Jaw, .Horn, .Fin, .Tentacle, .Branch, .Tail:
				return false
			case .Leg:
				if target_role != .Leg {
					return false
				}
			case .Wing:
				if target_role != .Wing {
					return false
				}
			case .Antenna:
				if target_role != .Antenna {
					return false
				}
			}
		}
		return true
	}
	for i in 0 ..< len(limbs) {
		si := side_of_limb(rig, cnames, limbs[i])
		if si != .Left {
			continue
		}
		best, best_gap := -1, max(f32)
		fi := forward_of(rig, limbs[i])
		ti := cnames[limbs[i].chain.bones[0]].tier
		ni := cnames[limbs[i].chain.bones[0]].number
		for j in 0 ..< len(limbs) {
			if i == j || side_of_limb(rig, cnames, limbs[j]) != .Right {
				continue
			}
			tj := cnames[limbs[j].chain.bones[0]].tier
			if ti != .None && tj != .None && ti != tj {
				continue
			}
			nj := cnames[limbs[j].chain.bones[0]].number
			if ni > 0 && nj > 0 && ni != nj {
				continue
			}
			// Only pair limbs that are near the same forward station and compatible reach.
			gap := abs(forward_of(rig, limbs[j]) - fi)
			if gap < 0.20 * rig.height && gap < best_gap {
				ri, rj := chain_length(rig, limbs[i].chain.bones), chain_length(rig, limbs[j].chain.bones)
				if max(ri, rj) <= 2.5 * min(ri, rj) + 0.05 * rig.height {
					best, best_gap = j, gap
				}
			}
		}
		if best < 0 {
			continue
		}
		a, b := &limbs[i], &limbs[best]
		if a.role == b.role {
			continue
		}
		if (a.role == .Wing && can_upgrade(rig, cnames, .Wing, b^)) || (b.role == .Wing && can_upgrade(rig, cnames, .Wing, a^)) {
			a.role, b.role = .Wing, .Wing
			continue
		}
		if (a.role == .Antenna && can_upgrade(rig, cnames, .Antenna, b^)) || (b.role == .Antenna && can_upgrade(rig, cnames, .Antenna, a^)) {
			a.role, b.role = .Antenna, .Antenna
			continue
		}
		if !upright && ((a.role == .Leg && can_upgrade(rig, cnames, .Leg, b^)) || (b.role == .Leg && can_upgrade(rig, cnames, .Leg, a^))) {
			other := a.role == .Leg ? b^ : a^
			if len(other.chain.bones) > 0 && height_of(rig, other.chain.bones[len(other.chain.bones) - 1]) < height_of(rig, other.chain.bones[0]) {
				a.role, b.role = .Leg, .Leg
			}
		}
	}
}

// Forward coordinate for slot sorting, breaking radial ties by chain centroid
// and creature front/mid/back tier hints.
@(private)
creature_limb_forward :: proc(rig: Rig, cnames: []Creature_Name, limb: Limb) -> f32 {
	bones := limb.chain.bones
	if len(bones) == 0 {
		return 0
	}
	root := linalg.dot(rig.position[bones[0]], rig.forward)
	mean: f32
	for b in bones {
		mean += linalg.dot(rig.position[b], rig.forward)
	}
	mean /= f32(len(bones))
	bias: f32
	switch cnames[bones[0]].tier {
	case .Front:
		bias = 0.02 * rig.height
	case .Back:
		bias = -0.02 * rig.height
	case .None, .Mid:
	}
	return root + 0.05 * (mean - root) + bias
}

// Blocks topology_mapping from reclassifying creatures (birds, bats, dragons,
// arthropods, snakes, branching rigs) as humanoids when leg_count < 2.
@(private)
creature_blocks_topology :: proc(skeleton: Skeleton, profile: Body_Profile) -> bool {
	for limb in profile.limbs {
		if limb.role == .Wing || limb.role == .Antenna {
			return true
		}
	}
	if len(profile.limbs) >= 5 {
		return true
	}
	cnames := creature_analyze_skeleton(skeleton, context.temp_allocator)
	for cn in cnames {
		#partial switch cn.part {
		case .Wing, .Antenna, .Fin, .Tentacle, .Branch:
			return true
		case .Leg:
			if cn.tier == .Front || cn.tier == .Back || cn.tier == .Mid {
				return true
			}
		case .Spine:
			if strings.contains(cn.words, "thorax") || strings.contains(cn.words, "abdomen") {
				return true
			}
		}
		if strings.contains(cn.words, "snake") || strings.contains(cn.words, "worm") || strings.contains(cn.words, "dragon") || strings.contains(cn.words, "wyvern") {
			return true
		}
	}
	return false
}

// Infers the Creature_Kind for UI/CLI display and compatibility checks.
// Returns .None for regular humanoids, empty/abstract skeletons, and truly unknown rigs.
retarget_creature_kind :: proc(skeleton: Skeleton, profile: Body_Profile) -> Creature_Kind {
	if len(skeleton.bones) < 2 || len(profile.trunk) == 0 {
		return .None
	}
	cnames := creature_analyze_skeleton(skeleton, context.temp_allocator)

	legs, arms, wings, tails, antennae, others := 0, 0, 0, 0, 0, 0
	max_tail_bones := 0
	for limb in profile.limbs {
		switch limb.role {
		case .Leg:
			legs += 1
		case .Arm:
			arms += 1
		case .Wing:
			wings += 1
		case .Tail:
			tails += 1
			max_tail_bones = max(max_tail_bones, len(limb.chain.bones))
		case .Antenna:
			antennae += 1
		case .Other:
			others += 1
		}
	}

	if profile.kind == .Humanoid {
		if wings >= 2 {
			return .Winged_Humanoid
		}
		return .None
	}

	has_dragon_name := false
	has_hind_name := false
	has_bird_name := false
	has_snake_name := false
	has_branch_name := false
	has_head_name := false
	has_tail_name := false
	has_spine_name := false
	has_arthropod_body := false
	has_crab_or_claw := false
	face_count, non_face_body := 0, 0
	for cn in cnames {
		if cn.face_only {
			face_count += 1
		} else if cn.part != .None && cn.part != .Jaw && cn.part != .Ear {
			non_face_body += 1
		}
		if (strings.contains(cn.words, "dragon") && !strings.contains(cn.words, "dragonfly")) || strings.contains(cn.words, "wyvern") || strings.contains(cn.words, "drake") {
			has_dragon_name = true
		}
		if strings.contains(cn.words, "bird") || strings.contains(cn.words, "eagle") || strings.contains(cn.words, "hawk") || strings.contains(cn.words, "owl") || strings.contains(cn.words, "crow") || strings.contains(cn.words, "raven") || strings.contains(cn.words, "parrot") || strings.contains(cn.words, "pigeon") || strings.contains(cn.words, "duck") || strings.contains(cn.words, "swan") || strings.contains(cn.words, "flamingo") || strings.contains(cn.words, "stork") || strings.contains(cn.words, "chicken") || strings.contains(cn.words, "penguin") || strings.contains(cn.words, "beak") || strings.contains(cn.words, "alula") || strings.contains(cn.words, "pinion") || strings.contains(cn.words, "rectrices") {
			has_bird_name = true
		}
		if strings.contains(cn.words, "snake") || strings.contains(cn.words, "worm") || strings.contains(cn.words, "serpent") || strings.contains(cn.words, "anaconda") || strings.contains(cn.words, "python") || strings.contains(cn.words, "cobra") || strings.contains(cn.words, "viper") {
			has_snake_name = true
		}
		if cn.part == .Branch {
			has_branch_name = true
		}
		if cn.part == .Head {
			has_head_name = true
		}
		if cn.part == .Tail {
			has_tail_name = true
		}
		if cn.part == .Spine {
			has_spine_name = true
		}
		if cn.part == .Leg && cn.tier == .Back {
			has_hind_name = true
		}
		if strings.contains(cn.words, "thorax") || strings.contains(cn.words, "abdomen") || strings.contains(cn.words, "pedicel") {
			has_arthropod_body = true
		}
		if strings.contains(cn.words, "crab") || strings.contains(cn.words, "pincer") || strings.contains(cn.words, "chela") {
			has_crab_or_claw = true
		}
	}

	if legs == 0 && arms == 0 && wings == 0 && tails == 0 && antennae == 0 && face_count > 0 && non_face_body <= 1 {
		return .None
	}

	// Spider: 4 leg pairs (7-8 legs, no wings).
	if (legs == 8 || (legs == 7 && has_arthropod_body)) && wings == 0 && antennae == 0 {
		return .Spider
	}
	// Insect: 3 leg pairs (5-6 legs, unless explicitly a crab with pincer arms).
	if (legs == 6 || (legs == 5 && (antennae > 0 || has_arthropod_body))) && !has_crab_or_claw && !(legs == 6 && arms >= 2) && !has_dragon_name {
		return .Insect
	}
	// Many-legged creatures (centipedes) and clawed arthropods.
	if legs >= 10 || (legs >= 5 && (arms >= 2 || has_crab_or_claw)) {
		return .Generic
	}
	// Dragon: winged quadruped, or winged biped with wyvern/dragon tail & hind legs.
	if wings >= 2 && legs >= 4 {
		return .Dragon
	}
	if wings >= 2 && legs == 2 && arms == 0 {
		if has_dragon_name || has_hind_name {
			return .Dragon
		}
		return .Bird
	}
	if wings >= 2 && legs == 0 && arms == 0 {
		if has_dragon_name || (!has_bird_name && tails >= 1 && max_tail_bones >= 5) {
			return .Dragon
		}
		return .Bird
	}
	// Quadruped: 4 legs without wings or human arms.
	if legs == 4 && wings == 0 && arms == 0 {
		return .Quadruped
	}
	// Snake/worm: limbless linear chain (trunk + optional single tail).
	trunk_bones := 0
	for seg in profile.trunk {
		trunk_bones += len(seg.bones)
	}
	// A tongue, fangs or a jaw can branch from a serpent's head.
	// These are not locomotion branches; keep the axial chain usable.
	if has_snake_name && has_head_name && !has_branch_name && legs+arms+wings+antennae == 0 && tails == 1 && trunk_bones >= 3 {
		return .Snake
	}
	if legs == 0 && arms == 0 && wings == 0 && antennae == 0 && others == 0 && tails <= 1 {
		if has_snake_name {
			return .Snake
		}
		if has_head_name && has_tail_name && len(skeleton.bones) >= 2 {
			return .Snake
		}
		if !has_branch_name && (has_snake_name || has_head_name || has_tail_name || has_spine_name) && trunk_bones + max_tail_bones >= 4 && len(skeleton.bones) <= trunk_bones + max_tail_bones + 2 {
			return .Snake
		}
	}
	// Generic: arbitrary branching rigs (procedural branches, tentacles, fins,
	// centaurs, multi-limbed creatures).
	if has_branch_name && len(skeleton.bones) >= 2 {
		return .Generic
	}
	non_hair_others := 0
	for limb in profile.limbs {
		if limb.role != .Other {
			continue
		}
		is_hair_or_head := false
		for b in limb.chain.bones {
			#partial switch cnames[b].part {
			case .Hair, .Ear, .Jaw, .Horn:
				is_hair_or_head = true
			}
		}
		if !is_hair_or_head {
			non_hair_others += 1
		}
	}
	if legs + arms + wings + tails + antennae + non_hair_others >= 2 && !(legs == 0 && arms == 0 && wings == 0 && face_count > 0) {
		return .Generic
	}
	return .None
}
