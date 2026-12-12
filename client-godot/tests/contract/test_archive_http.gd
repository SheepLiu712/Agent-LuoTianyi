extends "res://tests/support/test_harness.gd"

const TransferApi = preload("res://src/network/data_transfer_api.gd")
const Controller = preload("res://src/session/data_transfer_controller.gd")
const ClientLog = preload("res://src/logging/client_log.gd")


func _run_all() -> void:
	var base := OS.get_environment("GODOT_TEST_SERVER")
	if not base.begins_with("http://127.0.0.1:"):
		_fail("缺少本地归档测试服务")
		return
	var api := TransferApi.new(ClientLog.new("user://logs-test"), 3.0)
	root.add_child(api)
	var sample := PackedByteArray([80, 75, 3, 4])
	sample.append_array("fixture".to_utf8_buffer())
	var preview := await api.preview_import_bytes_async(base, "token", sample, {"scope": "memory"})
	_check(preview.ok, "仅预览指定范围的本项目归档")
	var key := str(preview.data.get("preview_id", ""))
	var merged := await api.commit_import_async(base, "token", key)
	_check(merged.ok, "合并导入符合服务端严格字段约束")
	var denied := await api.commit_import_async(base, "token", key, "replace")
	_eq(denied.code, "REPLACE_CONFIRMATION_REQUIRED", "替换前必须确认")
	var replaced := await api.commit_import_async(base, "token", key, "replace", true)
	_check(replaced.ok, "确认替换后可以导入")
	api.queue_free()
	var controller := Controller.new(ClientLog.new("user://logs-test"))
	root.add_child(controller)
	controller.set_session(base, "token")
	var path := "user://pending-%d.zip" % Time.get_ticks_usec()
	var blocked := await controller.export_async("memory", "zip", path)
	_eq(blocked.status, 409, "重启后导出发现上次索引未完成")
	_check(controller.is_index_pending(), "恢复原预览标识")
	_eq(controller.get_preview().get("backup_id"), "saved", "保留替换前备份")
	var resumed := await controller.commit_import_async()
	_check(resumed.ok and not controller.has_preview(), "不重新上传即可恢复索引")
	controller.queue_free()
	await _frames(2)
