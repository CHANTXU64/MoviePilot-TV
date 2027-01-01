"""为 tvOS 断供实验生成离线片源，测试宿主内部的 HTTP 服务按清单隐藏一个视频包。

python3 scripts/trial-fixtures.py /private/tmp/trial-fixtures
TEST_RUNNER_MPTV_TRIAL_FIXTURES=/private/tmp/trial-fixtures python3 scripts/test-tvos.py \
    --only-testing MoviePilot-TV-Tests/TrialStreamTests
另设 TEST_RUNNER_MPTV_TRIAL_LONG=1 会实际断供 10、30、45 秒。
测试真机时改用 MoviePilot-TV-Tests/Fixtures/TrialOffline.bundle 作为生成目录，不设置路径变量。
"""
import argparse
import json
from pathlib import Path
import subprocess


def make(directory, name, codec):
    video = directory / name
    subtitles = directory / "trial.srt"
    subtitles.write_text("1\n00:00:01,000 --> 00:00:04,000\nFirst\n\n"
                         "2\n00:00:14,500 --> 00:00:18,000\nAfter gap\n", encoding="utf-8")
    mp4 = video.suffix == ".mp4"
    options = (["-preset", "ultrafast", "-sc_threshold", "0"] if codec == "libx264" else ["-bf", "0"])
    shift = 3 if name == "offset.mp4" else 0
    if shift:
        options.extend(["-output_ts_offset", str(shift)])
    if name == "head.mp4":
        options.extend(["-movflags", "+faststart"])
    subprocess.run([
        "ffmpeg", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i",
        "testsrc2=size=512x288:rate=24:duration=22", "-f", "lavfi", "-i",
        "anullsrc=r=48000:cl=stereo:d=22", "-i", str(subtitles),
        "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s",
        "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=zho",
        "-c:a", "aac", "-c:s", "mov_text" if mp4 else "srt",
        "-c:v", codec, "-g", "48", "-b:v", "2200k", "-threads", "2", *options, str(video),
    ], check=True)
    packets = json.loads(subprocess.check_output([
        "ffprobe", "-loglevel", "error", "-select_streams", "v:0", "-show_packets",
        "-show_entries", "packet=pts_time,pos,size,flags", "-of", "json", str(video),
    ]))["packets"]
    hole = next(p for p in packets if float(p["pts_time"]) >= 10.5 + shift and "K" not in p["flags"])
    target = next(p for p in packets if "K" in p["flags"] and float(p["pts_time"]) >= 13.9 + shift)
    return dict(name=name, offset=int(hole["pos"]), length=int(hole["size"]),
                resumeMS=round(1000 * (float(target["pts_time"]) - shift)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    directory = parser.parse_args().directory
    directory.mkdir(parents=True, exist_ok=False)
    samples = [make(directory, name, codec) for name, codec in [
        ("head.mp4", "libx264"), ("tail.mp4", "libx264"),
        ("native.mkv", "libx264"), ("software.mkv", "mpeg4"),
    ]]
    offset = make(directory, "offset.mp4", "libx264")
    (directory / "offset.json").write_text(json.dumps(offset), encoding="utf-8")
    manifest = json.dumps(samples, indent=2)
    (directory / "samples.json").write_text(manifest, encoding="utf-8")
    print(manifest)


if __name__ == "__main__":
    main()
