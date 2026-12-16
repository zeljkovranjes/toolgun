package tests

import "base:runtime"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/jsondoc"
import "../src/usecases"
import "../src/version"

@(private = "file")
TOOLGUN_RELEASE_JSON :: `{
	"tag_name":"v0.10.16", "draft":false, "prerelease":false,
	"assets":[
		{"name":"toolgun-0.10.16-linux-arm64.tar.gz"},
		{"name":"toolgun-0.10.16-windows-x64.tar.gz"},
		{"name":"toolgun-0.10.16-linux-x64.tar.gz",
		 "browser_download_url":"https://github.com/zeljkovranjes/toolgun/releases/download/v0.10.16/toolgun-0.10.16-linux-x64.tar.gz",
		 "size":12345, "digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},
		{"name":"toolgun-0.10.16-windows-x64.zip",
		 "browser_download_url":"https://github.com/zeljkovranjes/toolgun/releases/download/v0.10.16/toolgun-0.10.16-windows-x64.zip",
		 "size":23456, "digest":"sha256:0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"},
		{"name":"toolgun-0.10.16-macos-arm64.tar.gz",
		 "browser_download_url":"https://github.com/zeljkovranjes/toolgun/releases/download/v0.10.16/toolgun-0.10.16-macos-arm64.tar.gz",
		 "size":34567, "digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}
	]
}`

@(test)
toolgun_release_selects_the_exact_platform_archive :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, _, ok := jsondoc.parse(TOOLGUN_RELEASE_JSON)
	testing.expect(t, ok)
	Target :: struct {
		os, arch, folder, extension: string,
		size: i64,
	}
	for target in ([]Target{
		{"Linux", "amd64", "toolgun-0.10.16-linux-x64", ".tar.gz", 12345},
		{"Windows", "amd64", "toolgun-0.10.16-windows-x64", ".zip", 23456},
		{"Darwin", "arm64", "toolgun-0.10.16-macos-arm64", ".tar.gz", 34567},
	}) {
		release, problem := domain.parse_toolgun_release(value, "0.9.99", target.os, target.arch)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, release.version, "0.10.16")
		testing.expect_value(t, release.folder, target.folder)
		base := "https://github.com/zeljkovranjes/toolgun/releases/download/v0.10.16/"
		testing.expect_value(t, release.url, strings.concatenate({base, target.folder, target.extension}))
		testing.expect_value(t, release.sha256, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
		testing.expect_value(t, release.size, target.size)
	}
	for os in ([]string{"Linux", "Windows", "Darwin"}) {
		release, problem := domain.parse_toolgun_release(value, "0.9.99", os, os == "Darwin" ? "amd64" : "arm64")
		testing.expect(t, release.version == "" && problem != "")
	}
}

@(test)
toolgun_check_never_reinstalls_or_downgrades :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: usecases.Services
	s.http.get_all = proc(urls: []string, allocator: runtime.Allocator) -> []usecases.Http_Response {
		responses := make([]usecases.Http_Response, 1, allocator)
		if len(urls) != 1 || urls[0] != "https://api.github.com/repos/zeljkovranjes/toolgun/releases/latest" {
			responses[0].error = "unexpected endpoint"
		} else {
			responses[0].body = transmute([]byte)string(TOOLGUN_RELEASE_JSON)
		}
		return responses
	}
	for current in ([]string{"0.10.16", "0.10.17", "0.11.0", "1.0.0"}) {
		release, problem := usecases.toolgun_check(s, current)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, release, domain.Toolgun_Release{})
	}
}

@(test)
toolgun_check_requires_a_known_stable_version :: proc(t: ^testing.T) {
	for current in ([]string{"", "dev-345abcd", "v1.2.3", "1.2", "1.2.3.4", "1..2", "01.2.3", "1.02.3", "1.2.03", "1.2.-3", "1.2.3-beta", "1.2.3+meta", "1.2.3/.."}) {
		testing.expect(t, !version.valid(current))
		// Invalid installations must not contact GitHub.
		release, problem := usecases.toolgun_check({}, current)
		testing.expect(t, release.version == "" && problem != "")
	}
}

@(test)
toolgun_release_rejects_unsafe_or_incomplete_metadata :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Change :: struct {from, to: string}
	for change in ([]Change{
		{"v0.10.16", "0.10.16"},
		{"0.10.16", "0.10.16-rc1"},
		{"0.10.16", "0.10.16/../other"},
		{`"draft":false`, `"draft":true`},
		{`"prerelease":false`, `"prerelease":true`},
		{"linux-x64.tar.gz", "linux-x64.tar.gz.asc"},
		{"https://github.com/", "https://github.com.invalid/"},
		{"download/v0.10.16/", "download/v0.10.15/"},
		{`"digest"`, `"other"`},
		{"sha256:", "sha512:"},
		{"sha256:0", "sha256:"},
		{"sha256:0", "sha256:g"},
		{`"size":12345`, `"size":0`},
		{`"size":12345`, `"size":-1`},
		{`"size":12345`, `"size":1.5`},
		{`"size":12345`, `"size":2147483648`},
		{`"size":12345`, `"size":"12345"`},
	}) {
		text, _ := strings.replace_all(TOOLGUN_RELEASE_JSON, change.from, change.to)
		value, _, ok := jsondoc.parse(text)
		testing.expect(t, ok)
		release, problem := domain.parse_toolgun_release(value, "0.9.99", "Linux", "amd64")
		testing.expect(t, problem != "", change.to)
		testing.expect_value(t, release, domain.Toolgun_Release{})
	}
}
