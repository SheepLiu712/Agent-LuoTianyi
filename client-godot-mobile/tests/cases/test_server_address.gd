extends "res://tests/support/test_case.gd"

const ServerAddress = preload("res://src/config/server_address.gd")
const SettingsStore = preload("res://src/config/settings_store.gd")
const TEST_SETTINGS_PATH := "user://test-mobile-settings.json"


func case_name() -> String:
	return "server_address"


func run() -> void:
	equal(
		ServerAddress.normalize("Example.COM:443/"),
		"https://example.com",
		"default scheme and canonical port"
	)
	equal(
		ServerAddress.normalize("http://127.0.0.1:8000/"),
		"http://127.0.0.1:8000",
		"loopback http keeps the explicit port"
	)
	equal(
		ServerAddress.normalize("https://example.com:8443/api/"),
		"https://example.com:8443/api",
		"path keeps interior slash and drops trailing slash"
	)
	equal(
		ServerAddress.api_address("https://example.com/", "/auth/public_key"),
		"https://example.com/auth/public_key",
		"api address joins the path"
	)
	equal(
		ServerAddress.websocket_address("https://example.com"),
		"wss://example.com/chat_ws",
		"https maps to wss"
	)
	equal(
		ServerAddress.websocket_address("http://127.0.0.1:8000"),
		"ws://127.0.0.1:8000/chat_ws",
		"loopback http maps to ws"
	)
	check(not ServerAddress.allows_insecure("http://example.com"), "remote http is rejected")
	check(ServerAddress.allows_insecure("https://example.com"), "remote https is accepted")
	check(ServerAddress.allows_insecure("http://[::1]:8000"), "ipv6 loopback is accepted")
	for invalid in [
		"", "ftp://example.com", "https://", "https://exa mple.com",
		"https://example.com:0", "https://example.com:70000", "https://-bad.example",
	]:
		equal(ServerAddress.normalize(invalid), "", "invalid address: %s" % invalid)

	SettingsStore.clear_server_url(TEST_SETTINGS_PATH)
	var saved := SettingsStore.save_server_url("https://Example.com/", TEST_SETTINGS_PATH)
	check(bool(saved.get("ok", false)), "valid address saves before login")
	equal(
		SettingsStore.load_server_url(TEST_SETTINGS_PATH),
		"https://example.com",
		"saved address loads normalized"
	)
	var file := FileAccess.open(TEST_SETTINGS_PATH, FileAccess.READ)
	check(file != null, "settings file exists after save")
	if file != null:
		var raw := file.get_as_text()
		file.close()
		check(raw.contains("\"server_url\""), "settings file stores server_url")
		check(not raw.to_lower().contains("password"), "settings file has no password")
		check(not raw.to_lower().contains("token"), "settings file has no token")
	SettingsStore.clear_server_url(TEST_SETTINGS_PATH)
	equal(SettingsStore.load_server_url(TEST_SETTINGS_PATH), "", "cleared address loads empty")
	var rejected := SettingsStore.save_server_url("http://example.com", TEST_SETTINGS_PATH)
	check(not bool(rejected.get("ok", true)), "insecure address is rejected before write")
	check(not FileAccess.file_exists(TEST_SETTINGS_PATH), "rejected address writes nothing")
