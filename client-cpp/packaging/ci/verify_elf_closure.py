#!/usr/bin/env python3
"""只读检查组件 staging 与目标 rootfs；不执行 ELF，也不使用宿主 ldd。"""

import argparse
from collections import deque
from dataclasses import dataclass
import glob
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import subprocess


@dataclass
class ElfInfo:
    machine: str
    elf_class: str
    soname: str
    needed: list
    runpaths: list
    interpreter: str
    requirements: dict
    definitions: set


def inspect_elf(path, readelf="readelf"):
    # readelf 只解析文件；固定 locale，避免架构与动态段字段受本地化影响。
    result = subprocess.run(
        [readelf, "-W", "-h", "-d", "-l", "-V", str(path)],
        check=True, capture_output=True, text=True,
        env={**os.environ, "LC_ALL": "C", "LD_PRELOAD": "", "LD_LIBRARY_PATH": ""},
    )
    return parse_readelf(result.stdout)


def parse_readelf(output):
    def field(name):
        match = re.search(r"^\s*" + name + r":\s*(.+)$", output, re.MULTILINE)
        return match.group(1).strip() if match else ""
    def dynamic(tag):
        return re.findall(r"\(" + tag + r"\).*?\[([^\]]*)\]", output)
    sonames = dynamic("SONAME")
    interpreter = re.search(r"Requesting program interpreter:\s*([^\]]+)\]", output)
    requirements, definitions = {}, set()
    section, provider = "", ""
    for line in output.splitlines():
        if line.startswith("Version needs section"):
            section = "needs"
        elif line.startswith("Version definition section"):
            section = "definitions"
        elif line.startswith("Version symbols section"):
            section = "symbols"
        if section == "needs":
            match = re.search(r"File:\s*(\S+)", line)
            if match:
                provider = match.group(1)
                requirements.setdefault(provider, set())
            match = re.search(r"Name:\s*(\S+)", line)
            if match and provider:
                requirements[provider].add(match.group(1))
        elif section == "definitions":
            match = re.search(r"Name:\s*(\S+)", line)
            if match:
                definitions.add(match.group(1))
    return ElfInfo(field("Machine"), field("Class"), sonames[0] if sonames else "",
                   dynamic("NEEDED"), dynamic("RUNPATH") or dynamic("RPATH"),
                   interpreter.group(1) if interpreter else "", requirements, definitions)


def normalized(path):
    return posixpath.normpath("/" + str(path).lstrip("/"))


def rooted_file(root, logical_path):
    """绝对软链接按目标根解析，禁止 Path.resolve 把 /lib 链接引向宿主。"""
    logical_path = normalized(logical_path)
    pending = deque(PurePosixPath(logical_path).parts[1:])
    resolved = []
    links = 0
    while pending:
        part = pending.popleft()
        if part in ("", "."):
            continue
        if part == "..":
            if not resolved:
                raise ValueError(f"Symlink escapes target root: {logical_path}")
            resolved.pop()
            continue
        candidate = root.joinpath(*resolved, part)
        if candidate.is_symlink():
            links += 1
            if links > 40:
                raise ValueError(f"Symlink loop: {logical_path}")
            destination = os.readlink(candidate)
            if destination.startswith("/"):
                resolved = []
            pending.extendleft(reversed(PurePosixPath(destination).parts[1:] if
                                         destination.startswith("/") else PurePosixPath(destination).parts))
        else:
            resolved.append(part)
    result = root.joinpath(*resolved)
    return result if result.is_file() else None


def is_elf(path):
    with path.open("rb") as stream:
        return stream.read(4) == b"\x7fELF"


def library_directories(root, architecture):
    triplet = "aarch64-linux-gnu" if architecture == "arm64" else "x86_64-linux-gnu"
    directories = [f"/lib/{triplet}", f"/usr/lib/{triplet}", "/lib", "/usr/lib", "/lib64", "/usr/lib64"]
    visited = set()
    def read_config(logical_path):
        if logical_path in visited:
            return
        visited.add(logical_path)
        config = rooted_file(root, logical_path)
        if not config:
            return
        for line in config.read_text(encoding="utf-8").splitlines():
            line = line.split("#", 1)[0].strip()
            if line.startswith("include "):
                pattern = line[8:].strip()
                if not pattern.startswith("/"):
                    pattern = posixpath.join(posixpath.dirname(logical_path), pattern)
                # 仅在目标根内部枚举；每个结果再次经 rooted_file 解析。
                for match in sorted(glob.glob(str(root / normalized(pattern).lstrip("/")))):
                    read_config("/" + str(Path(match).relative_to(root)).replace(os.sep, "/"))
            elif line.startswith("/"):
                directories.append(normalized(line))
    read_config("/etc/ld.so.conf")
    return list(dict.fromkeys(directories))


def private_library(name):
    return name.startswith(("libagentluo_", "libmod_", "libLive2DCubismCore", "libixwebsocket"))


def check_component_path(component, logical_path):
    name = posixpath.basename(logical_path)
    audio = {"audio", "call", "codec_ffmpeg", "audio_replay"}
    desktop = {"display_sdl2", "input_touch", "live2d", "ui_shell", "debug_panel"}
    match = re.fullmatch(r"libmod_(.+)\.so", name)
    expected = component
    if match:
        module = match.group(1)
        expected = "audio" if module in audio else "live2d" if module in desktop else "core"
        if "/agentluo/modules/" not in logical_path:
            raise ValueError(f"Module installed outside module directory: {logical_path}")
    elif name == "libagentluo_kernel.so" or name == "agentluo-cpp":
        expected = "core"
    elif name == "libLive2DCubismCore.so":
        expected = "live2d" if "/modules/" in logical_path else "core"
    else:
        raise ValueError(f"Unrecognized installed ELF: {component}:{logical_path}")
    if expected != component:
        raise ValueError(f"ELF in wrong component: {logical_path}: {component}, expected {expected}")


# Match FFmpeg families explicitly so libavahi and libavif remain usable.
MEDIA_LIBRARIES = (
    "libavcodec", "libavdevice", "libavfilter", "libavformat", "libavutil", "libavresample",
    "libswresample", "libswscale", "libpostproc", "libsdl2", "libegl", "libgles", "cubism",
)
PROFILE_FORBIDDEN_LIBRARIES = {
    "minimal": ("libsqlite", *MEDIA_LIBRARIES),
    "headless": ("libasound", *MEDIA_LIBRARIES),
}


def verify(components, target_root, architecture, readelf="readelf", arch_depends_dir=None, build_cache=None,
           forbidden_libraries=(), profile_tier=None):
    expected_machine = "AArch64" if architecture == "arm64" else "Advanced Micro Devices X86-64"
    forbidden = {library.lower() for library in forbidden_libraries}
    if profile_tier:
        forbidden.update(PROFILE_FORBIDDEN_LIBRARIES[profile_tier])
    dynamic_build = False
    if build_cache:
        cache = build_cache.read_text(encoding="utf-8")
        tier = re.search(r"^AGENTLUO_BUILD_TIER:INTERNAL=(.+)$", cache, re.MULTILINE)
        if tier:
            policy = {"minimal-pcm": "minimal", "headless": "headless"}.get(tier.group(1))
            if policy:
                forbidden.update(PROFILE_FORBIDDEN_LIBRARIES[policy])
        dynamic_build = bool(re.search(
            r"^AGENTLUO_DYNAMIC_MODULES:BOOL=(ON|TRUE|YES|1)$", cache, re.MULTILINE))
    system_dirs = library_directories(target_root, architecture)
    metadata = {}
    def info(path):
        if path not in metadata:
            metadata[path] = inspect_elf(path, readelf)
        result = metadata[path]
        if result.machine != expected_machine or result.elf_class != "ELF64":
            raise ValueError(f"Wrong target ELF architecture: {path}: {result.machine}/{result.elf_class}")
        return result
    def locate(roots, logical_path):
        for root in roots:
            path = rooted_file(root, logical_path)
            if path:
                return path
        return None
    installed = {}
    for component, root in components.items():
        entries = []
        for directory, _, files in os.walk(root):
            for name in files:
                path = Path(directory) / name
                logical_path = "/" + path.relative_to(root).as_posix()
                actual = rooted_file(root, logical_path)
                if not actual:
                    raise ValueError(f"Dangling staging symlink: {path}")
                if path.is_symlink() or not is_elf(actual):
                    continue
                check_component_path(component, logical_path)
                elf = info(actual)
                if name == "agentluo-cpp":
                    module_dependencies = sorted(dependency for dependency in elf.needed
                                                 if re.fullmatch(r"libmod_.+\.so(?:\..+)?", dependency))
                    if module_dependencies:
                        raise ValueError(
                            f"Dynamic host directly depends on module DSOs: {logical_path}: {module_dependencies}")
                if name != "agentluo-cpp" and elf.soname != name:
                    raise ValueError(f"SONAME mismatch: {path}: {elf.soname!r}, expected {name}")
                if any("/" in dependency or "ixwebsocket" in dependency for dependency in elf.needed):
                    raise ValueError(f"Non-relocatable/shared IX dependency: {path}: {elf.needed}")
                for runpath in elf.runpaths:
                    for entry in runpath.split(":"):
                        if entry != "$ORIGIN" and not entry.startswith("$ORIGIN/"):
                            raise ValueError(f"Unsafe installed RPATH/RUNPATH: {path}: {entry!r}")
                        expanded = normalized(entry.replace("$ORIGIN", posixpath.dirname(logical_path)))
                        if not expanded.startswith("/usr/"):
                            raise ValueError(f"Installed RPATH escapes /usr: {path}: {entry}")
                entries.append((actual, logical_path))
        installed[component] = entries
    if not any(logical_path == "/usr/bin/agentluo-cpp" for _, logical_path in installed.get("core", [])):
        raise ValueError("Core staging is missing the installed host ELF: /usr/bin/agentluo-cpp")
    if build_cache:
        if dynamic_build:
            expected = {"libagentluo_kernel.so"}
            expected.update("libmod_" + module.lower() + ".so" for module in re.findall(
                r"^ENABLE_MOD_([A-Z0-9_]+):BOOL=(?:ON|TRUE|YES|1)$", cache, re.MULTILINE))
            present = {posixpath.basename(logical_path) for entries in installed.values() for _, logical_path in entries}
            if expected - present:
                raise ValueError(f"Enabled shared targets missing from component staging: {sorted(expected - present)}")
    # 检查三种真实依赖组合，core 不能借用 audio/live2d 或宿主的私有库。
    for component in ("core", "audio", "live2d"):
        if component not in components:
            continue
        allowed = {"core"} if component == "core" else {"core", "audio"} if component == "audio" else set(components)
        stage_roots = [root for name, root in components.items() if name in allowed]
        queue = deque(entry for name in allowed for entry in installed.get(name, []))
        visited = set()
        while queue:
            path, logical_path = queue.popleft()
            if path in visited:
                continue
            visited.add(path)
            elf = info(path)
            blocked = sorted(dependency for dependency in elf.needed
                             if any(fragment in dependency.lower() for fragment in forbidden))
            if blocked:
                raise ValueError(f"Forbidden shared dependencies in {logical_path}: {blocked}")
            origin = posixpath.dirname(logical_path)
            search_dirs = []
            for value in elf.runpaths:
                for entry in value.split(":"):
                    expanded = entry.replace("${ORIGIN}", origin).replace("$ORIGIN", origin)
                    if "$" in expanded or not expanded.startswith("/"):
                        raise ValueError(f"Unsupported RPATH in target rootfs: {path}: {entry}")
                    search_dirs.append(normalized(expanded))
            if elf.interpreter:
                interpreter = rooted_file(target_root, elf.interpreter)
                if not interpreter:
                    raise ValueError(f"Missing target interpreter: {path}: {elf.interpreter}")
                info(interpreter)
                queue.append((interpreter, elf.interpreter))
            for dependency in elf.needed:
                if "/" in dependency:
                    raise ValueError(f"Absolute/path DT_NEEDED is not relocatable: {path}: {dependency}")
                resolved, resolved_logical = None, ""
                for directory in dict.fromkeys(search_dirs + system_dirs):
                    candidate = normalized(posixpath.join(directory, dependency))
                    resolved = locate(stage_roots, candidate)
                    if not resolved and not private_library(dependency):
                        resolved = rooted_file(target_root, candidate)
                    if resolved:
                        resolved_logical = candidate
                        break
                if not resolved:
                    raise ValueError(f"Missing {component} closure: {logical_path} -> {dependency}")
                provider = info(resolved)
                if provider.soname != dependency:
                    raise ValueError(f"Dependency SONAME mismatch: {path} -> {dependency}: {resolved}: {provider.soname}")
                missing_versions = elf.requirements.get(dependency, set()) - provider.definitions
                if missing_versions:
                    raise ValueError(f"Missing symbol versions: {path} -> {resolved}: {sorted(missing_versions)}")
                queue.append((resolved, resolved_logical))
        print(f"PASS: {component} component closure; {len(visited)} target ELF files")
        if arch_depends_dir:
            # 对实际闭包中每个系统库的所属包锁定精确版本；不假设 ALARM 提供某种 SONAME token。
            dependencies = set()
            for path in sorted(visited):
                if not path.is_relative_to(target_root) or any(path.is_relative_to(root) for root in stage_roots):
                    continue
                owner = subprocess.check_output(
                    ["pacman", "-Qqo", str(path)], text=True).strip().splitlines()
                if len(owner) != 1:
                    raise ValueError(f"Expected one Arch package owning {path}: {owner}")
                package = subprocess.check_output(["pacman", "-Q", owner[0]], text=True).strip().split()
                if len(package) != 2:
                    raise ValueError(f"Invalid pacman version record: {package}")
                dependencies.add("=".join(package))
            arch_depends_dir.mkdir(parents=True, exist_ok=True)
            (arch_depends_dir / f"{component}.depends").write_text(
                "".join(value + "\n" for value in sorted(dependencies)), encoding="utf-8")
    return installed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--component", action="append", required=True, help="core|audio|live2d=DESTDIR")
    parser.add_argument("--target-root", type=Path, required=True, help="Target runtime rootfs; / only for native checks")
    parser.add_argument("--architecture", choices=("arm64", "x86_64"), required=True)
    parser.add_argument("--readelf", default="readelf")
    parser.add_argument("--forbidden-libs", action="append", default=[],
                        help="Comma-separated case-insensitive DT_NEEDED name fragments to reject")
    parser.add_argument("--profile-tier", choices=tuple(PROFILE_FORBIDDEN_LIBRARIES),
                        help="Apply the minimal or headless shared-library exclusion set")
    parser.add_argument("--build-cache", type=Path,
                        help="Apply the CMake build tier policy and check enabled shared modules were installed")
    parser.add_argument("--arch-depends-dir", type=Path, help="Native Arch only: write exact runtime owner versions")
    args = parser.parse_args()
    components = {}
    for item in args.component:
        name, separator, directory = item.partition("=")
        if not separator or name not in ("core", "audio", "live2d") or name in components:
            parser.error(f"Invalid/duplicate component: {item}")
        root = Path(directory).absolute()
        if not root.is_dir():
            parser.error(f"Missing component stage: {root}")
        components[name] = root
    if "core" not in components or not args.target_root.is_dir():
        parser.error("A core component and an existing target rootfs are required")
    if args.arch_depends_dir and args.target_root.absolute() != Path("/"):
        parser.error("Arch owner version generation requires the native target root /")
    try:
        forbidden_libraries = tuple(library.strip() for value in args.forbidden_libs
                                     for library in value.split(",") if library.strip())
        verify(components, args.target_root.absolute(), args.architecture, args.readelf,
               args.arch_depends_dir, args.build_cache, forbidden_libraries, args.profile_tier)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"FAIL: {error}\n")


if __name__ == "__main__":
    main()
