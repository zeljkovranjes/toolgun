#+build !windows
#+build !linux
package adapters

// s&box runs under Wine here, whose windows toolgun does not reach.
@(private)
close_windows :: proc(pids: []int, title: string) -> (asked, able: bool) {
	return
}
