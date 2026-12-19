extends "res://tests/support/test_harness.gd"

const Transport = preload("res://tests/support/fake_transport.gd")
const Chat = preload("res://src/session/chat_session.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const VIEW = preload("res://scenes/ui/chat/chat_view.tscn")


func _run_all() -> void:
	var logger := ClientLog.new(_temp_dir("model_notice"))
	var transport := Transport.new()
	var chat := Chat.new(transport, logger)
	root.add_child(chat)
	var view := VIEW.instantiate()
	root.add_child(view)
	view.bind_session(chat)
	transport.set_phase("ready")
	var denied := "客户端模型调用失败（HTTP 401，认证失败，请检查密钥）。本轮未改用服务端模型。"
	var limited := "客户端模型调用失败（HTTP 429，请检查请求频率和额度）。本轮未改用服务端模型。"
	_report(transport, denied)
	_report(transport, limited)
	_report(transport, null)
	await _frames(2)
	var dialog := get_first_node_in_group("error_dialog") as Window
	_check(dialog != null, "客户端模型错误弹出提示")
	if dialog != null:
		for expected in [denied, limited, "客户端模型调用失败，请检查模型设置和本地日志。"]:
			_check(dialog.visible, "确认前错误提示保持可见")
			_eq(dialog.get_node("%ErrorText").text, expected, "按顺序显示具体原因，不展示原始详情")
			dialog.get_node("%ErrorConfirm").pressed.emit()
			await _frames(3)
		_check(not dialog.visible, "没有多余的通用错误弹窗")
		dialog.queue_free()
	_eq(chat.get_messages().size(), 0, "错误提示不进入聊天记录")
	var entries := JSON.stringify(logger.read_entries())
	_check(entries.contains("LLM_CLIENT_ERROR"), "本地诊断可识别模型代执行失败")
	_check(not entries.contains("原始错误"), "诊断不保存原始详情")
	view.queue_free()
	chat.queue_free()
	await _frames(3)
	logger.finish()


func _report(transport: Transport, message: Variant) -> void:
	var payload := {"code": "LLM_CLIENT_ERROR", "message": message, "detail": "原始错误"}
	transport._handle_event({"type": "error", "payload": payload}, Time.get_ticks_msec())
