"""Account/agreement HTTP contracts, including committed replies lost in transport.

Field shapes and replay ordering follow web/http/types.py and RegistrationService.
Passwords only exist in this disposable fixture's memory, never its diagnostics.
"""
import socket
import time


class AgreementFixture:
    def __init__(self, crypto, errors):
        self.crypto = crypto
        self.errors = errors
        self.versions = {}
        self.counts = {}
        self.records = {}
        self.signatures = {}
        self.submissions = []
        self.legacy_accounts = {}
        self.policies = {}

    def count(self, key):
        self.counts[key] = self.counts.get(key, 0) + 1
        return self.counts[key]

    def version(self, prefix):
        return self.versions.get(prefix, "terms-v1")

    def get(self, handler):
        path = handler.path
        prefix = path.split("/auth/")[0]
        if path == "/__fixture/stats":
            handler.reply(200, {"counts": self.counts, "submissions": self.submissions})
        elif path.endswith("/auth/agreement/policy"):
            self._policy(handler, prefix)
        elif path.endswith("/auth/agreement"):
            self._document(handler, prefix)
        else:
            return False
        return True

    def _policy(self, handler, prefix):
        self.count("policy:" + prefix)
        if prefix == "/policy-fail":
            handler.reply(503, {"detail": "policy unavailable"})
        elif prefix == "/policy-invalid":
            handler.reply(200, {"require_acceptance": "false"})
        else:
            handler.reply(200, {"require_acceptance": self.policies.get(prefix, prefix.startswith(("/terms", "/rotate")))})

    def _document(self, handler, prefix):
        attempt = self.count("document:" + prefix)
        if prefix == "/slow-agreement":
            time.sleep(0.5)
        if prefix == "/document-once" and attempt == 1:
            handler.reply(503, {"detail": "document unavailable"})
        elif prefix == "/document-invalid":
            handler.reply(200, {"version": "bad", "blocks": []})
        else:
            handler.reply(200, self.document(prefix))

    def document(self, prefix):
        return {"version": self.version(prefix), "title": "用户协议", "format": "agreement.richtext.v1",
                "blocks": [{"font_size": 24, "align": "center", "runs": [{"text": "使用说明", "bold": True}]},
                           {"runs": [{"text": "正文  保留空格\n[url=https://invalid]原文[/url]", "bold": False},
                                     {"text": "重要条款", "bold": True}]},
                           {"align": "justify", "runs": [{"text": "请完整阅读协议正文。" * 350}]}]}

    def post(self, handler, fields):
        path = handler.path
        if path == "/__fixture/upgrade":
            self.versions[fields["prefix"]] = fields["version"]
            if "require_acceptance" in fields:
                self.policies[fields["prefix"]] = fields["require_acceptance"]
            handler.reply(200, {"ok": True})
            return True
        prefix = path.split("/auth/")[0]
        operation = path.rsplit("/", 1)[-1]
        if path.endswith("/auth/agreement/accept"):
            return self._guard(handler, lambda: self._accept(prefix, fields))
        special = prefix.startswith(("/terms", "/rotate", "/legacy-"))
        special = special or fields.get("username", "").startswith(("unicode", "structured"))
        if not special and "registration_request_id" not in fields:
            return False
        return self._guard(handler, lambda: self._account(prefix, operation, fields))

    def _guard(self, handler, action):
        try:
            status, body = action()
        except Exception as error:
            self.errors.append(type(error).__name__)
            handler.reply(400, {"detail": "fixture protocol mismatch"})
            return True
        if status == 0:
            handler.close_connection = True
            handler.connection.shutdown(socket.SHUT_RDWR)
            handler.connection.close()
        else:
            handler.reply(status, body)
        return True

    def _account(self, prefix, operation, fields):
        self.count(operation + ":" + prefix)
        if operation == "register":
            return self._register(prefix, fields)
        username = fields["username"]
        if username.startswith("structured"):
            return self._structured(username)
        if not self._credential_valid(operation, fields):
            return 401, {"detail": "expired login token"}
        if username.startswith("gate") and self.signatures.get((prefix, username)) != self.version(prefix):
            return 403, {"code": "AGREEMENT_REQUIRED", "agreement_version": self.version(prefix), "detail": "请阅读协议"}
        if prefix.startswith("/legacy-") and (prefix, username) not in self.legacy_accounts:
            return 401, {"detail": "用户名或密码错误"}
        return 200, {"user_id": username, "login_token": "login-rotated", "message_token": "message-test"}

    def _credential_valid(self, operation, fields):
        if operation == "login":
            assert set(fields) == {"username", "password"}
            self._password(fields["password"], fields["username"])
            return True
        assert set(fields) == {"username", "token"}
        return fields["token"] != "invalid"

    def _password(self, encrypted, username):
        password = self.crypto.decrypt_password(encrypted)
        expected = "密碼🌙éPass" if username.startswith("unicode") else "synthetic-password"
        assert password == expected, "encrypted password mismatch"
        return password

    def _register(self, prefix, fields):
        allowed = {"username", "password", "invite_code"}
        signed = "registration_request_id" in fields
        if signed:
            allowed |= {"registration_request_id", "agreement_version", "accepted"}
        assert set(fields) == allowed, "register field mismatch"
        identity = fields.get("registration_request_id", "")
        self.submissions.append({"id": identity, "version": fields.get("agreement_version", ""),
                                 "username": fields["username"], "prefix": prefix})
        if self._rotate_key(prefix, fields["username"]):
            return 400, {"code": "PASSWORD_DECRYPT_FAILED", "detail": "Encryption error"}
        password = self._password(fields["password"], fields["username"])
        if not signed:
            if self.policies.get(prefix, False):
                return 403, {"code": "AGREEMENT_REQUIRED", "detail": "请阅读协议"}
            return self._legacy_register(prefix, fields, password)
        assert fields["accepted"] is True
        return self._signed_register(prefix, fields, password)

    def _legacy_register(self, prefix, fields, password):
        key = (prefix, fields["username"])
        attempt = self.count("legacy-register:" + prefix)
        if key in self.legacy_accounts:
            return 400, {"detail": "注册失败，请检查邀请码或用户名"}
        if prefix.startswith("/legacy-before-drop") and attempt == 1:
            return 0, {}
        self.legacy_accounts[key] = password
        if prefix == "/legacy-drop" and attempt == 1:
            return 0, {}
        return 200, {"message": "registered", "user_id": fields["username"]}

    def _rotate_key(self, prefix, username):
        if username == "decrypt-twice":
            return True
        if prefix == "/rotate" and self.count("rotate-post") == 1:
            self.crypto.generate_keys()
            return True
        return False

    def _signed_register(self, prefix, fields, password):
        identity = fields["registration_request_id"]
        if identity in self.records:
            return self._replay(self.records[identity], fields, password)
        forced = {"conflict": "REGISTRATION_REQUEST_CONFLICT", "unverifiable": "REGISTRATION_REQUEST_UNVERIFIABLE"}
        if fields["username"] in forced:
            return 409, {"code": forced[fields["username"]], "detail": "原请求需要确认"}
        return self._new_registration(prefix, fields, password)

    def _new_registration(self, prefix, fields, password):
        username = fields["username"]
        if (prefix, username) in self.legacy_accounts:
            return 400, {"detail": "注册失败，请检查邀请码或用户名"}
        if username == "change-once" and self.count("change:" + prefix) == 1:
            self.versions[prefix] = "terms-v2"
        if fields["agreement_version"] != self.version(prefix):
            return 409, {"code": "AGREEMENT_CHANGED", "agreement_version": self.version(prefix), "detail": "用户协议已更新"}
        if username == "server-error":
            return 503, {"detail": "unknown server outcome"}
        self.records[fields["registration_request_id"]] = {**fields, "plain": password}
        self.signatures[(prefix, username)] = self.version(prefix)
        if username == "drop-once":
            return 0, {}
        return 200, {"message": "registered", "user_id": username}

    def _replay(self, original, fields, password):
        matches = all(original[key] == fields[key] for key in ("username", "invite_code", "agreement_version"))
        if not matches:
            return 409, {"code": "REGISTRATION_REQUEST_CONFLICT", "detail": "原请求内容不一致"}
        if original["plain"] != password:
            return 409, {"code": "REGISTRATION_REQUEST_UNVERIFIABLE", "detail": "原凭据无法核验"}
        return 200, {"message": "registered", "user_id": fields["username"]}

    def _accept(self, prefix, fields):
        assert set(fields) == {"agreement_version", "accepted", "credential"}
        assert fields["accepted"] is True
        credential = fields["credential"]
        username = credential["username"]
        if prefix == "/rotate-agree" and self.count("accept-rotate") == 1:
            self.crypto.generate_keys()
            return 400, {"code": "PASSWORD_DECRYPT_FAILED", "detail": "Encryption error"}
        self.count("accept:" + prefix)
        if credential["kind"] == "password":
            assert set(credential) == {"kind", "username", "password"}
            self._password(credential["password"], username)
        else:
            assert set(credential) == {"kind", "username", "token"}
            if credential["token"] == "invalid":
                return 401, {"detail": "身份验证失败"}
        return self._record_acceptance(prefix, fields, username)

    def _record_acceptance(self, prefix, fields, username):
        if username == "gate-change" and self.count("accept-change:" + prefix) == 1:
            self.versions[prefix] = "terms-v2"
        if fields["agreement_version"] != self.version(prefix):
            return 409, {"code": "AGREEMENT_CHANGED", "agreement_version": self.version(prefix), "detail": "用户协议已更新"}
        self.signatures[(prefix, username)] = fields["agreement_version"]
        return 200, {"agreement_version": fields["agreement_version"], "accepted_at": "2026-12-01T12:00:00+08:00"}

    def _structured(self, username):
        if username == "structured-validation":
            return 422, {"detail": [{"type": "missing", "loc": ["body", "password"], "msg": "Field required",
                                      "input": {"password": "MUST-NOT-ESCAPE"}}]}
        detail = {"code": "AGREEMENT_REQUIRED", "agreement_version": "terms-v1", "message": "请阅读协议",
                  "password": "MUST-NOT-ESCAPE", "runtime": {"secret": "MUST-NOT-ESCAPE"}}
        if username == "structured-nested":
            return 403, {"detail": detail}
        return 403, {"error_code": "AGREEMENT_REQUIRED", "agreement": {"version": "terms-v1", "required": True},
                     "agreement_version": "terms-v1", "detail": "请阅读协议", "token": "MUST-NOT-ESCAPE"}
