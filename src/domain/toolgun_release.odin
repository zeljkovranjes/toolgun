package domain

import "core:fmt"
import "core:strings"

import "../jsondoc"
import "../version"

TOOLGUN_REPOSITORY :: "zeljkovranjes/toolgun"
TOOLGUN_LATEST_URL :: "https://api.github.com/repos/" + TOOLGUN_REPOSITORY + "/releases/latest"

Toolgun_Release :: struct {
	version: string,
	folder:  string,
	url:     string,
	sha256:  string,
	size:    i64,
}

@(private = "file")
toolgun_sha256 :: proc(digest: string) -> string {
	if len(digest) != len("sha256:") + 64 || !strings.has_prefix(digest, "sha256:") {
		return ""
	}
	hex := digest[len("sha256:"):]
	for c in transmute([]byte)hex {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return ""
		}
	}
	return hex
}

// GitHub release assets must be smaller than 2 GiB. Reject fractions,
// exponents and overflow rather than using a rounded byte count.
@(private = "file")
toolgun_asset_size :: proc(asset: jsondoc.Object) -> i64 {
	value, _ := jsondoc.get(asset, "size")
	number, _ := value.(jsondoc.Number)
	size: i64
	for c in transmute([]byte)string(number) {
		if c < '0' || c > '9' {
			return 0
		}
		size = size * 10 + i64(c - '0')
		if size >= 2 << 30 {
			return 0
		}
	}
	return size
}

// GitHub's latest stable release, for a known installed version. Reconstruct
// the exact archive name and URL from the tag and the release workflow's matrix.
parse_toolgun_release :: proc(value: jsondoc.Value, current, os, arch: string) -> (release: Toolgun_Release, error: string) {
	object, _ := value.(jsondoc.Object)
	for key in ([]string{"draft", "prerelease"}) {
		if flag, found := jsondoc.get(object, key); found {
			set, ok := flag.(bool)
			if !ok || set {
				return {}, "GitHub did not return a stable Toolgun release"
			}
		}
	}
	tag := string_member(object, "tag_name")
	if !strings.has_prefix(tag, "v") || !version.valid(tag[1:]) {
		return {}, "invalid Toolgun release tag on GitHub"
	}
	candidate := tag[1:]
	if !version.newer(candidate, current) {
		return {}, ""
	}

	platform, extension: string
	switch {
	case os == "Linux" && arch == "amd64":
		platform, extension = "linux-x64", ".tar.gz"
	case os == "Windows" && arch == "amd64":
		platform, extension = "windows-x64", ".zip"
	case os == "Darwin" && arch == "arm64":
		platform, extension = "macos-arm64", ".tar.gz"
	case:
		return {}, "no Toolgun updates for this platform"
	}
	folder := fmt.tprintf("toolgun-%s-%s", candidate, platform)
	name := strings.concatenate({folder, extension}, context.temp_allocator)
	items, _ := jsondoc.get(object, "assets")
	assets, _ := items.(jsondoc.Array)
	for item in assets {
		asset, _ := item.(jsondoc.Object)
		if string_member(asset, "name") != name {
			continue
		}
		url := fmt.tprintf("https://github.com/" + TOOLGUN_REPOSITORY + "/releases/download/%s/%s", tag, name)
		if string_member(asset, "browser_download_url") != url {
			return {}, "unexpected Toolgun download URL on GitHub"
		}
		hash := toolgun_sha256(string_member(asset, "digest"))
		if hash == "" {
			return {}, "missing or invalid Toolgun SHA-256 checksum on GitHub"
		}
		size := toolgun_asset_size(asset)
		if size == 0 {
			return {}, "invalid Toolgun download size on GitHub"
		}
		return Toolgun_Release {
			version = strings.clone(candidate),
			folder  = strings.clone(folder),
			url     = strings.clone(url),
			sha256  = strings.to_lower(hash),
			size    = size,
		}, ""
	}
	return {}, fmt.aprintf("Toolgun %s has no %s download", candidate, platform)
}
