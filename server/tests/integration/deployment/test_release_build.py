import hashlib
import io
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tarfile
from contextlib import closing
from pathlib import Path

import pytest

SERVER = Path(__file__).resolve().parents[3]
CLI = SERVER / "scripts/deploy/deploy.py"


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()


@pytest.fixture
def repo(tmp_path):
    return create_release_repo(tmp_path)


def create_release_repo(tmp_path, *, full_source=False, legacy_schema=False):
    server = tmp_path / "server"
    shutil.copytree(CLI.parent, server / "scripts/deploy", ignore=shutil.ignore_patterns("__pycache__"))
    for path in ("server_main.py", "README.md", "pyproject.toml", "src/server_runtime.py"):
        (server / path).parent.mkdir(exist_ok=True)
        shutil.copyfile(SERVER / path, server / path)
    for path in (
        "config/config.json.template",
        "config/public_term_aliases.json",
        "scripts/rebuild_memory_v1.py",
        "scripts/migrate_memory_v1.py",
        "src/utils/database_schema.json",
        "src/utils/database_schema.py",
        "src/utils/server_paths.py",
        "src/infrastructure/persistence/database/sql_database.py",
        "src/infrastructure/persistence/chat_history.py",
        "src/infrastructure/persistence/song_knowledge.py",
        "src/infrastructure/persistence/memory/__init__.py",
        "src/infrastructure/persistence/memory/batches.py",
        "src/infrastructure/persistence/memory/chunking.py",
        "src/infrastructure/persistence/memory/records.py",
    ):
        (server / path).parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(SERVER / path, server / path)
    if full_source:
        shutil.copytree(
            SERVER / "src", server / "src", dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__")
        )
    if legacy_schema:
        path = server / "src/utils/database_schema.json"
        schema = json.loads(path.read_text(encoding="utf-8"))
        schema["databases"]["songs"] = {"version": 1, "tables": schema["databases"]["songs"]["legacy_tables"]}
        path.write_text(json.dumps(schema), encoding="utf-8")
    resource = "res/agent/prompts/example.txt"
    (server / resource).parent.mkdir(parents=True)
    (server / resource).write_bytes(b"original")
    resources = {"files": [{"path": resource, "sha256": hashlib.sha256(b"original").hexdigest(), "size": 8}]}
    for source in sorted((SERVER / "res/user_agreements").glob("*")):
        if not source.is_file():
            continue
        relative = source.relative_to(SERVER)
        content = source.read_bytes()
        target = server / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
        resources["files"].append(
            {"path": relative.as_posix(), "sha256": hashlib.sha256(content).hexdigest(), "size": len(content)}
        )
    (server / "scripts/deploy/release/resources.lock.json").write_text(json.dumps(dict(schema_version=1, **resources)))
    for path in ("app/secret", "server/config/config.json", "server/res/tts/model.bin", "server/data/music.wav"):
        target = tmp_path / path
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_bytes(b"instance")
    git(tmp_path, "init", "-q")
    git(tmp_path, "config", "core.autocrlf", "false")
    git(tmp_path, "config", "user.email", "build-test@example.invalid")
    git(tmp_path, "config", "user.name", "build test")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-qm", "baseline")
    return tmp_path


def build(repo, ref):
    return subprocess.run(
        [sys.executable, str(CLI), "build", "--ref", ref, "--json"], cwd=repo, capture_output=True, check=False
    )


def test_build_from_commit_with_dirty_worktree_and_existing_package(repo):
    commit = git(repo, "rev-parse", "HEAD")
    (repo / "server/res/agent/prompts/example.txt").write_bytes(b"dirty")
    (repo / "server/src/untracked.py").write_bytes(b"dirty")
    first = build(repo, commit)
    assert first.returncode == 0, first.stderr
    result = json.loads(first.stdout)
    package = Path(result["package"])
    assert result["commit_sha"] == commit
    assert hashlib.sha256(package.read_bytes()).hexdigest() == result["package_sha256"]
    with tarfile.open(package) as archive:
        manifest = json.load(archive.extractfile("release.json"))
        files = {row["path"]: row for row in manifest["files"]}
        assert set(archive.getnames()) == set(files) | {"release.json"}
        assert {"server_main.py", "src/server_runtime.py", "scripts/deploy/deploy.py"} <= set(files)
        assert json.loads(archive.extractfile("config/config.json").read()) == json.loads(
            (SERVER / "config/config.json.template").read_text()
        )
        rebuild_path = "scripts/rebuild_memory_v1.py"
        assert archive.extractfile(rebuild_path).read() == (SERVER / rebuild_path).read_bytes()
        alias_path = "config/public_term_aliases.json"
        assert archive.extractfile(alias_path).read() == (SERVER / alias_path).read_bytes()
        assert manifest["databases"]["main"]["version"] == 1
        assert manifest["databases"]["songs"]["version"] == 2
        assert [
            (item["kind"], item["from"], item["to"], item["entrypoint"]) for item in manifest["database_migrations"]
        ] == [
            (kind, source, target, "scripts/deploy/release/migrate_database.py")
            for kind, source, target in (("main", 0, 1), ("songs", 0, 2), ("songs", 1, 2))
        ]
        assert not {"data/music.wav", "res/tts/model.bin", "src/untracked.py"} & set(files)
        assert not any(path.startswith("app/") for path in files)
        for path, row in files.items():
            content = archive.extractfile(path).read()
            assert (len(content), hashlib.sha256(content).hexdigest()) == (row["size"], row["sha256"])
        assert archive.extractfile("res/agent/prompts/example.txt").read() == b"original"
        assets = manifest["assets"]
        assert json.load(archive.extractfile(assets["lock"]))["asset_version"] == assets["version"]
        assert files[assets["lock"]]["sha256"] == assets["lock_sha256"]
        env = manifest["environment"]
        assert files[env["dependency_lock"]]["sha256"] == env["dependency_lock_sha256"]
        assert env["python_version"] and env["torch_version"] and env["platform"]
    assert json.loads(build(repo, "HEAD").stdout) == result
    package.write_bytes(b"existing different package")
    assert build(repo, commit).returncode != 0
    assert package.read_bytes() == b"existing different package"


def test_release_preserves_call_availability_and_maintenance_budget(repo):
    result = build(repo, "HEAD")
    assert result.returncode == 0, result.stderr
    with tarfile.open(json.loads(result.stdout)["package"]) as archive:
        config = json.load(archive.extractfile("config/config.json"))
    # Assert required production behavior, not merely equality to the template:
    # that equality passed even when the template silently disabled calls.
    call = config["call_transport"]
    assert call["enabled"] is True
    assert call["realtime_speech"]["enabled"] is True
    assert call["realtime_speech"]["api_key"] == "$QWEN_API_KEY"
    assert call["realtime_speech"]["model"] == "qwen3.5-omni-plus-realtime"
    assert call["realtime_speech"]["endpoint"] == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime"
    assert config["agent_runtime"]["omni_prompt_file"]
    assert config["stage_manager"]["stage"]["termination_timeout"] == 90


def test_release_package_can_run_all_memory_migration_commands(tmp_path):
    repo = create_release_repo(tmp_path / "repo", full_source=True)
    result = build(repo, "HEAD")
    assert result.returncode == 0, result.stderr
    instance = tmp_path / "package"
    with tarfile.open(json.loads(result.stdout)["package"]) as archive:
        for member in archive.getmembers():
            assert member.isfile()
            destination = instance / member.name
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(archive.extractfile(member).read())
    business, songs = tmp_path / "business.sqlite", tmp_path / "songs.sqlite"
    with closing(sqlite3.connect(business)) as db, db:
        db.execute("CREATE TABLE users (uuid TEXT)")
        db.execute("CREATE TABLE conversations (uuid, user_id, character_id, source, type, content, timestamp)")
    with closing(sqlite3.connect(songs)) as db, db:
        db.execute(
            "CREATE TABLE songs (uuid VARCHAR PRIMARY KEY, name VARCHAR NOT NULL, safe_name VARCHAR NOT NULL, "
            "uploader VARCHAR, singers VARCHAR, introduction TEXT NOT NULL, lyrics TEXT NOT NULL)"
        )
    manifest = tmp_path / "index.json"
    manifest.write_text(
        json.dumps(
            {
                "embedding_model": "offline-release-test",
                "dimensions": 2,
                "vector_collection": "release-migration",
                "chunker_version": "memory-v1-song-window-v1",
            }
        ),
        encoding="utf-8",
    )
    paths = [
        "--database",
        str(business),
        "--song-database",
        str(songs),
        "--manifest",
        str(manifest),
        "--work",
        str(tmp_path / "report"),
    ]
    target = tmp_path / "target"
    env = {**os.environ, "PYTHONPATH": "", "PYTHONIOENCODING": "utf-8", "MIGRATION_RELEASE_TEST_KEY": "local-test"}
    commands = {
        "preflight": [],
        "build": [
            "--target",
            str(target),
            "--offline",
            "--base-url",
            "http://127.0.0.1:1",
            "--key-env",
            "MIGRATION_RELEASE_TEST_KEY",
        ],
        "verify": ["--target", str(target)],
    }
    for action, options in commands.items():
        command = [sys.executable, "scripts/migrate_memory_v1.py", action, *paths, *options]
        executed = subprocess.run(command, cwd=instance, env=env, capture_output=True, check=False, timeout=60)
        assert executed.returncode == 0, (executed.stdout, executed.stderr)
    assert (target / "memory.sqlite").is_file() and (target / "index.json").is_file()
    with closing(sqlite3.connect(target / "songs.sqlite")) as db:
        assert db.execute("PRAGMA user_version").fetchone() == (2,)
        assert [row[2] for row in db.execute("PRAGMA index_info(songs_pending_index)")] == [
            "index_state",
            "memory_object_id",
        ]
        assert (
            db.execute("SELECT sql FROM sqlite_schema WHERE name='songs_pending_index'")
            .fetchone()[0]
            .endswith("WHERE index_state = 'pending'")
        )


@pytest.mark.parametrize("missing", [False, True], ids=["changed", "missing"])
def test_build_rejects_commit_with_modified_or_missing_resource(repo, missing):
    resource = repo / "server/res/agent/prompts/example.txt"
    if missing:
        resource.unlink()
    else:
        resource.write_bytes(b"modified")
    git(repo, "commit", "-qam", "change without lock update")
    failed = build(repo, "HEAD")
    assert failed.returncode != 0
    assert b"res/agent/prompts/example.txt" in failed.stderr
    assert not (repo / "dist").exists()


def test_build_rejects_inline_secret_in_release_template(repo):
    template = repo / "server/config/config.json.template"
    config = json.loads(template.read_text())
    config["llm_service"]["available_llms"]["dsv4-flash"]["api_key"] = "never-publish-this-secret"
    template.write_text(json.dumps(config))
    git(repo, "commit", "-qam", "unsafe template")
    result = build(repo, "HEAD")
    assert result.returncode != 0
    assert b"never-publish-this-secret" not in result.stderr
    assert not (repo / "dist").exists()


def test_release_contains_current_and_historical_agreement_documents(repo):
    result = build(repo, "HEAD")
    assert result.returncode == 0, result.stderr
    with tarfile.open(json.loads(result.stdout)["package"]) as archive:
        assert archive.extractfile("res/user_agreements/__init__.py") is not None
        manifest = json.load(archive.extractfile("res/user_agreements/manifest.json"))
        assert manifest["current_version"] in manifest["files"]
        for filename in manifest["files"].values():
            content = archive.extractfile(f"res/user_agreements/{filename}").read()
            assert json.loads(content)


def test_seed_public_aliases_preserves_instance_file(repo, monkeypatch):
    monkeypatch.syspath_prepend(str(SERVER / "scripts/deploy/release"))
    from release_contract import seed_public_aliases

    release = repo / "server"
    config = repo / "instance-config"
    config.mkdir()
    seed_public_aliases(release, config)
    filename = config / "public_term_aliases.json"
    assert filename.read_bytes() == (release / "config" / filename.name).read_bytes()
    filename.write_text("[]", encoding="utf-8")
    seed_public_aliases(release, config)
    assert filename.read_text(encoding="utf-8") == "[]"


@pytest.mark.parametrize("version", [0, 1])
def test_packaged_song_migration_preserves_legacy_data(repo, version):
    built = build(repo, "HEAD")
    assert built.returncode == 0, built.stderr
    installed = repo / "installed"
    with tarfile.open(json.loads(built.stdout)["package"]) as archive:
        archive.extractall(installed)
    database = repo / "old-songs.sqlite"
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute(
            "CREATE TABLE songs (uuid VARCHAR PRIMARY KEY, name VARCHAR NOT NULL, safe_name VARCHAR NOT NULL, "
            "uploader VARCHAR, singers VARCHAR, introduction TEXT NOT NULL, lyrics TEXT NOT NULL)"
        )
        connection.execute(
            "INSERT INTO songs VALUES (?, ?, ?, ?, ?, ?, ?)",
            ("kept", "旧歌", "旧歌", None, None, "旧简介", "旧歌词"),
        )
        connection.execute(f"PRAGMA user_version={version}")
    result = subprocess.run(
        [
            sys.executable,
            "-I",
            str(installed / "scripts/deploy/release/migrate_database.py"),
            "--kind",
            "songs",
            "--database",
            str(database),
        ],
        cwd=installed,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr.decode("utf-8", errors="replace")
    (backup,) = repo.glob(f"old-songs.sqlite.schema-{version}-backup-*")
    assert f"songs schema {version} -> 2".encode() in result.stdout
    assert os.fsencode(backup).replace(b"\\", b"/") in result.stdout.replace(b"\\", b"/")
    with closing(sqlite3.connect(database)) as connection:
        assert connection.execute("PRAGMA user_version").fetchone() == (2,)
        assert connection.execute("SELECT uuid, lyrics, index_state FROM songs").fetchall() == [
            ("kept", "旧歌词", None)
        ]
    with closing(sqlite3.connect(backup)) as connection:
        assert connection.execute("PRAGMA user_version").fetchone() == (version,)
        assert connection.execute("SELECT uuid, lyrics FROM songs").fetchall() == [("kept", "旧歌词")]


def rewrite_release(original, target, edit):
    with tarfile.open(original, "r:gz") as archive:
        files = {name: archive.extractfile(name).read() for name in archive.getnames()}
    manifest = json.loads(files["release.json"])
    edit(manifest, files)
    for entry in manifest["files"]:
        data = files[entry["path"]]
        entry.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
    files["release.json"] = json.dumps(manifest).encode()
    with tarfile.open(target, "w:gz") as archive:
        for name, data in files.items():
            header = tarfile.TarInfo(name)
            header.size = len(data)
            archive.addfile(header, io.BytesIO(data))


def test_read_package_rejects_declaration_different_from_schema_json(repo, monkeypatch):
    monkeypatch.syspath_prepend(str(CLI.parent / "release"))
    from plan import read_package

    original = json.loads(build(repo, "HEAD").stdout)["package"]
    altered = repo / "altered.tar.gz"

    def edit(manifest, files):
        manifest["databases"]["songs"]["version"] = 1

    rewrite_release(original, altered, edit)
    with pytest.raises(ValueError, match="发布声明与文件不一致：databases"):
        read_package(altered)


def test_build_historical_ref_and_read_dual_v1_with_generic_migration(tmp_path, monkeypatch):
    monkeypatch.syspath_prepend(str(CLI.parent / "release"))
    from plan import read_package
    from plan_database import inspect_databases

    repo = create_release_repo(tmp_path, legacy_schema=True)
    ref = git(repo, "rev-parse", "HEAD")
    # A newer worktree schema must not affect rebuilding the historical commit.
    schema_path = "src/utils/database_schema.json"
    shutil.copyfile(SERVER / schema_path, repo / "server" / schema_path)
    result = build(repo, ref)
    assert result.returncode == 0, result.stderr
    historical = Path(json.loads(result.stdout)["package"])
    generic = {"from": 0, "to": 1, "entrypoint": "scripts/deploy/release/migrate_database.py"}

    manifest, _, _ = read_package(historical)
    assert [item["version"] for item in manifest["databases"].values()] == [1, 1]
    assert manifest["database_migrations"] == [generic]
    for kind, item in manifest["databases"].items():
        path = repo / item["path"]
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path)) as db, db:
            db.execute(f"CREATE TABLE {'users' if kind == 'main' else 'songs'} (uuid VARCHAR)")
    result = {"blockers": []}
    inspect_databases(repo, manifest, result)
    assert not result["blockers"]
    assert [(item["kind"], item["from"], item["to"]) for item in result["migrations"]] == [
        ("main", 0, 1),
        ("songs", 0, 1),
    ]
