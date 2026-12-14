#!/usr/bin/env python3
"""依赖闭包负例回归；所有 ELF 元数据均为夹具，不执行 readelf 或目标代码。"""

from contextlib import redirect_stdout
from dataclasses import replace
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import verify_elf_closure as closure


class ElfClosureTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="agentluo-closure-fixture-")
        self.addCleanup(self.temporary.cleanup)
        self.workspace = Path(self.temporary.name)
        self.components = {name: self.workspace / name for name in ("core", "audio", "live2d")}
        self.target = self.workspace / "target"
        for root in [*self.components.values(), self.target]:
            root.mkdir()
        self.metadata = {}
        self.kernel = self.add("core", "/usr/lib/agentluo/libagentluo_kernel.so")
        self.host = self.add("core", "/usr/bin/agentluo-cpp", ("libagentluo_kernel.so", "libc.so.6"),
                             "$ORIGIN/../lib/agentluo")
        self.audio = self.add("audio", "/usr/lib/agentluo/modules/libmod_audio.so",
                              ("libagentluo_kernel.so",), "$ORIGIN/..:$ORIGIN")
        self.desktop = self.add("live2d", "/usr/lib/agentluo/modules/libmod_live2d.so",
                                ("libagentluo_kernel.so",), "$ORIGIN/..:$ORIGIN")
        self.libc = self.add("target", "/usr/lib/libc.so.6")

    def add(self, component, logical_path, needed=(), runpath="$ORIGIN"):
        root = self.target if component == "target" else self.components[component]
        path = root / logical_path.lstrip("/")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"\x7fELFfixture")
        self.metadata[path] = closure.ElfInfo("AArch64", "ELF64", "" if path.name == "agentluo-cpp"
                                             else path.name, list(needed), [runpath], "", {}, set())
        return path

    def verify(self, **kwargs):
        with patch.object(closure, "inspect_elf", side_effect=lambda path, _: self.metadata[path]), \
                redirect_stdout(io.StringIO()):
            return closure.verify(self.components, self.target, "arm64", **kwargs)

    def test_three_component_combinations(self):
        installed = self.verify()
        self.assertEqual({name: len(entries) for name, entries in installed.items()},
                         {"core": 2, "audio": 1, "live2d": 1})

    def test_missing_runtime_library(self):
        self.libc.unlink()
        with self.assertRaisesRegex(ValueError, "Missing core closure"):
            self.verify()

    def test_empty_core_cannot_pass(self):
        self.host.unlink()
        with self.assertRaisesRegex(ValueError, "missing the installed host ELF"):
            self.verify()

    def test_enabled_but_uninstalled_module_rejected(self):
        cache = self.workspace / "CMakeCache.txt"
        cache.write_text("AGENTLUO_DYNAMIC_MODULES:BOOL=ON\nENABLE_MOD_PAIRING:BOOL=ON\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "libmod_pairing.so"):
            self.verify(build_cache=cache)
        self.add("core", "/usr/lib/agentluo/modules/libmod_pairing.so")
        self.verify(build_cache=cache)

    def test_wrong_architecture_in_transitive_runtime(self):
        self.metadata[self.libc] = replace(self.metadata[self.libc], machine="Advanced Micro Devices X86-64")
        with self.assertRaisesRegex(ValueError, "Wrong target ELF architecture"):
            self.verify()

    def test_build_rpath_rejected(self):
        self.metadata[self.host] = replace(self.metadata[self.host], runpaths=["$ORIGIN:/work/build"])
        with self.assertRaisesRegex(ValueError, "Unsafe installed RPATH"):
            self.verify()

    def test_empty_rpath_entry_rejected(self):
        self.metadata[self.host] = replace(self.metadata[self.host], runpaths=["$ORIGIN:"])
        with self.assertRaisesRegex(ValueError, "Unsafe installed RPATH"):
            self.verify()

    def test_wrong_soname_rejected(self):
        self.metadata[self.libc] = replace(self.metadata[self.libc], soname="libc.so.99")
        with self.assertRaisesRegex(ValueError, "Dependency SONAME mismatch"):
            self.verify()

    def test_glibc_and_glibcxx_symbol_versions_checked(self):
        self.metadata[self.host] = replace(self.metadata[self.host], requirements={"libc.so.6": {"GLIBC_9.0"}})
        with self.assertRaisesRegex(ValueError, "Missing symbol versions"):
            self.verify()
        self.metadata[self.libc] = replace(self.metadata[self.libc], definitions={"GLIBC_9.0"})
        self.verify()

    def test_core_cannot_borrow_audio_component(self):
        self.metadata[self.kernel] = replace(self.metadata[self.kernel], needed=["libmod_audio.so"],
                                             runpaths=["$ORIGIN/modules"])
        with self.assertRaisesRegex(ValueError, "Missing core closure"):
            self.verify()

    def test_private_library_cannot_come_from_system(self):
        self.kernel.unlink()
        self.add("target", "/usr/lib/agentluo/libagentluo_kernel.so")
        with self.assertRaisesRegex(ValueError, "Missing core closure"):
            self.verify()

    def test_wrong_component_rejected(self):
        self.add("core", "/usr/lib/agentluo/modules/libmod_audio_replay.so")
        with self.assertRaisesRegex(ValueError, "ELF in wrong component"):
            self.verify()

    def test_shared_ix_rejected(self):
        self.metadata[self.audio] = replace(self.metadata[self.audio], needed=["libixwebsocket.so"])
        with self.assertRaisesRegex(ValueError, "shared IX dependency"):
            self.verify()

    def test_profile_forbidden_libraries_rejected(self):
        self.metadata[self.host] = replace(self.metadata[self.host], needed=["libsqlite3.so.0"])
        with self.assertRaisesRegex(ValueError, "Forbidden shared dependencies"):
            self.verify(profile_tier="minimal")
        self.metadata[self.host] = replace(self.metadata[self.host], needed=["libasound.so.2"])
        with self.assertRaisesRegex(ValueError, "Forbidden shared dependencies"):
            self.verify(profile_tier="headless")

    def test_build_cache_selects_policy_by_build_tier(self):
        cache = self.workspace / "CMakeCache.txt"
        for tier, library in (("minimal-pcm", "libsqlite3.so.0"), ("headless", "libasound.so.2")):
            with self.subTest(tier=tier):
                cache.write_text(f"AGENTLUO_BUILD_TIER:INTERNAL={tier}\n", encoding="utf-8")
                self.metadata[self.kernel] = replace(self.metadata[self.kernel], needed=[library])
                with self.assertRaisesRegex(ValueError, "Forbidden shared dependencies.*" + library):
                    self.verify(build_cache=cache)

    def test_voice_headless_is_audio_tier(self):
        cache = self.workspace / "CMakeCache.txt"
        cache.write_text("AGENTLUO_BUILD_TIER:INTERNAL=audio\n"
                         "AGENTLUO_DEFAULT_PROFILE:STRING=config/profiles/voice-headless.json\n", encoding="utf-8")
        self.add("target", "/usr/lib/libasound.so.2")
        self.metadata[self.audio] = replace(self.metadata[self.audio], needed=["libasound.so.2"])
        self.verify(build_cache=cache)

    def test_transitive_forbidden_dependencies(self):
        for library in ("libavcodec.so.59", "libswresample.so.4", "libswscale.so.6", "libSDL2-2.0.so.0",
                        "libEGL.so.1", "libGLESv2.so.2", "libLive2DCubismCore.so"):
            with self.subTest(library=library):
                self.metadata[self.libc] = replace(self.metadata[self.libc], needed=[library])
                with self.assertRaisesRegex(ValueError, "Forbidden shared dependencies.*libc.so.6.*" + library):
                    self.verify(profile_tier="headless")

    def test_ffmpeg_policy_allows_unrelated_library_prefixes(self):
        self.add("target", "/usr/lib/libavahi-common.so.3")
        self.metadata[self.host] = replace(self.metadata[self.host], needed=["libavahi-common.so.3"])
        self.verify(profile_tier="minimal")

    def test_dynamic_host_cannot_depend_directly_on_module_dso(self):
        cache = self.workspace / "CMakeCache.txt"
        cache.write_text("AGENTLUO_DYNAMIC_MODULES:BOOL=ON\n", encoding="utf-8")
        self.metadata[self.host] = replace(self.metadata[self.host],
                                           needed=["libagentluo_kernel.so", "libmod_audio.so"])
        with self.assertRaisesRegex(ValueError, "directly depends on module DSOs"):
            self.verify(build_cache=cache)
        with self.assertRaisesRegex(ValueError, "directly depends on module DSOs"):
            self.verify()

    def test_custom_forbidden_library_fragments(self):
        self.metadata[self.desktop] = replace(self.metadata[self.desktop], needed=["libSDL2-2.0.so.0"])
        with self.assertRaisesRegex(ValueError, "Forbidden shared dependencies"):
            self.verify(forbidden_libraries=("SDL2",))

    def test_absolute_needed_rejected(self):
        self.metadata[self.audio] = replace(self.metadata[self.audio], needed=["/work/libbad.so"])
        with self.assertRaisesRegex(ValueError, "Non-relocatable"):
            self.verify()

    def test_interpreter_required_from_target(self):
        self.metadata[self.host] = replace(self.metadata[self.host], interpreter="/lib/ld-linux-aarch64.so.1")
        with self.assertRaisesRegex(ValueError, "Missing target interpreter"):
            self.verify()
        self.add("target", "/lib/ld-linux-aarch64.so.1")
        self.verify()

    def test_ld_so_conf_target_directory(self):
        self.libc.unlink()
        self.libc = self.add("target", "/opt/target/lib/libc.so.6")
        (self.target / "etc").mkdir()
        (self.target / "etc/ld.so.conf").write_text("/opt/target/lib\n", encoding="utf-8")
        self.verify()

    @unittest.skipUnless(__import__("os").name == "posix", "Absolute POSIX symlink fixture requires Linux")
    def test_absolute_symlink_stays_inside_target(self):
        (self.target / "lib").symlink_to("/usr/lib")
        self.assertEqual(closure.rooted_file(self.target, "/lib/libc.so.6"), self.libc)

    def test_arch_versions_generated_from_system_closure(self):
        output = self.workspace / "depends"
        def pacman_output(command, **_):
            return "glibc\n" if command[1] == "-Qqo" else "glibc 2.42-1\n"
        with patch.object(closure.subprocess, "check_output", side_effect=pacman_output):
            self.verify(arch_depends_dir=output)
        self.assertEqual((output / "core.depends").read_text(), "glibc=2.42-1\n")
        self.assertNotIn("agentluo", (output / "live2d.depends").read_text())


class ReadelfParserTests(unittest.TestCase):
    def test_versions_needed_and_definitions(self):
        metadata = closure.parse_readelf("""
  Class:                             ELF64
  Machine:                           AArch64
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x000000000000000e (SONAME)             Library soname: [libmod_audio.so]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN/..:$ORIGIN]
      [Requesting program interpreter: /lib/ld-linux-aarch64.so.1]
Version needs section '.gnu.version_r' contains 1 entry:
  000000: Version: 1  File: libstdc++.so.6  Cnt: 1
  0x0010: Name: GLIBCXX_3.4.30  Flags: none  Version: 2
Version definition section '.gnu.version_d' contains 1 entry:
  0x0000: Rev: 1  Flags: BASE  Index: 1  Cnt: 1  Name: GLIBC_2.17
""")
        self.assertEqual(metadata.requirements, {"libstdc++.so.6": {"GLIBCXX_3.4.30"}})
        self.assertEqual(metadata.definitions, {"GLIBC_2.17"})
        self.assertEqual(metadata.interpreter, "/lib/ld-linux-aarch64.so.1")
        self.assertEqual(metadata.soname, "libmod_audio.so")


if __name__ == "__main__":
    unittest.main()
