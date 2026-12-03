extends RefCounted
## 用户选择的日志导出目标；路径只在此值对象中解释。

const ClientLog = preload("res://src/logging/client_log.gd")

# 用户选择的目标路径，不向界面暴露路径解释逻辑。
var _path: String


func _init(path: String) -> void:
	_path = path


## 空路径、目录路径或非绝对路径返回 ERR_FILE_BAD_PATH。
func export_log(logger: ClientLog, run_id: String) -> Error:
	if _path.strip_edges().is_empty() or not _path.is_absolute_path() or _path.get_file().is_empty():
		return ERR_FILE_BAD_PATH
	if DirAccess.dir_exists_absolute(_path):
		return ERR_FILE_BAD_PATH
	if logger == null:
		return ERR_INVALID_PARAMETER
	return logger.export_run(run_id, _path)
