extends "res://tests/support/test_harness.gd"

const Address = preload("res://src/domain/server_address.gd")
const Scope = preload("res://src/domain/account_scope.gd")


func _run_all() -> void:
	for address: String in ["Example.COM:443/", "https://example.com", " HTTPS://EXAMPLE.COM:0443/// "]:
		_eq(Address.normalize(address), "https://example.com", "equivalent normalized address")
		_eq(Scope.compute_key(address, "fixture"), Scope.compute_key("example.com", "fixture"),
			"equivalent addresses share account scope")
	_eq(Address.normalize("http://127.0.0.1:80/"), "http://127.0.0.1", "default HTTP port removed")
	_eq(Address.normalize("https://[::1]:443/"), "https://[::1]", "IPv6 HTTPS normalization")
	for address: String in ["http://localhost:11664", "http://127.0.0.1", "http://127.12.34.56", "http://[::1]"]:
		_check(Address.is_loopback(address), "recognizes loopback %s" % address)
		_check(Address.allows_insecure(address), "loopback plaintext permitted")
	for address: String in ["http://example.com", "http://192.168.1.1", "http://128.0.0.1"]:
		_check(not Address.is_loopback(address), "remote address is not loopback")
		_check(not Address.allows_insecure(address), "remote plaintext rejected")
	_check(Address.allows_insecure("https://example.com"), "remote TLS allowed")
	for address: String in [
		"", "https://exa mple.com", "https://example.com\\x", "https://example.com?token=x",
		"https://user:pass@example.com", "https://-bad.example", "https://a..example", "http://127.0.0.999",
		"https://example.com:0", "https://example.com:65536", "ftp://example.com", "https://example.com#fragment",
	]:
		_eq(Address.normalize(address), "", "dirty address rejected: %s" % address)
		_check(not Address.allows_insecure(address), "invalid address cannot pass security policy")
