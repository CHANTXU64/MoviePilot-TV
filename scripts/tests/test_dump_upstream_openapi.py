"""Exercise the upstream OpenAPI dumper offline; no network and no upstream checkout needed."""

import importlib.util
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

    def test_removed_operation_is_reported(self):
        left = {"paths": {"/api/v1/x": {"post": {}, "get": {}}}}
        right = {"paths": {"/api/v1/x": {"get": {}}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["operationsChanged"], ["POST /api/v1/x 移除"])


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


if __name__ == "__main__":
    unittest.main()
