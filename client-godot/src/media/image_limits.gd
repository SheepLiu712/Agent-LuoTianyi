extends RefCounted
## Shared image size and format signatures used by upload and history decoding.

const MAX_UPLOAD_BYTES := 6 * 1024 * 1024 - 4096 # Reserve protocol/body framing headroom.
const MAX_HISTORY_BYTES := 16 * 1024 * 1024
const MAX_SIDE := 8192
const MAX_PIXELS := 16000000
const UPLOAD_TARGET_BYTES := int(5.5 * 1024 * 1024)
const MAX_GIF_FRAMES := 256

const PNG_SIGNATURE := "89504e470d0a1a0a"
const RIFF_SIGNATURE := "RIFF"
const WEBP_SIGNATURE := "WEBP"
const BMP_SIGNATURE := "BM"
const GIF87_SIGNATURE := "GIF87a"
const GIF89_SIGNATURE := "GIF89a"
