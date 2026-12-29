"""Exercise the test entry point with command substitutes; no user's simulator is touched."""

import fcntl
import importlib.util
import json
import os
import platform
import re
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts/test-tvos.py"
OWNED_DEVICE = "11111111-22AA-4333-8444-555555555555"
COMMAND = r'''#!/usr/bin/env python3
import fcntl
import json
import os
from pathlib import Path
import sys
import time

root = Path(os.environ["TVOS_RUNNER_TEST_DIR"])
args = sys.argv[1:]
tool = Path(sys.argv[0]).name
registry_path = root / "devices.json"
lock_path = root / "state.lock"

def locked(mutator):
    with lock_path.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        devices = json.loads(registry_path.read_text()) if registry_path.exists() else []
        result = mutator(devices)
        temporary = registry_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(devices))
        temporary.replace(registry_path)
        return result

def remember_call():
    def mutate(devices):
        with (root / "calls.jsonl").open("a") as log:
            log.write(json.dumps({"tool": tool, "args": args, "test_environment": {
                key: value for key, value in os.environ.items() if key.startswith("TEST_RUNNER_MOVIEPILOT_COMPAT_")
            }}) + "\n")
        return devices
    locked(mutate)

def load_devices():
    return locked(lambda devices: list(devices))

remember_call()
mode = os.environ.get("TVOS_RUNNER_TEST_MODE", "success")
if tool == "xcrun":
    if args == ["simctl", "list", "runtimes", "-j"]:
        versions = json.loads(os.environ.get("TVOS_RUNNER_TEST_VERSIONS", '["18.5","26.5","27.0","27.2","27.10","28.0"]'))
        unavailable = json.loads(os.environ.get("TVOS_RUNNER_TEST_UNAVAILABLE", '[]'))
        no_device = os.environ.get("TVOS_RUNNER_TEST_NO_DEVICE")
        runtimes = [{"identifier": "com.apple.CoreSimulator.SimRuntime.tvOS-" + version.replace(".", "-"),
                     "version": version, "isAvailable": version not in unavailable,
                     "supportedDeviceTypes": [] if version == no_device else [
                         {"identifier": "type.apple-tv", "name": "Apple TV", "productFamily": "Apple TV"}]}
                    for version in versions]
        print(json.dumps({"runtimes": [] if mode == "no_runtime" else runtimes}))
    elif args[:2] == ["simctl", "create"]:
        def allocate(devices):
            owned = f"11111111-22AA-4333-8444-{555555555554 + len(devices) + 1}"
            devices.append({"name": args[2], "udid": owned, "deviceTypeIdentifier": args[3], "runtime": args[4]})
            return owned
        owned = locked(allocate)
        if mode == "create_failure_after_creation":
            sys.exit(1)
        if mode == "interrupt_during_create":
            (root / "create-started").touch()
            time.sleep(60)
        print("all" if mode in ("invalid_create_output", "ambiguous_create_output") else owned)
    elif args == ["simctl", "list", "devices", "-j"]:
        groups = {}
        for device in load_devices():
            runtime = device["runtime"]
            listed = {key: value for key, value in device.items() if key != "runtime"}
            daily = {"name": "Daily Apple TV", "udid": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                     "deviceTypeIdentifier": listed["deviceTypeIdentifier"]}
            matches = groups.setdefault(runtime, [daily])
            matches.append(listed)
            if mode == "ambiguous_create_output":
                matches.append(dict(listed, udid="bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"))
        print(json.dumps({"devices": groups}))
    elif args[0] == "simctl" and args[1] in ("bootstatus", "get_app_container", "uninstall", "keychain",
                                             "shutdown", "delete"):
        known = {device["udid"] for device in load_devices()}
        if args[2] not in known:
            raise SystemExit("Unexpected simulator operation: " + str(args))
        if args[1] == "bootstatus" and mode == "boot_failure":
            sys.exit(1)
        if args[1] == "delete" and os.environ.get("TVOS_RUNNER_TEST_DELETE_FAILURE"):
            (root / "delete-failed").touch()
            sys.exit(1)
    else:
        raise SystemExit("Unexpected simulator operation: " + str(args))
elif tool == "xcodebuild":
    current_runtime = ""
    if "-destination" in args and "generic/platform=tvOS Simulator" not in args:
        udid = args[args.index("-destination") + 1].split("id=")[1]
        matches = [device["runtime"] for device in load_devices() if device["udid"] == udid]
        current_runtime = matches[0] if matches else ""
        expected_concurrent = int(os.environ.get("TVOS_RUNNER_EXPECT_CONCURRENT", "0"))
        if expected_concurrent and not (root / "concurrent-released").exists():
            deadline = time.time() + 5
            while time.time() < deadline:
                created = 0
                for line in (root / "calls.jsonl").read_text().splitlines():
                    try:
                        created += json.loads(line)["args"][:2] == ["simctl", "create"]
                    except json.JSONDecodeError:
                        pass
                if created >= expected_concurrent:
                    break
                time.sleep(0.01)
            (root / "concurrent-released").touch()
    selected_failure = os.environ.get("TVOS_RUNNER_TEST_FAIL_RUNTIME")
    if selected_failure and current_runtime.endswith(selected_failure.replace(".", "-")) and "test-without-building" in args:
        sys.exit(65)
    if mode == "build_failure" and "build" in args:
        sys.exit(65)
    if mode == "test_build_failure" and "build-for-testing" in args:
        sys.exit(65)
    if mode == "resolve_failure" and "-resolvePackageDependencies" in args:
        sys.exit(65)
    fail_build = os.environ.get("TVOS_RUNNER_TEST_FAIL_BUILD_RUNTIME")
    is_debug_build = "build" in args and "build-for-testing" not in args and "test-without-building" not in args
    if is_debug_build and os.environ.get("TVOS_RUNNER_TEST_BUILD_BARRIER") == "1":
        def arrive(devices):
            arrived = root / "build-arrived"
            current = arrived.read_text() if arrived.exists() else ""
            arrived.write_text(current + current_runtime + "\n")
            return devices
        locked(arrive)
        deadline = time.time() + 5
        while time.time() < deadline and len((root / "build-arrived").read_text().splitlines()) < 2:
            time.sleep(0.01)
    if is_debug_build and fail_build and current_runtime.endswith(fail_build.replace(".", "-")):
        for key in ("TVOS_RUNNER_TEST_GAP_FILE", "TVOS_RUNNER_TEST_REGISTER_GAP_FILE"):
            gap = os.environ.get(key)
            if not gap:
                continue
            expected = 1
            if key == "TVOS_RUNNER_TEST_REGISTER_GAP_FILE":
                expected = int(os.environ.get("TVOS_RUNNER_TEST_REGISTER_GAP_COUNT", "1"))
            deadline = time.time() + 5
            while time.time() < deadline:
                try:
                    ready = len(Path(gap).read_text().splitlines()) >= expected
                except FileNotFoundError:
                    ready = False
                if ready:
                    break
                time.sleep(0.01)
        sys.exit(65)
    if is_debug_build and os.environ.get("TVOS_RUNNER_TEST_SLOW_BUILD") == "1":
        (root / "build-started").touch()
        time.sleep(60)
    if "build-for-testing" in args and os.environ.get("TVOS_RUNNER_TEST_SLOW_TEST_BUILD") == "1":
        time.sleep(60)
    if "test-without-building" in args:
        if os.environ.get("TVOS_RUNNER_TEST_HOLD_TESTS") == "1" and not current_runtime.endswith("18-5"):
            deadline = time.time() + 5
            while time.time() < deadline and not (root / "delete-failed").exists():
                time.sleep(0.01)
        if mode == "test_failure":
            sys.exit(65)
        if mode == "interrupt":
            (root / "test-started").touch()
            time.sleep(60)
        (root / ("test-done-" + current_runtime)).write_text("ok")
'''


class TestTVOSRunnerTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        # Run a copy so the default cache, which lives in the checkout, lands in this temporary directory.
        self.script = self.root / "scripts" / "test-tvos.py"
        self.script.parent.mkdir()
        shutil.copy(SCRIPT, self.script)
        for tool in ("xcrun", "xcodebuild"):
            path = self.root / tool
            path.write_text(COMMAND)
            path.chmod(0o755)
        self.lock_dir = self.root / "home/Library/Caches/org.chantxu.MoviePilot-TV.test-tvos"
        self.environment = dict(os.environ, TVOS_RUNNER_TEST_DIR=str(self.root), HOME=str(self.root / "home"),
                                PATH=str(self.root) + os.pathsep + os.environ["PATH"], TMPDIR=str(self.root))
        self.environment.pop("CI", None)
        self.environment.pop("XCODE_XCCONFIG_FILE", None)
        # A user's persistent state must survive every run, including failure and cancellation.
        self.sentinel = self.root / "daily-simulator-data"
        self.sentinel.write_text("saved session and password")

    def calls(self):
        path = self.root / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def run_script(self, mode="success", *arguments, matrix=False, full=True):
        self.environment["TVOS_RUNNER_TEST_MODE"] = mode
        runtime_args = [] if matrix or "--runtime" in arguments else ["--runtime", "27.0"]
        full_args = ["--full"] if full and "--only-testing" not in arguments else []
        return subprocess.run([sys.executable, str(self.script), *runtime_args, *full_args, *arguments], env=self.environment,
                              capture_output=True, text=True, timeout=20)

    def start_runner(self, name, *arguments, script=None, **environment):
        log = self.root / (name + ".log")
        with log.open("w") as output:
            process = subprocess.Popen([sys.executable, str(script or self.script), *arguments],
                                       env=dict(self.environment, **environment),
                                       stdout=output, stderr=subprocess.STDOUT)

        def stop():
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=15)

        self.addCleanup(stop)
        return process, log

    def wait_for_output(self, path, text, count=1):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if path.exists() and path.read_text().count(text) >= count:
                return
            time.sleep(0.02)
        self.fail(f"Missing {text!r} in {path}: {path.read_text() if path.exists() else ''}")

    def assert_owned_cleanup(self):
        mutations = [call["args"] for call in self.calls()
                     if call["tool"] == "xcrun" and call["args"][1] in ("shutdown", "delete", "erase")]
        self.assertEqual(mutations, [["simctl", "shutdown", OWNED_DEVICE],
                                     ["simctl", "delete", OWNED_DEVICE]])
        self.assertEqual(self.sentinel.read_text(), "saved session and password")

    def assert_cleanup_pairs(self):
        events = [(call["args"][1], call["args"][2]) for call in self.calls()
                  if call["tool"] == "xcrun" and call["args"][1] in ("shutdown", "delete", "erase")]
        self.assertTrue(events)
        self.assertTrue(all(kind != "erase" for kind, _ in events))
        order = {}
        for kind, udid in events:
            order.setdefault(udid, []).append(kind)
        for kinds in order.values():
            self.assertEqual(kinds, ["shutdown", "delete"])
        self.assertEqual(self.sentinel.read_text(), "saved session and password")
        return order

    def test_default_only_builds_latest_runtime_in_separate_incremental_directory(self):
        result = self.run_script(full=False, matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        self.assertEqual(len(builds), 1)
        self.assertEqual(builds[0][0], "build")
        self.assertIn("Debug", builds[0])
        self.assertNotIn("clean", builds[0])
        self.assertNotIn("test-without-building", builds[0])
        derived = Path(builds[0][builds[0].index("-derivedDataPath") + 1])
        # The default cache lives in the checkout, so it goes away with the clone and macOS does not expire it.
        cache = self.root / ".test-tvos-cache"
        self.assertTrue(derived.is_relative_to(cache.resolve()))
        # The Debug build stays out of the Testing DerivedData but reuses its package checkouts.
        self.assertEqual(derived.name, "tvos-28.0-debug")
        self.assertEqual(builds[0][builds[0].index("-clonedSourcePackagesDirPath") + 1],
                         str(derived.parent / "tvos-28.0" / "SourcePackages"))
        excluded = subprocess.run(["xattr", "-p", "com.apple.metadata:com_apple_backup_excludeItem", str(cache)],
                                  capture_output=True, text=True)
        self.assertEqual(excluded.returncode, 0, "the rebuildable cache is kept out of Time Machine backups")
        self.assertEqual(builds[0][builds[0].index("-destination") + 1], "generic/platform=tvOS Simulator")
        self.assertIn(f"ARCHS={platform.machine()}", builds[0])
        self.assertIn("ONLY_ACTIVE_ARCH=YES", builds[0])
        self.assertNotIn("SWIFT_OPTIMIZATION_LEVEL=-Onone", builds[0])
        self.assertEqual([call["args"][:2] for call in self.calls() if call["tool"] == "xcrun"],
                         [["simctl", "list"]])

    def test_targeted_tests_use_one_runtime_and_do_not_build_debug(self):
        result = self.run_script("success", "--only-testing", "MoviePilot-TV-Tests/TestIsolationTests", matrix=True, full=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        self.assertEqual([args[0] for args in builds], ["build-for-testing", "test-without-building"])
        self.assertIn("-only-testing:MoviePilot-TV-Tests/TestIsolationTests", builds[1])
        self.assertTrue(all("Testing" in args for args in builds))
        self.assertIn("generic/platform=tvOS Simulator", builds[0])
        self.assertIn(f"platform=tvOS Simulator,id={OWNED_DEVICE}", builds[1])
        for args in builds:
            self.assertIn("SWIFT_OPTIMIZATION_LEVEL=-Onone", args)
            self.assertIn("SWIFT_COMPILATION_MODE=singlefile", args)
        # Testing keeps the plain per-version directory, whose SourcePackages the Debug build points at.
        self.assertTrue(all(Path(args[args.index("-derivedDataPath") + 1]).name == "tvos-28.0" for args in builds))
        self.assertTrue(all("-clonedSourcePackagesDirPath" not in args for args in builds))
        result = self.run_script("success", "--only-testing", "Suite", matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [call["args"] for call in self.calls() if call["tool"] == "xcrun"]
        self.assertEqual(sum(args[1] == "create" for args in calls), 1)
        self.assertEqual(calls.count(["simctl", "bootstatus", OWNED_DEVICE, "-b"]), 2)
        self.assertIn(["simctl", "uninstall", OWNED_DEVICE, "org.chantxu.MoviePilot-TV.Testing"], calls)
        self.assertIn(["simctl", "keychain", OWNED_DEVICE, "reset"], calls)
        self.assertFalse(any(args[1] in ("shutdown", "delete", "erase") for args in calls))

    def test_failed_boot_replaces_only_the_failed_daily_device_on_next_run(self):
        result = self.run_script("boot_failure", "--only-testing", "Suite")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        result = self.run_script("success", "--only-testing", "Suite")
        self.assertEqual(result.returncode, 0, result.stderr)
        deletes = [c["args"] for c in self.calls() if c["args"][:2] == ["simctl", "delete"]]
        self.assertEqual(deletes, [["simctl", "delete", OWNED_DEVICE]])

    def assert_no_swift_overrides(self):
        for call in self.calls():
            if call["tool"] == "xcodebuild":
                self.assertFalse(any(arg.startswith(("SWIFT_OPTIMIZATION_LEVEL=", "SWIFT_COMPILATION_MODE="))
                                     for arg in call["args"]))

    def test_targeted_ci_and_custom_config_preserve_build_settings(self):
        for key in ("CI", "XCODE_XCCONFIG_FILE"):
            with self.subTest(key=key):
                self.environment[key] = "1"
                result = self.run_script("success", "--only-testing", "Suite")
                self.environment.pop(key)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assert_no_swift_overrides()

    def top_shelf_test_classes(self):
        """MoviePilot-TV-Tests 里真实存在的 TopShelf* XCTestCase 类名。"""
        declared = set()
        for path in (REPO / "MoviePilot-TV-Tests").glob("*.swift"):
            declared.update(re.findall(r"class\s+(TopShelf[A-Za-z0-9_]*Tests)\s*:", path.read_text()))
        return declared

    def test_top_shelf_skip_list_matches_the_swift_test_classes(self):
        spec = importlib.util.spec_from_file_location("test_tvos_runner", self.script)
        runner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner)
        self.assertEqual(set(runner.TOP_SHELF_SUITES), self.top_shelf_test_classes(),
                         "TOP_SHELF_SUITES 与 MoviePilot-TV-Tests 里的 TopShelf* 套件不同步")

    def test_skip_top_shelf_is_only_allowed_on_single_version_full_run(self):
        cases = (
            (["--skip-top-shelf"], {}),
            # 三版本矩阵不注入 --runtime，才能验证矩阵被拒绝。
            (["--full", "--skip-top-shelf"], {"matrix": True}),
            (["--only-testing", "MoviePilot-TV-Tests/TestIsolationTests", "--skip-top-shelf"], {}),
        )
        for arguments, options in cases:
            with self.subTest(arguments=arguments):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.run_script("success", *arguments, full=False, **options)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(self.calls(), [])

    def test_skip_top_shelf_filters_the_domain_and_keeps_full_build(self):
        result = self.run_script("success", "--skip-top-shelf")
        self.assertEqual(result.returncode, 0, result.stderr)
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        # 单版本 Push 验收仍走 --full 的完整构建顺序，只是测试段少一个域。
        self.assertEqual([args[0] for args in builds],
                         ["-resolvePackageDependencies", "build", "build-for-testing", "test-without-building"])
        self.assertIn("Debug", builds[1])
        test = builds[-1]
        declared = self.top_shelf_test_classes()
        skipped = {arg for arg in test if arg.startswith("-skip-testing:")}
        self.assertEqual({arg for arg in skipped if "TopShelf" in arg},
                         {f"-skip-testing:MoviePilot-TV-Tests/{name}" for name in declared})
        self.assertEqual(len(skipped), 3 + len(declared))
        self.assertIn("-skip-testing:MoviePilot-TV-Tests/BackendCompatibilityReadOnlyTests", skipped)
        self.assertIn("跳过 Top Shelf 域", result.stdout)
        self.assert_owned_cleanup()

    def test_resolve_failure_stops_before_any_simulator(self):
        result = self.run_script("resolve_failure", matrix=True)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(sum(call["args"][:2] == ["simctl", "create"] for call in self.calls()), 0)
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        self.assertEqual(self.sentinel.read_text(), "saved session and password")

    def test_build_failures_stop_every_parallel_version_before_tests(self):
        for mode in ("build_failure", "test_build_failure"):
            with self.subTest(mode=mode):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                (self.root / "devices.json").unlink(missing_ok=True)
                result = self.run_script(mode, "--parallel", matrix=True)
                self.assertEqual(result.returncode, 65, result.stderr)
                # Only the two running versions create simulators; the queued one never starts.
                self.assertEqual(sum(call["args"][:2] == ["simctl", "create"] for call in self.calls()), 2)
                self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
                self.assert_cleanup_pairs()

    def test_one_debug_build_failure_cancels_the_other_versions(self):
        self.environment["TVOS_RUNNER_TEST_FAIL_BUILD_RUNTIME"] = "18.5"
        self.environment["TVOS_RUNNER_TEST_SLOW_BUILD"] = "1"
        self.environment["TVOS_RUNNER_TEST_BUILD_BARRIER"] = "1"
        result = self.run_script("success", "--parallel", matrix=True)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(sum(call["args"][:2] == ["simctl", "create"] for call in self.calls()), 2)
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        self.assertIn("停止其余版本", result.stderr)
        self.assert_cleanup_pairs()

    def test_finished_debug_build_does_not_start_tests_after_sibling_failure(self):
        self.environment["TVOS_RUNNER_TEST_FAIL_BUILD_RUNTIME"] = "18.5"
        self.environment["TVOS_RUNNER_TEST_BUILD_BARRIER"] = "1"
        self.environment["TVOS_RUNNER_TEST_GAP_ON"] = "build-for-testing"
        self.environment["TVOS_RUNNER_TEST_GAP_FILE"] = str(self.root / "gap")
        result = self.run_script("success", "--parallel", matrix=True)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertTrue((self.root / "gap").exists())
        self.assertFalse(any("build-for-testing" in call["args"] for call in self.calls()))
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        self.assertIn("停止其余版本", result.stderr)
        self.assert_cleanup_pairs()

    def test_process_started_during_cancel_is_signalled_when_registered(self):
        self.environment["TVOS_RUNNER_TEST_FAIL_BUILD_RUNTIME"] = "18.5"
        self.environment["TVOS_RUNNER_TEST_BUILD_BARRIER"] = "1"
        self.environment["TVOS_RUNNER_TEST_REGISTER_GAP_ON"] = "build-for-testing"
        self.environment["TVOS_RUNNER_TEST_REGISTER_GAP_FILE"] = str(self.root / "spawned")
        self.environment["TVOS_RUNNER_TEST_REGISTER_GAP_COUNT"] = "1"
        self.environment["TVOS_RUNNER_TEST_CANCEL_EMPTY"] = str(self.root / "cancel-empty")
        self.environment["TVOS_RUNNER_TEST_SLOW_TEST_BUILD"] = "1"
        result = self.run_script("success", "--parallel", matrix=True)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual((self.root / "spawned").read_text().splitlines(), ["spawned"])
        self.assertTrue((self.root / "cancel-empty").exists())
        started = [call["args"] for call in self.calls() if "build-for-testing" in call["args"]]
        self.assertEqual(len(started), 1)
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        self.assertIn("停止其余版本", result.stderr)
        self.assert_cleanup_pairs()

    def test_parallel_delete_failure_lets_other_versions_finish(self):
        self.environment["TVOS_RUNNER_TEST_DELETE_FAILURE"] = "1"
        self.environment["TVOS_RUNNER_TEST_HOLD_TESTS"] = "1"
        result = self.run_script("success", "--parallel", "--skip-build", matrix=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(len(list(self.root.glob("test-done-*"))), 3)
        self.assertEqual(sum("test-without-building" in call["args"] for call in self.calls()), 3)
        self.assertNotIn("停止其余版本", result.stderr)
        self.assertIn("无法清理本次测试模拟器", result.stderr)
        self.assert_cleanup_pairs()

    def test_custom_derived_data_splits_debug_from_testing_and_lock_is_released(self):
        derived = self.root / "build-cache"
        for mode in ("build_failure", "success"):
            result = self.run_script(mode, "--derived-data-path", str(derived))
            self.assertEqual(result.returncode, 65 if mode == "build_failure" else 0, result.stderr)
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        version_derived = (derived / "tvos-27.0").resolve()
        debug_stages = [args for args in builds if "Debug" in args or "-resolvePackageDependencies" in args]
        testing_stages = [args for args in builds if "Testing" in args]
        self.assertTrue(debug_stages and testing_stages)
        self.assertEqual(len(debug_stages) + len(testing_stages), len(builds))
        # Debug and Testing alternate in one DerivedData would invalidate each other's package modules.
        self.assertTrue(all(args[args.index("-derivedDataPath") + 1] == str(version_derived) + "-debug"
                            for args in debug_stages))
        self.assertTrue(all(args[args.index("-clonedSourcePackagesDirPath") + 1]
                            == str(version_derived / "SourcePackages") for args in debug_stages))
        self.assertTrue(all(args[args.index("-derivedDataPath") + 1] == str(version_derived)
                            and "-clonedSourcePackagesDirPath" not in args for args in testing_stages))

    def test_busy_build_directory_exits_before_creating_simulator(self):
        derived = self.root / "build-cache"
        with (self.root / "build-cache.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_script("success", "--derived-data-path", str(derived), full=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("构建目录正在使用", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_busy_default_directory_waits_then_reuses_the_same_cache(self):
        cache = self.root / ".test-tvos-cache"
        cache.mkdir()
        with (cache / "DerivedData.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            runner, log = self.start_runner("retry", "--only-testing", "Suite/A", "--only-testing", "Suite/B")
            self.wait_for_output(log, "等待复用构建目录")
            self.assertEqual(self.calls(), [])
        self.assertEqual(runner.wait(timeout=15), 0, log.read_text())
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        self.assertEqual([args[0] for args in builds], ["build-for-testing", "test-without-building"])
        for args in builds:
            self.assertEqual(args[args.index("-derivedDataPath") + 1],
                             str(cache.resolve() / "DerivedData/tvos-28.0"))
        self.assertIn("-only-testing:Suite/A", builds[-1])
        self.assertIn("-only-testing:Suite/B", builds[-1])
        self.assertIn(f"platform=tvOS Simulator,id={OWNED_DEVICE}", builds[-1])

    def test_parallel_builds_share_two_slots_with_standalone_copy_and_release_before_tests(self):
        linked = self.root / "linked tree"
        script = linked / "scripts/test-tvos.py"
        script.parent.mkdir(parents=True)
        shutil.copy(SCRIPT, script)

        matrix, matrix_log = self.start_runner("matrix", "--full", "--parallel",
                                               TVOS_RUNNER_TEST_SLOW_BUILD="1",
                                               TVOS_RUNNER_TEST_BUILD_BARRIER="1")
        self.wait_for_output(self.root / "build-arrived", "SimRuntime", count=2)
        runner, log = self.start_runner("linked", "--only-testing", "Suite", script=script,
                                        TMPDIR=str(linked), TVOS_RUNNER_TEST_MODE="interrupt")
        self.wait_for_output(log, "等待编译名额")
        self.assertFalse(any("build-for-testing" in call["args"] for call in self.calls()))
        matrix.terminate()
        self.assertEqual(matrix.wait(timeout=15), 130, matrix_log.read_text())
        self.wait_for_output(log, "已取得编译名额")
        self.wait_for_output(self.root / "calls.jsonl", "test-without-building")
        testing = next(call["args"] for call in self.calls() if "build-for-testing" in call["args"])
        self.assertEqual(testing[testing.index("-derivedDataPath") + 1],
                         str(linked.resolve() / ".test-tvos-cache/DerivedData/tvos-28.0"))
        # The isolated simulator still owns its cache, but both compile slots are free.
        for slot in range(2):
            with (self.lock_dir / f"compile-{slot}.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        runner.terminate()
        self.assertEqual(runner.wait(timeout=15), 130, log.read_text())
        self.assertEqual(len(self.assert_cleanup_pairs()), 2)

    def test_cancel_parallel_waiters_cleans_devices_without_launching_builds(self):
        self.lock_dir.mkdir(parents=True)
        with (self.lock_dir / "compile-0.lock").open("a") as first, (self.lock_dir / "compile-1.lock").open("a") as second:
            for lock in (first, second):
                fcntl.flock(lock, fcntl.LOCK_EX)
            runner, log = self.start_runner("queued", "--full", "--skip-build", "--parallel",
                                            "--derived-data-path", str(self.root / "custom"))
            self.wait_for_output(log, "等待编译名额", count=2)
            runner.terminate()
            self.assertEqual(runner.wait(timeout=10), 130, log.read_text())
        self.assertFalse(any(call["tool"] == "xcodebuild" for call in self.calls()))
        self.assertEqual(len(self.assert_cleanup_pairs()), 2)

    def test_five_daily_slots_allow_parallel_tests_and_sixth_waits_after_building(self):
        self.lock_dir.mkdir(parents=True)
        locks = []
        for index in range(5):
            lock = (self.lock_dir / f"test-{index}.lock").open("a")
            self.addCleanup(lock.close)
            fcntl.flock(lock, fcntl.LOCK_EX)
            locks.append(lock)
        with locks[4]:
            with (self.lock_dir / "compile-0.lock").open("a") as build:
                fcntl.flock(build, fcntl.LOCK_EX)
                runner, log = self.start_runner("daily", "--only-testing", "Suite")
                self.wait_for_output(log, "等待测试名额")
                self.assertEqual([call["args"][0] for call in self.calls() if call["tool"] == "xcodebuild"],
                                 ["build-for-testing"])
                self.assertFalse(any(c["args"][:2] == ["simctl", "create"] for c in self.calls()))
                with (self.lock_dir / "compile-1.lock").open("a") as second:
                    fcntl.flock(second, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(runner.wait(timeout=15), 0, log.read_text())
        self.assertEqual([call["args"][0] for call in self.calls() if call["tool"] == "xcodebuild"],
                         ["build-for-testing", "test-without-building"])
        create = next(c["args"] for c in self.calls() if c["args"][:2] == ["simctl", "create"])
        self.assertTrue(create[2].startswith("MoviePilot-TV Daily 5 "))

    def test_skip_build_cannot_implicitly_start_full_tests(self):
        result = self.run_script("success", "--skip-build", full=False)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_options_without_effect_are_rejected_before_any_command(self):
        for arguments in (("--skip-build", "--only-testing", "MoviePilot-TV-Tests/TestIsolationTests"),
                          ("--result-bundle-path", str(self.root / "results.xcresult"))):
            with self.subTest(arguments=arguments):
                result = self.run_script("success", *arguments, full=False)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(self.calls(), [])

    def test_success_builds_debug_and_tests_isolated_configuration(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_no_swift_overrides()
        builds = [call["args"] for call in self.calls() if call["tool"] == "xcodebuild"]
        self.assertIn("-resolvePackageDependencies", builds[0])
        self.assertIn("Debug", builds[1])
        self.assertIn("build-for-testing", builds[2])
        test = builds[3]
        self.assertEqual(test[test.index("-configuration") + 1], "Testing")
        self.assertEqual(test[test.index("-destination") + 1],
                         f"platform=tvOS Simulator,id={OWNED_DEVICE}")
        self.assertEqual(test[test.index("-parallel-testing-enabled") + 1], "NO")
        self.assertEqual(test[test.index("-maximum-concurrent-test-simulator-destinations") + 1], "1")
        self.assertEqual(test[test.index("-collect-test-diagnostics") + 1], "never")
        self.assertNotIn("clean", builds[1])
        self.assertIn("CODE_SIGNING_ALLOWED=YES", test)
        self.assertIn("CODE_SIGN_IDENTITY=-", test)
        self.assertEqual(len([arg for arg in test if arg.startswith("-skip-testing:")]), 3)
        self.assert_owned_cleanup()

    def test_parallel_matrix_builds_and_tests_each_runtime_with_separate_results(self):
        self.environment["TVOS_RUNNER_EXPECT_CONCURRENT"] = "2"
        result = self.run_script("success", "--parallel", "--result-bundle-path", str(self.root / "results.xcresult"), matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        creates = [call["args"] for call in calls if call["args"][:2] == ["simctl", "create"]]
        versions = ["18.5", "26.5", "27.10"]
        self.assertEqual(sorted(args[4] for args in creates),
                         sorted("com.apple.CoreSimulator.SimRuntime.tvOS-" + v.replace(".", "-") for v in versions))
        builds = [call["args"] for call in calls if call["tool"] == "xcodebuild"]
        resolve = [args for args in builds if "-resolvePackageDependencies" in args]
        self.assertEqual(len(resolve), 1)
        self.assertNotIn("-destination", resolve[0])
        self.assertIn("-clonedSourcePackagesDirPath", resolve[0])
        self.assertIn("SourcePackages", resolve[0][resolve[0].index("-clonedSourcePackagesDirPath") + 1])
        package_derived = Path(resolve[0][resolve[0].index("-derivedDataPath") + 1])
        self.assertEqual(package_derived.name, "package-resolution")
        self.assertTrue(package_derived.is_relative_to((self.root / ".test-tvos-cache").resolve()))
        tests = [args for args in builds if "test-without-building" in args]
        self.assertEqual(len(tests), 3)
        destinations = [args[args.index("-destination") + 1] for args in tests]
        self.assertEqual(len(set(destinations)), 3)
        for test in tests:
            derived = test[test.index("-derivedDataPath") + 1]
            version = Path(derived).name.removeprefix("tvos-")
            self.assertIn(version, versions)
            self.assertEqual(test[test.index("-resultBundlePath") + 1],
                             str((self.root / f"results-tvos-{version}.xcresult").resolve()))
            self.assertIn("Testing", test)
            self.assertIn("CODE_SIGNING_ALLOWED=YES", test)
            self.assertIn("CODE_SIGN_IDENTITY=-", test)
            self.assertEqual(test[test.index("-parallel-testing-enabled") + 1], "NO")
            self.assertEqual(test[test.index("-maximum-concurrent-test-simulator-destinations") + 1], "1")
            self.assertEqual(test[test.index("-collect-test-diagnostics") + 1], "never")
            self.assertIn("-disableAutomaticPackageResolution", test)
            self.assertNotIn("clean", test)
            self.assertEqual(len([arg for arg in test if arg.startswith("-skip-testing:")]), 3)
        debug_builds = [args for args in builds if "build" in args and "build-for-testing" not in args
                        and "test-without-building" not in args]
        self.assertEqual(len(debug_builds), 3)
        self.assertTrue(all("Debug" in args and "clean" not in args for args in debug_builds))
        self.assertEqual(len({args[args.index("-derivedDataPath") + 1] for args in debug_builds}), 3)
        testing_paths = {args[args.index("-derivedDataPath") + 1] for args in builds
                         if "build-for-testing" in args or "test-without-building" in args}
        shared_packages = resolve[0][resolve[0].index("-clonedSourcePackagesDirPath") + 1]
        for args in debug_builds:
            debug_path = args[args.index("-derivedDataPath") + 1]
            self.assertTrue(debug_path.endswith("-debug"))
            self.assertIn(debug_path.removesuffix("-debug"), testing_paths)
            # The matrix resolves once; each Debug build reuses that checkout without resolving again.
            self.assertEqual(args[args.index("-clonedSourcePackagesDirPath") + 1], shared_packages)
            self.assertIn("-disableAutomaticPackageResolution", args)
        cleaned = self.assert_cleanup_pairs()
        self.assertEqual(set(cleaned), {destination.split("id=")[1] for destination in destinations})
        lifecycle = [call["args"][1] for call in calls if call["args"][:2] in (
            ["simctl", "create"], ["simctl", "delete"])]
        self.assertEqual(sorted(lifecycle), ["create"] * 3 + ["delete"] * 3)
        existing = [lifecycle[:index + 1].count("create") - lifecycle[:index + 1].count("delete")
                    for index in range(len(lifecycle))]
        self.assertEqual(max(existing), 2, f"two versions run together, never three: {lifecycle}")
        self.assertEqual(self.sentinel.read_text(), "saved session and password")

    def test_default_matrix_runs_one_version_at_a_time(self):
        result = self.run_script("success", "--skip-build", matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        lifecycle = [call["args"][1] for call in self.calls() if call["args"][:2] in (
            ["simctl", "create"], ["simctl", "delete"])]
        self.assertEqual(lifecycle, ["create", "delete"] * 3, "默认逐个版本运行，消除并行资源争用")
        existing = [lifecycle[:index + 1].count("create") - lifecycle[:index + 1].count("delete")
                    for index in range(len(lifecycle))]
        self.assertEqual(max(existing), 1, "任何时刻只有一个版本的模拟器存在")

    def test_explicit_runtime_runs_only_exact_version_and_keeps_result_path(self):
        self.environment["TVOS_RUNNER_TEST_VERSIONS"] = json.dumps(["27.0", "27.10", "28.0"])
        result_path = str((self.root / "single.xcresult").resolve())
        result = self.run_script("success", "--runtime", "27.0", "--skip-build",
                                 "--result-bundle-path", result_path, matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        creates = [call["args"] for call in self.calls() if call["args"][:2] == ["simctl", "create"]]
        self.assertEqual(len(creates), 1)
        self.assertTrue(creates[0][4].endswith("tvOS-27-0"))
        test = next(call["args"] for call in self.calls() if "test-without-building" in call["args"])
        self.assertEqual(test[test.index("-resultBundlePath") + 1], result_path)
        self.assert_owned_cleanup()

    def test_matrix_rejects_missing_or_unavailable_runtime_before_creating_device(self):
        for versions, unavailable, missing in [
            (["26.5", "27.0"], [], "18.5"),
            (["18.5", "26.5", "27.0"], ["26.5"], "26.5"),
            (["18.5", "26.5", "28.0"], [], "27.x"),
        ]:
            with self.subTest(missing=missing):
                self.environment["TVOS_RUNNER_TEST_VERSIONS"] = json.dumps(versions)
                self.environment["TVOS_RUNNER_TEST_UNAVAILABLE"] = json.dumps(unavailable)
                result = self.run_script(matrix=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn(missing, result.stderr)
        self.assertTrue(all(call["args"] == ["simctl", "list", "runtimes", "-j"] for call in self.calls()))

    def test_matrix_validates_supported_device_before_any_creation(self):
        self.environment["TVOS_RUNNER_TEST_NO_DEVICE"] = "26.5"
        result = self.run_script(matrix=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.calls()), 1)

    def test_matrix_continues_after_offline_failure_and_returns_failure(self):
        self.environment["TVOS_RUNNER_TEST_FAIL_RUNTIME"] = "26.5"
        result = self.run_script("success", "--skip-build", matrix=True)
        self.assertEqual(result.returncode, 65)
        self.assertIn("未通过的 tvOS 版本：26.5", result.stderr)
        tests = [call["args"] for call in self.calls() if "test-without-building" in call["args"]]
        self.assertEqual(len(tests), 3)
        self.assertEqual(sum(call["args"][:2] == ["simctl", "delete"] for call in self.calls()), 3)

    def test_backend_matrix_stops_after_first_failure(self):
        self.environment["TVOS_RUNNER_TEST_FAIL_RUNTIME"] = "18.5"
        result = self.run_script("success", "--skip-build", "--include-backend-tests", matrix=True)
        self.assertEqual(result.returncode, 65)
        self.assertEqual(sum(call["args"][:2] == ["simctl", "create"] for call in self.calls()), 1)
        self.assert_owned_cleanup()

    def test_cancellation_stops_every_parallel_version(self):
        self.assert_matrix_cancellation(signal.SIGTERM)

    def test_sigint_stops_every_parallel_version(self):
        self.assert_matrix_cancellation(signal.SIGINT)

    def test_sigterm_with_delete_failure_still_cleans_every_version(self):
        self.environment["TVOS_RUNNER_TEST_DELETE_FAILURE"] = "1"
        self.assert_matrix_cancellation(signal.SIGTERM)

    def test_sigint_with_delete_failure_still_cleans_every_version(self):
        self.environment["TVOS_RUNNER_TEST_DELETE_FAILURE"] = "1"
        self.assert_matrix_cancellation(signal.SIGINT)

    def assert_matrix_cancellation(self, signum):
        self.environment["TVOS_RUNNER_TEST_MODE"] = "interrupt"
        process = subprocess.Popen([sys.executable, str(self.script), "--full", "--parallel", "--skip-build"],
                                   env=self.environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                started = sum("test-without-building" in call["args"] for call in self.calls())
                if started >= 2:
                    break
                time.sleep(0.02)
            self.assertGreaterEqual(sum("test-without-building" in call["args"] for call in self.calls()), 2)
            process.send_signal(signum)
            output, errors = process.communicate(timeout=10)
            creates = [call["args"] for call in self.calls() if call["args"][:2] == ["simctl", "create"]]
            self.assertEqual(process.returncode, 130, f"{creates}\n{errors}")
            self.assertEqual(len(creates), 2, "the queued third version does not start after cancellation")
            cleaned = self.assert_cleanup_pairs()
            self.assertEqual(len(cleaned), 2)
            if self.environment.get("TVOS_RUNNER_TEST_DELETE_FAILURE"):
                self.assertIn("无法清理本次测试模拟器", errors)
                self.assertNotIn("已清理本次创建的测试模拟器", output)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def test_cleanup_failure_is_reported_as_failure(self):
        self.environment["TVOS_RUNNER_TEST_DELETE_FAILURE"] = "1"
        result = self.run_script("success", "--skip-build")
        self.assertEqual(result.returncode, 1)
        self.assertIn("无法清理本次测试模拟器", result.stderr)
        self.assertIn(OWNED_DEVICE, result.stderr)
        self.assertNotIn("已清理本次创建的测试模拟器", result.stdout)
        self.assert_owned_cleanup()

    def test_test_failure_is_not_replaced_by_cleanup_failure(self):
        self.environment["TVOS_RUNNER_TEST_DELETE_FAILURE"] = "1"
        result = self.run_script("test_failure", "--skip-build")
        self.assertEqual(result.returncode, 65)
        self.assertIn("无法清理本次测试模拟器", result.stderr)
        self.assert_owned_cleanup()

    def test_build_failure_cleans_only_owned_device_without_starting_tests(self):
        result = self.run_script("build_failure")
        self.assertEqual(result.returncode, 65)
        self.assertFalse(any("test-without-building" in call["args"] for call in self.calls()))
        self.assert_owned_cleanup()

    def test_compatibility_overrides_reach_xctest_without_rewriting_env_file(self):
        self.environment["MOVIEPILOT_COMPAT_ENV_FILE"] = "/tmp/config with spaces.env"
        self.environment["MOVIEPILOT_COMPAT_ENABLE_SIDE_EFFECTS"] = "false"
        result = self.run_script("success", "--include-backend-tests",
                                 "--only-testing", "MoviePilot-TV-Tests/BackendCompatibilityReadOnlyTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_no_swift_overrides()
        test = next(call for call in self.calls() if call["tool"] == "xcodebuild" and "test-without-building" in call["args"])
        self.assertEqual(test["test_environment"]["TEST_RUNNER_MOVIEPILOT_COMPAT_ENV_FILE"],
                         "/tmp/config with spaces.env")
        self.assertEqual(test["test_environment"]["TEST_RUNNER_MOVIEPILOT_COMPAT_ENABLE_SIDE_EFFECTS"], "false")
        self.assert_owned_cleanup()

    def test_test_failure_cleans_only_owned_device(self):
        result = self.run_script("test_failure", "--skip-build")
        self.assertEqual(result.returncode, 65)
        self.assert_owned_cleanup()

    def test_cancellation_stops_child_and_cleans_only_owned_device(self):
        self.environment["TVOS_RUNNER_TEST_MODE"] = "interrupt"
        process = subprocess.Popen([sys.executable, str(self.script), "--full", "--runtime", "27.0", "--skip-build"],
                                   env=self.environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True)
        try:
            deadline = time.monotonic() + 10
            while not (self.root / "test-started").exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue((self.root / "test-started").exists())
            process.send_signal(signal.SIGTERM)
            _, errors = process.communicate(timeout=10)
            self.assertEqual(process.returncode, 130, errors)
            self.assert_owned_cleanup()
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def test_no_runtime_does_not_create_or_clean_any_device(self):
        result = self.run_script("no_runtime")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.calls()), 1)

    def test_backend_suites_require_explicit_opt_in(self):
        result = self.run_script("success", "--include-backend-tests",
                                 "--only-testing", "MoviePilot-TV-Tests/BackendCompatibilityReadOnlyTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        test = next(call["args"] for call in self.calls() if "test-without-building" in call["args"])
        self.assertFalse(any(arg.startswith("-skip-testing:") for arg in test))
        self.assertIn("-only-testing:MoviePilot-TV-Tests/BackendCompatibilityReadOnlyTests", test)
        self.assert_owned_cleanup()

    def test_cancellation_during_create_recovers_only_owned_device(self):
        self.environment["TVOS_RUNNER_TEST_MODE"]="interrupt_during_create"
        process=subprocess.Popen([sys.executable,str(self.script),"--full","--runtime","27.0","--skip-build"],env=self.environment,
                                 stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            deadline=time.monotonic()+10
            while not (self.root / "create-started").exists() and time.monotonic()<deadline:
                time.sleep(0.02)
            self.assertTrue((self.root / "create-started").exists())
            process.send_signal(signal.SIGTERM)
            _,errors=process.communicate(timeout=10)
            self.assertEqual(process.returncode,130,errors)
            self.assert_owned_cleanup()
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def test_invalid_create_output_recovers_only_owned_device(self):
        result=self.run_script("invalid_create_output", "--skip-build")
        self.assertEqual(result.returncode,1)
        self.assert_owned_cleanup()
        self.assertTrue(any(call["args"]==["simctl","list","devices","-j"] for call in self.calls()))

    def test_create_failure_after_creation_recovers_owned_device(self):
        result=self.run_script("create_failure_after_creation", "--skip-build")
        self.assertEqual(result.returncode,1)
        self.assert_owned_cleanup()

    def test_ambiguous_device_identity_does_not_delete_any_device(self):
        result=self.run_script("ambiguous_create_output", "--skip-build")
        self.assertEqual(result.returncode,1)
        self.assertIn("身份不唯一",result.stderr)
        self.assertFalse(any(call["args"][1] in ("shutdown","delete","erase")
                             for call in self.calls() if call["tool"]=="xcrun"))
        self.assertEqual(self.sentinel.read_text(),"saved session and password")

    def test_existing_destination_cannot_be_passed_to_runner(self):
        result = self.run_script("success", "--destination", "platform=tvOS Simulator,name=Apple TV")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_serial_matrix_finishes_one_version_before_creating_the_next(self):
        result = self.run_script("success", "--serial", "--skip-build", matrix=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        lifecycle = [call["args"][1] for call in self.calls() if call["args"][:2] in (
            ["simctl", "create"], ["simctl", "delete"])]
        self.assertEqual(lifecycle, ["create", "delete"] * 3)


if __name__ == "__main__":
    unittest.main()
