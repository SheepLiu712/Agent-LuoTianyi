extends SceneTree
const Session = preload("res://src/session/account_session.gd")
const Flow = preload("res://src/session/registration_flow.gd")
const Api = preload("res://src/network/account_api.gd")
const Storage = preload("res://src/storage/godot_storage_service.gd")
const RegistrationStore = preload("res://src/storage/registration_store.gd")
const Scope = preload("res://src/domain/account_scope.gd")
var failures: Array[String] = []
var _folder := ""
var _server := ""

class Policy:
	extends Node
	func fetch_policy(_server: String) -> Dictionary:
		return {"ok":true, "data":{"require_acceptance":true}}

class Replies:
	extends Node
	var responses: Array = []
	var requests: Array = []
	func request(_operation: String, _server: String, fields: Dictionary) -> Dictionary:
		requests.append(fields.duplicate(true))
		return responses.pop_front()

class DelayedReplies:
	extends Node
	signal released
	func request(_operation: String, _server: String, _fields: Dictionary) -> Dictionary:
		await released
		return {"ok":true, "code":"OK", "status":200, "data":{"message":"registered", "user_id":"late"}}

func check(value: bool, description: String) -> void:
	if not value:
		failures.append(description)
		print("FAIL: ", description)

func _initialize() -> void:
	call_deferred("run")

func run() -> void:
	_folder = "user://registration-%s" % Time.get_ticks_usec()
	_server = OS.get_environment("GODOT_TEST_SERVER")
	await _policy_and_isolation()
	await _unknown_across_restart()
	await _conflict_and_unverifiable()
	await _version_change()
	await _legacy_unknown()
	await _legacy_not_created()
	await _legacy_policy_change()
	await _not_sent_after_unknown()
	await _storage_failure()
	await _outcome_classification()
	await _late_registration()
	await _corrupt_record()
	print("Registration resume: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func fields(username: String) -> Dictionary:
	return {"username":username, "password":"synthetic-password", "invite_code":"invite-test"}

func session_for(label: String) -> Node:
	var storage := Storage.new(_folder.path_join(label + "/account.cfg"))
	var logger := preload("res://tests/support/recording_logger.gd").new()
	var session := Session.new(Api.new(ClassDB.instantiate("WindowsSecurity"), 1.0, logger), storage, logger)
	root.add_child(session)
	return session

func _policy_and_isolation() -> void:
	var session := session_for("policy")
	var storage := Storage.new(_folder + "/policy/account.cfg")
	var response: Dictionary = await session.perform("register", _server + "/terms-policy", fields("policy-user"))
	check(response.code == "AGREEMENT_REQUIRED", "policy on requests signing before registration")
	check(storage.read_registration(_server + "/terms-policy", "policy-user").data.is_empty(), "opening agreement does not persist or submit registration")
	session.cancel_agreement()
	response = await session.perform("register", _server + "/policy-fail", fields("policy-user"))
	check(not response.ok, "policy lookup failure blocks registration")
	response = await session.perform("register", _server, fields("policy-user"))
	check(response.ok, "policy off uses legacy registration without agreement fields")
	session.queue_free()
	await process_frame

func _unknown_across_restart() -> void:
	var server := _server + "/terms-resume"
	var session := session_for("restart")
	var storage := Storage.new(_folder + "/restart/account.cfg")
	await session.perform("register", server, fields("drop-once"))
	var response: Dictionary = await session.complete_agreement("terms-v1")
	check(response.code == "REGISTRATION_RESULT_UNKNOWN", "dropped committed response is unknown, never safe-to-recreate")
	var original: Dictionary = storage.read_registration(server, "drop-once").data
	check(not original.is_empty() and original.agreement_version == "terms-v1", "unknown result persists original ID and original version")
	_check_record_privacy(original)
	session.cancel_agreement()
	var changed := fields("drop-once")
	changed.password = "changed"
	response = await session.perform("register", server, changed)
	check(response.code == "REGISTRATION_INPUT_CHANGED", "in-process changed password cannot start a replacement request")
	check(storage.read_registration(server + "/other", "drop-once").data.is_empty(), "pending requests are isolated by server")
	check(storage.read_registration(server, "other").data.is_empty(), "pending requests are isolated by account")
	session.queue_free()
	await process_frame
	await _upgrade("/terms-resume")
	session = session_for("restart")
	response = await session.perform("register", server, fields("drop-once"))
	check(response.code == "REGISTRATION_RESUME_REQUIRED", "new session explicitly offers original-request verification")
	await session.resume_registration()
	response = await session.complete_agreement("terms-v2")
	check(response.ok and response.recovered, "old successful request replays original version even after server upgrade")
	check(storage.read_registration(server, "drop-once").data.is_empty(), "verified registration success clears only its pending record")
	await _check_replay_identity(original.registration_request_id)
	session.queue_free()
	await process_frame

func _check_record_privacy(record: Dictionary) -> void:
	check(record.size() == 6, "persisted registration uses explicit six-field metadata whitelist")
	var text := JSON.stringify(record)
	for forbidden in ["synthetic-password", "invite-test", "fingerprint", "password", "invite_code"]:
		check(not text.contains(forbidden), "no credential or guessable digest persisted: " + forbidden)

func _upgrade(prefix: String) -> void:
	var http = preload("res://src/network/json_request.gd").new(15.0, 8*1024*1024, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(http)
	await http.send(_server + "/__fixture/upgrade", HTTPClient.METHOD_POST, {"prefix":prefix, "version":"terms-v2"})
	http.queue_free()

func _check_replay_identity(identity: String) -> void:
	var http = preload("res://src/network/json_request.gd").new(15.0, 8*1024*1024, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(http)
	var response: Dictionary = await http.send(_server + "/__fixture/stats", HTTPClient.METHOD_GET)
	var records: Array = response.data.submissions.filter(func(item): return item.id == identity)
	check(records.size() == 2, "cross-restart replay sends same stable request identity exactly twice")
	check(records.all(func(item): return item.version == "terms-v1"), "replay wire version remains original V1")
	http.queue_free()

func _conflict_and_unverifiable() -> void:
	var server := _server + "/terms-confirm"
	var session := session_for("confirm")
	var storage := Storage.new(_folder + "/confirm/account.cfg")
	await session.perform("register", server, fields("conflict"))
	var response: Dictionary = await session.complete_agreement("terms-v1")
	check(response.code == "REGISTRATION_REQUEST_CONFLICT", "server conflict remains explicit")
	var record: Dictionary = storage.read_registration(server, "conflict").data
	check(record.confirmation_required == "conflict", "conflict persists across dialog close or restart")
	check(not session.discard_registration("wrong-request").ok, "discard cannot affect a different request")
	check(session.discard_registration(record.registration_request_id).ok, "only an explicit confirmed conflict can abandon local recovery")
	check(storage.read_registration(server, "conflict").data.is_empty(), "confirmed discard clears conflict record")
	await session.perform("register", server, fields("unverifiable"))
	response = await session.complete_agreement("terms-v1")
	check(response.code == "REGISTRATION_LOGIN_REQUIRED", "unverifiable response requires same-user login")
	check(storage.read_registration(server, "unverifiable").data.confirmation_required == "same_user_login", "unverifiable confirmation is durable")
	session.cancel_agreement()
	await session.perform("login", server, {"username":"other", "password":"synthetic-password"})
	check(not storage.read_registration(server, "unverifiable").data.is_empty(), "another user's login does not settle original registration")
	await session.perform("login", server, {"username":"unverifiable", "password":"synthetic-password"})
	check(storage.read_registration(server, "unverifiable").data.is_empty(), "same-server same-user successful login settles pending registration")
	session.queue_free()
	await process_frame

func _version_change() -> void:
	var server := _server + "/terms-version"
	var session := session_for("version")
	var storage := Storage.new(_folder + "/version/account.cfg")
	await session.perform("register", server, fields("change-once"))
	var response: Dictionary = await session.complete_agreement("terms-v1")
	check(response.code == "AGREEMENT_CHANGED", "version update is an explicit no-side-effect result")
	check(storage.read_registration(server, "change-once").data.is_empty(), "confirmed version change releases obsolete pending record")
	response = await session.complete_agreement("terms-v2")
	check(response.ok, "new version uses a new request identity after rereading")
	var http = preload("res://src/network/json_request.gd").new(15.0, 8*1024*1024, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(http)
	var stats: Dictionary = await http.send(_server + "/__fixture/stats", HTTPClient.METHOD_GET)
	var records: Array = stats.data.submissions.filter(func(item): return item.prefix == "/terms-version")
	check(records.size() == 2 and records[0].id != records[1].id, "AGREEMENT_CHANGED rotates request ID rather than mutating an old request")
	http.queue_free()
	session.queue_free()
	await process_frame

func _legacy_unknown() -> void:
	var server := _server + "/legacy-drop"
	var session := session_for("legacy")
	var storage := Storage.new(_folder + "/legacy/account.cfg")
	var response: Dictionary = await session.perform("register", server, fields("legacy-user"))
	check(response.code == "REGISTRATION_RESULT_UNKNOWN", "policy-off transport loss is also unresolved")
	response = await session.perform("register", server, fields("legacy-user"))
	check(response.code == "REGISTRATION_RESUME_REQUIRED", "non-idempotent legacy registration requires explicit recovery confirmation")
	response = await session.resume_registration()
	check(response.code == "REGISTRATION_LOGIN_REQUIRED", "occupied legacy replay cannot be mistaken for failed original registration")
	check(not storage.read_registration(server, "legacy-user").data.is_empty(), "legacy pending survives until login confirmation")
	session.cancel_agreement()
	await session.perform("login", server, {"username":"legacy-user", "password":"synthetic-password"})
	check(storage.read_registration(server, "legacy-user").data.is_empty(), "legacy result can be settled by successful original-account login")
	session.queue_free()
	await process_frame

func _legacy_not_created() -> void:
	var server := _server + "/legacy-before-drop"
	var session := session_for("legacy-not-created")
	var storage := Storage.new(_folder + "/legacy-not-created/account.cfg")
	await session.perform("register", server, fields("legacy-new"))
	var original: Dictionary = storage.read_registration(server, "legacy-new").data
	var login: Dictionary = await session.perform("login", server, {"username":"legacy-new", "password":"synthetic-password"})
	check(not login.ok, "fixture proves uncommitted legacy registration cannot log in")
	check(not storage.read_registration(server, "legacy-new").data.is_empty(), "failed login cannot clear unknown result")
	var response: Dictionary = await session.perform("register", server, fields("legacy-new"))
	check(response.code == "REGISTRATION_RESUME_REQUIRED", "uncommitted legacy result remains available for explicit original-input recovery")
	response = await session.resume_registration()
	check(response.ok and response.recovered, "explicit original-input retry can complete an uncommitted legacy registration")
	check(not original.registration_request_id.is_empty() and storage.read_registration(server, "legacy-new").data.is_empty(), "legacy request keeps a durable identity until authoritative success")
	session.queue_free()
	await process_frame

func _not_sent_after_unknown() -> void:
	var api := Replies.new()
	var policy := Policy.new()
	var storage := Storage.new(_folder + "/not-sent/account.cfg")
	var flow := Flow.new(api, policy, storage)
	api.responses = [{"ok":false, "code":"TIMEOUT", "status":0, "request_sent":true},
		{"ok":false, "code":"PUBLIC_KEY_ERROR", "status":0, "request_sent":false}]
	await flow.prepare(_server, fields("uncertain"))
	await flow.submit("terms-v1")
	var identity: String = storage.read_registration(_server, "uncertain").data.registration_request_id
	var response: Dictionary = await flow.submit("terms-v1")
	check(response.code == "REGISTRATION_RESULT_UNKNOWN", "a later preflight failure does not disprove earlier submission")
	check(storage.read_registration(_server, "uncertain").data.registration_request_id == identity, "not-sent retry preserves earlier unknown record")
	check(not flow.discard_conflict(identity).ok, "unknown result cannot use conflict-only discard")
	api.free()
	policy.free()

func _legacy_policy_change() -> void:
	var prefix := "/legacy-before-drop-policy"
	var server := _server + prefix
	var session := session_for("legacy-policy")
	var storage := Storage.new(_folder + "/legacy-policy/account.cfg")
	await session.perform("register", server, fields("legacy-policy"))
	var original: Dictionary = storage.read_registration(server, "legacy-policy").data
	var http = preload("res://src/network/json_request.gd").new(15.0, 8*1024*1024, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(http)
	await http.send(_server + "/__fixture/upgrade", HTTPClient.METHOD_POST,
		{"prefix":prefix, "version":"terms-v2", "require_acceptance":true})
	await session.perform("register", server, fields("legacy-policy"))
	var response: Dictionary = await session.resume_registration()
	check(response.code == "AGREEMENT_REQUIRED", "policy enabled during legacy uncertainty requires explicit reading")
	check(session.registration_context().registration_request_id == original.registration_request_id, "legacy policy change preserves unresolved identity")
	response = await session.complete_agreement("terms-v2")
	check(response.ok, "legacy recovery upgrades to signed protocol after new policy reading")
	http.queue_free()
	session.queue_free()
	await process_frame

func _outcome_classification() -> void:
	for pair in [[503,"HTTP_ERROR"], [429,"HTTP_ERROR"], [409,"HTTP_ERROR"],
		[400,"FUTURE_BUSINESS_CODE"], [200,"INVALID_RESPONSE"], [0,"TIMEOUT"]]:
		await _uncertain_outcome(pair[0], pair[1])
	var api := Replies.new()
	var policy := Policy.new()
	var storage := Storage.new(_folder + "/known/account.cfg")
	var flow := Flow.new(api, policy, storage)
	api.responses = [{"ok":false,"code":"HTTP_ERROR","status":400,"request_sent":true}]
	await flow.prepare(_server, fields("known-invalid"))
	await flow.submit("terms-v1")
	check(storage.read_registration(_server, "known-invalid").data.is_empty(), "plain server 400 validation releases an uncommitted signed request")
	api.free()
	policy.free()

func _uncertain_outcome(status: int, code: String) -> void:
	var api := Replies.new()
	var policy := Policy.new()
	var storage := Storage.new(_folder + "/classification/account.cfg")
	var username := "%s-%s" % [status, code]
	var flow := Flow.new(api, policy, storage)
	api.responses = [{"ok":false,"code":code,"status":status,"request_sent":true}]
	await flow.prepare(_server, fields(username))
	var response: Dictionary = await flow.submit("terms-v1")
	check(response.code == "REGISTRATION_RESULT_UNKNOWN", "uncertain response remains unresolved: " + username)
	check(not storage.read_registration(_server, username).data.is_empty(), "uncertain response retains durable identity: " + username)
	api.free()
	policy.free()

func _late_registration() -> void:
	var api := DelayedReplies.new()
	var policy := Policy.new()
	var storage := Storage.new(_folder + "/late/account.cfg")
	var flow := Flow.new(api, policy, storage)
	await flow.prepare(_server, fields("late"))
	var results: Array = []
	_submit_later(flow, results)
	flow.cancel()
	api.released.emit()
	await process_frame
	check(results.size() == 1 and results[0].code == "CANCELLED", "late success cannot republish a cancelled registration flow")
	check(not storage.read_registration(_server, "late").data.is_empty(), "cancelling a real in-flight submit preserves durable recovery")
	api.free()
	policy.free()

func _submit_later(flow: RefCounted, results: Array) -> void:
	results.append(await flow.submit("terms-v1"))

func _corrupt_record() -> void:
	var directory := _folder + "/corrupt/registrations"
	DirAccess.make_dir_recursive_absolute(directory)
	var path := directory.path_join(Scope.key(_server, "corrupt") + ".json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string("{broken")
	file.close()
	var api := Replies.new()
	var policy := Policy.new()
	var flow := Flow.new(api, policy, Storage.new(_folder + "/corrupt/account.cfg"))
	var response: Dictionary = await flow.prepare(_server, fields("corrupt"))
	check(response.code == "STORAGE_ERROR" and api.requests.is_empty(), "corrupt recovery cannot silently generate a replacement ID")
	check(FileAccess.get_file_as_string(path) == "{broken", "corrupt pending evidence remains untouched")
	api.free()
	policy.free()

func _storage_failure() -> void:
	var api := Replies.new()
	var policy := Policy.new()
	DirAccess.make_dir_recursive_absolute(_folder + "/blocked")
	var obstacle := FileAccess.open(_folder + "/blocked/registrations", FileAccess.WRITE)
	obstacle.close()
	var flow := Flow.new(api, policy, Storage.new(_folder + "/blocked/account.cfg"))
	await flow.prepare(_server, fields("blocked"))
	var response: Dictionary = await flow.submit("terms-v1")
	check(response.code == "STORAGE_ERROR" and api.requests.is_empty(), "failed persistence blocks network submission")
	api.free()
	policy.free()
