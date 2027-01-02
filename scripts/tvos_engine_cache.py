"""Reuse the local simulator build of AetherEngine, never a device or release binary."""

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET


PROJECT = "MoviePilot-TV.xcodeproj"
LOCKFILE = "xcshareddata/swiftpm/Package.resolved"
ENGINE = "AetherEngine"
ENGINE_VERSION = "8.1.0"
BUNDLE = "AetherEngine_AetherEngine.bundle"
# Keep this adapter tied to the package graph it was verified against.
REVISIONS = {
    "aetherengine": "ddfce11ee70606580a7e2987689367cb7fe36218",
    "ffmpegbuild-spm": "804de5f59c7eb51a49aeb2e1188919974cbc7b05",
    "libdovi": "3d77238a9be6d07d1a27c1b6bc8080e10bb3cbf7",
}


def read_tool(*command):
    return subprocess.check_output(command, text=True, stderr=subprocess.PIPE).strip()


def matching_checkouts(packages, *, allow_missing):
    for name in ("AetherEngine", "FFmpegBuild-SPM", "LibDovi"):
        path = packages / "checkouts" / name
        if allow_missing and not path.exists():
            continue
        git = ["git", "--no-optional-locks", "-C", str(path)]
        if (read_tool(*git, "rev-parse", "HEAD") != REVISIONS[name.lower()]
                or read_tool(*git, "status", "--porcelain")):
            return False
    return True


def manifest(traits):
    # A binaryTarget cannot declare dependencies. Keep a source target in the
    # product so Xcode imports Dovi's headers and embeds FFmpeg's frameworks.
    return f"""// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "AetherEngine",
    platforms: [.tvOS("17.4")],
    products: [.library(name: "AetherEngine", targets: ["AetherEngine", "EngineLinkage"])],
    traits: [{traits}],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/FFmpegBuild-SPM", exact: "4.5.0"),
        .package(url: "https://github.com/superuser404notfound/LibDovi", exact: "2.4.0"),
    ],
    targets: [
        .binaryTarget(name: "AetherEngine", path: "AetherEngine.xcframework"),
        .target(name: "EngineLinkage", dependencies: [
            .product(name: "AetherFFmpegBuild", package: "FFmpegBuild-SPM"),
            .product(name: "Dovi", package: "LibDovi"),
        ]),
    ]
)
"""


def engine_traits(pbx):
    # Xcode can reorder the keys of a package reference when saving a project.
    try:
        objects = json.loads(read_tool("/usr/bin/plutil", "-extract", "objects", "json", "-o", "-", str(pbx)))
    except (subprocess.CalledProcessError, ValueError):
        return None
    if not isinstance(objects, dict):
        return None
    matches = [obj for obj in objects.values() if isinstance(obj, dict)
               and obj.get("repositoryURL") == "https://github.com/superuser404notfound/AetherEngine"]
    if len(matches) != 1:
        return None
    spec = matches[0]
    if (spec.get("isa") != "XCRemoteSwiftPackageReference"
            or spec.get("requirement") != {"kind": "exactVersion", "version": ENGINE_VERSION}
            or spec.keys() - {"isa", "repositoryURL", "requirement", "traits"}):
        return None
    traits = spec.get("traits", [])
    if not isinstance(traits, list) or not all(isinstance(name, str) for name in traits):
        return None
    supported = {"DolbyVisionStillReshaping", "DolbyVisionFelCurves", "BitstreamMediaClock"}
    return set(traits) if supported.issuperset(traits) else None


def prepare(repo, cache, configuration, swift_flags=()):
    if configuration not in ("Debug", "Testing") or platform.machine() != "arm64" or any(os.environ.get(k) for k in (
        "CI", "XCODE_XCCONFIG_FILE", "TOOLCHAINS", "SWIFT_EXEC", "SDKROOT",
    )):
        return None
    project = repo / PROJECT
    traits = engine_traits(project / "project.pbxproj")
    if traits is None:
        return None
    lock = project / "project.xcworkspace" / LOCKFILE
    mirror = lock.parent / "configuration/mirrors.json"
    resolved = lock.read_bytes()
    revisions = {p["identity"]: p["state"].get("revision") for p in json.loads(resolved)["pins"]}
    if not REVISIONS.items() <= revisions.items():
        return None
    package = manifest(", ".join(f'.trait(name: "{name}")' for name in sorted(traits)))
    # The compiled swiftmodule is only portable within an identical toolchain.
    inputs = [read_tool("git", "-C", str(repo), "rev-parse", "--path-format=absolute", "--git-common-dir"),
              read_tool("xcodebuild", "-version"), read_tool("xcrun", "--sdk", "appletvsimulator",
                                                           "--show-sdk-build-version"),
              configuration, package, sorted(REVISIONS.items()), "v2", *swift_flags]
    key = hashlib.sha256(json.dumps(inputs).encode()).hexdigest()
    return EngineCache(cache / key / ENGINE, package, resolved, mirror.read_bytes() if mirror.is_file() else None,
                       configuration)


class EngineCache:
    def __init__(self, root, package, resolved, mirror, configuration):
        self.root = root
        self.package = package
        self.resolved = resolved
        self.mirror = mirror
        self.configuration = configuration

    def complete(self, root=None):
        root = self.root if root is None else root
        xcframework = root / "AetherEngine.xcframework"
        framework = xcframework / "tvos-arm64-simulator/AetherEngine.framework"
        files = (root / "Package.swift", root / "Sources/EngineLinkage/Linkage.swift", xcframework / "Info.plist",
                 framework / "Info.plist", framework / ENGINE, framework / BUNDLE / "silent-atmos.mp4",
                 framework / BUNDLE / "Info.plist", framework / BUNDLE / "PrivacyInfo.xcprivacy",
                 framework / "Modules/AetherEngine.swiftmodule/arm64-apple-tvos-simulator.swiftmodule")
        return (all(path.is_file() and path.stat().st_size for path in files)
                and (root / "Package.swift").read_bytes() == self.package.encode())

    @contextmanager
    def populate_if_missing(self, emit):
        # Serialize only producers of this exact engine variant. A waiting build
        # can reuse the published framework, or take over after a failed producer.
        if not self.complete():
            self.root.parent.mkdir(parents=True, exist_ok=True)
            with (self.root.parent / "populate.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    emit(f"等待复用 {self.configuration} 的 AetherEngine…")
                    fcntl.flock(lock, fcntl.LOCK_EX)
                if not self.complete():
                    yield True
                    return
        yield False

    def workspace(self, repo, derived, source_packages, binary_packages):
        # Once a tree has a native source build, leave that incremental graph alone.
        if (derived / "Build/Products" / (self.configuration + "-appletvsimulator") / "AetherEngine.o").exists():
            return None
        # Respect local source edits and validate the checkouts Xcode will actually link.
        if not self.complete() or not all(matching_checkouts(path, allow_missing=True)
                                          for path in (source_packages, binary_packages)):
            return None
        workspace = derived / "MoviePilotLocal.xcworkspace"
        lock = workspace / LOCKFILE
        mirror = lock.parent / "configuration/mirrors.json"
        mirror.parent.mkdir(parents=True, exist_ok=True)
        xml = ET.Element("Workspace", version="1.0")
        for path in (repo / PROJECT, self.root):
            ET.SubElement(xml, "FileRef", location="absolute:" + str(path))
        for path, data in [(workspace / "contents.xcworkspacedata", ET.tostring(xml, encoding="utf-8")),
                           (lock, self.resolved), (mirror, self.mirror)]:
            if data is None:
                path.unlink(missing_ok=True)
            elif not path.exists() or path.read_bytes() != data:
                path.write_bytes(data)
        return workspace

    def publish(self, derived, packages):
        if self.complete():
            return
        products = derived / "Build/Products" / (self.configuration + "-appletvsimulator")
        if not (products / "AetherEngine.o").is_file():
            return
        if not matching_checkouts(packages, allow_missing=False):
            return
        self.root.parent.mkdir(parents=True, exist_ok=True)
        # A concurrent consumer only sees a fully assembled package.
        with tempfile.TemporaryDirectory(dir=self.root.parent) as tmp:
            stage = Path(tmp) / ENGINE
            sources = stage / "Sources/EngineLinkage"
            sources.mkdir(parents=True)
            (sources / "Linkage.swift").write_text("// Framework dependencies for the binary target.\n")
            (stage / "Package.swift").write_text(self.package)
            framework = Path(tmp) / "AetherEngine.framework"
            framework.mkdir()
            shutil.copytree(products / "AetherEngine.swiftmodule", framework / "Modules/AetherEngine.swiftmodule")
            shutil.copytree(products / BUNDLE, framework / BUNDLE)
            (framework / "Info.plist").write_bytes(plistlib.dumps(dict(
                CFBundleExecutable=ENGINE, CFBundleIdentifier="org.chantxu.MoviePilot-TV.LocalEngine",
                CFBundlePackageType="FMWK", CFBundleName=ENGINE, CFBundleVersion="1",
                CFBundleShortVersionString=ENGINE_VERSION, MinimumOSVersion="17.4",
                CFBundleSupportedPlatforms=["AppleTVSimulator"],
            )))
            sdk = ["xcrun", "--sdk", "appletvsimulator"]
            read_tool(*sdk, "swiftc", "-emit-library", "-sdk", read_tool(*sdk, "--show-sdk-path"),
                      "-target", "arm64-apple-tvos17.4-simulator", "-module-name", ENGINE,
                      "-Xlinker", "-install_name", "-Xlinker", "@rpath/AetherEngine.framework/AetherEngine",
                      "-F", str(products), "-L", str(products), "-ldovi",
                      "-profile-generate",
                      str(products / "AetherEngine.o"), "-o", str(framework / ENGINE))
            read_tool("xcodebuild", "-create-xcframework", "-allow-internal-distribution",
                      "-framework", str(framework), "-output", str(stage / "AetherEngine.xcframework"))
            # The runner holds the per-engine lock. Only retire a broken entry once
            # its replacement has passed the same checks used by readers.
            if not self.complete(stage):
                raise OSError("新生成的引擎缓存不完整")
            if self.root.exists():
                self.root.rename(Path(tmp) / "incomplete")
            stage.rename(self.root)
