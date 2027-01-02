// Publishing a model to sbox.game without the editor: what a window or the
// command line asks of it. The work is in publish.odin (Steam, the login,
// the backend) and publish_model.odin (the model's files and the upload).
package usecases

import "../domain"

// How far connecting to sbox.game through Steam got.
Publish_Connection :: enum {
	// Not tried yet.
	Not_Tried,
	Connected,
	// No s&box install to take Steam's library from.
	No_Install,
	// This system cannot use the install's Steam library (a Mac, or a Windows
	// build of s&box under Proton).
	Unsupported,
	// Steam is not running.
	Steam_Closed,
	// Steam runs with nobody signed in.
	Steam_Signed_Out,
	// The Steam account does not have s&box in its library.
	No_Licence,
	// Steam or sbox.game could not be reached.
	Offline,
	// sbox.game turned the login down.
	Refused,
}

// An organisation (team) the account can publish under.
Publish_Org :: struct {
	ident: string,
	title: string,
}

// The login. Kept in memory only; a window never reads or shows it.
Publish_Session :: struct {
	token:       string,
	engine_path: string,
	// What every request tells the backend of the engine, and this run's id.
	engine:      domain.Publish_Engine,
	launch:      string,
}

Publish_Account :: struct {
	state:    Publish_Connection,
	// One plain sentence for the person when state is not Connected.
	message:  string,
	// The Steam name.
	name:     string,
	steam_id: u64,
	orgs:     []Publish_Org,
	session:  Publish_Session,
}

// Whether the Steam client runs. Cheap: a window asks every second or two.
publish_steam_running :: proc(s: Services) -> bool {
	return steam_running(s)
}

// Starts the Steam client.
publish_open_steam :: proc(s: Services) -> (error: string) {
	return publish_start_steam(s)
}

// Takes a ticket from the running Steam and logs in to sbox.game with it.
// Blocks for seconds: run it on a job. Never fails loudly: state and message
// say what happened.
publish_connect :: proc(s: Services, engine_path: string, allocator := context.allocator) -> Publish_Account {
	return publish_login(s, engine_path, allocator)
}

// Reads the account's teams again, into account.orgs: for a window waiting
// while the person makes their first team on sbox.game. changed says the
// list is different now. Blocks for a moment: run it on a job.
publish_refresh_orgs :: proc(s: Services, account: ^Publish_Account, allocator := context.allocator) -> (changed: bool, error: string) {
	return publish_reread_orgs(s, account, allocator)
}

// What a window needs to know about a model before the person presses
// Publish. Reads the disk only.
Publish_Model_Check :: struct {
	// The .vmdl, absolute, and the Assets folder it is under.
	model:           string,
	assets_root:     string,
	// Suggestions from the file's name.
	title:           string,
	ident:           string,
	// Whether the model has physics bodies and joints.
	has_ragdoll:     bool,
	// Whether toolgun's Ragdoll tool can fit one (a skeleton it knows).
	can_add_ragdoll: bool,
	// Whether the model has any physics shape.
	has_collision:     bool,
	// Whether collision shapes can be fitted to it: no skeleton to speak
	// of and a mesh toolgun can read.
	can_add_collision: bool,
	// What stops a publish, and what is only worth knowing.
	problems:        []string,
	notes:           []string,
}

publish_model_check :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (check: Publish_Model_Check, error: string) {
	return publish_check_model(s, model_path, engine_path, allocator)
}

// Gives a model without a skeleton collision shapes fitted to its mesh,
// written into its .vmdl (backed up first, as the other tools do). note is
// one line on what was added.
publish_add_collision :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (note: string, error: string) {
	return publish_fit_collision(s, model_path, engine_path, allocator)
}

// Gives a rigged model a ragdoll fitted by toolgun's Ragdoll tool, written
// into its .vmdl (backed up first). note is one line on what was added.
publish_add_ragdoll :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (note: string, error: string) {
	return publish_fit_ragdoll(s, model_path, engine_path, allocator)
}

// Why sbox.game would refuse an ident or a title; empty when it is fine.
publish_ident_problem :: proc(ident: string) -> string {
	return domain.publish_ident_problem(ident)
}

publish_title_problem :: proc(title: string) -> string {
	return domain.publish_title_problem(title)
}

// What sbox.game already has under org.ident. A public read: no login.
Publish_Package :: struct {
	exists:   bool,
	title:    string,
	// The package type there: model, material, game...
	type:     string,
	url:      string,
	// Archived packages take no new versions.
	archived: bool,
}

publish_package_lookup :: proc(s: Services, org, ident: string, allocator := context.allocator) -> (pkg: Publish_Package, error: string) {
	return publish_lookup(s, org, ident, nil, allocator)
}

Publish_Model_Request :: struct {
	// A .vmdl under a project's Assets folder.
	model:     string,
	org:       string,
	ident:     string,
	title:     string,
	// A PNG or JPEG file; empty sends none.
	thumbnail: string,
	// What changed in this version.
	note:      string,
	// CC0, CC_BY, CC_BYSA or CC_BYNCND; empty leaves the package's as it is.
	license:   string,
	// What the user was told it does. When sbox.game says something else by
	// then, nothing is sent.
	told:      Publish_Told,
}

// What publishing to an address does.
Publish_Told :: enum {
	Nothing,
	Makes_New,
	Updates,
}

Publish_File_State :: enum {
	Waiting,
	// sbox.game has this exact file from an earlier version.
	Already_There,
	Uploading,
	Uploaded,
	Failed,
}

Publish_File :: struct {
	// The path inside the package, and the file on disk.
	name:  string,
	path:  string,
	size:  i64,
	state: Publish_File_State,
	// Its CRC64 as the manifest writes it.
	hash:  string,
	// The contents when they are made rather than read (a chosen thumbnail
	// turned into a square PNG); path is empty then.
	data:  []byte,
	// The live version's picture, kept as it is: sbox.game has it, there is
	// nothing on disk.
	kept:  bool,
}

// The files a publish sends. Making it compiles what is out of date with the
// install's own compiler; it sends nothing.
Publish_Plan :: struct {
	files:              []Publish_File,
	bytes:              i64,
	// How many assets were compiled to make the plan.
	compiled:           int,
	notes:              []string,
	// What the revision's meta says of the model, the engine API it is made
	// for, and the asset's own package settings.
	meta:               domain.Publish_Model_Meta,
	engine_api:         int,
	schema:             int,
	package_references: []string,
	editor_references:  []string,
}

publish_model_plan :: proc(s: Services, request: Publish_Model_Request, engine_path: string, progress: ^Progress = nil, allocator := context.allocator) -> (plan: Publish_Plan, error: string) {
	return publish_plan_model(s, request, engine_path, progress, allocator)
}

Publish_Result :: struct {
	// The package's page, and the page where its listing is edited.
	url:            string,
	edit_url:       string,
	// Whether this was the package's first version.
	created:        bool,
	uploaded:       int,
	skipped:        int,
	bytes_uploaded: i64,
	seconds:        f64,
	// What went wrong after the version was made (the licence not set).
	notes:          []string,
}

// Sends the plan and makes it the package's new version. Updates each file's
// state in the plan as it goes; progress counts bytes sent and cancels.
publish_model :: proc(s: Services, account: ^Publish_Account, plan: ^Publish_Plan, request: Publish_Model_Request, progress: ^Progress = nil, allocator := context.allocator) -> (result: Publish_Result, error: string) {
	return publish_send_model(s, account, plan, request, progress, allocator)
}

// What a publish would do, found without changing anything: what sbox.game
// has under the ident, and which of the plan's files its live version holds
// already (their state set to Already_There, the others to Waiting).
Publish_Preview :: struct {
	lookup:       Publish_Package,
	// The live version's file list was read.
	live:         bool,
	upload:       int,
	upload_bytes: i64,
	same:         int,
	problems:     []string,
	notes:        []string,
}

publish_model_preview :: proc(s: Services, account: ^Publish_Account, plan: ^Publish_Plan, request: Publish_Model_Request, allocator := context.allocator) -> (preview: Publish_Preview, error: string) {
	return publish_preview_model(s, account, plan, request, allocator)
}
