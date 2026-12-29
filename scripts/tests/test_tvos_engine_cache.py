"""Exercise simulator package selection without touching the developer's caches."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

SCRIPT = Path(__file__).resolve().parents[1] / "tvos_engine_cache.py"
spec = importlib.util.spec_from_file_location("tvos_engine_cache", SCRIPT)
engine = importlib.util.module_from_spec(spec)
spec.loader.exec_module(engine)


class EngineCacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name) / "Checkout & TV"
        self.cache = Path(temp.name) / "engines"
        self.project = self.repo / engine.PROJECT
        self.pins = self.project / "project.xcworkspace" / engine.LOCKFILE
        self.mirror = self.pins.parent / "configuration/mirrors.json"
        self.mirror.parent.mkdir(parents=True)
        self.mirror.write_text('{"object":[{"mirror":"local"}]}')
        self.pins.write_text(json.dumps({"pins": [
            {"identity": name, "state": {"revision": revision}} for name, revision in engine.REVISIONS.items()
        ]}))
        self.pbx = self.project / "project.pbxproj"
        self.pbx.write_text('repositoryURL = "https://github.com/superuser404notfound/AetherEngine";\n'
                            'traits = (BitstreamMediaClock,);\n'
                            'requirement = {kind = exactVersion; version = 7.86.0;};')
        self.output = self.repo / "test build"
        self.products = self.output / "Build/Products/Testing-appletvsimulator"
        self.packages = self.output / "SourcePackages"
        for mock in (patch.dict(os.environ, {}, clear=True), patch.object(engine.platform, "machine", return_value="arm64"),
                     patch.object(engine, "read_tool", side_effect=self.tool)):
            mock.start()
            self.addCleanup(mock.stop)
        self.sdk = "sdk-1"
        self.dirty = False
        self.fail_link = False

    def tool(self, *cmd):
        if cmd[0] == "git" and cmd[-1] == "HEAD":
            return engine.REVISIONS[Path(cmd[3]).name.lower()]
        if cmd[-1] == "--porcelain":
            return "M Package.swift" if self.dirty else ""
        if cmd[-1] == "--show-sdk-build-version":
            return self.sdk
        if "swiftc" in cmd:
            if self.fail_link:
                raise subprocess.CalledProcessError(1, cmd)
            Path(cmd[-1]).write_bytes(b"binary")
        elif "-create-xcframework" in cmd:
            dest = Path(cmd[-1])
            shutil.copytree(Path(cmd[cmd.index("-framework") + 1]),
                            dest / "tvos-arm64-simulator/AetherEngine.framework")
            (dest / "Info.plist").write_bytes(b"xcframework")
        return "local-toolchain"

    def source_build(self):
        module = self.products / "AetherEngine.swiftmodule"
        module.mkdir(parents=True)
        (module / "arm64-apple-tvos-simulator.swiftmodule").write_bytes(b"module")
        (self.products / "AetherEngine.o").write_bytes(b"object")
        resources = self.products / engine.BUNDLE
        resources.mkdir()
        for file in ("silent-atmos.mp4", "PrivacyInfo.xcprivacy", "Info.plist"):
            (resources / file).write_bytes(b"test")

    def test_new_build_reuses_package_and_mirror_but_preserves_native_incremental_build(self):
        cache = engine.prepare(self.repo, self.cache, "Testing")
        self.source_build()
        cache.publish(self.output, self.packages)
        self.assertIsNone(cache.workspace(self.repo, self.output, self.packages))
        cold = self.repo / "new build"
        workspace = cache.workspace(self.repo, cold, self.packages)
        lock = workspace / engine.LOCKFILE
        self.assertEqual(lock.read_bytes(), self.pins.read_bytes())
        self.assertEqual((lock.parent / "configuration/mirrors.json").read_bytes(), self.mirror.read_bytes())
        xml = ET.parse(workspace / "contents.xcworkspacedata")
        self.assertEqual([e.get("location") for e in xml.findall("FileRef")],
                         ["absolute:" + str(self.project), "absolute:" + str(cache.root)])
        (self.packages / "checkouts/FFmpegBuild").mkdir(parents=True)
        self.dirty = True
        self.assertIsNone(cache.workspace(self.repo, cold, self.packages))
        self.dirty = False
        next(cache.root.rglob("silent-atmos.mp4")).unlink()
        self.assertIsNone(cache.workspace(self.repo, cold, self.packages))

    def test_unsupported_inputs_and_toolchain_changes_cannot_reuse_binary(self):
        original = engine.prepare(self.repo, self.cache, "Testing")
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Debug").root, original.root)
        self.assertIsNone(engine.prepare(self.repo, self.cache, "Release"))
        with patch.dict(os.environ, CI="1"):
            self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))
        self.sdk = "sdk-2"
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.sdk = "sdk-1"
        self.pbx.write_text(self.pbx.read_text().replace("traits = (BitstreamMediaClock,);", ""))
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.pins.write_text(self.pins.read_text().replace(engine.REVISIONS["libdovi"], "changed"))
        self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))

    def test_dirty_checkout_and_failed_link_do_not_publish_partial_package(self):
        cache = engine.prepare(self.repo, self.cache, "Testing")
        self.source_build()
        self.dirty = True
        cache.publish(self.output, self.packages)
        self.assertFalse(cache.root.exists())
        self.dirty = False
        self.fail_link = True
        with self.assertRaises(subprocess.CalledProcessError):
            cache.publish(self.output, self.packages)
        self.assertFalse(cache.root.exists())
        self.fail_link = False
        cache.publish(self.output, self.packages)
        self.assertTrue(cache.complete())
