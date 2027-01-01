#!/usr/bin/env python3
"""给 UI 预览的场景截图。

先运行 `python3 scripts/test-tvos.py` 构建，再运行这里。脚本新建模拟器，逐个打开场景，等它走到标题写的画面再截，
最后删掉自己建的模拟器。有场景没走到位或缺回包时列出来，并返回失败。

  python3 scripts/ui-preview-shots.py --docs                        README 和文档的配图，图注在同一处的 README.md
  python3 scripts/ui-preview-shots.py --docs doc.player             只重截一张配图
  python3 scripts/ui-preview-shots.py --out /tmp/shots              全部场景
  python3 scripts/ui-preview-shots.py --out /tmp/shots home 'detail.*'
  python3 scripts/ui-preview-shots.py --list                        只列出场景
"""

import argparse
import fnmatch
import json
from pathlib import Path
import plistlib
import queue
import signal
import subprocess
import sys
import threading
import time
import uuid


REPO = Path(__file__).resolve().parents[1]
# 配图放在仓库外面：全部有十几 MB，文档要用哪张再挑进 main。
DOCS_OUT = REPO.parent / "MoviePilot-TV-文档配图"
BUNDLE_ID = "org.chantxu.MoviePilot-TV.Preview"
DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-4K"
DOCS_GROUP = "文档配图"
# 这张要看的是主屏上的推荐，App 准备好内容后回到主屏再截。
HOME_SCREEN_SCENE = "doc.topShelf"
LAUNCH_ARGUMENTS = ("-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN")


def simctl(*arguments, check=True, timeout=120):
    return subprocess.run(
        ["xcrun", "simctl", *arguments], check=check, timeout=timeout, text=True, capture_output=True).stdout.strip()


def newest_build():
    apps = REPO.glob(".test-tvos-cache/DerivedData/tvos-*-debug/Build/Products/Debug-appletvsimulator/MoviePilot-TV.app")
    built = sorted((app for app in apps if (app / "MoviePilot-TV").exists()), key=lambda app: (app / "MoviePilot-TV").stat().st_mtime)
    if not built:
        sys.exit("还没有构建，先运行 python3 scripts/test-tvos.py")
    app = built[-1]
    identifier = subprocess.run(
        ["/usr/libexec/PlistBuddy", "-c", "Print CFBundleIdentifier", app / "Info.plist"], text=True, capture_output=True).stdout.strip()
    if identifier != BUNDLE_ID:
        sys.exit(f"最新的构建不是预览 App（{identifier}），先在 ai/ui-preview-mode 分支上运行 python3 scripts/test-tvos.py")
    return app


def newest_runtime():
    runtimes = json.loads(simctl("list", "runtimes", "--json"))["runtimes"]
    tvos = [item for item in runtimes if item["isAvailable"] and item["identifier"].split(".")[-1].startswith("tvOS")]
    return max(tvos, key=lambda item: tuple(map(int, item["version"].split("."))))["identifier"]


class Simulator:
    """自己新建、用完就删的一台模拟器，不打开 Simulator 窗口。"""

    def __init__(self, app, runtime):
        self.id = simctl("create", f"MoviePilot-TV Preview Shots {uuid.uuid4().hex[:8]}", DEVICE_TYPE, runtime)
        try:
            simctl("bootstatus", self.id, "-b", timeout=600)
            simctl("install", self.id, str(app))
            self.caches = Path(simctl("get_app_container", self.id, BUNDLE_ID, "data")) / "Library/Caches"
        except BaseException:
            self.delete()
            raise

    def delete(self):
        """电脑忙时 `simctl` 可能超时，关不掉也照样去删；删不掉就把编号写出来。"""
        for action in ("shutdown", "delete"):
            try:
                result = subprocess.run(["xcrun", "simctl", action, self.id], text=True, capture_output=True, timeout=120)
                failure = result.stderr.strip() if result.returncode else ""
            except subprocess.TimeoutExpired:
                failure = "超时"
        if failure:
            print(f"模拟器 {self.id} 没删掉：{failure}", file=sys.stderr)

    def read(self, name):
        try:
            return json.loads((self.caches / name).read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            return None

    def terminate(self):
        simctl("terminate", self.id, BUNDLE_ID, check=False)
        # 紧接着启动会停在主屏。
        time.sleep(1)

    def launch(self, *arguments):
        simctl("launch", self.id, BUNDLE_ID, *LAUNCH_ARGUMENTS, *arguments)

    def catalog(self):
        self.launch()
        for _ in range(120):
            if (scenes := self.read("UIPreviewCatalog.json")) is not None:
                return scenes
            time.sleep(0.5)
        sys.exit("预览 App 没有打开")

    def screenshot(self, path):
        """电脑忙时 `simctl` 存好图也可能不退出，所以只等文件写完。"""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.unlink(missing_ok=True)
        for _ in range(3):
            process = subprocess.Popen(
                ["xcrun", "simctl", "io", self.id, "screenshot", "--type=png", str(path)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    if path.exists() and path.read_bytes().endswith(b"IEND\xaeB`\x82"):
                        return
                    time.sleep(0.1)
            finally:
                process.kill()
                process.wait()
        raise OSError("截图没有写出来")

    def put_first_on_home_screen(self):
        """主屏推荐只显示焦点所在 App 的，回到主屏时焦点在第一个图标上。图标顺序要关机改。"""
        order = Path.home() / f"Library/Developer/CoreSimulator/Devices/{self.id}/data/Library/com.apple.HeadBoard/AppOrder.plist"
        for _ in range(60):
            layout = plistlib.loads(order.read_bytes()) if order.exists() else {}
            icons = layout.get("HBRootFolderKey", {}).get("HBFolderItemsKey", [])
            mine = [icon for icon in icons if icon.get("HBAppIdentifierKey") == BUNDLE_ID]
            if mine:
                break
            time.sleep(0.5)
        else:
            raise OSError("主屏上没有预览 App 的图标")
        simctl("shutdown", self.id)
        icons.remove(mine[0])
        icons.insert(0, mine[0])
        for index, icon in enumerate(icons):
            icon["HBAppGridOrderKey"] = 11000 + index * 1000
        order.write_bytes(plistlib.dumps(layout))
        simctl("bootstatus", self.id, "-b", timeout=600)

    def shoot(self, scene, path, settle, timeout):
        """返回这个场景的问题，没有问题时为空。"""
        is_home_screen = scene["id"] == HOME_SCREEN_SCENE
        if is_home_screen:
            self.put_first_on_home_screen()
        # 先关掉上一个场景，它退出前还可能写报告。
        self.terminate()
        (self.caches / "UIPreviewReport.json").unlink(missing_ok=True)
        self.launch("-uiPreviewScene", scene["id"])

        def report():
            content = self.read("UIPreviewReport.json")
            return content if content and content["scene"] == scene["id"] else None

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline and not (report() or {}).get("isFinished"):
            time.sleep(0.3)
        # 图片淡入和转场做完再截。
        time.sleep(settle)
        if is_home_screen:
            self.terminate()
            time.sleep(8)
        self.screenshot(path)
        # 截图时再读一次：画面停稳的这几秒里也可能发现缺回包。
        final = report()
        if not final:
            return ["没有打开"]
        return final["problems"] + ([] if final["isFinished"] else [f"{timeout} 秒内没有走完"])


def shrink(path, width):
    """模拟器截的是 4K，文档用的图缩小后存成 JPEG。"""
    target = path.with_suffix(".jpg")
    subprocess.run(
        ["sips", "-Z", str(width), "-s", "format", "jpeg", "-s", "formatOptions", "82", str(path), "--out", str(target)],
        check=True, capture_output=True)
    path.unlink()


def write_index(scenes, out):
    """配图清单：按文档的章节列出每张图和图注。"""
    lines = ["# 文档配图", "", "由 `scripts/ui-preview-shots.py --docs` 生成，画面和片源都是示例。要换图注或增减图片，改 `ai/ui-preview-mode` 分支的 `UIPreviewDocs.swift` 后重新截图。"]
    chapter = None
    for scene in scenes:
        if scene["chapter"] != chapter:
            chapter = scene["chapter"]
            lines += ["", f"## {chapter}"]
        name = scene["id"].removeprefix("doc.") + ".jpg"
        lines += ["", f"`{name}` {scene['title']}", "", f"![{scene['title']}]({name})"]
    (out / "README.md").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scenes", nargs="*", help="场景编号，可以用 * 匹配；不写就是全部")
    parser.add_argument("--docs", action="store_true", help=f"只截「{DOCS_GROUP}」，默认写进 {DOCS_OUT}")
    parser.add_argument("--list", action="store_true", help="只列出场景，不截图")
    parser.add_argument("--out", type=Path, help="截图放在哪里")
    parser.add_argument("--jobs", type=int, default=1, choices=(1, 2), help="同时用几台模拟器")
    parser.add_argument("--settle", type=float, default=2.5, help="走到画面后再等几秒")
    parser.add_argument("--timeout", type=float, default=90, help="一个场景最多等几秒")
    options = parser.parse_args()
    out = options.out or (DOCS_OUT if options.docs else None)
    if out is None and not options.list:
        parser.error("用 --out 写明截图放在哪里")

    app, runtime = newest_build(), newest_runtime()
    # 被要求停止时也走到最后，把自己建的模拟器删掉。
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("已停止"))
    simulators = []
    problems = []
    finished = []
    try:
        simulators.append(Simulator(app, runtime))
        scenes = simulators[0].catalog()
        if options.docs:
            scenes = [scene for scene in scenes if scene["group"] == DOCS_GROUP]
        if options.scenes:
            scenes = [scene for scene in scenes if any(fnmatch.fnmatchcase(scene["id"], pattern) for pattern in options.scenes)]
        if options.list:
            for scene in scenes:
                print(f"{scene['group']}\t{scene['id']}\t{scene['title']}")
            return
        if not scenes:
            sys.exit("没有符合的场景")
        if options.jobs == 2 and len(scenes) > 1:
            simulators.append(Simulator(app, runtime))
        waiting = queue.SimpleQueue()
        for scene in scenes:
            waiting.put(scene)

        def work(simulator):
            while True:
                try:
                    scene = waiting.get_nowait()
                except queue.Empty:
                    return
                path = out / f"{scene['id'].removeprefix('doc.')}.png"
                try:
                    found = simulator.shoot(scene, path, options.settle, options.timeout)
                    if options.docs:
                        shrink(path, 1600)
                except Exception as error:
                    found = [f"截图失败：{error!r}"]
                finished.append(scene["id"])
                if found:
                    problems.append(scene["id"])
                print("\n  ".join([("✗ " if found else "✓ ") + scene["id"], *found]), flush=True)

        workers = [threading.Thread(target=work, args=(simulator,), daemon=True) for simulator in simulators]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
    finally:
        for simulator in simulators:
            simulator.delete()

    if len(finished) < len(scenes):
        sys.exit(f"只截了 {len(finished)} 个，还差 {len(scenes) - len(finished)} 个")
    if options.docs and not options.scenes:
        write_index(scenes, out)
    print(f"\n截了 {len(scenes)} 个场景，图在 {out}")
    if problems:
        sys.exit(f"{len(problems)} 个有问题：{'、'.join(problems)}")


if __name__ == "__main__":
    main()
