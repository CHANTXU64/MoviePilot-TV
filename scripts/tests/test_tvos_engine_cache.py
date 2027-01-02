"""Exercise simulator package selection without touching the developer's caches."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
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
        self.traits = "traits = (DolbyVisionFelCurves, DolbyVisionStillReshaping,);"
        self.requirement = "requirement = {kind = exactVersion; version = 8.1.0;};"
        self.pbx.write_text(f"""// !$*UTF8*$!
        {{ objects = {{
            A /* XCRemoteSwiftPackageReference "AetherEngine" */ = {{
                isa = XCRemoteSwiftPackageReference;
                repositoryURL = "https://github.com/superuser404notfound/AetherEngine";
                {self.traits}
                {self.requirement}
            }};
            B = {{ isa = XCRemoteSwiftPackageReference; repositoryURL = "https://example.org/Other";
                   traits = (OtherTrait,); }};
        }}; }}""")
        self.output = self.repo / "test build"
        self.products = self.output / "Build/Products/Testing-appletvsimulator"
        self.packages = self.output / "SourcePackages"
        self.binary_packages = self.output / "BinaryPackages"
        self.read_tool = engine.read_tool
        for mock in (patch.dict(os.environ, {}, clear=True), patch.object(engine.platform, "machine", return_value="arm64"),
                     patch.object(engine, "read_tool", side_effect=self.tool)):
            mock.start()
            self.addCleanup(mock.stop)
        self.sdk = "sdk-1"
        self.dirty = False
        self.wrong_revision = False
        self.fail_link = False

    def tool(self, *cmd):
        if Path(cmd[0]).name == "plutil":
            return self.read_tool(*cmd)
        if cmd[0] == "git" and cmd[-1] == "HEAD":
            if self.wrong_revision:
                return "different-revision"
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
        self.assertIsNone(cache.workspace(self.repo, self.output, self.packages, self.binary_packages))
        cold = self.repo / "new build"
        workspace = cache.workspace(self.repo, cold, self.packages, self.binary_packages)
        lock = workspace / engine.LOCKFILE
        self.assertEqual(lock.read_bytes(), self.pins.read_bytes())
        self.assertEqual((lock.parent / "configuration/mirrors.json").read_bytes(), self.mirror.read_bytes())
        xml = ET.parse(workspace / "contents.xcworkspacedata")
        self.assertEqual([e.get("location") for e in xml.findall("FileRef")],
                         ["absolute:" + str(self.project), "absolute:" + str(cache.root)])
        self.mirror.unlink()
        cache = engine.prepare(self.repo, self.cache, "Testing")
        self.assertEqual(cache.workspace(self.repo, cold, self.packages, self.binary_packages), workspace)
        self.assertFalse((lock.parent / "configuration/mirrors.json").exists())
        (self.packages / "checkouts/FFmpegBuild-SPM").mkdir(parents=True)
        self.dirty = True
        self.assertIsNone(cache.workspace(self.repo, cold, self.packages, self.binary_packages))

    def test_runner_checks_the_binary_packages_passed_to_xcode(self):
        runner_spec = importlib.util.spec_from_file_location("runner", SCRIPT.with_name("test-tvos.py"))
        runner = importlib.util.module_from_spec(runner_spec)
        runner_spec.loader.exec_module(runner)
        runner.REPO = self.repo
        runner.RUNNER_CACHE = self.repo / "cache"
        runner.DEFAULT_CACHE = self.repo
        cache = engine.prepare(self.repo, runner.RUNNER_CACHE / "engines", "Testing", runner.DAILY_TESTING_FLAGS)
        self.assertNotEqual(cache.root, engine.prepare(self.repo, runner.RUNNER_CACHE / "engines", "Testing").root)
        self.source_build()
        cache.publish(self.output, self.packages)

        def run(command, **kwargs):
            if command[:3] == ["xcrun", "simctl", "list"]:
                return json.dumps({"runtimes": [dict(identifier="sim.tvOS-27-3", version="27.3", isAvailable=True,
                    supportedDeviceTypes=[dict(productFamily="Apple TV", name="Apple TV", identifier="tv")])]})
            if command[:3] == ["xcrun", "simctl", "create"]:
                return "11111111-22AA-4333-8444-555555555555"
            if command[0] == "xcodebuild":
                builds.append(command)

        with patch.dict(sys.modules, tvos_engine_cache=engine), patch.object(runner, "run", side_effect=run):
            for state in ("missing", "dirty", "wrong", "clean"):
                with self.subTest(state=state):
                    builds = []
                    self.dirty = state == "dirty"
                    self.wrong_revision = state == "wrong"
                    self.assertEqual(runner.main(["--only-testing", "Suite"]), 0)
                    self.assertEqual([cmd[1] for cmd in builds], ["build-for-testing", "test-without-building"])
                    if state == "missing":
                        binary = Path(builds[0][builds[0].index("-clonedSourcePackagesDirPath") + 1])
                        self.assertEqual(binary.name, "BinaryPackages")
                        (binary / "checkouts/LibDovi").mkdir(parents=True)
                    for cmd in builds:
                        self.assertIn("SWIFT_OPTIMIZATION_LEVEL=-Onone", cmd)
                        self.assertIn("SWIFT_COMPILATION_MODE=singlefile", cmd)
                        if state in ("dirty", "wrong"):
                            self.assertIn("-project", cmd)
                            self.assertNotIn("-workspace", cmd)
                        else:
                            self.assertIn("-workspace", cmd)
                            self.assertIn(str(binary), cmd)

    def test_broken_package_is_repaired_only_after_successful_source_build_and_packaging(self):
        cache = engine.prepare(self.repo, self.cache, "Testing")
        self.source_build()
        cache.publish(self.output, self.packages)
        cold = self.repo / "cold"
        for missing in ("silent-atmos.mp4", "Package.swift"):
            with self.subTest(missing=missing):
                next(cache.root.rglob(missing)).unlink()
                self.assertIsNone(cache.workspace(self.repo, cold, self.packages, self.binary_packages))
                self.fail_link = True
                with self.assertRaises(subprocess.CalledProcessError):
                    cache.publish(self.output, self.packages)
                self.assertTrue(cache.root.exists())
                self.assertFalse(cache.complete())
                self.fail_link = False
                cache.publish(self.output, self.packages)
                self.assertTrue(cache.complete())
                self.assertIsNotNone(cache.workspace(self.repo, cold, self.packages, self.binary_packages))
        self.fail_link = True
        cache.publish(self.output, self.packages)
        self.assertTrue(cache.complete())

    def test_new_engine_revision_cannot_reuse_binary_with_identical_dependencies(self):
        original = engine.prepare(self.repo, self.cache, "Testing")
        self.source_build()
        original.publish(self.output, self.packages)
        self.assertTrue(original.complete())
        self.pins.write_text(self.pins.read_text().replace(engine.REVISIONS["aetherengine"], "new-revision"))
        with patch.dict(engine.REVISIONS, aetherengine="new-revision"):
            updated = engine.prepare(self.repo, self.cache, "Testing")
            self.assertEqual(updated.package, original.package)
            self.assertFalse(updated.complete())

    def test_unsupported_inputs_and_toolchain_changes_cannot_reuse_binary(self):
        original = engine.prepare(self.repo, self.cache, "Testing")
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Debug").root, original.root)
        self.assertIsNone(engine.prepare(self.repo, self.cache, "Release"))
        with patch.dict(os.environ, CI="1"):
            self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))
        self.sdk = "sdk-2"
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.sdk = "sdk-1"
        self.assertIn('.trait(name: "DolbyVisionStillReshaping")', original.package)
        self.assertIn('.trait(name: "DolbyVisionFelCurves")', original.package)
        spec = self.pbx.read_text()
        self.pbx.write_text(spec.replace("DolbyVisionFelCurves, ", ""))
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.pbx.write_text(spec.replace("DolbyVisionFelCurves, DolbyVisionStillReshaping",
                                         "DolbyVisionStillReshaping,\n DolbyVisionFelCurves"))
        self.assertEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.pbx.write_text(spec.replace("DolbyVisionStillReshaping", "BitstreamMediaClock"))
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.pbx.write_text(spec.replace("DolbyVisionStillReshaping", "UnknownTrait"))
        self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))
        self.pbx.write_text(spec.replace(self.traits, ""))
        self.assertNotEqual(engine.prepare(self.repo, self.cache, "Testing").root, original.root)
        self.pins.write_text(self.pins.read_text().replace(engine.REVISIONS["libdovi"], "changed"))
        self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))

    def test_package_key_order_does_not_change_traits_or_cache_identity(self):
        original = engine.prepare(self.repo, self.cache, "Testing")
        spec = self.pbx.read_text().replace(self.traits, "")
        self.pbx.write_text(spec)
        empty = engine.prepare(self.repo, self.cache, "Testing")
        self.pbx.write_text(spec.replace(self.requirement, self.requirement + "\n" + self.traits))
        reordered = engine.prepare(self.repo, self.cache, "Testing")
        self.assertEqual(reordered.package, original.package)
        self.assertEqual(reordered.root, original.root)
        self.assertNotEqual(reordered.root, empty.root)

    def test_unrecognized_package_fields_after_requirement_cannot_reuse_binary(self):
        spec = self.pbx.read_text().replace(self.traits, "")
        for field in ("traits = (DualLayerDolbyVision,);", "traits = DolbyVisionFelCurves;",
                      "traits = ((DolbyVisionFelCurves,),);", "otherSetting = YES;"):
            with self.subTest(field=field):
                self.pbx.write_text(spec.replace(self.requirement, self.requirement + "\n" + field))
                self.assertIsNone(engine.prepare(self.repo, self.cache, "Testing"))

    def test_ambiguous_or_invalid_package_reference_disables_cache(self):
        spec = self.pbx.read_text()
        for invalid in (spec.replace("8.1.0", "8.0.0"), spec.replace("exactVersion", "branch"),
                        spec.replace("https://example.org/Other", "https://github.com/superuser404notfound/AetherEngine"),
                        spec.replace("XCRemoteSwiftPackageReference", "XCLocalSwiftPackageReference"),
                        spec + " invalid"):
            with self.subTest(project=invalid):
                self.pbx.write_text(invalid)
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
