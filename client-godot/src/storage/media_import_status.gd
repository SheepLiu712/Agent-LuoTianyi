extends RefCounted
## Python 媒体导入器共用的结果状态与错误码。
## 音频、图片两个导入器与迁移门面必须使用同一套字符串，
## 否则消费方（迁移进度与设置页）会把成功误判为失败。

enum Status { FAILED, SKIPPED, IMPORTED }

const FAILED := "failed"
const SKIPPED := "skipped"
const IMPORTED := "imported"

const CODE_OK := "OK"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_ALREADY_CACHED := "ALREADY_CACHED"
const CODE_STREAM_ACTIVE := "STREAM_ACTIVE"
const CODE_SOURCE_UNREADABLE := "SOURCE_UNREADABLE"
const CODE_CACHE_WRITE_FAILED := "CACHE_WRITE_FAILED"
const CODE_UNSUPPORTED_IMAGE := "UNSUPPORTED_IMAGE"


static func to_text(status: int) -> String:
	match status:
		Status.SKIPPED:
			return SKIPPED
		Status.IMPORTED:
			return IMPORTED
		_:
			return FAILED


static func is_imported(value: String) -> bool:
	return value == IMPORTED


static func is_success(value: String) -> bool:
	return value in [IMPORTED, SKIPPED]
