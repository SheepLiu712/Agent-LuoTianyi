extends SceneTree
const Api = preload("res://src/network/data_transfer_api.gd")
const TransferFiles = preload("res://src/storage/transfer_files.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

var failures: Array[String] = []
var fixture: Fixture
var scenario := ""
var preview_result: Dictionary = {}
var commit_result: Dictionary = {}
var commit_status := 200
var zip_bytes := PackedByteArray()
var large_bytes := PackedByteArray()
var temp_root := ""
var _pending: Dictionary = {}


class Fixture:
	extends Node
	var server := TCPServer.new()
	var requests: Array[Dictionary] = []
	var handler: Callable
	var peers: Array = []
	var buffers: Dictionary = {}

	func start() -> String:
		var error := server.listen(0, "127.0.0.1")
		if error != OK:
			return ""
		return "http://127.0.0.1:" + str(server.get_local_port())

	func _process(_delta: float) -> void:
		while server.is_connection_available():
			var peer: StreamPeerTCP = server.take_connection()
			if peer != null:
				peers.append(peer)
				buffers[peer] = PackedByteArray()
		for peer in peers.duplicate():
			if not is_instance_valid(peer) or peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
				peers.erase(peer)
				buffers.erase(peer)
				continue
			var available: int = peer.get_available_bytes()
			if available > 0:
				var read_result: Array = peer.get_data(available)
				if int(read_result[0]) == OK:
					var buffer: PackedByteArray = buffers.get(peer, PackedByteArray())
					buffer.append_array(read_result[1])
					buffers[peer] = buffer
			_handle_peer(peer)

	func _handle_peer(peer: StreamPeerTCP) -> void:
		var buffer: PackedByteArray = buffers.get(peer, PackedByteArray())
		var header_end := _find_header_end(buffer)
		if header_end < 0:
			return
		var lines := buffer.slice(0, header_end).get_string_from_utf8().split("\r\n")
		if lines.is_empty():
			return
		var first := lines[0].split(" ")
		if first.size() < 3:
			return
		var headers := {}
		for index in range(1, lines.size()):
			var colon := lines[index].find(":")
			if colon > 0:
				headers[lines[index].left(colon).to_lower()] = lines[index].substr(colon + 1).strip_edges()
		var content_length := int(headers.get("content-length", "0"))
		var total := header_end + 4 + content_length
		if buffer.size() < total:
			return
		var body := buffer.slice(header_end + 4, total)
		buffers[peer] = PackedByteArray()
		var target: String = first[1]
		var path := target
		var query := ""
		var question := target.find("?")
		if question >= 0:
			path = target.left(question)
			query = target.substr(question + 1)
		var request := {
			"method": first[0],
			"target": target,
			"path": path,
			"query": query,
			"headers": headers,
			"body": body,
		}
		requests.append(request)
		var response: Dictionary = handler.call(request)
		if response.is_empty():
			return
		var status := int(response.get("status", 200))
		var response_body: PackedByteArray = response.get("body", PackedByteArray())
		var content_type := str(response.get("content_type", "application/json"))
		var chunked := bool(response.get("chunked", false))
		var omit_length := bool(response.get("omit_length", false))
		var reason: String = {200: "OK", 302: "Found", 401: "Unauthorized", 409: "Conflict", 500: "Internal Server Error"}.get(status, "OK")
		var head := "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nConnection: close\r\n" % [
			status, reason, content_type,
		]
		if chunked:
			head += "Transfer-Encoding: chunked\r\n"
		elif not omit_length:
			head += "Content-Length: %d\r\n" % response_body.size()
		var extra_headers: Dictionary = response.get("headers", {})
		for key in extra_headers:
			head += str(key) + ": " + str(extra_headers[key]) + "\r\n"
		head += "\r\n"
		peer.put_data(head.to_utf8_buffer())
		if chunked:
			var pieces: Array = response.get("chunks", [response_body])
			for piece in pieces:
				var chunk: PackedByteArray = piece
				peer.put_data(("%x\r\n" % chunk.size()).to_utf8_buffer())
				peer.put_data(chunk)
				peer.put_data("\r\n".to_utf8_buffer())
			peer.put_data("0\r\n\r\n".to_utf8_buffer())
		elif response_body.size() > 0:
			peer.put_data(response_body)
		peer.disconnect_from_host()
		peers.erase(peer)
		buffers.erase(peer)

	func _find_header_end(buffer: PackedByteArray) -> int:
		var marker := PackedByteArray([13, 10, 13, 10])
		if buffer.size() < marker.size():
			return -1
		for index in range(buffer.size() - marker.size() + 1):
			if buffer.slice(index, index + marker.size()) == marker:
				return index
		return -1


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	temp_root = OS.get_temp_dir().path_join("agentluo-transfer-api-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(temp_root)
	fixture = Fixture.new()
	fixture.handler = Callable(self, "_handle")
	root.add_child(fixture)
	var server := fixture.start()
	check(not server.is_empty(), "local HTTP fixture starts")
	var source := temp_root.path_join("fixture-source")
	_write_text(source.path_join("a.txt"), "alpha")
	var zip := temp_root.path_join("fixture.zip")
	var archived := TransferFiles.create_directory_archive(source, zip)
	check(archived.ok, "fixture ZIP is created")
	zip_bytes = FileAccess.get_file_as_bytes(zip)
	var pattern := PackedByteArray()
	pattern.resize(4096)
	for index in pattern.size():
		pattern[index] = index % 251
	for index in 256:
		large_bytes.append_array(pattern)
	check(large_bytes.size() == 1024 * 1024, "large streaming fixture is 1 MiB")
	var api = Api.new(RecordingLogger.new(), 10.0)
	root.add_child(api)
	await _test_export(api, server)
	await _test_unicode_export(api, server)
	await _test_stream_shapes(api, server)
	await _test_preview(api, server)
	await _test_commit(api, server)
	await _test_backup(api, server)
	await _test_rejections(api, server)
	await _test_cancel(api, server)
	api.queue_free()
	fixture.queue_free()
	TransferFiles.remove_tree(temp_root)
	print("Data transfer API: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _handle(request: Dictionary) -> Dictionary:
	if scenario == "unauthorized":
		return {"status": 401, "body": JSON.stringify({"detail": "bad token"}).to_utf8_buffer()}
	if request.path == "/user/data/export":
		if scenario == "redirect":
			return {"status": 302, "headers": {"Location": "/elsewhere"}, "body": PackedByteArray()}
		if scenario == "hold":
			return {}
		if scenario == "chunked":
			var text := "chunked export body"
			var bytes := text.to_utf8_buffer()
			return {
				"status": 200,
				"body": bytes,
				"chunked": true,
				"chunks": [bytes.slice(0, 7), bytes.slice(7)],
				"content_type": "text/markdown",
			}
		if scenario == "no_length":
			return {"status": 200, "body": "no length export body".to_utf8_buffer(), "omit_length": true, "content_type": "text/markdown"}
		if scenario == "large":
			return {"status": 200, "body": large_bytes, "content_type": "application/octet-stream"}
		if scenario == "conflict":
			return {
				"status": 409,
				"body": JSON.stringify({"detail": {
					"code": "TRANSFER_CONFLICT",
					"backup_id": "bk-9",
					"committed": false,
					"retryable": true,
				}}).to_utf8_buffer(),
			}
		if request.query.contains("format=zip"):
			return {"status": 200, "body": zip_bytes, "content_type": "application/zip"}
		return {"status": 200, "body": "export body".to_utf8_buffer(), "content_type": "text/markdown"}
	if request.path == "/user/data/import/preview":
		if scenario == "preview_missing":
			return {"status": 200, "body": JSON.stringify({"scope": "all"}).to_utf8_buffer()}
		return {"status": 200, "body": JSON.stringify(preview_result).to_utf8_buffer()}
	if request.path == "/user/data/import/commit":
		return {"status": commit_status, "body": JSON.stringify(commit_result).to_utf8_buffer()}
	if request.path.begins_with("/user/data/backups/"):
		return {"status": 200, "body": zip_bytes, "content_type": "application/zip"}
	return {"status": 404, "body": JSON.stringify({"detail": "not found"}).to_utf8_buffer()}


func _test_export(api, server: String) -> void:
	scenario = ""
	var destination := temp_root.path_join("export.md")
	var response: Dictionary = await api.export_data(server, "message-token", "chat", "markdown", destination)
	check(response.ok, "export succeeds: " + str(response.code))
	check(_read_text(destination) == "export body", "export downloads body to destination")
	check(not FileAccess.file_exists(destination + ".part"), "export leaves no .part file")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "GET", "export uses GET")
	check(request.target == "/user/data/export?scope=chat&format=markdown", "export path and query are exact")
	check(request.headers.get("authorization") == "Bearer message-token", "export sends Bearer token")

	scenario = "export_zip"
	var directory := temp_root.path_join("export-directory")
	response = await api.export_data(server, "message-token", "all", "zip", directory, true)
	check(response.ok, "directory export succeeds: " + str(response.code))
	check(_read_text(directory.path_join("a.txt")) == "alpha", "directory export unpacks files")
	check(not FileAccess.file_exists(directory + ".part"), "directory export removes the .part ZIP")
	check(not DirAccess.dir_exists_absolute(directory + ".part-dir"), "directory export removes staging")


func _test_unicode_export(api, server: String) -> void:
	scenario = ""
	var unicode_root := temp_root.path_join("中文目录").path_join("导出子目录")
	DirAccess.make_dir_recursive_absolute(unicode_root)
	var destination := unicode_root.path_join("导出结果.md")
	var response: Dictionary = await api.export_data(server, "message-token", "chat", "markdown", destination)
	check(response.ok, "export succeeds under a non-ASCII path: " + str(response.code))
	check(_read_text(destination) == "export body", "non-ASCII export writes the body")
	check(not FileAccess.file_exists(destination + ".part"), "non-ASCII export leaves no .part file")

	scenario = "conflict"
	var conflict_path := unicode_root.path_join("冲突.zip")
	response = await api.export_data(server, "message-token", "all", "zip", conflict_path)
	check(not response.ok and response.code == "TRANSFER_CONFLICT", "409 is classified as transfer conflict")
	check(response.status == 409, "409 keeps the HTTP status")
	check(response.error_code == "TRANSFER_CONFLICT", "409 keeps the controlled server code")
	check(response.data.get("backup_id") == "bk-9", "409 keeps the backup id")
	check(response.data.get("retryable") == true, "409 keeps the retryable flag")
	check(not FileAccess.file_exists(conflict_path) and not FileAccess.file_exists(conflict_path + ".part"), "409 leaves no files")


func _test_stream_shapes(api, server: String) -> void:
	scenario = "chunked"
	var destination := temp_root.path_join("chunked.md")
	var response: Dictionary = await api.export_data(server, "message-token", "chat", "markdown", destination)
	check(response.ok, "chunked response succeeds: " + str(response.code))
	check(_read_text(destination) == "chunked export body", "chunked response is reassembled")
	check(int(response.data.get("bytes", 0)) == "chunked export body".to_utf8_buffer().size(), "chunked response reports its byte count")
	response = await api.export_data(server, "message-token", "chat", "markdown", temp_root.path_join("chunked-copy.md"))
	check(response.ok and _read_text(temp_root.path_join("chunked-copy.md")) == "chunked export body", "chunked response is repeatable")

	scenario = "no_length"
	var missing := temp_root.path_join("no-length.md")
	response = await api.export_data(server, "message-token", "chat", "markdown", missing)
	check(response.ok, "response without Content-Length succeeds: " + str(response.code))
	check(_read_text(missing) == "no length export body", "close-delimited body is written completely")
	check(not FileAccess.file_exists(missing + ".part"), "close-delimited download leaves no .part file")

	scenario = "large"
	var large_path := temp_root.path_join("large.bin")
	response = await api.export_data(server, "message-token", "all", "zip", large_path)
	check(response.ok, "multi-chunk streaming download succeeds: " + str(response.code))
	var written := FileAccess.get_file_as_bytes(large_path)
	check(written.size() == large_bytes.size(), "multi-chunk download writes every byte")
	check(written == large_bytes, "multi-chunk download keeps the exact payload")
	check(int(response.data.get("bytes", 0)) == large_bytes.size(), "multi-chunk download reports its byte count")


func _test_preview(api, server: String) -> void:
	scenario = "preview_ok"
	preview_result = {"preview_id": "pv-1", "scope": "all", "source_format": "native", "counts": {"conversations": 1}}
	var payload := temp_root.path_join("payload.json")
	_write_text(payload, "abc")
	var response: Dictionary = await api.preview_import(server, "message-token", payload, {
		"source_format": "native", "scope": "all", "character_id": "luotianyi",
	})
	check(response.ok and response.data.preview_id == "pv-1", "preview succeeds with preview_id")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "POST", "preview uses POST")
	check(request.target == "/user/data/import/preview?source_format=native&scope=all&character_id=luotianyi", "preview path and query are exact")
	check(request.headers.get("content-type") == "application/octet-stream", "preview sends octet-stream")
	check(request.body == "abc".to_utf8_buffer(), "preview sends raw file bytes")

	scenario = "preview_missing"
	response = await api.preview_import(server, "message-token", payload, {"source_format": "native"})
	check(not response.ok and response.code == "INVALID_RESPONSE", "preview without preview_id is a business failure")

	var small = Api.new(RecordingLogger.new(), 10.0, 4)
	root.add_child(small)
	var before := fixture.requests.size()
	response = await small.preview_import(server, "message-token", PackedByteArray([1, 2, 3, 4, 5]), {"source_format": "auto"})
	check(not response.ok and response.code == "STREAMING_UPLOAD_UNSUPPORTED", "oversized memory upload is refused explicitly")
	check(fixture.requests.size() == before, "unsupported upload sends no request")
	small.queue_free()


func _test_commit(api, server: String) -> void:
	scenario = "commit_ok"
	commit_status = 200
	commit_result = {
		"success": true,
		"committed": true,
		"failed_phase": null,
		"backup_id": "bk-1",
		"imported": {"conversations": 1, "memories": 2},
		"extraction": {"status": "succeeded", "memories": 2},
	}
	var response: Dictionary = await api.commit_import(server, "message-token", "pv-1", "replace", true, true)
	check(response.ok and response.data.committed == true, "commit succeeds when success and committed are true")
	check(response.data.get("backup_id") == "bk-1" and response.data.extraction.memories == 2, "commit keeps backup and extraction fields")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "POST" and request.target == "/user/data/import/commit", "commit method and path are exact")
	check(request.headers.get("content-type") == "application/json", "commit sends JSON content type")
	var parsed = JSON.parse_string(request.body.get_string_from_utf8())
	check(parsed is Dictionary, "commit body is valid JSON")
	if parsed is Dictionary:
		check(parsed.get("preview_id") == "pv-1" and parsed.get("mode") == "replace", "commit body keeps preview and mode")
		check(parsed.get("confirm_replace") == true and parsed.get("extract_memories") == true, "commit body keeps confirmation flags")

	scenario = "commit_business"
	commit_status = 200
	commit_result = {
		"success": false,
		"committed": false,
		"failed_phase": "commit",
		"backup_id": "bk-2",
		"error": "TRANSFER_COMMIT_FAILED",
	}
	response = await api.commit_import(server, "message-token", "pv-1")
	check(not response.ok and response.code == "TRANSFER_COMMIT_FAILED", "200 with success=false is a business failure")
	check(response.data.get("failed_phase") == "commit" and response.data.get("backup_id") == "bk-2", "business failure keeps controlled fields")
	check(response.data.get("committed") == false, "business failure keeps committed=false")

	scenario = "commit_500"
	commit_status = 500
	commit_result = {"detail": {
		"code": "TRANSFER_RECEIPT_UNAVAILABLE",
		"backup_id": "bk-3",
		"committed": false,
		"failed_phase": "commit",
		"rollback_error": "BOOM",
	}}
	response = await api.commit_import(server, "message-token", "pv-1")
	check(not response.ok and response.status == 500, "commit HTTP error is reported")
	check(response.error_code == "TRANSFER_RECEIPT_UNAVAILABLE", "commit HTTP error keeps server code")
	check(response.data.get("backup_id") == "bk-3" and response.data.get("rollback_error") == "BOOM", "commit HTTP error keeps controlled fields")


func _test_backup(api, server: String) -> void:
	scenario = "backup"
	var destination := temp_root.path_join("backup.zip")
	var response: Dictionary = await api.download_backup(server, "message-token", "bk_1", destination)
	check(response.ok and FileAccess.file_exists(destination), "backup download succeeds")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "GET" and request.target == "/user/data/backups/bk_1", "backup method and path are exact")
	check(request.headers.get("authorization") == "Bearer message-token", "backup sends Bearer token")
	var before := fixture.requests.size()
	response = await api.download_backup(server, "message-token", "../bad", temp_root.path_join("bad.zip"))
	check(not response.ok and response.code == "INVALID_BACKUP_ID", "unsafe backup id is refused")
	check(fixture.requests.size() == before, "unsafe backup id sends no request")


func _test_rejections(api, server: String) -> void:
	scenario = "redirect"
	var destination := temp_root.path_join("redirect.zip")
	var before := fixture.requests.size()
	var response: Dictionary = await api.export_data(server, "message-token", "all", "zip", destination)
	check(not response.ok and response.code == "REDIRECT_BLOCKED", "redirect is not followed")
	check(fixture.requests.size() == before + 1, "redirect does not cause a second request")
	check(not FileAccess.file_exists(destination) and not FileAccess.file_exists(destination + ".part"), "redirect leaves no files")
	scenario = "unauthorized"
	response = await api.commit_import(server, "message-token", "pv-1")
	check(not response.ok and response.code == "AUTH_REJECTED", "401 is classified as auth rejection")
	response = await api.preview_import(server, "", PackedByteArray([1]), {})
	check(response.code == "NOT_LOGGED_IN", "missing token is refused before any request")
	response = await api.export_data(server, "message-token", "bad", "zip", temp_root.path_join("bad.zip"))
	check(response.code == "INVALID_SCOPE", "invalid scope is refused before any request")


func _test_cancel(api, server: String) -> void:
	scenario = "hold"
	var destination := temp_root.path_join("cancelled.zip")
	_start_export(api, server, destination)
	await create_timer(0.15).timeout
	api.cancel()
	await create_timer(0.2).timeout
	check(_pending.get("code") == "CANCELLED", "cancel resolves the pending download")
	check(not FileAccess.file_exists(destination + ".part"), "cancel removes the .part download")
	check(not FileAccess.file_exists(destination), "cancel does not publish a partial download")


func _start_export(api, server: String, destination: String) -> void:
	_pending = await api.export_data(server, "message-token", "all", "zip", destination)


func _write_text(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file != null:
		file.store_string(text)
		file.close()


func _read_text(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var text := file.get_as_text()
	file.close()
	return text
