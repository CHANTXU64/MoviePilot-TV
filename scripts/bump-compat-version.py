#!/usr/bin/env python3
"""机械同步 MoviePilot 兼容版本登记，并校验跨文件版本一致性。

职责分离：
- 本脚本只处理确定性的机械同步（登记表、远端兼容清单、README 徽章、测试断言、
  OpenAPI 基线夹具、来源清单、差异矩阵行、文档版本表行）和跨文件一致性校验；
- 源码语义审查、核对小节正文（docs/backend-version-compatibility.md）与功能候选清点
  （docs/frontend-update-todo.md）仍由研发或 AI 在确认无破坏性变更后撰写。

原子性保证：
- 更新前先在内存中渲染全部目标文件并完成检查；
- 写盘前保存原文件快照，落盘失败或后置一致性校验失败时自动回滚全部文件。

用法：
    python3 scripts/bump-compat-version.py --check
    python3 scripts/bump-compat-version.py --check --git-ref origin/main
    python3 scripts/bump-compat-version.py --version v3.3.2 \
        --frontend-version v3.3.2 \
        --summary "描述本次上游改动与 TV 兼容结论"
"""

import argparse
from datetime import date, datetime, timezone
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys


REPO = Path(__file__).resolve().parents[1]
DUMPER_PATH = REPO / "scripts" / "dump-upstream-openapi.py"

REL_PATHS = {
    "registry": "MoviePilot-TV/Models/BackendCompatibility.swift",
    "xcconfig": "Configuration/Base.xcconfig",
    "readme": "README.md",
    "remote_manifest": "compatibility.json",
    "system_tests": "MoviePilot-TV-Tests/SystemVersionInfoTests.swift",
    "offline_tests": "MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift",
    "baseline": "MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json",
    "compat_doc": "docs/backend-version-compatibility.md",
    "matrix_doc": "docs/upstream-openapi-matrix.md",
    "openapi_manifest": "docs/upstream-openapi-manifest.json",
}


class CompatBumpError(RuntimeError):
    """兼容版本登记或一致性校验失败。"""


def load_dumper():
    spec = importlib.util.spec_from_file_location("dump_upstream_openapi", DUMPER_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _paths(repo_root):
    root = Path(repo_root)
    return {key: root / rel for key, rel in REL_PATHS.items()}


def _read_text(repo_root, key, git_ref=None):
    rel = REL_PATHS[key]
    if git_ref is None:
        return (Path(repo_root) / rel).read_text(encoding="utf-8")
    result = subprocess.run(
        ["git", "-C", str(repo_root), "show", f"{git_ref}:{rel}"],
        capture_output=True,
        text=True,
    )
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise CompatBumpError(f"无法读取 {git_ref}:{rel}：{detail}")
    return result.stdout


def _extract_version_strings(block):
    return re.findall(r'"(v\d+\.\d+\.\d+(?:-[1-9]\d*)?)"', block)


def read_registry_versions(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "registry", git_ref)
    match = re.search(
        r"static let current = BackendCompatibilityRegistry\(\s*versions:\s*\[(.*?)\]\.map",
        text,
        re.S,
    )
    if not match:
        raise CompatBumpError("无法在 BackendCompatibility.swift 中定位 BackendCompatibilityRegistry.current")
    return _extract_version_strings(match.group(1))


def read_app_marketing_version(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "xcconfig", git_ref)
    match = re.search(r"^\s*MARKETING_VERSION\s*=\s*([^\s]+)\s*$", text, re.M)
    if not match:
        raise CompatBumpError("无法在 Configuration/Base.xcconfig 中读取 MARKETING_VERSION")
    return match.group(1)


def read_readme_backend_version(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "readme", git_ref)
    match = re.search(r"img\.shields\.io/badge/MoviePilot-(v[^-\s]+(?:-[1-9]\d*)?)-darkviolet", text)
    if not match:
        raise CompatBumpError("无法在 README.md 中定位 MoviePilot 版本徽章")
    return match.group(1)


def read_system_version_tests(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "system_tests", git_ref)
    latest_match = re.search(
        r'XCTAssertEqual\(\s*AppVersionInfo\.latestCompatibleMoviePilotVersion,\s*"([^"]+)"\s*\)',
        text,
        re.S,
    )
    if not latest_match:
        raise CompatBumpError("无法在 SystemVersionInfoTests.swift 中定位 latestCompatibleMoviePilotVersion 断言")
    list_match = re.search(
        r"XCTAssertEqual\(\s*BackendCompatibilityRegistry\.current\.versions\.map\(\\\.description\),\s*\[(.*?)\]\s*\)",
        text,
        re.S,
    )
    if not list_match:
        raise CompatBumpError("无法在 SystemVersionInfoTests.swift 中定位登记表版本数组断言")
    return {
        "latest": latest_match.group(1),
        "versions": _extract_version_strings(list_match.group(1)),
    }


def read_offline_baseline_version(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "offline_tests", git_ref)
    match = re.search(r'XCTAssertEqual\(\s*baseline\.version,\s*"([^"]+)"\s*\)', text, re.S)
    if not match:
        raise CompatBumpError("无法在 OpenAPIContractOfflineTests.swift 中定位 baseline.version 断言")
    return match.group(1)


def read_baseline_fixture_version(repo_root=REPO, git_ref=None):
    data = json.loads(_read_text(repo_root, "baseline", git_ref))
    version = (data.get("info") or {}).get("version")
    if not isinstance(version, str) or not version:
        raise CompatBumpError("openapi-baseline.json 缺少有效的 info.version")
    return version


def read_compatibility_doc_table(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "compat_doc", git_ref)
    rows = []
    in_section = False
    for line in text.splitlines():
        if line.strip() == "## 已登记版本":
            in_section = True
            continue
        if in_section and line.startswith("## "):
            break
        if not in_section:
            continue
        match = re.match(
            r"^\|\s*(v[0-9.\-]+)\s*\|\s*([0-9a-f]{40})\s*\|\s*(v[0-9.\-]+)\s*\|\s*(.+?)\s*\|$",
            line,
        )
        if match:
            rows.append(
                {
                    "tag": match.group(1),
                    "commit": match.group(2),
                    "frontendVersion": match.group(3),
                    "summary": match.group(4),
                }
            )
    if not rows:
        raise CompatBumpError("无法在 docs/backend-version-compatibility.md 中解析「已登记版本」表格")
    return rows


def read_matrix_versions(repo_root=REPO, git_ref=None):
    text = _read_text(repo_root, "matrix_doc", git_ref)
    versions = []
    for line in text.splitlines():
        match = re.match(r"^\|\s*(v\d+\.\d+\.\d+(?:-[1-9]\d*)?)\s*\|\s*\d+\s*\|\s*\d+\s*\|", line)
        if match:
            versions.append(match.group(1))
    if not versions:
        raise CompatBumpError("无法在 docs/upstream-openapi-matrix.md 中解析版本矩阵行")
    return versions


def read_manifest_entries(repo_root=REPO, git_ref=None):
    data = json.loads(_read_text(repo_root, "openapi_manifest", git_ref))
    versions = data.get("versions")
    if not isinstance(versions, list) or not versions:
        raise CompatBumpError("docs/upstream-openapi-manifest.json 缺少有效的 versions 列表")
    return versions


def read_remote_manifest_segment(repo_root=REPO, git_ref=None):
    """返回当前 MARKETING_VERSION 及其在 compatibility.json 中对应的精确段版本列表。"""
    marketing_version = read_app_marketing_version(repo_root, git_ref)
    remote = json.loads(_read_text(repo_root, "remote_manifest", git_ref))
    segments = remote.get("segments")
    if not isinstance(segments, list):
        raise CompatBumpError("compatibility.json 缺少 segments 数组")
    matched = [seg for seg in segments if seg.get("tvVersion") == marketing_version]
    if len(matched) != 1:
        raise CompatBumpError(
            f"compatibility.json 必须包含且仅包含一条当前 TV 版本 {marketing_version} 的精确段"
        )
    compat_versions = matched[0].get("compatibleMoviePilotVersions")
    if not isinstance(compat_versions, list):
        raise CompatBumpError(
            f"compatibility.json {marketing_version} 段缺少 compatibleMoviePilotVersions 数组"
        )
    return marketing_version, compat_versions


def check_consistency(repo_root=REPO, git_ref=None):
    """核对仓库（或指定 git ref）中全部兼容版本真相来源是否一致，返回错误消息列表。"""
    dumper = load_dumper()
    errors = []

    registry = read_registry_versions(repo_root, git_ref)
    if not registry:
        return ["BackendCompatibility.swift 登记表为空"]

    parsed = []
    for version in registry:
        key = dumper.parse_stable_version(version)
        if key is None:
            errors.append(f"BackendCompatibility.swift 包含无效版本号：{version}")
        else:
            parsed.append((key, version))
    if len(set(registry)) != len(registry):
        errors.append("BackendCompatibility.swift 登记表存在重复版本")
    if [item[1] for item in sorted(parsed, key=lambda item: item[0])] != registry:
        errors.append("BackendCompatibility.swift 登记表未按版本号升序排列")

    latest = registry[-1]
    v3_plus_registry = [
        version
        for version in registry
        if (dumper.parse_stable_version(version) or (0,))[0] >= 3
    ]

    system_tests = read_system_version_tests(repo_root, git_ref)
    if system_tests["versions"] != registry:
        errors.append(
            "SystemVersionInfoTests.swift 登记表断言与 BackendCompatibility.swift 不一致"
        )
    if system_tests["latest"] != latest:
        errors.append(
            f"SystemVersionInfoTests.swift latestCompatibleMoviePilotVersion={system_tests['latest']}，"
            f"与登记表最新 {latest} 不一致"
        )

    readme_version = read_readme_backend_version(repo_root, git_ref)
    if readme_version != latest:
        errors.append(f"README.md 徽章版本 {readme_version} 与登记表最新 {latest} 不一致")

    baseline_version = read_baseline_fixture_version(repo_root, git_ref)
    if baseline_version != latest:
        errors.append(f"openapi-baseline.json 版本 {baseline_version} 与登记表最新 {latest} 不一致")

    offline_version = read_offline_baseline_version(repo_root, git_ref)
    if offline_version != baseline_version:
        errors.append(
            f"OpenAPIContractOfflineTests.swift 钉住的基线版本 {offline_version} "
            f"与 openapi-baseline.json ({baseline_version}) 不一致"
        )

    doc_rows = read_compatibility_doc_table(repo_root, git_ref)
    doc_versions = [row["tag"] for row in doc_rows]
    if doc_versions != registry:
        errors.append(
            "docs/backend-version-compatibility.md「已登记版本」表与 BackendCompatibility.swift 不一致"
        )

    manifest_entries = read_manifest_entries(repo_root, git_ref)
    manifest_tags = [entry.get("tag") for entry in manifest_entries]
    if manifest_tags != v3_plus_registry:
        errors.append(
            "docs/upstream-openapi-manifest.json 的版本列表与 v3+ 登记表不一致"
        )

    matrix_versions = read_matrix_versions(repo_root, git_ref)
    if matrix_versions != v3_plus_registry:
        errors.append(
            "docs/upstream-openapi-matrix.md 矩阵行与 v3+ 登记表不一致"
        )

    try:
        marketing_version, compat_versions = read_remote_manifest_segment(repo_root, git_ref)
    except CompatBumpError as error:
        errors.append(str(error))
    else:
        registry_set = set(registry)
        for version in compat_versions:
            if dumper.parse_stable_version(version) is None:
                errors.append(f"compatibility.json ({marketing_version}) 包含无效版本：{version}")
            elif version not in registry_set:
                errors.append(f"compatibility.json ({marketing_version}) 包含未在登记表登记的版本：{version}")

    return errors


def _next_hotfix_tag(tag, dumper):
    major, minor, patch, hotfix = dumper.parse_stable_version(tag)
    return f"v{major}.{minor}.{patch}-{hotfix + 1}"


def _render_registry_swift(text, tag):
    pattern = re.compile(
        r"(static let current = BackendCompatibilityRegistry\(\s*versions:\s*\[.*?)(    \]\.map)",
        re.S,
    )
    match = pattern.search(text)
    if not match:
        raise CompatBumpError("无法更新 BackendCompatibility.swift")
    prefix = match.group(1)
    if not prefix.endswith("\n"):
        prefix += "\n"
    return text[: match.start()] + f'{prefix}      "{tag}",\n' + match.group(2) + text[match.end() :]


def _render_remote_manifest(text, marketing_version, previous, tag, dumper):
    data = json.loads(text)
    segments = data.get("segments")
    if not isinstance(segments, list):
        raise CompatBumpError("compatibility.json 缺少 segments 数组")
    matched = [seg for seg in segments if seg.get("tvVersion") == marketing_version]
    if len(matched) != 1:
        raise CompatBumpError(f"compatibility.json 未找到唯一的 {marketing_version} 精确段")
    versions = list(matched[0].get("compatibleMoviePilotVersions") or [])
    if previous not in versions:
        raise CompatBumpError(
            f"compatibility.json 的当前 TV 段 {marketing_version} 未包含上一登记版本 {previous}"
            f"（现有：{', '.join(versions) or '空'}）；不能跳过可能含 TV 适配要求的版本直接把 {tag} "
            "下发给旧二进制。请先核对已发布二进制并改用 --skip-remote-manifest，或等新版 TV 发布后再更新。"
        )
    if tag not in versions:
        versions.append(tag)
        versions.sort(key=lambda item: dumper.parse_stable_version(item))
    matched[0]["compatibleMoviePilotVersions"] = versions
    return json.dumps(data, ensure_ascii=False, indent=2) + "\n"


def _render_readme(text, previous, tag):
    old = f"img.shields.io/badge/MoviePilot-{previous}-darkviolet"
    new = f"img.shields.io/badge/MoviePilot-{tag}-darkviolet"
    if text.count(old) != 1:
        raise CompatBumpError(f"README.md 中未找到唯一的 {previous} 徽章")
    return text.replace(old, new, 1)


def _render_system_version_tests(text, previous, tag, dumper):
    # 1. latestCompatibleMoviePilotVersion（容忍参数间换行）
    latest_pattern = re.compile(
        r'(XCTAssertEqual\(\s*AppVersionInfo\.latestCompatibleMoviePilotVersion,\s*")'
        + re.escape(previous)
        + r'("\s*\))',
        re.S,
    )
    latest_matches = list(latest_pattern.finditer(text))
    if len(latest_matches) != 1:
        raise CompatBumpError("SystemVersionInfoTests.swift 未找到唯一的 latestCompatibleMoviePilotVersion 断言")
    match = latest_matches[0]
    text = text[: match.start()] + match.group(1) + tag + match.group(2) + text[match.end() :]

    # 2. testProductionRegistryListsSourceReviewedVersions 数组末尾追加
    array_pattern = re.compile(
        r'(XCTAssertEqual\(\s*BackendCompatibilityRegistry\.current\.versions\.map\(\\\.description\),\s*\[.*?"'
        + re.escape(previous)
        + r'",)(\s*\])',
        re.S,
    )
    array_match = array_pattern.search(text)
    if not array_match:
        raise CompatBumpError("SystemVersionInfoTests.swift 未找到登记表数组末尾的上一版本")
    text = (
        text[: array_match.start()]
        + array_match.group(1)
        + f' "{tag}",'
        + array_match.group(2)
        + text[array_match.end() :]
    )

    # 3. testRegistryOnlyTreatsExactVersionsAsCompatible 边界推进（兼容热修复与普通版本、容忍空白/换行）
    bare_tag = tag[1:] if tag.startswith("v") else tag
    prev_next_hotfix = _next_hotfix_tag(previous, dumper)
    tag_next_hotfix = _next_hotfix_tag(tag, dumper)
    boundary_pattern = re.compile(
        r'\(\s*"' + re.escape(prev_next_hotfix) + r'"\s*,\s*\.newerThanRegistry\s*\)\s*,',
        re.S,
    )
    boundary_matches = list(boundary_pattern.finditer(text))
    if len(boundary_matches) != 1:
        raise CompatBumpError(
            f"SystemVersionInfoTests.swift 未找到唯一的 {prev_next_hotfix} .newerThanRegistry 边界断言"
        )
    bmatch = boundary_matches[0]
    if tag == prev_next_hotfix:
        new_boundary = (
            f'("{tag}", .registered), ("{bare_tag}", .registered),\n'
            f'      ("{tag_next_hotfix}", .newerThanRegistry),'
        )
    else:
        new_boundary = (
            f'("{prev_next_hotfix}", .unregistered), ("{tag}", .registered), ("{bare_tag}", .registered),\n'
            f'      ("{tag_next_hotfix}", .newerThanRegistry),'
        )
    text = text[: bmatch.start()] + new_boundary + text[bmatch.end() :]
    return text


def _render_offline_tests(text, previous, tag):
    pattern = re.compile(
        r'(XCTAssertEqual\(\s*baseline\.version,\s*")' + re.escape(previous) + r'("\s*\))',
        re.S,
    )
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        raise CompatBumpError(f"OpenAPIContractOfflineTests.swift 未找到唯一的 baseline.version={previous} 断言")
    match = matches[0]
    return text[: match.start()] + match.group(1) + tag + match.group(2) + text[match.end() :]


def _render_openapi_manifest(text, tag, spec, provenance, dumper):
    """增量更新来源清单，避免在仅含少量本地快照的独立 worktree 中覆盖丢失历史版本。"""
    data = json.loads(text)
    versions = [entry for entry in (data.get("versions") or []) if entry.get("tag") != tag]
    versions.append(
        {
            "tag": tag,
            "commit": provenance["commit"],
            "appVersion": provenance.get("appVersion") or spec["info"]["version"],
            "sha256": provenance["sha256"],
            "pathCount": len(spec["paths"]),
            "schemaCount": len(spec["components"]["schemas"]),
        }
    )
    versions.sort(key=lambda entry: dumper.version_sort_key(entry["tag"]))
    payload = {
        "generatedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "versions": versions,
    }
    return json.dumps(payload, ensure_ascii=False, indent=2) + "\n"


def _render_compat_doc(text, previous, tag, commit, frontend_version, summary):
    text = re.sub(
        r"(仓库里的契约基线已刷新到 )v[0-9.\-]+(；再登记新版本时)",
        rf"\g<1>{tag}\g<2>",
        text,
        count=1,
    )
    row_pattern = re.compile(
        r"(^\|\s*" + re.escape(previous) + r"\s*\|\s*[0-9a-f]{40}\s*\|[^\n]+$)",
        re.M,
    )
    match = row_pattern.search(text)
    if not match:
        raise CompatBumpError(f"docs/backend-version-compatibility.md 未找到上一版本 {previous} 表格行")
    clean_summary = summary.replace("\n", " ").replace("|", "｜").strip()
    new_row = f"| {tag} | {commit} | {frontend_version} | {clean_summary} |"
    return text[: match.end()] + "\n" + new_row + text[match.end() :]


def _render_matrix_doc(text, previous, tag, total_count, v3_count, stats, storage_note, today_str):
    text = re.sub(
        r"（\d{4}-\d{2}-\d{2} 执行，登记 \d+ 个版本中 \d+ 个可生成）",
        f"（{today_str} 执行，登记 {total_count} 个版本中 {v3_count} 个可生成）",
        text,
        count=1,
    )
    row_pattern = re.compile(
        r"(^\|\s*" + re.escape(previous) + r"\s*\|\s*\d+\s*\|\s*\d+\s*\|[^\n]+$)",
        re.M,
    )
    match = row_pattern.search(text)
    if not match:
        raise CompatBumpError(f"docs/upstream-openapi-matrix.md 未找到上一版本 {previous} 矩阵行")
    clean_note = (storage_note or "—").replace("\n", " ").replace("|", "｜").strip() or "—"
    new_row = (
        f"| {tag} | {stats['pathCount']} | {stats['schemaCount']} | "
        f"{stats['pathsAdded']} | {stats['pathsRemoved']} | {stats['schemasChanged']} | "
        f"{stats['componentsChanged']} | {stats['operationsChanged']} | {clean_note} |"
    )
    text = text[: match.end()] + "\n" + new_row + text[match.end() :]

    if stats["pathsRemoved"] == 0:
        text = text.replace(
            f"**路径只增不删**：v3.0.4 → {previous}",
            f"**路径只增不删**：v3.0.4 → {tag}",
            1,
        )

    text = re.sub(
        r"仓库里提交的基线已刷新到 \*\*v[0-9.\-]+\*\*（由 `--tag v[0-9.\-]+` 生成后按紧凑单行格式保存，\d{4}-\d{2}-\d{2}；JSON 结构与 `\.upstream-contracts/openapi-v[0-9.\-]+\.json` 完全一致",
        f"仓库里提交的基线已刷新到 **{tag}**（由 `--tag {tag}` 生成后按紧凑单行格式保存，{today_str}；JSON 结构与 `.upstream-contracts/openapi-{tag}.json` 完全一致",
        text,
        count=1,
    )
    return text


def bump_version(
    tag,
    frontend_version,
    summary,
    commit=None,
    sha256=None,
    storage_note="—",
    skip_remote_manifest=False,
    snapshots_dir=None,
    repo_root=REPO,
    dry_run=False,
    today_str=None,
):
    dumper = load_dumper()
    if snapshots_dir is not None:
        dumper.OUTPUT_DIR = Path(snapshots_dir)

    parsed_new = dumper.parse_stable_version(tag)
    if parsed_new is None:
        raise CompatBumpError(f"目标版本不是合法的官方稳定版本：{tag}")
    normalized_tag = dumper.format_stable_version(parsed_new)
    if normalized_tag != tag:
        raise CompatBumpError(f"请使用规范版本号格式：{normalized_tag}（收到 {tag}）")

    if not summary or not summary.strip():
        raise CompatBumpError("--summary 不能为空")
    if not frontend_version or not frontend_version.strip():
        raise CompatBumpError("--frontend-version 不能为空")

    pre_errors = check_consistency(repo_root)
    if pre_errors:
        raise CompatBumpError(
            "更新前仓库版本状态已不一致，拒绝继续自动修改：\n- " + "\n- ".join(pre_errors)
        )

    registry = read_registry_versions(repo_root)
    previous = registry[-1]
    parsed_prev = dumper.parse_stable_version(previous)
    if parsed_new <= parsed_prev:
        raise CompatBumpError(f"目标版本 {tag} 必须高于当前最新登记版本 {previous}")

    try:
        prev_spec, _ = dumper.load_snapshot_with_provenance(previous)
        target_spec, target_provenance = dumper.load_snapshot_with_provenance(tag)
    except dumper.DumpError as error:
        raise CompatBumpError(f"读取或校验 OpenAPI 快照失败：{error}") from error

    provenance_commit = target_provenance.get("commit")
    if not isinstance(provenance_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", provenance_commit):
        raise CompatBumpError(f"provenance-{tag}.json 缺少合法的 40 位 commit")
    if commit is None:
        commit = provenance_commit
    elif commit != provenance_commit:
        raise CompatBumpError(
            f"--commit ({commit}) 与 provenance-{tag}.json 记录的提交 ({provenance_commit}) 不一致"
        )
    provenance_sha256 = target_provenance.get("sha256")
    if sha256 is not None and sha256 != provenance_sha256:
        raise CompatBumpError(
            f"--sha256 ({sha256}) 与 provenance-{tag}.json 记录的快照校验值 ({provenance_sha256}) 不一致"
        )

    diff = dumper.diff_snapshots(prev_spec, target_spec)
    stats = {
        "pathCount": len(target_spec["paths"]),
        "schemaCount": len(target_spec["components"]["schemas"]),
        "pathsAdded": len(diff["pathsAdded"]),
        "pathsRemoved": len(diff["pathsRemoved"]),
        "schemasChanged": len(diff["schemasChanged"]),
        "componentsChanged": len(diff["componentsChanged"]) + len(diff["securityChanged"]),
        "operationsChanged": len(diff["operationsChanged"]),
    }

    paths = _paths(repo_root)
    marketing_version = read_app_marketing_version(repo_root)
    today_str = today_str or date.today().isoformat()
    total_count = len(registry) + 1
    v3_count = sum(
        1 for item in registry if (dumper.parse_stable_version(item) or (0,))[0] >= 3
    ) + (1 if parsed_new[0] >= 3 else 0)

    # 第一阶段：纯内存渲染全部目标文件（任一锚点或约束失败时不触碰磁盘）。
    planned_writes = {}
    planned_writes[paths["registry"]] = _render_registry_swift(
        paths["registry"].read_text(encoding="utf-8"), tag
    ).encode("utf-8")
    if not skip_remote_manifest:
        planned_writes[paths["remote_manifest"]] = _render_remote_manifest(
            paths["remote_manifest"].read_text(encoding="utf-8"),
            marketing_version,
            previous,
            tag,
            dumper,
        ).encode("utf-8")
    planned_writes[paths["readme"]] = _render_readme(
        paths["readme"].read_text(encoding="utf-8"), previous, tag
    ).encode("utf-8")
    planned_writes[paths["system_tests"]] = _render_system_version_tests(
        paths["system_tests"].read_text(encoding="utf-8"), previous, tag, dumper
    ).encode("utf-8")
    planned_writes[paths["baseline"]] = json.dumps(
        target_spec, ensure_ascii=False, separators=(",", ":")
    ).encode("utf-8")
    planned_writes[paths["offline_tests"]] = _render_offline_tests(
        paths["offline_tests"].read_text(encoding="utf-8"), previous, tag
    ).encode("utf-8")
    planned_writes[paths["openapi_manifest"]] = _render_openapi_manifest(
        paths["openapi_manifest"].read_text(encoding="utf-8"),
        tag,
        target_spec,
        target_provenance,
        dumper,
    ).encode("utf-8")
    planned_writes[paths["matrix_doc"]] = _render_matrix_doc(
        paths["matrix_doc"].read_text(encoding="utf-8"),
        previous=previous,
        tag=tag,
        total_count=total_count,
        v3_count=v3_count,
        stats=stats,
        storage_note=storage_note,
        today_str=today_str,
    ).encode("utf-8")
    planned_writes[paths["compat_doc"]] = _render_compat_doc(
        paths["compat_doc"].read_text(encoding="utf-8"),
        previous=previous,
        tag=tag,
        commit=commit,
        frontend_version=frontend_version.strip(),
        summary=summary,
    ).encode("utf-8")

    result = {
        "previous": previous,
        "version": tag,
        "commit": commit,
        "frontendVersion": frontend_version.strip(),
        "marketingVersion": marketing_version,
        "updatedRemoteManifest": not skip_remote_manifest,
        "stats": stats,
        "dryRun": dry_run,
    }
    if dry_run:
        return result

    # 第二阶段：保留原文件快照后原子写入；若写入或后置校验失败则全部回滚。
    backups = {path: path.read_bytes() for path in planned_writes}
    written = []
    try:
        for path, payload in planned_writes.items():
            dumper.write_atomically(path, payload)
            written.append(path)
        post_errors = check_consistency(repo_root)
        if post_errors:
            raise CompatBumpError(
                "更新后跨文件一致性校验未通过：\n- " + "\n- ".join(post_errors)
            )
    except BaseException:
        for path in reversed(written):
            try:
                dumper.write_atomically(path, backups[path])
            except OSError:
                pass
        raise

    return result


def verify_preflight_binding(repo_root, preflight_json_path, git_ref=None):
    """核验仓库当前登记的最新版本、目标快照文件及其 sha256 与本轮预检 JSON 完全一致。"""
    errors = []
    preflight_path = Path(preflight_json_path)
    if not preflight_path.is_file():
        return [f"预检 JSON 不存在：{preflight_path}"]
    try:
        report = json.loads(preflight_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        return [f"读取预检 JSON 失败（{preflight_path}）：{error}"]
    if not isinstance(report, dict):
        return [f"预检 JSON 不是对象：{preflight_path}"]

    target_version = report.get("targetVersion")
    target_commit = (report.get("backend") or {}).get("targetCommit")
    openapi = report.get("openapi") or {}
    target_snapshot = openapi.get("targetSnapshot")
    target_sha256 = openapi.get("targetSha256")
    if not target_version or not target_commit or not target_snapshot or not target_sha256:
        return [
            f"预检 JSON（{preflight_path}）缺少 targetVersion / backend.targetCommit / "
            "openapi.targetSnapshot / openapi.targetSha256"
        ]

    snap_path = Path(target_snapshot)
    if not snap_path.is_file():
        errors.append(f"预检记录的目标快照不存在：{snap_path}")
    else:
        dumper = load_dumper()
        dumper.OUTPUT_DIR = snap_path.parent
        expected_snap_path = dumper.snapshot_path(target_version)
        if snap_path.resolve() != expected_snap_path.resolve():
            errors.append(
                f"预检目标快照路径 ({snap_path}) 与规范文件名 ({expected_snap_path}) 不符"
            )
        else:
            try:
                _, provenance = dumper.load_snapshot_with_provenance(target_version)
            except dumper.DumpError as error:
                errors.append(f"预检目标快照校验失败：{error}")
            else:
                if provenance.get("commit") != target_commit:
                    errors.append(
                        f"目标快照 provenance commit ({provenance.get('commit')}) "
                        f"与预检 targetCommit ({target_commit}) 不一致"
                    )
                if provenance.get("sha256") != target_sha256:
                    errors.append(
                        f"目标快照 sha256 ({provenance.get('sha256')}) "
                        f"与预检 targetSha256 ({target_sha256}) 不一致"
                    )

    try:
        manifest_entries = read_manifest_entries(repo_root, git_ref=git_ref)
    except CompatBumpError as error:
        errors.append(str(error))
    else:
        if not manifest_entries:
            errors.append("docs/upstream-openapi-manifest.json 为空")
        else:
            latest = manifest_entries[-1]
            if latest.get("tag") != target_version:
                errors.append(
                    f"manifest 最新版本 ({latest.get('tag')}) 与预检 targetVersion ({target_version}) 不一致"
                )
            if latest.get("commit") != target_commit:
                errors.append(
                    f"manifest 最新条目 commit ({latest.get('commit')}) 与预检 targetCommit ({target_commit}) 不一致"
                )
            if latest.get("sha256") != target_sha256:
                errors.append(
                    f"manifest 最新条目 sha256 ({latest.get('sha256')}) 与预检 targetSha256 ({target_sha256}) 不一致"
                )
    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="校验全仓兼容版本、断言、基线与文档一致性")
    mode.add_argument("--version", help="要登记的新 MoviePilot 稳定版本（例如 v3.3.2）")
    parser.add_argument("--git-ref", help="配合 --check 使用：从指定 git ref（如 origin/main）读取并校验")
    parser.add_argument(
        "--verify-preflight",
        type=Path,
        help="配合 --check 使用：同时核验最新登记条目与指定预检 JSON 的 targetCommit / targetSnapshot / targetSha256 一致",
    )
    parser.add_argument("--commit", help="目标后端 40 位提交哈希；传入时强制与快照 provenance 核对一致")
    parser.add_argument("--sha256", help="本轮已审查快照的 sha256；传入时强制与快照 provenance 核对一致")
    parser.add_argument("--frontend-version", help="目标后端 version.py 指定的配套前端版本（例如 v3.3.2）")
    parser.add_argument("--summary", help="写入 docs/backend-version-compatibility.md 版本表的简明说明")
    parser.add_argument("--storage-note", default="—", help="写入差异矩阵最后一列的存储/整理备注（默认 —）")
    parser.add_argument(
        "--skip-remote-manifest",
        action="store_true",
        help="不更新 compatibility.json（需要修改 TV 生产代码才兼容新版本时必须开启）",
    )
    parser.add_argument("--snapshots-dir", type=Path, help="快照目录，默认 .upstream-contracts/")
    parser.add_argument("--repo-root", type=Path, default=REPO, help="仓库根目录")
    parser.add_argument("--dry-run", action="store_true", help="只做前置校验与渲染检查，不写文件")
    args = parser.parse_args(argv)

    if args.git_ref and not args.check:
        parser.error("--git-ref 只能与 --check 一起使用")
    if args.verify_preflight and not args.check:
        parser.error("--verify-preflight 只能与 --check 一起使用")

    try:
        if args.check:
            errors = check_consistency(args.repo_root, git_ref=args.git_ref)
            if args.verify_preflight is not None:
                errors.extend(
                    verify_preflight_binding(
                        args.repo_root, args.verify_preflight, git_ref=args.git_ref
                    )
                )
            if errors:
                print("兼容版本一致性校验失败：", file=sys.stderr)
                for error in errors:
                    print(f"  - {error}", file=sys.stderr)
                return 1
            registry = read_registry_versions(args.repo_root, git_ref=args.git_ref)
            source = f" ({args.git_ref})" if args.git_ref else ""
            print(f"兼容版本一致性校验通过{source}：共 {len(registry)} 个已登记版本，最新 {registry[-1]}")
            return 0

        if not args.frontend_version or not args.summary:
            parser.error("--version 模式必须提供 --frontend-version 和 --summary")

        result = bump_version(
            tag=args.version,
            frontend_version=args.frontend_version,
            summary=args.summary,
            commit=args.commit,
            sha256=args.sha256,
            storage_note=args.storage_note,
            skip_remote_manifest=args.skip_remote_manifest,
            snapshots_dir=args.snapshots_dir,
            repo_root=args.repo_root,
            dry_run=args.dry_run,
        )
        prefix = "[DRY-RUN] " if args.dry_run else ""
        print(
            f"{prefix}已同步 {result['previous']} -> {result['version']} "
            f"(commit={result['commit'][:9]}, web={result['frontendVersion']}, "
            f"remote_manifest={'updated' if result['updatedRemoteManifest'] else 'skipped'})"
        )
        return 0
    except (CompatBumpError, OSError, ValueError) as error:
        print(f"错误：{error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
