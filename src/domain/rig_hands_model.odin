package domain

// The optional hand prior: MediaPipe's hand landmark model run by ONNX
// Runtime 1.23.2, downloaded on first use into toolgun's config folder and
// checked against the SHA-256 pinned here. Nothing of the user's character
// is uploaded. Without them, hands keep geometric detection.

// Under toolgun's config folder.
HAND_MODEL_FOLDER :: "inference/hand-v1"

// OpenCV Zoo's ONNX conversion of MediaPipe's 2023 hand landmark model, the
// float variant (Apache 2.0).
HAND_MODEL_URL :: "https://media.githubusercontent.com/media/opencv/opencv_zoo/25f423d0e04c31a17254620e58febd7386da523b/models/handpose_estimation_mediapipe/handpose_estimation_mediapipe_2023feb.onnx"
HAND_MODEL_FILE :: "hand.onnx"
HAND_MODEL_SHA256 :: "db0898ae717b76b075d9bf563af315b29562e11f8df5027a1ef07b02bef6d81c"
HAND_MODEL_SIZE :: 4_099_621

// The model's input: NHWC [1, 224, 224, 3] RGB in [0, 1], fingers up.
HAND_VIEW_RESOLUTION :: 224
HAND_LANDMARKS :: 21

// ONNX Runtime's C API version the binding uses: 1.23's.
ORT_API_VERSION :: 23

// Where a platform's ONNX Runtime 1.23.2 comes from. Microsoft's GitHub
// releases have answered 404 since 2026-11-17, so the library comes from
// Microsoft's own `onnxruntime` wheel on PyPI (onnxruntime.ai's install
// page points there), a zip that holds it in onnxruntime/capi/. The wheel's
// SHA-256 is PyPI's digest for it.
Ort_Asset :: struct {
	url:            string,
	archive:        string,
	archive_sha256: string,
	// Paths in the archive: the library, then its licence and notices.
	member:         string,
	license:        string,
	notices:        string,
	// The library's file name in the cache, and its own SHA-256.
	library:        string,
	library_sha256: string,
}

ORT_LINUX_X64 :: Ort_Asset {
	url            = "https://files.pythonhosted.org/packages/ef/88/9cc25d2bafe6bc0d4d3c1db3ade98196d5b355c0b273e6a5dc09c5d5d0d5/onnxruntime-1.23.2-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
	archive        = "onnxruntime-1.23.2-linux-x64.whl",
	archive_sha256 = "0f9b4ae77f8e3c9bee50c27bc1beede83f786fe1d52e99ac85aa8d65a01e9b77",
	member         = "onnxruntime/capi/libonnxruntime.so.1.23.2",
	license        = "onnxruntime/LICENSE",
	notices        = "onnxruntime/ThirdPartyNotices.txt",
	library        = "libonnxruntime.so.1.23.2",
	library_sha256 = "718c3fb0785d5ea06061b92c32ce4ad35be1bd4c71ae6192efe06f1ab21f0f8a",
}

ORT_MACOS_ARM64 :: Ort_Asset {
	url            = "https://files.pythonhosted.org/packages/1b/9e/f748cd64161213adeef83d0cb16cb8ace1e62fa501033acdd9f9341fff57/onnxruntime-1.23.2-cp312-cp312-macosx_13_0_arm64.whl",
	archive        = "onnxruntime-1.23.2-macos-arm64.whl",
	archive_sha256 = "b8f029a6b98d3cf5be564d52802bb50a8489ab73409fa9db0bf583eabb7c2321",
	member         = "onnxruntime/capi/libonnxruntime.1.23.2.dylib",
	license        = "onnxruntime/LICENSE",
	notices        = "onnxruntime/ThirdPartyNotices.txt",
	library        = "libonnxruntime.1.23.2.dylib",
	library_sha256 = "92500010659b052368797e30c1841956b0efd699a8061ef8b3b25f27449c86e7",
}

ORT_WINDOWS_X64 :: Ort_Asset {
	url            = "https://files.pythonhosted.org/packages/c0/b4/569d298f9fc4d286c11c45e85d9ffa9e877af12ace98af8cab52396e8f46/onnxruntime-1.23.2-cp312-cp312-win_amd64.whl",
	archive        = "onnxruntime-1.23.2-win-x64.whl",
	archive_sha256 = "25de5214923ce941a3523739d34a520aac30f21e631de53bba9174dc9c004435",
	member         = "onnxruntime/capi/onnxruntime.dll",
	license        = "onnxruntime/LICENSE",
	notices        = "onnxruntime/ThirdPartyNotices.txt",
	library        = "onnxruntime.dll",
	library_sha256 = "462ea8e85b881b26388c595f96b1b9b39e57565aa4725fe29136695c1ead179f",
}

// The runtime for os and arch (ODIN_OS and ODIN_ARCH as text); false where
// none is pinned, and hands keep geometric detection.
ort_asset :: proc(os, arch: string) -> (asset: Ort_Asset, ok: bool) {
	switch {
	case os == "Linux" && arch == "amd64":
		return ORT_LINUX_X64, true
	case os == "Darwin" && arch == "arm64":
		return ORT_MACOS_ARM64, true
	case os == "Windows" && arch == "amd64":
		return ORT_WINDOWS_X64, true
	}
	return {}, false
}

// One run of the hand model: hand presence, handedness, and the 21 landmarks
// in the view's pixels (x right, y down, z depth). Presence, not handedness,
// is the prediction's confidence.
Hand_Prediction :: struct {
	presence:   f32,
	handedness: f32,
	pixels:     [HAND_LANDMARKS][3]f32,
}

// The hand model as the domain sees it. predict takes HAND_VIEW_RESOLUTION²
// RGB values in [0, 1] and may be called from several threads at once;
// error is set when it could not run.
Hand_Landmark_Model :: struct {
	predict: proc(data: rawptr, rgb: []f32) -> (prediction: Hand_Prediction, error: string),
	data:    rawptr,
}
