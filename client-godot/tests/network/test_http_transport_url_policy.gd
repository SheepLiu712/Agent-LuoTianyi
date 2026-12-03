extends SceneTree
## 传输层 URL 策略回归：查询串与片段不能导致 HTTPS 请求在本地被拒绝。

const Transport = preload("res://src/network/http_transport.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")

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
	_check(
		Transport._allowed_url(
			"https://www-api.example.com:11664/history?protocol_version=2&limit=10"
		),
		"HTTPS URL with query is allowed",
	)
	_check(
		Transport._allowed_url(
			"https://www-api.example.com:11664/avatars?username=alice#top"
		),
		"HTTPS URL with query and fragment is allowed",
	)
	_check(
		Transport._allowed_url("http://127.0.0.1:8317/history?x=1"),
		"loopback HTTP URL with query is allowed",
	)
	_check(
		Transport._allowed_url("http://localhost:8317/dynamics?x=1"),
		"localhost HTTP URL with query is allowed",
	)
	_check(
		not Transport._allowed_url("http://example.com/history?x=1"),
		"non-loopback HTTP URL is rejected",
	)
	_check(
		not Transport._allowed_url("/history?x=1"),
		"relative URL is rejected",
	)
	_check(
		ServerAddress.normalize("https://host?token=x").is_empty(),
		"server address contract still rejects query strings",
	)
	var transport := Transport.new(15.0, 1024, null)
	root.add_child(transport)
	_check(
		transport._rejection(
			"https://www-api.example.com:11664/history?protocol_version=2"
		).is_empty(),
		"transport accepts HTTPS URL with query",
	)
	_check(
		transport._rejection("http://example.com/history?x=1")
		== "INSECURE_SERVER",
		"transport rejects non-loopback HTTP URL with query",
	)
	transport.queue_free()
	print("RESULT: ", "PASS" if _failures == 0 else "FAIL")
	quit(0 if _failures == 0 else 1)
