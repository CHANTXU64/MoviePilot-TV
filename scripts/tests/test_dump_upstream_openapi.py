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

    def test_removed_schema_reports_direct_and_transitive_refs_with_cycles(self):
        left = {
            "paths": {
                "/api/v1/message/webpush/subscribe": {
                    "post": {
                        "requestBody": {
                            "content": {
                                "application/json": {
                                    "schema": {"$ref": "#/components/schemas/Subscription"}
                                }
                            }
                        }
                    }
                },
                "/api/v1/media/detail": {
                    "parameters": [
                        {"name": "q", "schema": {"$ref": "#/components/schemas/PathParamModel"}}
                    ],
                    "get": {
                        "responses": {
                            "200": {"$ref": "#/components/responses/WrappedResponse"}
                        }
                    },
                },
            },
            "components": {
                "responses": {
                    "WrappedResponse": {
                        "content": {
                            "application/json": {
                                "schema": {"$ref": "#/components/schemas/CycleA"}
                            }
                        }
                    }
                },
                "schemas": {
                    "Subscription": {"type": "object", "properties": {"endpoint": {"type": "string"}}},
                    "CycleA": {
                        "type": "object",
                        "properties": {
                            "self": {"$ref": "#/components/schemas/CycleA"},
                            "next": {"$ref": "#/components/schemas/CycleB"},
                        },
                    },
                    "CycleB": {
                        "type": "object",
                        "properties": {
                            "back": {"$ref": "#/components/schemas/CycleA"},
                            "leaf": {"$ref": "#/components/schemas/DeepLeaf"},
                        },
                    },
                    "DeepLeaf": {"type": "object", "properties": {"$ref": {"type": "string"}}},
                    "PathParamModel": {"type": "string"},
                    "OrphanModel": {"type": "object"},
                },
            },
        }
        right = {
            "paths": left["paths"],
            "components": {
                "responses": left["components"]["responses"],
                "schemas": {
                    "CycleA": left["components"]["schemas"]["CycleA"],
                    "CycleB": left["components"]["schemas"]["CycleB"],
                },
            },
        }
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(
            report["schemasRemoved"],
            ["DeepLeaf", "OrphanModel", "PathParamModel", "Subscription"],
        )
        self.assertEqual(
            report["schemasRemovedRefs"],
            {
                "DeepLeaf": ["GET /api/v1/media/detail"],
                "OrphanModel": [],
                "PathParamModel": ["GET /api/v1/media/detail"],
                "Subscription": ["POST /api/v1/message/webpush/subscribe"],
            },
        )
        # 即使按 schema 名过滤，引用路径仍来自完整旧基线，不因路径不含过滤词而漏报。
        filtered = self.module.diff_snapshots(left, right, name_filter="deepleaf")
        self.assertEqual(filtered["schemasRemoved"], ["DeepLeaf"])
        self.assertEqual(filtered["schemasRemovedRefs"], {"DeepLeaf": ["GET /api/v1/media/detail"]})

        # print_report 展示每个被删 schema 的旧基线引用路径
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.module.print_report(report)
        rendered = output.getvalue()
        self.assertIn(
            "Subscription（旧基线引用：POST /api/v1/message/webpush/subscribe）", rendered
        )
        self.assertIn("DeepLeaf（旧基线引用：GET /api/v1/media/detail）", rendered)
        self.assertIn("OrphanModel（旧基线引用：无路径引用）", rendered)

    def test_parse_component_ref_unescapes_json_pointer_tokens(self):
        self.assertEqual(
            self.module.parse_component_ref("#/components/schemas/Foo~1Bar~0Baz"),
            ("schemas", "Foo/Bar~Baz"),
        )
        self.assertIsNone(self.module.parse_component_ref("#/paths/a"))
        self.assertIsNone(self.module.parse_component_ref({"type": "string"}))

    def test_removed_schema_traces_request_bodies_webhooks_path_items_paths_defs_and_escaped_names(self):
        left = {
            "paths": {
                "/api/v1/submit": {
                    "post": {
                        "requestBody": {"$ref": "#/components/requestBodies/SubmitBody"},
                    }
                },
                "/api/v1/alias": {
                    "get": {
                        "responses": {
                            "200": {"$ref": "#/paths/~1api~1v1~1submit/post/requestBody"}
                        }
                    }
                },
                "/api/v1/mcp": {
                    "post": {
                        "requestBody": {
                            "content": {
                                "application/json": {
                                    "schema": {
                                        "$defs": {
                                            "LocalNode": {
                                                "type": "object",
                                                "properties": {
                                                    "self": {"$ref": "#/$defs/LocalNode"},
                                                    "escaped": {
                                                        "$ref": "#/components/schemas/Foo~1Bar~0Baz"
                                                    },
                                                },
                                            }
                                        },
                                        "anyOf": [{"$ref": "#/$defs/LocalNode"}],
                                    }
                                }
                            }
                        }
                    }
                },
            },
            "webhooks": {
                "directEvent": {
                    "parameters": [
                        {
                            "name": "id",
                            "in": "query",
                            "schema": {"$ref": "#/components/schemas/WebhookParamModel"},
                        }
                    ],
                    "post": {
                        "requestBody": {
                            "content": {
                                "application/json": {
                                    "schema": {"$ref": "#/components/schemas/WebhookBodyModel"}
                                }
                            }
                        }
                    },
                },
                "refEvent": {"$ref": "#/components/pathItems/SharedWebhookItem"},
            },
            "components": {
                "requestBodies": {
                    "SubmitBody": {
                        "content": {
                            "application/json": {
                                "schema": {"$ref": "#/components/schemas/BodyModel"}
                            }
                        }
                    }
                },
                "pathItems": {
                    "SharedWebhookItem": {
                        "parameters": [
                            {
                                "name": "token",
                                "in": "header",
                                "schema": {"$ref": "#/components/schemas/PathItemParamModel"},
                            }
                        ],
                        "post": {
                            "requestBody": {
                                "content": {
                                    "application/json": {
                                        "schema": {
                                            "$ref": "#/components/schemas/PathItemBodyModel"
                                        }
                                    }
                                }
                            }
                        },
                    }
                },
                "schemas": {
                    "BodyModel": {"type": "object"},
                    "Foo/Bar~Baz": {"type": "object"},
                    "WebhookParamModel": {"type": "string"},
                    "WebhookBodyModel": {"type": "object"},
                    "PathItemParamModel": {"type": "string"},
                    "PathItemBodyModel": {"type": "object"},
                },
            },
        }
        right = {
            "paths": left["paths"],
            "webhooks": left["webhooks"],
            "components": {
                "requestBodies": left["components"]["requestBodies"],
                "pathItems": left["components"]["pathItems"],
                "schemas": {},
            },
        }
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["schemasRemovedUnresolvedRefs"], [])
        self.assertEqual(
            report["schemasRemovedRefs"],
            {
                "BodyModel": ["GET /api/v1/alias", "POST /api/v1/submit"],
                "Foo/Bar~Baz": ["POST /api/v1/mcp"],
                "PathItemBodyModel": ["WEBHOOK POST refEvent"],
                "PathItemParamModel": ["WEBHOOK POST refEvent"],
                "WebhookBodyModel": ["WEBHOOK POST directEvent"],
                "WebhookParamModel": ["WEBHOOK POST directEvent"],
            },
        )

    def test_removed_schema_reports_unresolved_refs_instead_of_claiming_zero_refs(self):
        left = {
            "paths": {
                "/api/v1/external": {
                    "post": {
                        "requestBody": {"$ref": "external.yaml#/components/requestBodies/Ext"}
                    }
                }
            },
            "components": {
                "schemas": {
                    "MaybeUsed": {"type": "object"},
                }
            },
        }
        right = {"paths": left["paths"], "components": {"schemas": {}}}
        report = self.module.diff_snapshots(left, right)
        self.assertEqual(report["schemasRemoved"], ["MaybeUsed"])
        self.assertEqual(report["schemasRemovedRefs"], {"MaybeUsed": []})
        self.assertEqual(
            report["schemasRemovedUnresolvedRefs"],
            ["external.yaml#/components/requestBodies/Ext"],
        )
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.module.print_report(report)
        rendered = output.getvalue()
        self.assertNotIn("无路径引用", rendered)
        self.assertIn("分析不完整", rendered)
        self.assertIn("external.yaml#/components/requestBodies/Ext", rendered)

    def test_removed_schema_distinguishes_business_field_names_from_schema_value_keywords(self):
        left = {
            "paths": {
                "/api/v1/items": {
                    "get": {
                        "responses": {
                            "200": {
                                "content": {
                                    "application/json": {
                                        "schema": {"$ref": "#/components/schemas/Holder"}
                                    }
                                }
                            },
                            "default": {
                                "content": {
                                    "application/json": {
                                        "schema": {"$ref": "#/components/schemas/DefaultErrorModel"}
                                    }
                                }
                            },
                        }
                    }
                }
            },
            "components": {
                "schemas": {
                    "Holder": {
                        "type": "object",
                        "properties": {
                            "default": {"$ref": "#/components/schemas/DefaultPropModel"},
                            "examples": {"$ref": "#/components/schemas/ExamplesPropModel"},
                            "literal": {
                                "type": "object",
                                "default": {"$ref": "#/components/schemas/LiteralOnlyModel"},
                                "examples": [{"$ref": "fake-external.yaml#/Ignored"}],
                            },
                        },
                    },
                    "DefaultPropModel": {"type": "string"},
                    "ExamplesPropModel": {"type": "string"},
                    "DefaultErrorModel": {"type": "object"},
                    "LiteralOnlyModel": {"type": "object"},
                }
            },
        }
        right = {
            "paths": left["paths"],
            "components": {"schemas": {"Holder": left["components"]["schemas"]["Holder"]}},
        }
        report = self.module.diff_snapshots(left, right)
        # properties.default / properties.examples / responses.default 里的真实 $ref 必须命中
        # Schema 关键字 default / examples 中的字面数据伪 $ref 不应命中，也不应误报未解析 $ref
        self.assertEqual(report["schemasRemovedUnresolvedRefs"], [])
        self.assertEqual(
            report["schemasRemovedRefs"],
            {
                "DefaultErrorModel": ["GET /api/v1/items"],
                "DefaultPropModel": ["GET /api/v1/items"],
                "ExamplesPropModel": ["GET /api/v1/items"],
                "LiteralOnlyModel": [],
            },
        )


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
        ):
            with contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as context:
                    self.module.main(argv)
            self.assertEqual(context.exception.code, 2, argv)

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

    def write_baseline(self, name, document):
        path = Path(self.directory.name) / name
        path.write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")
        return path

    def test_diff_baseline_compares_against_baseline_file_without_upstream(self):
        baseline = self.write_baseline(
            "baseline.json",
            {
                "info": {"version": "v3.3.1"},
                "paths": {"/api/v1/a": {"get": {}}},
                "components": {"schemas": {"A": {"properties": {}}}},
            },
        )
        self.write_snapshot(
            "v3.3.2",
            {"/api/v1/a": {"get": {}}, "/api/v1/b": {"get": {}}},
            {"A": {"properties": {}}, "B": {"properties": {}}},
        )
        code, stdout, stderr = self.run_cli(
            [
                "--diff-baseline",
                "v3.3.2",
                "--baseline",
                str(baseline),
                "--source",
                "/nonexistent/upstream",
            ]
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("v3.3.1 (baseline) -> v3.3.2", stdout)
        self.assertIn("/api/v1/b", stdout)
        self.assertEqual(
            self.run_cli(
                [
                    "--diff-baseline",
                    "v3.3.2",
                    "--baseline",
                    str(baseline),
                    "--fail-on-difference",
                    "--source",
                    "/nonexistent/upstream",
                ]
            )[0],
            1,
        )
        # 过滤后无匹配变化时返回 0
        code, stdout, stderr = self.run_cli(
            [
                "--diff-baseline",
                "v3.3.2",
                "--baseline",
                str(baseline),
                "--filter",
                "storage",
                "--fail-on-difference",
                "--source",
                "/nonexistent/upstream",
            ]
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("无结构差异", stdout)

    def test_diff_baseline_uses_default_baseline(self):
        baseline = self.write_baseline(
            "default-baseline.json",
            {
                "info": {"version": "v3.3.1"},
                "paths": {"/api/v1/a": {"get": {}}},
                "components": {"schemas": {"A": {"properties": {}}}},
            },
        )
        self.module.DEFAULT_BASELINE = baseline
        self.write_snapshot("v3.3.2", {"/api/v1/a": {"get": {}}}, {"A": {"properties": {}}})
        code, stdout, stderr = self.run_cli(
            ["--diff-baseline", "v3.3.2", "--source", "/nonexistent/upstream"]
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("v3.3.1 (baseline) -> v3.3.2", stdout)
        self.assertIn("无结构差异", stdout)

    def test_lite_tag_uses_its_own_baseline_unless_explicitly_overridden(self):
        paths = {"/api/v1/shared": {"get": {}}}
        schemas = {"A": {"properties": {}}}
        self.module.DEFAULT_BASELINE = self.write_baseline(
            "openapi-baseline.json",
            {"info": {"version": "v3.4.0"}, "paths": {"/api/v1/only-standard": {}}, "components": {"schemas": schemas}},
        )
        self.write_baseline(
            "openapi-lite-baseline.json",
            {"info": {"version": "v3.4.0"}, "paths": paths, "components": {"schemas": schemas}},
        )
        self.write_snapshot("lite-v3.4.0", paths, schemas)
        args = ["--diff-baseline", "lite-v3.4.0", "--fail-on-difference"]
        code, stdout, stderr = self.run_cli(args)
        self.assertEqual(code, 0, stderr)
        self.assertIn("无结构差异", stdout)
        code, stdout, stderr = self.run_cli(args + ["--baseline", str(self.module.DEFAULT_BASELINE)])
        self.assertEqual(code, 1, stderr)
        self.assertIn("/api/v1/only-standard", stdout)
        tags = ["lite-v3.4.10", "v3.4.0", "lite-v3.4.2"]
        self.assertEqual(sorted(tags, key=self.module.version_sort_key), ["v3.4.0", "lite-v3.4.2", "lite-v3.4.10"])

    def test_diff_baseline_rejects_invalid_baseline_and_untrusted_target(self):
        self.write_snapshot("v3.3.2", {"/api/v1/a": {}}, {"A": {}})

        # 基线不存在 / 为空路径
        code, _, stderr = self.run_cli(
            ["--diff-baseline", "v3.3.2", "--baseline", str(Path(self.directory.name) / "missing.json")]
        )
        self.assertEqual(code, 2)
        self.assertIn("基线快照不存在", stderr)

        code, _, stderr = self.run_cli(["--diff-baseline", "v3.3.2", "--baseline", "   "])
        self.assertEqual(code, 2)
        self.assertIn("不能为空", stderr)

        # 基线缺少有效 info.version
        no_version = self.write_baseline(
            "no-version.json",
            {"info": {"version": "  "}, "paths": {"/a": {}}, "components": {"schemas": {"A": {}}}},
        )
        code, _, stderr = self.run_cli(["--diff-baseline", "v3.3.2", "--baseline", str(no_version)])
        self.assertEqual(code, 2)
        self.assertIn("info.version", stderr)

        # 非法目标 tag 与被篡改的目标快照照样拦截
        valid_baseline = self.write_baseline(
            "valid.json",
            {"info": {"version": "v3.3.1"}, "paths": {"/a": {}}, "components": {"schemas": {"A": {}}}},
        )
        code, _, stderr = self.run_cli(["--diff-baseline", "../escape", "--baseline", str(valid_baseline)])
        self.assertEqual(code, 2)
        self.assertIn("不支持的 tag 名", stderr)

        (Path(self.directory.name) / "openapi-v3.3.2.json").write_text(
            json.dumps({"info": {"version": "v3.3.2"}, "paths": {"/tampered": {}}, "components": {"schemas": {"A": {}}}}),
            encoding="utf-8",
        )
        code, _, stderr = self.run_cli(["--diff-baseline", "v3.3.2", "--baseline", str(valid_baseline)])
        self.assertEqual(code, 2)
        self.assertIn("sha256", stderr)

    def test_diff_baseline_and_baseline_flag_conflicts(self):
        for argv in (
            ["--baseline", "x.json", "--diff", "v1", "v2"],
            ["--baseline", "x.json", "--list-tags"],
            ["--diff-baseline", "v3.3.2", "--diff", "v1", "v2"],
            ["--diff-baseline", "v3.3.2", "--tag", "v3.3.2"],
            ["--diff-baseline", "v3.3.2", "--list-tags"],
            ["--diff-baseline", "v3.3.2", "--write-manifest"],
        ):
            with contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as context:
                    self.module.main(argv)
            self.assertEqual(context.exception.code, 2, argv)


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


if __name__ == "__main__":
    unittest.main()
