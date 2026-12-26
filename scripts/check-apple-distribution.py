"""Check the Xcode project before archiving for TestFlight or the App Store."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlsplit


PROJECT = Path(__file__).resolve().parents[1] / "MoviePilot-TV.xcodeproj" / "project.pbxproj"
TRAIT = "BitstreamMediaClock"


def engine_traits(path):
    raw = subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(path)])
    project = json.loads(raw)
    objects = project["objects"]
    references = objects[project["rootObject"]]["packageReferences"]
    engines = []
    for reference in references:
        package = objects[reference]
        if package["isa"] != "XCRemoteSwiftPackageReference":
            continue
        name = urlsplit(package["repositoryURL"]).path.rstrip("/").split("/")[-1].lower()
        if name.removesuffix(".git") == "aetherengine":
            engines.append(package)
    if len(engines) != 1:
        raise ValueError("无法唯一确定 AetherEngine 远程包")
    # AetherEngine 7.86.0 defaults to no optional components.
    traits = engines[0].get("traits", [])
    if not isinstance(traits, list) or not all(isinstance(item, str) for item in traits):
        raise ValueError("无法识别 AetherEngine 的 traits 配置")
    return traits


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-file", type=Path, default=PROJECT)
    parser.add_argument("--archive-warning", action="store_true",
                        help="Archive 时尚未选择分发渠道，对侧载专用配置只给出警告")
    args = parser.parse_args()
    try:
        traits = engine_traits(args.project_file)
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError) as exc:
        print(f"error: 无法核对 AetherEngine 的构建选项。{exc}", file=sys.stderr)
        return 1
    if TRAIT in traits:
        level = "warning" if args.archive_warning else "error"
        print(f"{level}: 该配置启用了 {TRAIT}，仅供侧载。提交 TestFlight 或 App Store 前"
              "请在 AetherEngine 包设置中取消勾选并重新归档。关闭应用内 TrueHD 开关无效。", file=sys.stderr)
        return 0 if args.archive_warning else 1
    print(f"AetherEngine 工程配置未启用 {TRAIT}。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
