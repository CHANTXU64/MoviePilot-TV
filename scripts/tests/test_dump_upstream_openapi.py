"""Exercise the upstream OpenAPI dumper offline; no network and no upstream checkout needed."""

import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts/dump-upstream-openapi.py"


def load_module():
    spec = importlib.util.spec_from_file_location("dump_upstream_openapi", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SignatureTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()

    def test_ignores_presentation_fields(self):
        left = {"type": "string", "description": "存储类型", "title": "Storage"}
        right = {"type": "string", "description": "存储实例 ID", "title": "Storage Id"}
        self.assertEqual(self.module.signature(left), self.module.signature(right))

    def test_detects_nullability_change(self):
        left = {"type": "string"}
        right = {"anyOf": [{"type": "string"}, {"type": "null"}]}
        self.assertNotEqual(self.module.signature(left), self.module.signature(right))

    def test_keeps_default_and_required(self):
        self.assertNotEqual(
            self.module.signature({"default": "local"}),
            self.module.signature({"default": "auto"}),
        )
        self.assertNotEqual(
            self.module.signature({"required": ["id"]}),
            self.module.signature({"required": []}),
        )


class DiffTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()
        self.left = {
            "paths": {"/api/v1/storage/options": {"get": {"responses": {}}}},
            "components": {
                "schemas": {
                    "StorageOption": {"properties": {"type": {"type": "string"}}},
                    "FileItem-Input": {"properties": {"storage": {"type": "string"}}},
                }
            },
        }

    def test_reports_added_path_and_schema(self):
        right = {
            "paths": {
                "/api/v1/storage/options": {"get": {"responses": {}}},
                "/api/v1/storage/instances": {"get": {"responses": {}}},
            },
            "components": {
                "schemas": {
                    "StorageOption": {"properties": {"type": {"type": "string"}}},
                    "FileItem-Input": {"properties": {"storage": {"type": "string"}}},
                    "StorageInstanceSettings": {"properties": {}},
                }
            },
        }
        report = self.module.diff_snapshots(self.left, right)
        self.assertEqual(report["pathsAdded"], ["/api/v1/storage/instances"])
        self.assertEqual(report["schemasAdded"], ["StorageInstanceSettings"])
        self.assertEqual(report["schemasChanged"], [])
        self.assertTrue(self.module.has_differences(report))

    def test_description_only_change_is_not_reported(self):
        right = {
            "paths": self.left["paths"],
            "components": {
                "schemas": {
                    "StorageOption": {
                        "properties": {
                            "type": {"type": "string", "description": "存储类型标识"}
                        }
                    },
                    "FileItem-Input": self.left["components"]["schemas"]["FileItem-Input"],
                }
            },
        }
        report = self.module.diff_snapshots(self.left, right)
        self.assertEqual(report["schemasChanged"], [])
        self.assertFalse(self.module.has_differences(report))

    def test_type_change_is_reported(self):
        right = {
            "paths": self.left["paths"],
            "components": {
                "schemas": {
                    "StorageOption": self.left["components"]["schemas"]["StorageOption"],
                    "FileItem-Input": {
                        "properties": {
                            "storage": {
                                "anyOf": [{"type": "string"}, {"type": "null"}]
                            }
                        }
                    },
                }
            },
        }
        report = self.module.diff_snapshots(self.left, right)
        self.assertEqual(report["schemasChanged"], ["FileItem-Input"])

    def test_filter_limits_reporting(self):
        right = {
            "paths": {"/api/v1/mcp/keys": {"get": {}}},
            "components": {"schemas": {"McpApiKeyInfo": {"properties": {}}}},
        }
        filtered = self.module.diff_snapshots(self.left, right, "storage")
        self.assertEqual(filtered["pathsAdded"], [])
        self.assertEqual(filtered["schemasAdded"], [])
        unfiltered = self.module.diff_snapshots(self.left, right)
        self.assertEqual(unfiltered["pathsAdded"], ["/api/v1/mcp/keys"])

    def test_property_named_content_only_changing_description_is_ignored(self):
        left = {
            "paths": {},
            "components": {"schemas": {"AnthropicMessage": {"properties": {
                "content": {"$ref": "#/components/schemas/JsonData-Input"},
            }}}},
        }
        right = {
            "paths": {},
            "components": {"schemas": {"AnthropicMessage": {"properties": {
                "content": {
                    "$ref": "#/components/schemas/JsonData-Input",
                    "description": "消息内容",
                },
            }}}},
        }
        self.assertEqual(self.module.diff_snapshots(left, right)["schemasChanged"], [])

    def test_default_value_inside_schema_is_compared_verbatim(self):
        left = {"paths": {}, "components": {"schemas": {
            "A": {"properties": {"x": {"type": "object", "default": {"title": "旧"}}}},
        }}}
        right = {"paths": {}, "components": {"schemas": {
            "A": {"properties": {"x": {"type": "object", "default": {"title": "新"}}}},
        }}}
        self.assertEqual(self.module.diff_snapshots(left, right)["schemasChanged"], ["A"])

    def test_security_scheme_change_is_reported(self):
        left = {
            "paths": {"/a": {"get": {}}},
            "components": {"schemas": {}, "securitySchemes": {
                "HTTPBearer": {"type": "http", "scheme": "bearer"},
            }},
        }
        right = {
            "paths": {"/a": {"get": {}}},
            "components": {"schemas": {}, "securitySchemes": {
                "HTTPBearer": {"type": "apiKey", "in": "header", "name": "Authorization"},
            }},
        }
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["componentsChanged"], ["securitySchemes/HTTPBearer 变化"])
        self.assertTrue(self.module.has_differences(report))

    def test_top_level_security_change_is_reported(self):
        left = {"paths": {"/a": {"get": {}}}, "security": [{"HTTPBearer": []}], "components": {"schemas": {}}}
        right = {"paths": {"/a": {"get": {}}}, "security": [], "components": {"schemas": {}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["securityChanged"], ["顶层 security 变化"])
        filtered = self.module.diff_snapshots(left, right, "storage")
        self.assertEqual(filtered["securityChanged"], [])

    def test_path_item_presentation_keys_are_ignored(self):
        left = {"paths": {"/api/v1/a": {"description": "旧路径说明", "summary": "旧摘要", "get": {}}}}
        right = {"paths": {"/api/v1/a": {"description": "新路径说明", "summary": "新摘要", "get": {}}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["operationsChanged"], [])
        self.assertFalse(self.module.has_differences(report))

    def test_boolean_default_changing_to_number_is_reported(self):
        def document(value):
            return {
                "paths": {},
                "components": {"schemas": {"A": {"properties": {
                    "x": {"type": "boolean", "default": value},
                }}}},
            }

        self.assertEqual(self.module.diff_snapshots(document(False), document(0))["schemasChanged"], ["A"])
        self.assertEqual(self.module.diff_snapshots(document(True), document(1))["schemasChanged"], ["A"])
        self.assertEqual(self.module.diff_snapshots(document(False), document(False))["schemasChanged"], [])

    def test_operation_id_is_not_a_contract_change(self):
        left = {"paths": {"/a": {"get": {"operationId": "a_get"}}}}
        right = {"paths": {"/a": {"get": {"operationId": "a_head"}}}}
        self.assertEqual(self.module.diff_snapshots(left, right)["operationsChanged"], [])

    def test_parameter_description_is_ignored(self):
        left = {
            "paths": {"/a": {"get": {"parameters": [
                {"name": "page", "description": "旧说明", "schema": {"type": "integer"}},
            ]}}},
        }
        right = {
            "paths": {"/a": {"get": {"parameters": [
                {"name": "page", "description": "新说明", "schema": {"type": "integer"}},
            ]}}},
        }
        self.assertEqual(self.module.diff_snapshots(left, right)["operationsChanged"], [])

    def test_property_named_title_is_compared(self):
        left = {
            "paths": {},
            "components": {"schemas": {"TransferHistory-Output": {
                "properties": {"title": {"type": "string"}},
            }}},
        }
        right = {
            "paths": {},
            "components": {"schemas": {"TransferHistory-Output": {
                "properties": {"title": {"type": "integer"}},
            }}},
        }
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["schemasChanged"], ["TransferHistory-Output"])

    def test_schema_level_description_is_still_ignored(self):
        left = {"paths": {}, "components": {"schemas": {"A": {"description": "旧", "type": "object"}}}}
        right = {"paths": {}, "components": {"schemas": {"A": {"description": "新", "type": "object"}}}}
        self.assertEqual(self.module.diff_snapshots(left, right)["schemasChanged"], [])

    def test_deprecated_is_a_semantic_change(self):
        left = {"paths": {"/api/v1/message/web": {"get": {}}}, "components": {"schemas": {}}}
        right = {
            "paths": {"/api/v1/message/web": {"get": {"deprecated": True}}},
            "components": {"schemas": {}},
        }
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["operationsChanged"], ["GET /api/v1/message/web 变化"])

    def test_method_added_on_existing_path_is_reported(self):
        left = {"paths": {"/api/v1/history/transfer": {"get": {}}}}
        right = {"paths": {"/api/v1/history/transfer": {"get": {}, "post": {}}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["operationsChanged"], ["POST /api/v1/history/transfer 新增"])
        self.assertTrue(self.module.has_differences(report))

    def test_removed_operation_is_reported(self):
        left = {"paths": {"/api/v1/x": {"post": {}, "get": {}}}}
        right = {"paths": {"/api/v1/x": {"get": {}}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["operationsChanged"], ["POST /api/v1/x 移除"])


class CliTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.module.OUTPUT_DIR = Path(self.directory.name)

    def write_snapshot(self, tag, paths, schemas, components=None, commit="0123456789abcdef"):
        document = {
            "info": {"version": tag},
            "paths": paths,
            "components": {"schemas": schemas, **(components or {})},
        }
        payload = json.dumps(document, ensure_ascii=False).encode("utf-8")
        target = Path(self.directory.name) / f"openapi-{tag}.json"
        target.write_bytes(payload)
        provenance = {
            "tag": tag,
            "commit": commit,
            "appVersion": tag,
            "pathCount": len(paths),
            "schemaCount": len(schemas),
            "sha256": hashlib.sha256(payload).hexdigest(),
        }
        (Path(self.directory.name) / f"provenance-{tag}.json").write_text(
            json.dumps(provenance), encoding="utf-8"
        )

    def run_cli(self, argv):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = self.module.main(argv)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_write_manifest_lists_snapshots_without_upstream(self):
        self.write_snapshot("v3.2.9", {"/a": {}}, {"A": {}}, commit="aaaa1111")
        self.write_snapshot("v3.3.0", {"/a": {}, "/b": {}}, {"A": {}}, commit="bbbb2222")
        target = Path(self.directory.name) / "manifest.json"
        code, stdout, stderr = self.run_cli(
            ["--write-manifest", str(target), "--source", "/nonexistent/upstream"])
        self.assertEqual(code, 0, stderr)
        manifest = json.loads(target.read_text(encoding="utf-8"))
        self.assertEqual([item["tag"] for item in manifest["versions"]], ["v3.2.9", "v3.3.0"])
        self.assertEqual(manifest["versions"][0]["commit"], "aaaa1111")
        self.assertEqual(manifest["versions"][1]["pathCount"], 2)
        self.assertEqual(manifest["versions"][1]["schemaCount"], 1)
        self.assertTrue(manifest["versions"][0]["sha256"])
        self.assertIn("清单已写出", stdout)

    def test_write_manifest_rejects_missing_provenance(self):
        self.write_snapshot("v3.2.9", {"/a": {}}, {"A": {}})
        (Path(self.directory.name) / "openapi-v3.3.0.json").write_text(
            json.dumps({"info": {"version": "v3.3.0"}, "paths": {"/a": {}}, "components": {"schemas": {"A": {}}}}),
            encoding="utf-8",
        )
        target = Path(self.directory.name) / "manifest.json"
        code, _, stderr = self.run_cli(["--write-manifest", str(target)])
        self.assertEqual(code, 2)
        self.assertIn("provenance-v3.3.0.json", stderr)
        self.assertFalse(target.exists())

    def test_write_manifest_rejects_tampered_snapshot(self):
        self.write_snapshot("v3.3.0", {"/a": {}}, {"A": {}})
        (Path(self.directory.name) / "openapi-v3.3.0.json").write_text(
            json.dumps({"info": {"version": "v3.3.0"}, "paths": {"/tampered": {}}, "components": {"schemas": {"A": {}}}}),
            encoding="utf-8",
        )
        target = Path(self.directory.name) / "manifest.json"
        code, _, stderr = self.run_cli(["--write-manifest", str(target)])
        self.assertEqual(code, 2)
        self.assertIn("sha256", stderr)
        self.assertFalse(target.exists())

    def test_write_manifest_rejects_missing_commit(self):
        self.write_snapshot("v3.3.0", {"/a": {}}, {"A": {}}, commit="")
        target = Path(self.directory.name) / "manifest.json"
        code, _, stderr = self.run_cli(["--write-manifest", str(target)])
        self.assertEqual(code, 2)
        self.assertIn("commit", stderr)
        self.assertFalse(target.exists())

    def test_write_manifest_conflicts_with_tag_and_diff(self):
        for argv in (
            ["--write-manifest", "--tag", "v3.3.0"],
            ["--write-manifest", "--diff", "v1", "v2"],
            ["--write-manifest", "--list-tags"],
            ["--write-baseline", "v3.3.0", "--tag", "v3.3.0"],
            ["--write-baseline", "v3.3.0", "--write-manifest"],
        ):
            with contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as context:
                    self.module.main(argv)
            self.assertEqual(context.exception.code, 2, argv)

    def test_write_baseline_writes_compact_json_after_validation(self):
        self.write_snapshot("v3.3.1", {"/api/v1/a": {"get": {}}}, {"A": {"type": "object"}})
        target = Path(self.directory.name) / "baseline.json"
        code, stdout, stderr = self.run_cli(
            ["--write-baseline", "v3.3.1", "--baseline-output", str(target), "--source", "/nonexistent"]
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("基线已写出", stdout)
        raw = target.read_text(encoding="utf-8")
        self.assertNotIn("\n", raw)
        self.assertNotIn(": ", raw)
        self.assertEqual(json.loads(raw)["info"]["version"], "v3.3.1")

    def test_write_baseline_rejects_tampered_snapshot(self):
        self.write_snapshot("v3.3.1", {"/api/v1/a": {"get": {}}}, {"A": {"type": "object"}})
        (Path(self.directory.name) / "openapi-v3.3.1.json").write_text(
            json.dumps({"info": {"version": "v3.3.1"}, "paths": {"/tampered": {}}, "components": {"schemas": {"A": {}}}}),
            encoding="utf-8",
        )
        target = Path(self.directory.name) / "baseline.json"
        code, _, stderr = self.run_cli(
            ["--write-baseline", "v3.3.1", "--baseline-output", str(target), "--source", "/nonexistent"]
        )
        self.assertEqual(code, 2)
        self.assertIn("sha256", stderr)
        self.assertFalse(target.exists())

    def test_non_object_json_exits_two_without_attribute_error(self):
        # provenance 为数组而非对象
        (Path(self.directory.name) / "openapi-v1.json").write_text("{}", encoding="utf-8")
        (Path(self.directory.name) / "provenance-v1.json").write_text("[]", encoding="utf-8")
        code, _, stderr = self.run_cli(["--diff", "v1", "v1", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("JSON 对象", stderr)

        # 快照顶层为数组
        payload = b"[]"
        (Path(self.directory.name) / "openapi-v2.json").write_bytes(payload)
        (Path(self.directory.name) / "provenance-v2.json").write_text(
            json.dumps({"tag": "v2", "appVersion": "v2", "sha256": hashlib.sha256(payload).hexdigest()}),
            encoding="utf-8",
        )
        code, _, stderr = self.run_cli(["--diff", "v2", "v2", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("JSON 对象", stderr)

        # components 为数组
        payload = json.dumps({"info": {"version": "v3"}, "paths": {"/a": {}}, "components": []}).encode("utf-8")
        (Path(self.directory.name) / "openapi-v3.json").write_bytes(payload)
        (Path(self.directory.name) / "provenance-v3.json").write_text(
            json.dumps({"tag": "v3", "appVersion": "v3", "sha256": hashlib.sha256(payload).hexdigest()}),
            encoding="utf-8",
        )
        code, _, stderr = self.run_cli(["--diff", "v3", "v3", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("components", stderr)

    def test_version_sort_orders_hotfix_after_release(self):
        self.assertEqual(
            sorted(["v3.2.10", "v3.2.9-1", "v3.2.9"], key=self.module.version_sort_key),
            ["v3.2.9", "v3.2.9-1", "v3.2.10"],
        )

    def test_missing_snapshot_exits_two(self):
        code, _, stderr = self.run_cli(["--diff", "v1", "v2", "--source", "/nonexistent/upstream"])
        self.assertEqual(code, 2)
        self.assertIn("缺少快照", stderr)

    def test_diff_does_not_require_upstream_checkout(self):
        self.write_snapshot("v1", {"/a": {}}, {"A": {"properties": {}}})
        self.write_snapshot("v2", {"/a": {}}, {"A": {"properties": {}}})
        code, stdout, stderr = self.run_cli(
            ["--diff", "v1", "v2", "--source", "/nonexistent/upstream"]
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("无结构差异", stdout)

    def test_diff_and_fail_on_difference_exit_codes(self):
        self.write_snapshot("v1", {"/a": {}}, {"A": {"properties": {}}})
        self.write_snapshot("v2", {"/a": {}, "/b": {}}, {"A": {"properties": {}}})
        self.assertEqual(self.run_cli(["--diff", "v1", "v2", "--source", "/nonexistent"])[0], 0)
        self.assertEqual(
            self.run_cli(["--diff", "v1", "v2", "--fail-on-difference", "--source", "/nonexistent"])[0],
            1,
        )

    def test_invalid_tag_is_rejected_for_diff(self):
        code, _, stderr = self.run_cli(
            ["--diff", "../escape", "v2", "--source", "/nonexistent"]
        )
        self.assertEqual(code, 2)
        self.assertIn("不支持的 tag 名", stderr)

    def test_list_tags_conflicts_with_tag(self):
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as context:
                self.module.main(["--list-tags", "--tag", "v3.3.0"])
        self.assertEqual(context.exception.code, 2)

    def test_snapshot_without_provenance_is_rejected(self):
        document = {"info": {"version": "v1"}, "paths": {"/a": {}}, "components": {"schemas": {}}}
        (Path(self.directory.name) / "openapi-v1.json").write_text(
            json.dumps(document), encoding="utf-8"
        )
        code, _, stderr = self.run_cli(["--diff", "v1", "v1", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("provenance", stderr)

    def test_tampered_snapshot_is_rejected(self):
        self.write_snapshot("v1", {"/a": {}}, {"A": {}})
        target = Path(self.directory.name) / "openapi-v1.json"
        target.write_text(
            json.dumps({"info": {"version": "v1"}, "paths": {"/b": {}}, "components": {"schemas": {}}}),
            encoding="utf-8",
        )
        code, _, stderr = self.run_cli(["--diff", "v1", "v1", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("sha256", stderr)

    def test_empty_snapshot_is_rejected(self):
        payload = b"{}"
        target = Path(self.directory.name) / "openapi-v1.json"
        target.write_bytes(payload)
        (Path(self.directory.name) / "provenance-v1.json").write_text(
            json.dumps({"tag": "v1", "appVersion": "v1", "sha256": hashlib.sha256(payload).hexdigest()}),
            encoding="utf-8",
        )
        code, _, stderr = self.run_cli(["--diff", "v1", "v1", "--source", "/nonexistent"])
        self.assertEqual(code, 2)
        self.assertIn("paths", stderr)

    def test_diff_and_tag_together_is_usage_error(self):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as context:
                self.module.main(["--diff", "v1", "v2", "--tag", "v3.3.0"])
        self.assertEqual(context.exception.code, 2)


class SpecValidationTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()

    def test_reads_app_version(self):
        with tempfile.TemporaryDirectory() as directory:
            tree = Path(directory)
            (tree / "version.py").write_text(
                '"""doc"""\nAPP_VERSION = \'v3.3.0\'\nFRONTEND_VERSION = \'v3.3.0\'\n',
                encoding="utf-8",
            )
            self.assertEqual(self.module.read_app_version(tree), "v3.3.0")

    def test_read_app_version_ignores_prefixed_names_and_comments(self):
        with tempfile.TemporaryDirectory() as directory:
            tree = Path(directory)
            (tree / "version.py").write_text(
                "APP_VERSION_MAJOR = 'v9.9.9'\nAPP_VERSION = 'v3.3.0'  # 发布版本\n",
                encoding="utf-8",
            )
            self.assertEqual(self.module.read_app_version(tree), "v3.3.0")

    def test_missing_version_file_returns_none(self):
        with tempfile.TemporaryDirectory() as directory:
            self.assertIsNone(self.module.read_app_version(Path(directory)))

    def test_rejects_version_mismatch(self):
        spec = {
            "info": {"version": "v3.2.18"},
            "paths": {"/a": {}},
            "components": {"schemas": {"A": {}}},
        }
        with self.assertRaises(self.module.DumpError):
            self.module.validate_spec(spec, "v3.3.0")

    def test_rejects_document_without_paths(self):
        spec = {"info": {"version": "v3.3.0"}, "paths": {}, "components": {"schemas": {"A": {}}}}
        with self.assertRaises(self.module.DumpError):
            self.module.validate_spec(spec, "v3.3.0")

    def test_parse_version_py_reads_app_and_frontend_versions(self):
        info = self.module.parse_version_py(
            "APP_VERSION = 'v3.3.1'\nFRONTEND_VERSION = 'v3.3.1'\n"
        )
        self.assertEqual(info, {"appVersion": "v3.3.1", "frontendVersion": "v3.3.1"})

    def test_parse_stable_version_matches_swift_rules(self):
        self.assertEqual(self.module.parse_stable_version("v3.3.1"), (3, 3, 1, 0))
        self.assertEqual(self.module.parse_stable_version(" V3.0.10-1 \n"), (3, 0, 10, 1))
        self.assertLess(
            self.module.parse_stable_version("v3.0.10"),
            self.module.parse_stable_version("v3.0.10-1"),
        )
        for bad in (
            None, "", "v3.0", "v3.0.10-beta", "v3.0.10-rc.1", "v3.0.10-0",
            "v3.0.10-01", "v03.0.10", "v3.0.10+build", "v３.0.10",
        ):
            self.assertIsNone(self.module.parse_stable_version(bad), repr(bad))

    def test_isolated_dump_env_drops_host_secrets_and_isolates_home(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as directory:
            staging = Path(directory)
            fake_python = staging / ".venv" / "bin" / "python"
            fake_python.parent.mkdir(parents=True)
            (staging / ".venv" / "pyvenv.cfg").write_text("", encoding="utf-8")
            with mock.patch.dict(
                os.environ,
                {"GH_TOKEN": "secret-token", "API_DOCS_ENABLE": "true", "CUSTOM_SECRET": "xyz"},
                clear=False,
            ):
                env = self.module.isolated_dump_env(staging, fake_python)
            self.assertNotIn("GH_TOKEN", env)
            self.assertNotIn("API_DOCS_ENABLE", env)
            self.assertNotIn("CUSTOM_SECRET", env)
            self.assertEqual(env["PYTHONHASHSEED"], "0")
            self.assertEqual(env["HOME"], str(staging / "home"))
            self.assertEqual(env["TMPDIR"], str(staging / "tmp"))
            self.assertEqual(env["CONFIG_DIR"], str(staging / "config"))
            self.assertEqual(env["VIRTUAL_ENV"], str(staging / ".venv"))


if __name__ == "__main__":
    unittest.main()
