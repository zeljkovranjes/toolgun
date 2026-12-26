package usecases

import "base:runtime"
import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"

// A lasting connection to the s&box editor that has a project open. Its tools
// (s&box's own, toolgun's and the project's) are called one after another over
// sbox-cli, the engine's MCP bridge, which stays running between calls: a call
// then takes about as long as a frame of the editor. The editor stays open when
// the connection ends.
Editor_Link :: struct {
	talk: Conversation,
	pid:  int,
	next: int,
}

@(private = "file")
PROTOCOL :: "2025-11-25"

// Connects to the editor with project_dir open, or says why it cannot.
editor_link_open :: proc(s: Services, engine, project_dir: string) -> (link: Editor_Link, problem: string) {
	if engine == "" {
		return {}, "Choose an s&box install first."
	}
	pid := editor_with_project(s, project_dir)
	if pid == 0 {
		return {}, "This project is not open in the s&box editor."
	}
	cli, wine, missing := engine_program(s, engine, "sbox-cli")
	if missing != "" {
		return {}, strings.clone(missing)
	}
	command := make([dynamic]string, 0, len(cli) + 2, context.temp_allocator)
	append(&command, ..cli)
	// Under Wine the editor's own process number is not the system's.
	append(&command, "--connect", wine ? domain.wine_path(project_dir, context.temp_allocator) : fmt.tprint(pid))
	talk, error := s.processes.converse(command[:], project_dir)
	if error != "" {
		return {}, fmt.aprintf("sbox-cli could not start: %s", error)
	}
	link = {talk = talk, pid = pid}
	params: jsondoc.Object
	params.allocator = context.temp_allocator
	client: jsondoc.Object
	client.allocator = context.temp_allocator
	jsondoc.set(&client, "name", string("toolgun"))
	jsondoc.set(&client, "version", string("1"))
	capabilities: jsondoc.Object
	capabilities.allocator = context.temp_allocator
	jsondoc.set(&params, "protocolVersion", string(PROTOCOL))
	jsondoc.set(&params, "capabilities", capabilities)
	jsondoc.set(&params, "clientInfo", client)
	if _, refused := link_request(&link, "initialize", params, context.temp_allocator); refused != "" {
		editor_link_close(&link)
		return {}, "The editor did not answer. Turn on Project Settings > AI > Enable MCP Communication, or wait until the project has loaded."
	}
	_ = link.talk.write(link.talk.data, `{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	return link, ""
}

editor_link_close :: proc(link: ^Editor_Link) {
	if link.talk.close != nil {
		link.talk.close(link.talk.data)
	}
	link^ = {}
}

// Calls one of the editor's tools. result is what it returned: its structured
// result, else its text. error is the tool's own message, or why there is no
// answer; lost says the connection has ended.
editor_call :: proc(link: ^Editor_Link, tool: string, arguments: jsondoc.Object, allocator := context.allocator) -> (result: jsondoc.Value, error: string, lost: bool) {
	params: jsondoc.Object
	params.allocator = context.temp_allocator
	jsondoc.set(&params, "name", tool)
	jsondoc.set(&params, "arguments", arguments)
	answer, refused := link_request(link, "tools/call", params, allocator)
	if refused != "" {
		return nil, refused, link.talk.data == nil
	}
	object, _ := answer.(jsondoc.Object)
	text := ""
	content, _ := jsondoc.get(object, "content")
	if blocks, is_array := content.(jsondoc.Array); is_array {
		for block in blocks {
			if b, is_object := block.(jsondoc.Object); is_object {
				if t := domain.string_member(b, "text"); t != "" {
					text = t
					break
				}
			}
		}
	}
	failed, _ := jsondoc.get(object, "isError")
	if is_error, _ := failed.(bool); is_error {
		return nil, text != "" ? text : "The editor's tool failed without a message.", false
	}
	if structured, found := jsondoc.get(object, "structuredContent"); found && structured != nil {
		return structured, "", false
	}
	if value, _, parsed := jsondoc.parse(text, allocator); parsed {
		return value, "", false
	}
	return text, "", false
}

// Sends a request and waits for its own answer, passing over what the editor
// says by itself.
@(private = "file")
link_request :: proc(link: ^Editor_Link, method: string, params: jsondoc.Object, allocator: runtime.Allocator) -> (result: jsondoc.Value, error: string) {
	LOST :: "The connection to the s&box editor was lost."
	if link.talk.data == nil {
		return nil, LOST
	}
	link.next += 1
	id := jsondoc.Number(fmt.tprint(link.next))
	request: jsondoc.Object
	request.allocator = context.temp_allocator
	jsondoc.set(&request, "jsonrpc", string("2.0"))
	jsondoc.set(&request, "id", id)
	jsondoc.set(&request, "method", method)
	jsondoc.set(&request, "params", params)
	if !link.talk.write(link.talk.data, jsondoc.to_line(request, context.temp_allocator)) {
		editor_link_close(link)
		return nil, LOST
	}
	for {
		line, ok := link.talk.read(link.talk.data, context.temp_allocator)
		if !ok {
			editor_link_close(link)
			return nil, LOST
		}
		value, _, parsed := jsondoc.parse(line, allocator)
		message, is_object := value.(jsondoc.Object)
		if !parsed || !is_object {
			continue
		}
		problem, has_problem := jsondoc.get(message, "error")
		answered, _ := jsondoc.get(message, "id")
		number, is_number := answered.(jsondoc.Number)
		if is_number && number != id || !is_number && !has_problem {
			continue
		}
		if has_problem {
			reason, _ := problem.(jsondoc.Object)
			text := domain.string_member(reason, "message")
			return nil, text != "" ? text : "The editor refused the request."
		}
		result, _ = jsondoc.get(message, "result")
		return result, ""
	}
}
