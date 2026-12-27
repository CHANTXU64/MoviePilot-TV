"""Apple-channel preflight and the Xcode Archive warning use the same check."""

import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-apple-distribution.py"
PROJECT = ROOT / "MoviePilot-TV.xcodeproj/project.pbxproj"


@unittest.skipUnless(sys.platform == "darwin", "requires Apple's plutil")
class AppleDistributionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "project.pbxproj"
        self.project = json.loads(subprocess.check_output(
            ["/usr/bin/plutil", "-convert", "json", "-o", "-", str(PROJECT)]))
        self.objects = self.project["objects"]
        self.refs = self.objects[self.project["rootObject"]]["packageReferences"]
        self.engine = next(self.objects[key] for key in self.refs
                           if "AetherEngine" in self.objects[key].get("repositoryURL", ""))

    def check_project(self, *flags):
        self.path.write_bytes(plistlib.dumps(self.project))
        return subprocess.run([sys.executable, str(SCRIPT), "--project-file", str(self.path), *flags],
                              capture_output=True, text=True)

    def test_apple_distribution_rejects_clock_but_allows_other_traits(self):
        self.engine["traits"] = ["TrueHDObjectAudio", "BitstreamMediaClock"]
        result = self.check_project()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BitstreamMediaClock", result.stderr)
        self.engine["traits"] = ["TrueHDObjectAudio"]
        self.assertEqual(self.check_project().returncode, 0)
        del self.engine["traits"]
        self.assertEqual(self.check_project().returncode, 0)

    def test_unknown_package_or_trait_format_fails_closed(self):
        self.engine["traits"] = "BitstreamMediaClock"
        self.assertNotEqual(self.check_project().returncode, 0)
        self.refs.clear()
        self.assertNotEqual(self.check_project().returncode, 0)

    def test_archive_phase_warns_without_blocking_sideload(self):
        app = next(obj for obj in self.objects.values()
                   if obj["isa"] == "PBXNativeTarget" and obj["name"] == "MoviePilot-TV")
        phase = next(self.objects[key] for key in app["buildPhases"]
                     if self.objects[key].get("name") == "Check Apple distribution")
        self.assertEqual(str(phase["runOnlyForDeploymentPostprocessing"]), "1")
        self.engine["traits"] = ["BitstreamMediaClock"]
        self.path.write_bytes(plistlib.dumps(self.project))
        inputs = [value.replace("$(SRCROOT)", str(ROOT)).replace("$(PROJECT_FILE_PATH)", str(self.path.parent))
                  for value in phase["inputPaths"]]
        result = subprocess.run([phase["shellPath"], "-c", phase["shellScript"]],
                                env={f"SCRIPT_INPUT_FILE_{i}": path for i, path in enumerate(inputs)},
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("warning:", result.stderr)
        self.assertIn("BitstreamMediaClock", result.stderr)
