"""Offline tests for cross-file compatibility consistency, version bumping, and preflight."""

import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


REPO = Path(__file__).resolve().parents[2]
BUMPER_SCRIPT = REPO / "scripts" / "bump-compat-version.py"
PREFLIGHT_SCRIPT = REPO / "scripts" / "compat-preflight.py"


def load_script(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def copy_version_tracked_files(target_root):
    relative_files = [
        "MoviePilot-TV/Models/BackendCompatibility.swift",
        "Configuration/Base.xcconfig",
        "README.md",
        "compatibility.json",
        "MoviePilot-TV-Tests/SystemVersionInfoTests.swift",
        "MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift",
        "MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json",
        "docs/backend-version-compatibility.md",
        "docs/upstream-openapi-matrix.md",
        "docs/upstream-openapi-manifest.json",
    ]
    for rel in relative_files:
        src = REPO / rel
        dst = target_root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)


def write_fake_snapshot(directory, tag, commit, paths, schemas, components=None, security=None):
    document = {
        "openapi": "3.1.0",
        "info": {"title": "MoviePilot", "version": tag},
        "paths": paths,
        "components": {"schemas": schemas, **(components or {})},
    }
    if security is not None:
        document["security"] = security
    payload = json.dumps(document, ensure_ascii=False).encode("utf-8")
    (directory / f"openapi-{tag}.json").write_bytes(payload)
    provenance = {
        "tag": tag,
        "commit": commit,
        "appVersion": tag,
        "pathCount": len(paths),
        "schemaCount": len(schemas),
        "sha256": hashlib.sha256(payload).hexdigest(),
    }
    (directory / f"provenance-{tag}.json").write_text(
        json.dumps(provenance, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return provenance


def git_run(repo, *args):
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def git_init_commit(repo, files, message, tag=None):
    if not (repo / ".git").exists():
        git_run(repo, "init", "-b", "main")
        git_run(repo, "config", "user.email", "test@example.com")
        git_run(repo, "config", "user.name", "Test User")
    for rel, content in files.items():
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    git_run(repo, "add", ".")
    git_run(repo, "commit", "-m", message)
    commit = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    if tag:
        git_run(repo, "tag", tag)
    return commit


def attach_bare_origin(repo, bare_dir):
    bare_dir.mkdir(parents=True, exist_ok=True)
    git_run(bare_dir, "init", "--bare")
    git_run(repo, "remote", "add", "origin", str(bare_dir))
    git_run(repo, "push", "origin", "main", "--tags")


class RepositoryConsistencyTests(unittest.TestCase):
    def setUp(self):
        self.bumper = load_script("bump_compat_version", BUMPER_SCRIPT)

    def test_repository_version_files_are_consistent(self):
        errors = self.bumper.check_consistency(REPO)
        self.assertEqual(errors, [], "\n".join(errors))


class BumpCompatVersionTests(unittest.TestCase):
    def setUp(self):
        self.bumper = load_script("bump_compat_version", BUMPER_SCRIPT)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo_root = Path(self.temp.name) / "repo"
        self.snaps = Path(self.temp.name) / "snaps"
        self.snaps.mkdir(parents=True)
        copy_version_tracked_files(self.repo_root)
        self.current = self.bumper.read_registry_versions(self.repo_root)[-1]
        self.prev_commit = "a" * 40
        self.next_commit = "b" * 40
        write_fake_snapshot(
            self.snaps,
            self.current,
            self.prev_commit,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )

    def test_bump_regular_version_updates_all_files_and_keeps_manifest_history(self):
        manifest_before = self.bumper.read_manifest_entries(self.repo_root)
        next_tag = "v9.0.0"
        write_fake_snapshot(
            self.snaps,
            next_tag,
            self.next_commit,
            {"/api/v1/a": {"get": {}}, "/api/v1/b": {"post": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}, "extra": {"type": "string"}}}},
        )

        result = self.bumper.bump_version(
            tag=next_tag,
            frontend_version=next_tag,
            summary="新增只读接口与可选字段，TV 兼容。",
            storage_note="—",
            snapshots_dir=self.snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        self.assertEqual(result["version"], next_tag)
        self.assertEqual(result["stats"]["pathsAdded"], 1)
        self.assertEqual(result["stats"]["schemasChanged"], 1)
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

        manifest_after = self.bumper.read_manifest_entries(self.repo_root)
        self.assertEqual(len(manifest_after), len(manifest_before) + 1)
        self.assertEqual(manifest_after[-1]["tag"], next_tag)
        self.assertEqual(manifest_after[-1]["commit"], self.next_commit)

        marketing = self.bumper.read_app_marketing_version(self.repo_root)
        remote = json.loads((self.repo_root / "compatibility.json").read_text(encoding="utf-8"))
        seg = next(item for item in remote["segments"] if item["tvVersion"] == marketing)
        self.assertIn(next_tag, seg["compatibleMoviePilotVersions"])

        tests_text = (self.repo_root / "MoviePilot-TV-Tests/SystemVersionInfoTests.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn(f'("{self.current}-1", .unregistered)', tests_text)
        self.assertIn(f'("{next_tag}", .registered), ("9.0.0", .registered)', tests_text)
        self.assertIn(f'("{next_tag}-1", .newerThanRegistry)', tests_text)

        baseline_raw = (
            self.repo_root / "MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json"
        ).read_text(encoding="utf-8")
        self.assertNotIn("\n", baseline_raw)
        self.assertEqual(json.loads(baseline_raw)["info"]["version"], next_tag)

    def test_bump_hotfix_version_promotes_boundary_without_conflict(self):
        hotfix_tag = f"{self.current}-1"
        write_fake_snapshot(
            self.snaps,
            hotfix_tag,
            self.next_commit,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        self.bumper.bump_version(
            tag=hotfix_tag,
            frontend_version=self.current,
            summary="热修复，接口未变。",
            snapshots_dir=self.snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])
        tests_text = (self.repo_root / "MoviePilot-TV-Tests/SystemVersionInfoTests.swift").read_text(
            encoding="utf-8"
        )
        self.assertNotIn(f'("{hotfix_tag}", .unregistered)', tests_text)
        self.assertIn(f'("{hotfix_tag}", .registered)', tests_text)
        self.assertIn(f'("{self.current}-2", .newerThanRegistry)', tests_text)

    def test_refuses_remote_manifest_update_when_previous_version_was_skipped(self):
        # 第一版 v9.0.0 因需要 TV 代码适配而跳过远端 compatibility.json
        write_fake_snapshot(
            self.snaps,
            "v9.0.0",
            self.next_commit,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        self.bumper.bump_version(
            tag="v9.0.0",
            frontend_version="v9.0.0",
            summary="需要新版 TV 代码适配，不更新旧二进制远端清单。",
            skip_remote_manifest=True,
            snapshots_dir=self.snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

        # 下一版 v9.0.1 试图不加 --skip-remote-manifest 直接写远端清单：必须被拒绝且不留脏写
        write_fake_snapshot(
            self.snaps,
            "v9.0.1",
            "c" * 40,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        before_registry = (self.repo_root / "MoviePilot-TV/Models/BackendCompatibility.swift").read_bytes()
        before_remote = (self.repo_root / "compatibility.json").read_bytes()
        with self.assertRaises(self.bumper.CompatBumpError) as ctx:
            self.bumper.bump_version(
                tag="v9.0.1",
                frontend_version="v9.0.1",
                summary="测试跳号远端写回。",
                skip_remote_manifest=False,
                snapshots_dir=self.snaps,
                repo_root=self.repo_root,
                today_str="2026-12-08",
            )
        self.assertIn("未包含上一登记版本 v9.0.0", str(ctx.exception))
        self.assertEqual(
            (self.repo_root / "MoviePilot-TV/Models/BackendCompatibility.swift").read_bytes(),
            before_registry,
        )
        self.assertEqual((self.repo_root / "compatibility.json").read_bytes(), before_remote)
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

    def test_handles_multiline_swift_assertions_and_preserves_state_on_failure(self):
        # 1) 换行后的 Swift 断言仍能正常匹配更新
        sys_test_path = self.repo_root / "MoviePilot-TV-Tests/SystemVersionInfoTests.swift"
        original_sys = sys_test_path.read_text(encoding="utf-8")
        wrapped = original_sys.replace(
            f'XCTAssertEqual(AppVersionInfo.latestCompatibleMoviePilotVersion, "{self.current}")',
            f'XCTAssertEqual(\n      AppVersionInfo.latestCompatibleMoviePilotVersion,\n      "{self.current}"\n    )',
            1,
        )
        sys_test_path.write_text(wrapped, encoding="utf-8")
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

        write_fake_snapshot(
            self.snaps,
            "v9.0.0",
            self.next_commit,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        self.bumper.bump_version(
            tag="v9.0.0",
            frontend_version="v9.0.0",
            summary="支持换行断言。",
            snapshots_dir=self.snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

        # 2) 中途写盘异常时自动回滚所有文件，仓库保持完全一致
        write_fake_snapshot(
            self.snaps,
            "v9.0.1",
            "c" * 40,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        before_snapshot = {
            rel: (self.repo_root / rel).read_bytes()
            for rel in self.bumper.REL_PATHS.values()
        }
        dumper = self.bumper.load_dumper()
        real_write = dumper.write_atomically
        call_count = {"n": 0}

        def flaky_write(path, payload):
            call_count["n"] += 1
            if call_count["n"] == 4:
                raise OSError("simulated disk full")
            return real_write(path, payload)

        with mock.patch.object(self.bumper, "load_dumper") as mock_loader:
            dumper.write_atomically = flaky_write
            mock_loader.return_value = dumper
            with self.assertRaises(OSError):
                self.bumper.bump_version(
                    tag="v9.0.1",
                    frontend_version="v9.0.1",
                    summary="模拟写盘中断。",
                    snapshots_dir=self.snaps,
                    repo_root=self.repo_root,
                    today_str="2026-12-08",
                )
        dumper.write_atomically = real_write
        for rel, expected in before_snapshot.items():
            self.assertEqual((self.repo_root / rel).read_bytes(), expected, f"{rel} 未回滚")
        self.assertEqual(self.bumper.check_consistency(self.repo_root), [])

    def test_bump_rejects_dirty_repo_and_mismatched_commit_or_sha256(self):
        next_tag = "v9.0.0"
        prov = write_fake_snapshot(
            self.snaps,
            next_tag,
            self.next_commit,
            {"/api/v1/a": {"get": {}}},
            {"Item": {"properties": {"id": {"type": "integer"}}}},
        )
        # 1) --sha256 不一致必须拒绝（防止共享缓存中途被替换）
        with self.assertRaises(self.bumper.CompatBumpError) as ctx:
            self.bumper.bump_version(
                tag=next_tag,
                frontend_version=next_tag,
                summary="test",
                commit=self.next_commit,
                sha256="0" * 64,
                snapshots_dir=self.snaps,
                repo_root=self.repo_root,
            )
        self.assertIn("sha256", str(ctx.exception))

        # 2) --commit 不一致必须拒绝
        with self.assertRaises(self.bumper.CompatBumpError) as ctx:
            self.bumper.bump_version(
                tag=next_tag,
                frontend_version=next_tag,
                summary="test",
                commit="d" * 40,
                sha256=prov["sha256"],
                snapshots_dir=self.snaps,
                repo_root=self.repo_root,
            )
        self.assertIn("--commit", str(ctx.exception))

        # 3) 仓库本身脏基线必须拒绝
        readme = self.repo_root / "README.md"
        readme.write_text(
            readme.read_text(encoding="utf-8").replace(self.current, "v0.0.1"),
            encoding="utf-8",
        )
        with self.assertRaises(self.bumper.CompatBumpError) as ctx:
            self.bumper.bump_version(
                tag=next_tag,
                frontend_version=next_tag,
                summary="test",
                commit=self.next_commit,
                sha256=prov["sha256"],
                snapshots_dir=self.snaps,
                repo_root=self.repo_root,
            )
        self.assertIn("不一致", str(ctx.exception))

    def test_verify_preflight_binding_checks_snapshot_sha256_and_manifest(self):
        next_tag = "v9.0.0"
        commit = "4" * 40
        custom_snaps = Path(self.temp.name) / "isolated-snaps"
        custom_snaps.mkdir()
        write_fake_snapshot(
            custom_snaps,
            self.current,
            "1" * 40,
            {"/api/v1/a": {"get": {}}},
            {"A": {"properties": {}}},
        )
        target_prov = write_fake_snapshot(
            custom_snaps,
            next_tag,
            commit,
            {"/api/v1/a": {"get": {}}, "/api/v1/b": {"get": {}}},
            {"A": {"properties": {}}},
        )
        self.bumper.bump_version(
            tag=next_tag,
            frontend_version=next_tag,
            summary="验证预检绑定。",
            commit=commit,
            sha256=target_prov["sha256"],
            snapshots_dir=custom_snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        preflight_path = Path(self.temp.name) / "preflight.json"
        preflight_data = {
            "targetVersion": next_tag,
            "backend": {"targetCommit": commit},
            "openapi": {
                "targetSnapshot": str(custom_snaps / f"openapi-{next_tag}.json"),
                "targetSha256": target_prov["sha256"],
            },
        }
        preflight_path.write_text(json.dumps(preflight_data), encoding="utf-8")
        self.assertEqual(
            self.bumper.verify_preflight_binding(self.repo_root, preflight_path), []
        )
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = self.bumper.main(
                [
                    "--check",
                    "--repo-root", str(self.repo_root),
                    "--verify-preflight", str(preflight_path),
                ]
            )
        self.assertEqual(code, 0, stderr.getvalue())

        # 若预检记录的 targetSha256 与实际登记/快照不符，必须报错
        preflight_data["openapi"]["targetSha256"] = "0" * 64
        preflight_path.write_text(json.dumps(preflight_data), encoding="utf-8")
        mismatch_errors = self.bumper.verify_preflight_binding(self.repo_root, preflight_path)
        self.assertTrue(any("targetSha256" in err for err in mismatch_errors), mismatch_errors)

        # 若目标快照缺失，也必须报错
        preflight_data["openapi"]["targetSha256"] = target_prov["sha256"]
        preflight_data["openapi"]["targetSnapshot"] = str(custom_snaps / "missing.json")
        preflight_path.write_text(json.dumps(preflight_data), encoding="utf-8")
        missing_errors = self.bumper.verify_preflight_binding(self.repo_root, preflight_path)
        self.assertTrue(any("不存在" in err for err in missing_errors), missing_errors)


class CompatPreflightTests(unittest.TestCase):
    def setUp(self):
        self.preflight = load_script("compat_preflight", PREFLIGHT_SCRIPT)
        self.bumper = load_script("bump_compat_version", BUMPER_SCRIPT)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.repo_root = root / "tv"
        self.backend = root / "MoviePilot"
        self.frontend = root / "MoviePilot-Frontend"
        self.backend_origin = root / "origin-MoviePilot.git"
        self.frontend_origin = root / "origin-MoviePilot-Frontend.git"
        self.tv_origin = root / "origin-MoviePilot-TV.git"
        self.snaps = root / "snaps"
        for d in (self.backend, self.frontend, self.snaps):
            d.mkdir(parents=True)
        copy_version_tracked_files(self.repo_root)
        self.current = self.bumper.read_registry_versions(self.repo_root)[-1]

        self.base_be_commit = git_init_commit(
            self.backend,
            {"version.py": f"APP_VERSION = '{self.current}'\nFRONTEND_VERSION = '{self.current}'\n"},
            f"release {self.current}",
            tag=self.current,
        )
        self.base_fe_commit = git_init_commit(
            self.frontend,
            {"package.json": '{"version":"1.0.0"}\n'},
            f"release {self.current}",
            tag=self.current,
        )
        attach_bare_origin(self.backend, self.backend_origin)
        attach_bare_origin(self.frontend, self.frontend_origin)

        manifest_path = self.repo_root / "docs" / "upstream-openapi-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["versions"]:
            if entry["tag"] == self.current:
                entry["commit"] = self.base_be_commit
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        # 把临时 TV 目录也初始化成 Git 仓库以便测试 --repo-ref 与已发布 TV tag 核对
        git_run(self.repo_root, "init", "-b", "main")
        git_run(self.repo_root, "config", "user.email", "test@example.com")
        git_run(self.repo_root, "config", "user.name", "Test User")
        git_run(self.repo_root, "add", ".")
        git_run(self.repo_root, "commit", "-m", "initial")
        marketing = self.bumper.read_app_marketing_version(self.repo_root)
        git_run(self.repo_root, "tag", f"v{marketing}")
        attach_bare_origin(self.repo_root, self.tv_origin)

    def test_official_remote_identity_validates_host_path_and_strips_credentials(self):
        official_be = self.preflight.OFFICIAL_BACKEND_IDENTITY
        for valid in (
            "https://github.com/jxxghp/MoviePilot.git",
            "https://github.com/jxxghp/MoviePilot",
            "git@github.com:jxxghp/MoviePilot.git",
            "ssh://git@github.com/jxxghp/MoviePilot.git",
            "https://user:ghp_secret_tok@github.com/jxxghp/MoviePilot.git",
        ):
            self.assertTrue(self.preflight.matches_official_identity(valid, official_be), valid)
        for invalid in (
            "https://evil.example/jxxghp/MoviePilot.git",
            "git@evil.example:jxxghp/MoviePilot.git",
            "https://github.com/CHANTXU64/MoviePilot.git",
            "https://github.com/jxxghp/MoviePilot-Frontend.git",
            "/tmp/jxxghp/MoviePilot.git",
        ):
            self.assertFalse(self.preflight.matches_official_identity(invalid, official_be), invalid)

        secret = "ghp_super_secret_token_999"
        self.assertEqual(
            self.preflight.sanitize_remote_url(f"https://user:{secret}@github.com/jxxghp/MoviePilot.git?a=1#b"),
            "https://github.com/jxxghp/MoviePilot.git",
        )
        self.assertEqual(
            self.preflight.sanitize_remote_url("git@github.com:jxxghp/MoviePilot.git"),
            "github.com:jxxghp/MoviePilot.git",
        )
        git_run(self.backend, "remote", "add", "spoof", f"https://u:{secret}@evil.example/jxxghp/MoviePilot.git")
        with self.assertRaises(self.preflight.PreflightError) as ctx:
            self.preflight.run_preflight(
                self.backend,
                self.frontend,
                repo_root=self.repo_root,
                backend_remote="spoof",
                skip_openapi=True,
                snapshots_dir=self.snaps,
            )
        self.assertNotIn(secret, str(ctx.exception))
        self.assertIn("https://evil.example/jxxghp/MoviePilot.git", str(ctx.exception))

        # 不可达地址触发 git 失败诊断时，stderr 中的 userinfo 与 query token 也必须全部脱敏
        query_token = "tok_secret_query_42"
        git_run(
            self.backend,
            "remote",
            "add",
            "badnet",
            f"https://u:{secret}@127.0.0.1:1/jxxghp/MoviePilot.git?token={query_token}#frag",
        )
        with self.assertRaises(self.preflight.PreflightError) as ctx:
            self.preflight.run_preflight(
                self.backend,
                self.frontend,
                repo_root=self.repo_root,
                backend_remote="badnet",
                allow_unverified_remote=True,
                skip_openapi=True,
                snapshots_dir=self.snaps,
            )
        err_msg = str(ctx.exception)
        self.assertNotIn(secret, err_msg)
        self.assertNotIn(query_token, err_msg)
        self.assertNotIn("#frag", err_msg)
        self.assertIn("127.0.0.1:1", err_msg)

        # 默认（不加 allow_unverified_remote）必须拒绝本地目录 bare repo，不放行
        with self.assertRaises(self.preflight.PreflightError) as ctx:
            self.preflight.run_preflight(
                self.backend,
                self.frontend,
                repo_root=self.repo_root,
                skip_openapi=True,
                snapshots_dir=self.snaps,
            )
        self.assertIn("github.com/jxxghp/MoviePilot", str(ctx.exception))

    def test_only_trusts_remote_tags_and_ignores_local_only_tags(self):
        git_init_commit(
            self.backend,
            {"version.py": "APP_VERSION = 'v9.9.9'\nFRONTEND_VERSION = 'v9.9.9'\n"},
            "local rogue commit",
            tag="v9.9.9",
        )
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report["status"], "up_to_date")
        self.assertEqual(report["newerStableTags"], [])

        with self.assertRaises(self.preflight.PreflightError) as ctx:
            self.preflight.run_preflight(
                self.backend,
                self.frontend,
                repo_root=self.repo_root,
                target_tag="v9.9.9",
                allow_unverified_remote=True,
                skip_openapi=True,
                snapshots_dir=self.snaps,
            )
        self.assertIn("拒绝信任仅存在于本地的标签", str(ctx.exception))

    def test_missing_published_tv_tag_blocks_remote_manifest_auto_update(self):
        marketing = self.bumper.read_app_marketing_version(self.repo_root)
        tag_name = f"v{marketing}"
        git_run(self.repo_root, "tag", "-d", tag_name)

        # 1. 缺失发布标签必须阻断
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        rm = report["remoteManifest"]
        self.assertIsNone(rm["publishedTagCommit"])
        self.assertFalse(rm["publishedTagVerified"])
        self.assertIsNone(rm["tvSourceChangedSincePublishedTag"])
        self.assertFalse(rm["canAutoUpdateRemoteManifest"])
        self.assertIn("verificationError", rm)

        # 2. 仅建同名分支（而非 refs/tags/<tag>）也必须继续阻断
        git_run(self.repo_root, "branch", tag_name)
        report_branch = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertFalse(report_branch["remoteManifest"]["publishedTagVerified"])
        self.assertFalse(report_branch["remoteManifest"]["canAutoUpdateRemoteManifest"])
        git_run(self.repo_root, "branch", "-D", tag_name)

        # 3. 本地真实标签指向的提交与发布远端不一致时也必须阻断
        (self.repo_root / "README.md").write_text(
            (self.repo_root / "README.md").read_text(encoding="utf-8") + "\n",
            encoding="utf-8",
        )
        git_run(self.repo_root, "add", "README.md")
        git_run(self.repo_root, "commit", "-m", "local drift")
        git_run(self.repo_root, "tag", tag_name)
        report_drift = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertFalse(report_drift["remoteManifest"]["publishedTagVerified"])
        self.assertFalse(report_drift["remoteManifest"]["canAutoUpdateRemoteManifest"])
        self.assertIn("不一致", report_drift["remoteManifest"]["verificationError"])

    def test_fetch_preserves_local_upstream_tags_and_fetches_missing_objects(self):
        # 把本地同名标签改指到一个仅存在于本地的提交，验证 --fetch 绝不改写它
        local_override = git_init_commit(
            self.backend,
            {"README.md": "local experiment\n"},
            "local experiment",
        )
        git_run(self.backend, "tag", "-f", self.current, local_override)

        # 1. up_to_date 场景下带 fetch=True，不改写本地标签
        report_idle = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            fetch=True,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report_idle["status"], "up_to_date")
        self.assertEqual(
            git_run(self.backend, "rev-parse", f"refs/tags/{self.current}^{{commit}}"),
            local_override,
        )

        # 2. 远端新增仅存在于远端的 v9.0.0 提交（本地无该 commit 对象，且本地已有同名野标签 v9.0.0）
        next_tag = "v9.0.0"
        be_clone = Path(self.temp.name) / "be-pusher"
        fe_clone = Path(self.temp.name) / "fe-pusher"
        git_run(Path(self.temp.name), "clone", str(self.backend_origin), str(be_clone))
        git_run(be_clone, "config", "user.email", "test@example.com")
        git_run(be_clone, "config", "user.name", "Test User")
        (be_clone / "version.py").write_text(
            f"APP_VERSION = '{next_tag}'\nFRONTEND_VERSION = '{next_tag}'\n",
            encoding="utf-8",
        )
        git_run(be_clone, "add", "version.py")
        git_run(be_clone, "commit", "-m", f"release {next_tag}")
        remote_v9_be = git_run(be_clone, "rev-parse", "HEAD")
        git_run(be_clone, "tag", next_tag)
        git_run(be_clone, "push", "origin", f"refs/tags/{next_tag}")

        git_run(Path(self.temp.name), "clone", str(self.frontend_origin), str(fe_clone))
        git_run(fe_clone, "config", "user.email", "test@example.com")
        git_run(fe_clone, "config", "user.name", "Test User")
        (fe_clone / "package.json").write_text('{"version":"9.0.0"}\n', encoding="utf-8")
        git_run(fe_clone, "add", "package.json")
        git_run(fe_clone, "commit", "-m", f"release {next_tag}")
        remote_v9_fe = git_run(fe_clone, "rev-parse", "HEAD")
        git_run(fe_clone, "tag", next_tag)
        git_run(fe_clone, "push", "origin", f"refs/tags/{next_tag}")

        # 本地先放一个指向本地提交的同名标签 v9.0.0，确保预检按需 fetch --no-tags 后也不改写它
        git_run(self.backend, "tag", next_tag, local_override)
        report_new = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            fetch=True,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report_new["status"], "ready_for_review")
        self.assertEqual(report_new["backend"]["targetCommit"], remote_v9_be)
        self.assertEqual(report_new["frontend"]["targetCommit"], remote_v9_fe)
        self.assertEqual(
            git_run(self.backend, "rev-parse", f"refs/tags/{self.current}^{{commit}}"),
            local_override,
        )
        self.assertEqual(
            git_run(self.backend, "rev-parse", f"refs/tags/{next_tag}^{{commit}}"),
            local_override,
        )

    def test_detects_remote_stable_tag_and_repo_ref_ignores_dirty_worktree(self):
        next_tag = "v9.0.0"
        target_be_commit = git_init_commit(
            self.backend,
            {
                "version.py": f"APP_VERSION = '{next_tag}'\nFRONTEND_VERSION = '{next_tag}'\n",
                "app/api/endpoints/media.py": "# media change\n",
                "app/schemas/context.py": "# schema change\n",
            },
            f"release {next_tag}",
            tag=next_tag,
        )
        git_run(self.backend, "push", "origin", "main", "--tags")
        git_init_commit(
            self.frontend,
            {"src/api/media.ts": "// api change\n"},
            f"release {next_tag}",
            tag=next_tag,
        )
        git_run(self.frontend, "push", "origin", "main", "--tags")
        write_fake_snapshot(
            self.snaps,
            self.current,
            self.base_be_commit,
            {"/api/v1/media/search": {"get": {}}},
            {"MetaInfo": {"properties": {"title": {"type": "string"}}}},
        )
        write_fake_snapshot(
            self.snaps,
            next_tag,
            target_be_commit,
            {"/api/v1/media/search": {"get": {}}, "/api/v1/media/extra": {"get": {}}},
            {"MetaInfo": {"properties": {"title": {"type": "string"}, "variant": {"type": "string"}}}},
        )

        # 把当前工作区改脏（模拟用户切在已登记 v9.0.0 的本地分支），但用 --repo-ref main 判定
        self.bumper.bump_version(
            tag=next_tag,
            frontend_version=next_tag,
            summary="本地分支提前登记。",
            snapshots_dir=self.snaps,
            repo_root=self.repo_root,
            today_str="2026-12-07",
        )
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            repo_ref="main",
            allow_unverified_remote=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report["status"], "ready_for_review")
        self.assertEqual(report["currentVersion"], self.current)
        self.assertEqual(report["targetVersion"], next_tag)
        self.assertIn("api_endpoints", report["backend"]["sensitiveDomains"])
        self.assertIn("schemas", report["backend"]["sensitiveDomains"])
        self.assertIn("api_types", report["frontend"]["sensitiveDomains"])
        self.assertEqual(report["openapi"]["diff"]["pathsAdded"], ["/api/v1/media/extra"])
        self.assertTrue(report["remoteManifest"]["canAutoUpdateRemoteManifest"])

    def test_blocks_when_openapi_removes_path_or_frontend_tag_missing(self):
        next_tag = "v9.0.0"
        target_be_commit = git_init_commit(
            self.backend,
            {"version.py": f"APP_VERSION = '{next_tag}'\nFRONTEND_VERSION = 'v9.9.9-missing'\n"},
            f"release {next_tag}",
            tag=next_tag,
        )
        git_run(self.backend, "push", "origin", "main", "--tags")
        write_fake_snapshot(
            self.snaps,
            self.current,
            self.base_be_commit,
            {"/api/v1/a": {"get": {}}, "/api/v1/b": {"get": {}}},
            {"A": {"properties": {}}},
        )
        write_fake_snapshot(
            self.snaps,
            next_tag,
            target_be_commit,
            {"/api/v1/a": {"get": {}}},
            {"A": {"properties": {}}},
        )
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report["status"], "blocked")
        reasons = "\n".join(report["blockingReasons"])
        self.assertIn("配套前端标签解析失败", reasons)
        self.assertIn("移除了 1 条路径", reasons)

    def test_detects_moved_registered_tag_on_remote(self):
        git_init_commit(
            self.backend,
            {"README.md": "tag moved\n"},
            "retag",
        )
        git_run(self.backend, "tag", "-f", self.current)
        git_run(self.backend, "push", "origin", f"+refs/tags/{self.current}")
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(len(report["movedRegisteredTags"]), 1)
        self.assertEqual(report["movedRegisteredTags"][0]["tag"], self.current)

    def test_contract_check_exit_codes_dedup_and_baseline_pinning(self):
        zero_findings_report = """
OpenAPI 契约检查
文档: MoviePilot v3.3.2 (3.1.0)
已检查 TV 接口 114 个；同族未使用接口 200 个。

覆盖缺口 0

信息 1
- [unusedEndpoint] GET /media/x /media/x: 未使用
Test Case '-[MoviePilot_TV_Tests.UpstreamContractSnapshotTests testSnapshotAgainstCatalogAndBaseline]' passed (1.0 seconds).
Test Suite 'UpstreamContractSnapshotTests' passed at 2026-12-06 18:00:00.000.
\t Executed 1 test, with 0 failures (0 unexpected) in 1.0 (1.0) seconds
"""
        parsed_ok = self.preflight.parse_contract_check_output(zero_findings_report)
        self.assertEqual(self.preflight.evaluate_contract_check_outcome(parsed_ok, 0), ("passed", None))
        outcome_70, reason_70 = self.preflight.evaluate_contract_check_outcome(parsed_ok, 70)
        self.assertEqual(outcome_70, "error")
        self.assertIn("70", reason_70)

        duplicate_review_report = """
OpenAPI 契约检查
文档: MoviePilot v3.3.2 (3.1.0)
已检查 TV 接口 114 个；同族未使用接口 200 个。

待审查 2
- [newWritableField] GET /media/search response[].foo: 相对基线新增响应字段
- [newWritableField] GET /media/recognize response.bar: 相对基线新增响应字段

覆盖缺口 0
/tmp/UpstreamContractSnapshotTests.swift:143: error: -[MoviePilot_TV_Tests.UpstreamContractSnapshotTests testSnapshotAgainstCatalogAndBaseline] : XCTAssertFalse failed - 上游 v3.3.2 相对基线存在阻断项：
OpenAPI 契约检查
文档: MoviePilot v3.3.2 (3.1.0)
已检查 TV 接口 114 个；同族未使用接口 200 个。

待审查 2
- [newWritableField] GET /media/search response[].foo: 相对基线新增响应字段
- [newWritableField] GET /media/recognize response.bar: 相对基线新增响应字段
Test Case '-[MoviePilot_TV_Tests.UpstreamContractSnapshotTests testSnapshotAgainstCatalogAndBaseline]' failed (1.0 seconds).
Test Suite 'UpstreamContractSnapshotTests' failed at 2026-12-06 18:00:00.000.
\t Executed 1 test, with 1 failure (0 unexpected) in 1.0 (1.0) seconds
"""
        parsed_review = self.preflight.parse_contract_check_output(duplicate_review_report)
        self.assertTrue(parsed_review["parsed"])
        self.assertEqual(parsed_review["reviewCount"], 2)
        self.assertEqual(parsed_review["reviewsByKind"], {"newWritableField": 2})
        self.assertEqual(
            self.preflight.evaluate_contract_check_outcome(parsed_review, 65),
            ("review_only", None),
        )
        self.assertEqual(
            self.preflight.evaluate_contract_check_outcome(parsed_review, 70)[0],
            "error",
        )

        truncated_report = """
OpenAPI 契约检查
文档: MoviePilot v3.3.2 (3.1.0)
已检查 TV 接口 114 个；同族未使用接口 200 个。

待审查 2
- [newWritableField] GET /media/search response[].foo: 相对基线新增响应字段
Test Case '-[MoviePilot_TV_Tests.UpstreamContractSnapshotTests testSnapshotAgainstCatalogAndBaseline]' failed (1.0 seconds).
Test Suite 'UpstreamContractSnapshotTests' failed at 2026-12-06 18:00:00.000.
\t Executed 1 test, with 1 failure (0 unexpected) in 1.0 (1.0) seconds
"""
        parsed_truncated = self.preflight.parse_contract_check_output(truncated_report)
        self.assertFalse(parsed_truncated["parsed"])
        self.assertEqual(
            self.preflight.evaluate_contract_check_outcome(parsed_truncated, 65)[0],
            "error",
        )

        # 验证 _run_contract_check 显式覆盖基线并剥离遗留的 TEST_RUNNER_* 环境变量
        captured_env = {}

        def fake_run(command, cwd, env, capture_output, text):
            captured_env.update(env)
            return subprocess.CompletedProcess(command, 0, stdout=zero_findings_report, stderr="")

        snap_a = self.snaps / "openapi-v3.3.2.json"
        base_a = self.snaps / "openapi-v3.3.1.json"
        with mock.patch.dict(
            os.environ,
            {
                "MOVIEPILOT_COMPAT_UPSTREAM_BASELINE": "/stale/baseline.json",
                "TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_BASELINE": "/stale/runner-baseline.json",
                "TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT": "/stale/runner-snap.json",
            },
            clear=False,
        ):
            with mock.patch.object(self.preflight.subprocess, "run", side_effect=fake_run):
                info = self.preflight._run_contract_check(self.repo_root, snap_a, base_a, "27.2")
        self.assertTrue(info["passed"])
        self.assertEqual(captured_env["MOVIEPILOT_COMPAT_UPSTREAM_BASELINE"], str(base_a.resolve()))
        self.assertEqual(captured_env["MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT"], str(snap_a.resolve()))
        self.assertNotIn("TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_BASELINE", captured_env)
        self.assertNotIn("TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT", captured_env)

    def test_json_stdout_stays_valid_when_cold_cache_generates_snapshot(self):
        next_tag = "v9.0.0"
        target_be_commit = git_init_commit(
            self.backend,
            {"version.py": f"APP_VERSION = '{next_tag}'\nFRONTEND_VERSION = '{next_tag}'\n"},
            f"release {next_tag}",
            tag=next_tag,
        )
        git_run(self.backend, "push", "origin", "main", "--tags")
        git_init_commit(
            self.frontend,
            {"package.json": '{"version":"2.0.0"}\n'},
            f"release {next_tag}",
            tag=next_tag,
        )
        git_run(self.frontend, "push", "origin", "main", "--tags")
        write_fake_snapshot(
            self.snaps,
            self.current,
            self.base_be_commit,
            {"/api/v1/a": {"get": {}}},
            {"A": {"properties": {}}},
        )

        real_load = self.preflight._load_script

        def patched_load(name, path):
            module = real_load(name, path)
            if name == "dump_upstream_openapi":
                module.find_python = lambda source, override: Path("/fake/python")
                module.find_sites_so = lambda source, override, py: None

                def fake_generate(source, tag, python, sites_so, commit=None, log_stream=None):
                    # 模拟冷缓存向传入流和 stdout 写进度，确保不会污染 preflight --json 的 stdout
                    print(f"{tag}: generated", file=log_stream or sys.stdout)
                    write_fake_snapshot(
                        module.OUTPUT_DIR,
                        tag,
                        commit or target_be_commit,
                        {"/api/v1/a": {"get": {}}},
                        {"A": {"properties": {}}},
                    )

                module.generate = fake_generate
            return module

        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.object(self.preflight, "_load_script", side_effect=patched_load):
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = self.preflight.main(
                    [
                        "--backend", str(self.backend),
                        "--frontend", str(self.frontend),
                        "--repo-root", str(self.repo_root),
                        "--snapshots-dir", str(self.snaps),
                        "--allow-unverified-remote",
                        "--json",
                    ]
                )
        self.assertEqual(code, 0, stderr.getvalue())
        parsed = json.loads(stdout.getvalue())
        self.assertEqual(parsed["status"], "ready_for_review")
        self.assertTrue(parsed["openapi"]["generatedTarget"])
        self.assertIn("v9.0.0: generated", stderr.getvalue())

    def test_format_markdown_handles_blocked_report_without_new_tags(self):
        # 破坏 README 使无新标签时进入 blocked 状态，确认 Markdown 输出不抛 KeyError
        readme = self.repo_root / "README.md"
        readme.write_text(
            readme.read_text(encoding="utf-8").replace(self.current, "v0.0.1"),
            encoding="utf-8",
        )
        report = self.preflight.run_preflight(
            self.backend,
            self.frontend,
            repo_root=self.repo_root,
            allow_unverified_remote=True,
            skip_openapi=True,
            snapshots_dir=self.snaps,
        )
        self.assertEqual(report["status"], "blocked")
        rendered = self.preflight.format_markdown(report)
        self.assertIn("机器硬阻断", rendered)
        self.assertIn("README.md", rendered)


if __name__ == "__main__":
    unittest.main()
