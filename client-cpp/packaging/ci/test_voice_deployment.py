#!/usr/bin/env python3
"""Read-only packaging contracts; Linux-only display preflight tests never start the host."""
import configparser
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SYSTEMD = ROOT / "packaging/systemd"
GRAPHICS = {"display_sdl2", "input_touch", "live2d", "ui_shell", "debug_panel"}


def profile(name):
    document = json.loads((ROOT / "config/profiles" / (name + ".json")).read_text(encoding="utf-8"))
    if document.get("profile") != name:
        raise ValueError("profile name does not match its installed filename")
    modules = {item["id"]: item for item in document["modules"]}
    if len(modules) != len(document["modules"]):
        raise ValueError("duplicate module")
    return modules


def unit(relative):
    parser = configparser.ConfigParser(interpolation=None, strict=True)
    parser.optionxform = str
    # systemd supports repeated Environment=, unlike ConfigParser.
    content = (SYSTEMD / relative).read_text(encoding="utf-8").replace("\\\n", " ")
    content = re.sub(r"^Environment=.*\n", "", content, flags=re.MULTILINE)
    parser.read_string(content)
    return parser


def enabled(modules):
    return {name for name, entry in modules.items() if entry.get("enabled", True)}


class VoiceDeployment(unittest.TestCase):
    def test_deployment_docs_match_packaged_voice_units_and_platform_setup(self):
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        guide = (SYSTEMD / "voice-deployment.md").read_text(encoding="utf-8")
        self.assertIn("[语音部署指南](packaging/systemd/voice-deployment.md)", readme)
        self.assertIn("voice-headless.json", readme)
        self.assertIn("仅附加 audio 组", readme)
        self.assertIn("agentluo-voice-session.service", readme)
        self.assertNotIn("附加 audio/video/render 组", readme)
        debian_setup = guide.split("Debian/Ubuntu core 包的 postinst", 1)[1].split("Arch/ALARM core 包", 1)[0]
        self.assertIn("不需要手工运行 sysusers/tmpfiles 命令", debian_setup)
        arch_setup = guide.split("Arch/ALARM core 包提供 sysusers/tmpfiles 规则", 1)[1].split("从旧快照升级", 1)[0]
        self.assertIn("systemd-sysusers /usr/lib/sysusers.d/agentluo.conf", arch_setup)
        self.assertIn("systemd-tmpfiles --create /usr/lib/tmpfiles.d/agentluo.conf", arch_setup)
        self.assertIn("voice-headless.json", guide)
        self.assertIn("tspi3m-voice.json", guide)

    def test_arch_source_archive_excludes_local_screenshots_without_deleting_them(self):
        script = (ROOT / "packaging/arch/prepare_source.sh").read_text(encoding="utf-8")
        self.assertIn("--exclude='./.shots'", script)
        self.assertIn("--exclude='./build'", script)
        self.assertIn("--exclude='./.codex'", script)
        self.assertNotIn("rm ", script)

    def test_headless_keeps_all_non_graphical_voice_features(self):
        graphical = profile("tspi3m-voice")
        headless = profile("voice-headless")
        self.assertEqual(set(headless), set(graphical) - GRAPHICS)
        for name, entry in headless.items():
            self.assertEqual(entry, graphical[name], name)
        self.assertTrue({"pairing", "auth", "audio", "codec_ffmpeg", "call", "chat_ws",
                         "sync_sqlite", "local_ipc", "audio_replay", "diagnostics"} <= enabled(headless))
        self.assertFalse(enabled(headless) & GRAPHICS)
        self.assertTrue(GRAPHICS <= enabled(graphical))
        self.assertIs(graphical["display_sdl2"]["config"]["headless_test"], False)

    def test_system_service_is_headless_and_restarts_are_bounded(self):
        service = unit("agentluo-voice.service")
        self.assertEqual(service["Install"]["WantedBy"], "multi-user.target")
        self.assertEqual(service["Service"]["User"], "agentluo")
        self.assertEqual(service["Service"]["SupplementaryGroups"], "audio")
        self.assertIn("agentluo.service", service["Unit"]["Conflicts"])
        self.assertIn("agentluo.service", service["Unit"]["After"])
        command = service["Service"]["ExecStart"]
        for value in ("/usr/bin/agentluo-cpp", "--profile /usr/share/agentluo/profiles/voice-headless.json",
                      "--module-dir /usr/lib/agentluo/modules", "--runtime-dir /run/agentluo"):
            self.assertIn(value, command)
        self.assertEqual(service["Unit"]["StartLimitBurst"], "3")
        self.assertEqual(service["Unit"]["StartLimitIntervalSec"], "120")
        self.assertEqual(service["Service"]["RestartSec"], "10")

    def test_graphical_service_belongs_to_a_user_graphical_session(self):
        service = unit("user/agentluo-voice-session.service")
        self.assertEqual(service["Install"]["WantedBy"], "graphical-session.target")
        self.assertEqual(service["Unit"]["PartOf"], "graphical-session.target")
        self.assertEqual(service["Unit"]["After"], "graphical-session-pre.target")
        self.assertNotIn("User", service["Service"])
        self.assertNotIn("PrivateTmp", service["Service"])
        self.assertNotIn("ProtectHome", service["Service"])
        self.assertEqual(service["Service"]["ExecCondition"], "/bin/sh /usr/lib/agentluo/voice-session --check")
        self.assertEqual(service["Service"]["ExecStart"], "/bin/sh /usr/lib/agentluo/voice-session --run")
        self.assertEqual(service["Service"]["RestartPreventExitStatus"], "78")
        self.assertEqual(service["Unit"]["StartLimitBurst"], "3")
        launcher = (SYSTEMD / "voice-session.sh").read_text(encoding="utf-8")
        self.assertIn("--profile /usr/share/agentluo/profiles/tspi3m-voice.json", launcher)
        self.assertIn("--module-dir /usr/lib/agentluo/modules", launcher)
        self.assertIn("export SDL_VIDEODRIVER=$driver", launcher)
        self.assertNotIn("systemctl start", launcher)
        self.assertNotIn("xhost", launcher)

    def test_debian_and_ubuntu_component_ownership_and_dependencies(self):
        rules = (ROOT / "packaging/debian/rules").read_text(encoding="utf-8").replace("\\\n", " ")
        self.assertIn("-DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR=lib", rules)
        for source, component, destination in (
            ("agentluo-voice.service", "audio", "usr/lib/systemd/system/agentluo-voice.service"),
            ("user/agentluo-voice-session.service", "live2d", "usr/lib/systemd/user/agentluo-voice-session.service"),
            ("voice-session.sh", "live2d", "usr/lib/agentluo/voice-session"),
            ("voice-deployment.md", "live2d", "usr/share/doc/agentluo-cpp-live2d/voice-deployment.md"),
        ):
            self.assertRegex(rules, re.escape("install -Dm644 packaging/systemd/" + source) +
                             r"\s+" + re.escape("debian/agentluo-cpp-" + component + "/" + destination))
        self.assertIn("dh_installsystemd -pagentluo-cpp-audio --no-start --no-enable --name=agentluo-voice", rules)
        self.assertIn("dh_installsystemduser -pagentluo-cpp-live2d --no-enable --name=agentluo-voice-session", rules)
        self.assertIn("python3 packaging/ci/test_voice_deployment.py", rules)
        control = (ROOT / "packaging/debian/control").read_text(encoding="utf-8")
        audio = control.split("Package: agentluo-cpp-audio\n", 1)[1].split("Package: agentluo-cpp-live2d\n", 1)[0]
        self.assertIn("Replaces: agentluo-cpp-live2d (<= ${binary:Version})", audio)
        live2d = control.split("Package: agentluo-cpp-live2d\n", 1)[1]
        self.assertIn("agentluo-cpp-audio (= ${binary:Version})", live2d)
        self.assertIn("Architecture: amd64 arm64", live2d)
        self.assertNotRegex(live2d, r"Depends:.*(?:weston|xserver|gnome)")

    def test_arch_component_ownership_and_dependencies(self):
        pkg = (ROOT / "packaging/arch/PKGBUILD").read_text(encoding="utf-8").replace("\\\n", " ")
        self.assertIn("-DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR=lib", pkg)
        audio = pkg.split("package_agentluo-cpp-audio() {", 1)[1].split("package_agentluo-cpp-live2d() {", 1)[0]
        live2d = pkg.split("package_agentluo-cpp-live2d() {", 1)[1]
        self.assertIn('"$pkgdir/usr/lib/systemd/system/agentluo-voice.service"', audio)
        self.assertNotIn("/system/agentluo-voice.service", live2d)
        for path in ("usr/lib/systemd/user/agentluo-voice-session.service", "usr/lib/agentluo/voice-session",
                     "usr/share/doc/agentluo-cpp-live2d/voice-deployment.md"):
            self.assertIn('"$pkgdir/' + path + '"', live2d)
        self.assertIn('"agentluo-cpp-audio=$pkgver-$pkgrel"', live2d)
        self.assertIn("python packaging/ci/test_voice_deployment.py", pkg.split("build() {", 1)[1].split("}", 1)[0])
        self.assertIn("arch=('x86_64' 'aarch64')", pkg)

    def test_cmake_installs_profiles_from_build_copy_and_keeps_packager_units_separate(self):
        cmake = (ROOT / "CMakeLists.txt").read_text(encoding="utf-8")
        self.assertIn('file(COPY config DESTINATION "${CMAKE_BINARY_DIR}")', cmake)
        self.assertRegex(cmake, r'install\(DIRECTORY "\$\{CMAKE_BINARY_DIR\}/config/profiles/"\s+'
                         r'DESTINATION \$\{CMAKE_INSTALL_DATADIR\}/agentluo/profiles\s+COMPONENT core')
        self.assertNotIn("install(FILES packaging/systemd/agentluo-voice.service", cmake)

    def test_packaged_voice_files_and_documentation_exist(self):
        for path in ("agentluo-voice.service", "user/agentluo-voice-session.service",
                     "voice-session.sh", "voice-deployment.md"):
            self.assertTrue((SYSTEMD / path).is_file(), path)
        for relative in ("agentluo-voice.service", "user/agentluo-voice-session.service"):
            documentation = unit(relative)["Unit"]["Documentation"]
            self.assertRegex(documentation, r"^file:/usr/share/doc/agentluo-cpp-(audio|live2d)/voice-deployment\.md$")


@unittest.skipUnless(sys.platform.startswith("linux"), "display preflight uses Linux Unix sockets and /bin/sh")
class DisplayPreflight(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agentluo-voice-check-")
        self.addCleanup(self.temp.cleanup)
        self.runtime = Path(self.temp.name)
        self.env = {"PATH": "/usr/bin:/bin", "XDG_RUNTIME_DIR": str(self.runtime)}

    def check(self, mode="--check"):
        return subprocess.run(["/bin/sh", str(SYSTEMD / "voice-session.sh"), mode], env=self.env,
                              text=True, capture_output=True, timeout=5)

    def test_missing_runtime_is_explained_and_skipped(self):
        self.env.pop("XDG_RUNTIME_DIR")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("XDG_RUNTIME_DIR", result.stderr)

    def test_missing_wayland_socket_is_explained_and_skipped(self):
        self.env["WAYLAND_DISPLAY"] = "wayland-missing"
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Wayland socket", result.stderr)

    def test_available_wayland_socket_passes_without_launching_host(self):
        with socket.socket(socket.AF_UNIX) as compositor:
            compositor.bind(str(self.runtime / "wayland-test"))
            self.env["WAYLAND_DISPLAY"] = "wayland-test"
            self.assertEqual(self.check().returncode, 0)
            self.env["WAYLAND_DISPLAY"] = str(self.runtime / "wayland-test")
            self.assertEqual(self.check().returncode, 0)

    def test_regular_file_is_not_a_compositor_socket(self):
        (self.runtime / "wayland-test").touch()
        self.env["WAYLAND_DISPLAY"] = "wayland-test"
        self.assertEqual(self.check().returncode, 1)

    def test_direct_drm_is_an_explicit_configuration_error(self):
        self.env["SDL_VIDEODRIVER"] = "kmsdrm"
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("board integration", result.stderr)

    def test_run_race_exits_with_restart_prevention_status(self):
        self.env["WAYLAND_DISPLAY"] = "wayland-missing"
        self.assertEqual(self.check("--run").returncode, 78)

    def test_remote_x11_is_not_silently_accepted(self):
        self.env.update(SDL_VIDEODRIVER="x11", DISPLAY="untrusted:0")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("local X11", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
