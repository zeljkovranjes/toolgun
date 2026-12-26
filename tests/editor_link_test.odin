package tests

import "base:runtime"
import "core:strings"
import "core:testing"

import "../src/jsondoc"
import "../src/usecases"

// An editor that says what the test gives it and keeps what it was asked.
@(private = "file")
Fake_Editor :: struct {
	says:   []string,
	next:   int,
	asked:  [dynamic]string,
	closed: bool,
}

@(private = "file")
fake_link :: proc(editor: ^Fake_Editor) -> usecases.Editor_Link {
	editor.asked = make([dynamic]string, context.temp_allocator)
	return {
		pid = 7,
		talk = {
			data = editor,
			write = proc(data: rawptr, line: string) -> bool {
				append(&(^Fake_Editor)(data).asked, strings.clone(line, context.temp_allocator))
				return true
			},
			read = proc(data: rawptr, allocator: runtime.Allocator) -> (string, bool) {
				e := (^Fake_Editor)(data)
				if e.next >= len(e.says) {
					return "", false
				}
				e.next += 1
				return strings.clone(e.says[e.next - 1], allocator), true
			},
			close = proc(data: rawptr) {
				(^Fake_Editor)(data).closed = true
			},
		},
	}
}

@(test)
editor_call_takes_its_own_answer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	editor := Fake_Editor {
		says = {
			`{"jsonrpc":"2.0","method":"notifications/message","params":{}}`,
			`{"jsonrpc":"2.0","id":99,"result":{"content":[]}}`,
			`{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"x"}],"structuredContent":{"Name":"Chair"}}}`,
		},
	}
	link := fake_link(&editor)
	arguments: jsondoc.Object
	jsondoc.set(&arguments, "name", string("a \"wall\"\nhere"))
	result, error, lost := usecases.editor_call(&link, "find_game_objects", arguments)
	testing.expect_value(t, error, "")
	testing.expect(t, !lost)
	object, _ := result.(jsondoc.Object)
	name, _ := jsondoc.get(object, "Name")
	testing.expect_value(t, name.(string) or_else "", "Chair")
	testing.expect_value(t, len(editor.asked), 1)
	testing.expect_value(t, editor.asked[0], `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"find_game_objects","arguments":{"name":"a \"wall\"\nhere"}}}`)
}

@(test)
editor_call_gives_the_tools_own_error :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	editor := Fake_Editor {
		says = {`{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"No game object here."}]}}`},
	}
	link := fake_link(&editor)
	_, error, lost := usecases.editor_call(&link, "get_game_object", {})
	testing.expect_value(t, error, "No game object here.")
	testing.expect(t, !lost && !editor.closed)
}

@(test)
editor_call_reads_json_given_as_text :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	editor := Fake_Editor {
		says = {`{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"revision\":4}"}]}}`},
	}
	link := fake_link(&editor)
	result, _, _ := usecases.editor_call(&link, "motionbricks_session_changes", {})
	object, _ := result.(jsondoc.Object)
	revision, _ := jsondoc.get(object, "revision")
	testing.expect_value(t, string(revision.(jsondoc.Number) or_else ""), "4")
}

@(test)
editor_call_after_the_editor_closed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	editor: Fake_Editor
	link := fake_link(&editor)
	_, error, lost := usecases.editor_call(&link, "editor_status", {})
	testing.expect(t, error != "" && lost && editor.closed)
	// A later call says so again instead of writing to a program that is gone.
	_, error, lost = usecases.editor_call(&link, "editor_status", {})
	testing.expect(t, error != "" && lost)
	testing.expect_value(t, len(editor.asked), 1)
}
