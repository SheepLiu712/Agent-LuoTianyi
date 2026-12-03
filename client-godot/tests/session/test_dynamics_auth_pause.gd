extends SceneTree
## 消息令牌失效后，动态轮询必须暂停并只保留一条可诊断状态。

const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

var _failures := 0


func _initialize() -> void:
	call_deferred("_run")


func _check(ok: bool, message: String) -> void:
	if ok:
		print("PASS: ", message)
		return
	_failures += 1
	print("FAIL: ", message)


func _run() -> void:
	var directory := OS.get_temp_dir().path_join("agentluo-dyn-auth-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(directory)
	var logger := ClientLog.new(directory)
	var controller := DynamicsController.new(logger)
	root.add_child(controller)
	await process_frame

	controller._timer.start()
	var handled: bool = controller._pause_after_auth_rejected({"ok": false, "code": "AUTH_REJECTED"})
	_check(handled, "AUTH_REJECTED is recognized")
	_check(controller._auth_paused, "polling pauses on auth rejection")
	_check(controller._timer.is_stopped(), "poll timer stops")
	_check(str(controller.get_state().get("code", "")) == "AUTH_REJECTED", "state exposes auth rejection")
	_check(
		str(controller.get_state().get("unread_code", "")) == "AUTH_REJECTED",
		"unread state exposes auth rejection",
	)
	_check(
		controller._pause_after_auth_rejected({"ok": false, "code": "AUTH_REJECTED"}),
		"repeated auth rejection stays paused",
	)
	_check(not controller._pause_after_auth_rejected({"ok": true, "code": "OK"}), "success is untouched")

	root.remove_child(controller)
	controller.free()
	print("RESULT: ", "PASS" if _failures == 0 else "FAIL")
	quit(0 if _failures == 0 else 1)
