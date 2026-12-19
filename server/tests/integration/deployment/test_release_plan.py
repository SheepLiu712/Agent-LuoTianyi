"""plan 的只读约束、准备清单和阻断行为。"""

import json
import sqlite3
import subprocess
import sys
from contextlib import closing
from pathlib import Path

import pytest
from integration.deployment.test_release_build import CLI, build, repo  # noqa: F401
from src.infrastructure.persistence.database.sql_database import init_sql_db
from src.infrastructure.persistence.song_knowledge import open_song_database


def invoke(package, config, out, name="production"):
    return subprocess.run(
        [
            sys.executable,
            str(CLI),
            "--config",
            str(config),
            "plan",
            "--package",
            str(package),
            "--instance",
            name,
            "--out",
            str(out),
            "--json",
        ],
        capture_output=True,
        text=True,
    )


def test_plan_reports_preparation_without_changing_instance(repo):  # noqa: F811
    built = json.loads(build(repo, "HEAD").stdout)
    root = repo / "production"
    (root / "config").mkdir(parents=True)
    (root / "config/config.json").write_text('{"secret":"must-not-leak"}')
    config = repo / "deploy.toml"
    config.write_text(f'[instances.production]\nroot = "{root.as_posix()}"\nservice = "agentluo.service"\n')
    before = {str(p): p.read_bytes() for p in root.rglob("*") if p.is_file()}
    out = repo / "plan.json"
    command = invoke(built["package"], config, out)
    assert command.returncode == 3, command.stderr
    result = json.loads(command.stdout)
    assert result == json.loads(out.read_text())
    assert result["executable"] is False
    assert result["first_takeover"] is True
    assert all(c["action"] == "prepare" for c in result["components"].values())
    assert "must-not-leak" not in command.stdout
    assert {str(p): p.read_bytes() for p in root.rglob("*") if p.is_file()} == before
    assert not (root / "releases").exists()
    assert not (root / "environments").exists()


def test_bad_package_and_unknown_instance_are_not_successful(tmp_path):
    package = tmp_path / "bad.tar.gz"
    package.write_bytes(b"broken")
    config = tmp_path / "deploy.toml"
    config.write_text(
        f'[instances.production]\nroot = "{(tmp_path / "target").as_posix()}"\nservice = "test.service"\n'
    )
    out = tmp_path / "plan.json"
    result = invoke(package, config, out)
    assert result.returncode == 3
    assert json.loads(out.read_text())["blockers"]
    result = invoke(package, config, tmp_path / "unknown.json", "unknown")
    assert result.returncode == 2
    assert not (tmp_path / "unknown.json").exists()


def test_output_cannot_overwrite_instance(tmp_path):
    config = tmp_path / "deploy.toml"
    config.write_text(f'[instances.production]\nroot = "{tmp_path.as_posix()}"\nservice = "test.service"\n')
    result = invoke(Path("missing"), config, tmp_path / "config.json")
    assert result.returncode == 2
    assert not (tmp_path / "config.json").exists()


def test_existing_release_corruption_blocks_reuse(repo):  # noqa: F811
    built = json.loads(build(repo, "HEAD").stdout)
    root = repo / "production"
    release = root / "releases" / built["release_id"]
    release.mkdir(parents=True)
    (release / "server_main.py").write_bytes(b"corrupted")
    config = repo / "deploy.toml"
    config.write_text(f'[instances.production]\nroot = "{root.as_posix()}"\nservice = "agentluo.service"\n')
    result = invoke(built["package"], config, repo / "plan.json")
    assert result.returncode == 3
    component = json.loads(result.stdout)["components"]["release"]
    assert component["action"] == "blocked"
    assert any("server_main.py" in error for error in component["problems"])
    assert (release / "server_main.py").read_bytes() == b"corrupted"


def test_asset_content_is_checked_not_only_directory_name(tmp_path, monkeypatch):
    monkeypatch.syspath_prepend(str(CLI.parent / "release"))
    import hashlib

    from plan import check_tree

    asset = tmp_path / "model.bin"
    asset.write_bytes(b"model")
    entries = [{"path": "model.bin", "size": 5, "sha256": hashlib.sha256(b"model").hexdigest()}]
    assert check_tree(tmp_path, entries) == []
    asset.write_bytes(b"other")
    assert check_tree(tmp_path, entries) == ["校验不一致：model.bin"]
    asset.unlink()
    assert check_tree(tmp_path, entries) == ["缺少文件：model.bin"]


def test_environment_without_interpreter_is_blocked(tmp_path, monkeypatch):
    monkeypatch.syspath_prepend(str(CLI.parent / "release"))
    from plan import check_environment

    assert check_environment(tmp_path, {}, {}) == ["Python 解释器缺失"]


def prepare_plan_instance(repo):
    import hashlib
    import tarfile

    from integration.deployment.test_release_build import git

    asset_data = b"model"
    asset_lock = {
        "schema_version": 1,
        "asset_version": "test-assets",
        "files": [{"path": "tts/model.bin", "size": len(asset_data), "sha256": hashlib.sha256(asset_data).hexdigest()}],
    }
    (repo / "server/scripts/deploy/release/assets.lock.json").write_text(json.dumps(asset_lock))
    git(repo, "commit", "-qam", "test asset requirement")
    built = json.loads(build(repo, "HEAD").stdout)
    root = repo / "production"
    release = root / "releases" / built["release_id"]
    release.mkdir(parents=True)
    with tarfile.open(built["package"]) as archive:
        archive.extractall(release)  # Trusted fixture generated by build.
    (root / "current").symlink_to(release)
    (root / "assets/test-assets/tts").mkdir(parents=True)
    (root / "assets/test-assets/tts/model.bin").write_bytes(asset_data)
    (root / "config").mkdir()
    (root / "config/config.json").write_bytes((release / "config/config.json").read_bytes())
    (root / "config/secrets.local.env").write_text("QWEN_API_KEY=private-value")
    manifest = json.loads((release / "release.json").read_text())
    config = repo / "deploy.toml"
    config.write_text(f'[instances.production]\nroot = "{root.as_posix()}"\nservice = "agentluo.service"\n')
    config.write_text(
        config.read_text() + 'health_url = "http://127.0.0.1:12345/health"\n'
        'admin_url = "http://127.0.0.1:12345/admin"\n'
    )
    return root, manifest, config, built["package"]


def prepare_plan_databases(root, manifest, version):
    from integration.deployment.test_database_schema_version import LEGACY_SONGS

    main = root / manifest["databases"]["main"]["path"]
    songs = root / manifest["databases"]["songs"]["path"]
    if version == 1:
        session = init_sql_db(str(main.parent), main.name)
        session.kw["bind"].dispose()
        open_song_database({"db_folder": str(songs.parent), "db_file": songs.name}).dispose()
        with closing(sqlite3.connect(songs)) as db:
            db.execute("PRAGMA user_version=1")
    else:
        for path, sql in ((main, "CREATE TABLE users(uuid TEXT)"), (songs, LEGACY_SONGS)):
            path.parent.mkdir(parents=True, exist_ok=True)
            with closing(sqlite3.connect(path)) as db, db:
                db.execute(sql)
    return main, songs


@pytest.mark.parametrize("version", [0, 1])
def test_plan_generates_database_migration_and_allows_compatible_release(repo, version):  # noqa: F811
    root, manifest, config, package = prepare_plan_instance(repo)
    main, _ = prepare_plan_databases(root, manifest, version)
    before = {path: path.read_bytes() for path in (root / "data").rglob("*") if path.is_file()}
    result = invoke(package, config, repo / "migration-plan.json")
    assert result.returncode == 0, result.stdout + result.stderr
    document = json.loads(result.stdout)
    paths = [(item["kind"], item["from"], item["to"]) for item in document["migrations"]]
    assert paths == ([("main", 0, 1), ("songs", 0, 2)] if version == 0 else [("songs", 1, 2)])
    assert all(
        item["requires_stop"] and item["backup"] == "sqlite_backup_before_migration" for item in document["migrations"]
    )
    assert document["configuration"]["policy"] == "replace_file_only"
    assert "private-value" not in result.stdout
    assert {path: path.read_bytes() for path in (root / "data").rglob("*") if path.is_file()} == before
    assert not list(root.rglob("*.schema-*-backup-*"))
    # No route exists from a future database schema; never downgrade or reset it.
    with closing(sqlite3.connect(main)) as connection:
        connection.execute("PRAGMA user_version=9")
    result = invoke(package, config, repo / "future-plan.json")
    assert result.returncode == 3
    assert any("schema 9" in problem for problem in json.loads(result.stdout)["blockers"])


@pytest.mark.parametrize(
    ("corruption", "message"),
    [
        ("ALTER TABLE songs DROP COLUMN lyrics", "missing songs.lyrics"),
        ("PRAGMA user_version=3", "schema 3"),
        ("replace", "file is not a database"),
        ("remove", "数据库缺失"),
    ],
)
def test_invalid_song_source_is_blocked_without_migration(repo, corruption, message):  # noqa: F811
    root, manifest, config, package = prepare_plan_instance(repo)
    _, songs = prepare_plan_databases(root, manifest, 1)
    if corruption == "replace":
        songs.write_bytes(b"unrelated file")
    elif corruption == "remove":
        songs.unlink()
    else:
        with closing(sqlite3.connect(songs)) as connection, connection:
            connection.execute(corruption)
    result = invoke(package, config, repo / "blocked.json")
    assert result.returncode == 3, (result.stdout, result.stderr)
    document = json.loads(result.stdout)
    assert not document["migrations"]
    assert any("songs:" in problem and message in problem for problem in document["blockers"])
