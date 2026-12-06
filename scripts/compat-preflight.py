#!/usr/bin/env python3
"""MoviePilot 上游兼容预检：确定性地收集版本差、OpenAPI 变化、敏感域改动与契约检查结果。

本脚本承担自动化兼容流程的第一层（确定性预检），不修改仓库文件、不提交、不开 PR：
1. 默认强制核验官方仓库主机与路径（github.com/jxxghp/MoviePilot 与 github.com/jxxghp/MoviePilot-Frontend），
   自动匹配对应的远端名（如 MP/upstream/origin），只信任官方远端标签并脱敏输出地址；
2. 支持 --repo-ref（如 origin/main）直接读取远端主干版本登记状态，不受本地分支影响；
3. 核查当前已发布 TV 标签与 compatibility.json 覆盖状态（发布标签缺失时不允许自动更新远端清单）；
4. 仅在确认官方发布提交后，以隔离环境生成快照并执行结构化 OpenAPI --diff；
5. 可选运行 UpstreamContractSnapshotTests（显式固定基线），严格解析单份完整报告并核对声明数与明细数一致。

用法：
    python3 scripts/compat-preflight.py --repo-ref origin/main --fetch --skip-openapi --json
    python3 scripts/compat-preflight.py --target v3.3.2 --run-contract-check --output /tmp/preflight.json
"""

import argparse
from collections import Counter
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit


REPO = Path(__file__).resolve().parents[1]
DUMPER_PATH = REPO / "scripts" / "dump-upstream-openapi.py"
BUMPER_PATH = REPO / "scripts" / "bump-compat-version.py"

OFFICIAL_BACKEND_IDENTITY = ("github.com", "jxxghp/MoviePilot")
OFFICIAL_FRONTEND_IDENTITY = ("github.com", "jxxghp/MoviePilot-Frontend")
OFFICIAL_TV_IDENTITY = ("github.com", "CHANTXU64/MoviePilot-TV")

BACKEND_SENSITIVE_RULES = {
    "api_endpoints": (r"^app/api/",),
    "schemas": (r"^app/schemas/",),
    "auth_permission": (
        r"(?:^|/)(?:login|auth|user|mfa|permission|security)[^/]*\.py$",
        r"(?:^|/)(?:locale|locales|i18n)/",
    ),
    "subscribe": (r"subscribe",),
    "transfer_storage": (r"(?:transfer|storage|filemanager|transhandler)",),
    "search_download": (r"(?:search|download|torrent|subtitle)",),
    "mediaserver_image": (r"(?:mediaserver|emby|jellyfin|plex|image|img)",),
}

FRONTEND_SENSITIVE_RULES = {
    "api_types": (r"^src/api/",),
    "subscribe_ui": (r"subscribe",),
    "search_download_ui": (r"(?:search|download|torrent|subtitle)",),
    "transfer_storage_ui": (r"(?:transfer|storage|reorganize|directory)",),
    "mediaserver_media_ui": (r"(?:mediaserver|media|discover|recommend|person|douban|tmdb)",),
    "auth_settings_ui": (r"(?:login|auth|user|setting)",),
}


class PreflightError(RuntimeError):
    """兼容预检执行失败。"""


def _load_script(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _git(repo, *args):
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
    )
    if result.returncode:
        detail = sanitize_text_urls((result.stderr or result.stdout).strip())
        safe_args = " ".join(sanitize_text_urls(str(arg)) for arg in args)
        raise PreflightError(f"git -C {repo} {safe_args} 失败：{detail}")
    return result.stdout.strip()


def _is_git_repo(path):
    if not path.is_dir():
        return False
    result = subprocess.run(
        ["git", "-C", str(path), "rev-parse", "--is-inside-work-tree"],
        capture_output=True,
        text=True,
    )
    return result.returncode == 0 and result.stdout.strip() == "true"


def parse_remote_identity(url):
    """解析 Git 远端 URL 的 (host, owner/repo)；拒绝将恶意路径伪装成官方主机。"""
    if not isinstance(url, str):
        return None, None
    raw = url.strip()
    if "://" in raw:
        parts = urlsplit(raw)
        host = (parts.hostname or "").lower()
        path = parts.path.strip("/")
        if path.endswith(".git"):
            path = path[:-4]
        if host and path:
            return host, path
        return None, None
    scp = re.match(r"^(?:[^@/\s]+@)?([^:/\s]+):([^/\s].*)$", raw)
    if scp:
        host = scp.group(1).lower()
        path = scp.group(2).strip("/")
        if path.endswith(".git"):
            path = path[:-4]
        if host and path:
            return host, path
    return None, None


def sanitize_remote_url(url):
    """移除远端 URL 中可能包含的凭据（userinfo、query、fragment），只保留可安全记录的地址。"""
    if not isinstance(url, str):
        return ""
    raw = url.strip()
    if "://" in raw:
        parts = urlsplit(raw)
        scheme = parts.scheme.lower()
        if scheme == "file":
            return f"file://{parts.path}"
        try:
            host = parts.hostname or ""
            if ":" in host:
                host = f"[{host}]"
            port = f":{parts.port}" if parts.port is not None else ""
            authority = f"{host}{port}"
        except ValueError:
            authority = parts.netloc.rsplit("@", 1)[-1]
        return f"{scheme}://{authority}{parts.path}"
    scp = re.match(r"^(?:[^@/\s]+@)?([^:/\s]+):(.+)$", raw)
    if scp:
        path = re.split(r"[?#]", scp.group(2), maxsplit=1)[0]
        return f"{scp.group(1)}:{path}"
    return raw


_SCHEME_URL_RE = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s'\"<>]+")
_SCP_URL_RE = re.compile(
    r"(?<![A-Za-z0-9._+-])[^\s'\"<>/@:]+(?::[^\s'\"<>/@]+)?@[^\s'\"<>/:]+:[^\s'\"<>]+"
)


def _strip_trailing_punct(token):
    stripped = token.rstrip(".,;:)]}，。；：）")
    return stripped, token[len(stripped) :]


def sanitize_text_urls(text):
    """清除诊断文本中的全部 URL 凭据（userinfo）、查询参数和片段。"""
    if not isinstance(text, str) or not text:
        return text or ""

    def _replace(match):
        core, suffix = _strip_trailing_punct(match.group(0))
        return sanitize_remote_url(core) + suffix

    cleaned = _SCHEME_URL_RE.sub(_replace, text)
    cleaned = _SCP_URL_RE.sub(_replace, cleaned)
    return cleaned


def matches_official_identity(url, expected_identity):
    host, path = parse_remote_identity(url)
    if not host or not path:
        return False
    expected_host, expected_path = expected_identity
    return host == expected_host.lower() and path.lower() == expected_path.lower()


def list_remote_tags(repo, remote):
    """通过 git ls-remote --tags 获取远端权威标签集合（{tag: commit}），自动解包 annotated tag。"""
    output = _git(repo, "ls-remote", "--tags", remote)
    direct = {}
    peeled = {}
    for line in output.splitlines():
        parts = line.split("\t")
        if len(parts) != 2:
            continue
        sha, ref = parts[0].strip(), parts[1].strip()
        if not ref.startswith("refs/tags/"):
            continue
        name = ref[len("refs/tags/") :]
        if name.endswith("^{}"):
            peeled[name[:-3]] = sha
        else:
            direct[name] = sha
    return {name: peeled.get(name, sha) for name, sha in direct.items()}


def _list_remotes(repo):
    output = _git(repo, "remote")
    remotes = []
    for name in [line.strip() for line in output.splitlines() if line.strip()]:
        url = _git(repo, "remote", "get-url", name)
        remotes.append((name, url))
    return remotes


def resolve_tag_source(
    repo,
    remote,
    allow_local_tags,
    expected_identity,
    allow_unverified_remote,
    label,
):
    """定位官方远端并校验主机与仓库路径；返回 (remote_name, remote_tags, safe_source_label)。"""
    remotes = _list_remotes(repo)
    chosen_name = None
    chosen_url = None
    expected_display = f"{expected_identity[0]}/{expected_identity[1]}"

    if remote is not None:
        matched = [(name, url) for name, url in remotes if name == remote]
        if matched:
            chosen_name, chosen_url = matched[0]
    elif not allow_unverified_remote:
        matched = [
            (name, url)
            for name, url in remotes
            if matches_official_identity(url, expected_identity)
        ]
        if matched:
            priority = {"origin": 0, "upstream": 1}
            matched.sort(key=lambda item: (priority.get(item[0], 2), item[0]))
            chosen_name, chosen_url = matched[0]
    else:
        matched = [(name, url) for name, url in remotes if name == "origin"]
        if matched:
            chosen_name, chosen_url = matched[0]

    if chosen_name is None:
        if not allow_local_tags:
            if remote is None and not allow_unverified_remote:
                raise PreflightError(
                    f"{label}仓库没有任何远端指向官方仓库 {expected_display}"
                    "（仅离线调试可使用 --allow-local-tags）"
                )
            target_name = remote or "origin"
            raise PreflightError(
                f"{label}仓库缺少远端 {target_name!r}，无法核验官方发布来源（仅离线调试可使用 --allow-local-tags）"
            )
        return None, None, "local"

    safe_url = sanitize_remote_url(chosen_url)
    if not allow_unverified_remote and not matches_official_identity(chosen_url, expected_identity):
        raise PreflightError(
            f"{label}远端 {chosen_name!r} ({safe_url}) 未指向官方仓库 {expected_display}"
        )

    if allow_local_tags:
        return chosen_name, None, f"local(remote={chosen_name}:{safe_url})"

    remote_tags = list_remote_tags(repo, chosen_name)
    return chosen_name, remote_tags, f"remote:{chosen_name}({safe_url})"


def _ensure_local_commit(repo, remote, tag, remote_commit):
    """确保远端官方标签指向的 commit 在本地对象库可读且与远端一致（不改写本地 tag 引用）。"""
    try:
        local = _git(repo, "rev-parse", "--verify", f"{remote_commit}^{{commit}}")
        if local == remote_commit:
            return local
    except PreflightError:
        pass
    _git(repo, "fetch", "--no-tags", remote, f"refs/tags/{tag}")
    return _git(repo, "rev-parse", "--verify", f"{remote_commit}^{{commit}}")


def classify_changed_files(files, rules):
    """按敏感域对改动路径分组；仅用于辅助聚焦，不代替全量审查。"""
    hits = {}
    for domain, patterns in rules.items():
        matched = [
            path
            for path in files
            if any(re.search(pattern, path, re.IGNORECASE) for pattern in patterns)
        ]
        if matched:
            hits[domain] = matched
    return hits


def parse_contract_check_output(output):
    """从 UpstreamContractSnapshotTests 输出只解析第一份完整契约报告，并核对声明数与明细一致。"""
    test_passed = bool(
        re.search(
            r"Test Case '-\[MoviePilot_TV_Tests\.UpstreamContractSnapshotTests "
            r"testSnapshotAgainstCatalogAndBaseline\]' passed",
            output,
        )
    )
    test_failed = bool(
        re.search(
            r"Test Case '-\[MoviePilot_TV_Tests\.UpstreamContractSnapshotTests "
            r"testSnapshotAgainstCatalogAndBaseline\]' failed",
            output,
        )
    )
    suite_match = re.search(
        r"Test Suite 'UpstreamContractSnapshotTests' (?:passed|failed).*?\n"
        r"\s*Executed (\d+) tests?, with (\d+) failures? \((\d+) unexpected\)",
        output,
        re.S,
    )
    executed_tests = int(suite_match.group(1)) if suite_match else None
    test_failures = int(suite_match.group(2)) if suite_match else None
    unexpected_failures = int(suite_match.group(3)) if suite_match else None

    lines = output.splitlines()
    start_index = None
    for index, line in enumerate(lines):
        if line.strip() == "OpenAPI 契约检查":
            start_index = index
            break

    if start_index is None:
        return {
            "parsed": False,
            "integrityError": "输出中未找到 OpenAPI 契约检查报告",
            "checkedOperations": None,
            "failureCount": None,
            "reviewCount": None,
            "failures": [],
            "reviewsByKind": {},
            "reviews": [],
            "testPassed": test_passed,
            "testFailed": test_failed,
            "executedTests": executed_tests,
            "testFailures": test_failures,
            "unexpectedFailures": unexpected_failures,
        }

    # 只截取第一份报告：遇到重复报告、XCTest 断言行或 Test Case/Suite 行立即结束。
    report_lines = []
    for line in lines[start_index + 1 :]:
        stripped = line.strip()
        if (
            stripped == "OpenAPI 契约检查"
            or stripped.startswith("Test Case '")
            or stripped.startswith("Test Suite '")
            or "XCTAssert" in line
            or re.search(r"\.swift:\d+:\s*error:", line)
        ):
            break
        report_lines.append(line)

    checked_operations = None
    declared_failures = 0
    declared_reviews = 0
    failures = []
    reviews = []
    reviews_by_kind = Counter()
    section = None
    for line in report_lines:
        checked_match = re.match(r"^已检查 TV 接口 (\d+) 个", line)
        if checked_match:
            checked_operations = int(checked_match.group(1))
            continue
        fail_header = re.match(r"^失败 (\d+)$", line)
        if fail_header:
            declared_failures = int(fail_header.group(1))
            section = "failure"
            continue
        review_header = re.match(r"^待审查 (\d+)$", line)
        if review_header:
            declared_reviews = int(review_header.group(1))
            section = "review"
            continue
        if re.match(r"^(?:覆盖缺口|信息) \d+$", line):
            section = None
            continue
        if not line.startswith("- [") or section is None:
            continue
        kind_match = re.match(r"^- \[([^\]]+)\]\s*(.+)$", line)
        if not kind_match:
            continue
        item = {"kind": kind_match.group(1), "detail": kind_match.group(2)}
        if section == "failure":
            failures.append(item)
        elif section == "review":
            reviews.append(item)
            reviews_by_kind[item["kind"]] += 1

    integrity_error = None
    if checked_operations is None:
        integrity_error = "契约报告缺少“已检查 TV 接口”汇总行"
    elif len(failures) != declared_failures:
        integrity_error = (
            f"契约报告声明失败 {declared_failures} 条，但只解析到 {len(failures)} 条明细"
        )
    elif len(reviews) != declared_reviews:
        integrity_error = (
            f"契约报告声明待审查 {declared_reviews} 条，但只解析到 {len(reviews)} 条明细"
        )

    return {
        "parsed": integrity_error is None,
        "integrityError": integrity_error,
        "checkedOperations": checked_operations,
        "failureCount": len(failures),
        "reviewCount": len(reviews),
        "failures": failures,
        "reviewsByKind": dict(sorted(reviews_by_kind.items())),
        "reviews": reviews,
        "testPassed": test_passed,
        "testFailed": test_failed,
        "executedTests": executed_tests,
        "testFailures": test_failures,
        "unexpectedFailures": unexpected_failures,
    }


def evaluate_contract_check_outcome(parsed, exit_code):
    """严格判定契约检查退出态，区分通过、纯 review 阻断、契约 failure 与异常退出。"""
    if not parsed.get("parsed"):
        detail = parsed.get("integrityError") or "未产出可解析报告"
        return "error", f"UpstreamContractSnapshotTests 报告无效（退出码 {exit_code}）：{detail}"

    failure_count = parsed["failureCount"]
    review_count = parsed["reviewCount"]
    unexpected = parsed.get("unexpectedFailures")

    if exit_code == 0:
        if failure_count == 0 and review_count == 0 and parsed.get("testPassed"):
            return "passed", None
        return "error", (
            f"UpstreamContractSnapshotTests 以 0 退出但结果不一致"
            f"（failure={failure_count}, review={review_count}, testPassed={parsed.get('testPassed')}）"
        )

    clean_assertion_failure = (
        exit_code == 65
        and parsed.get("testFailed")
        and parsed.get("executedTests") == 1
        and parsed.get("testFailures") == 1
        and unexpected == 0
    )
    if not clean_assertion_failure:
        return "error", (
            f"UpstreamContractSnapshotTests 异常退出（退出码 {exit_code}，"
            f"testFailed={parsed.get('testFailed')}, unexpected={unexpected}）"
        )
    if failure_count > 0:
        return "contract_failure", f"OpenAPIContractChecker 检出 {failure_count} 个 failure"
    if review_count > 0:
        return "review_only", None
    return "error", f"UpstreamContractSnapshotTests 在 0 failure / 0 review 下异常失败（退出码 {exit_code}）"


def _collect_git_range(repo, base_commit, target_commit):
    if base_commit == target_commit:
        return {"commitCount": 0, "commits": [], "changedFiles": []}
    log_out = _git(repo, "log", "--oneline", "--no-decorate", f"{base_commit}..{target_commit}")
    commits = [line.strip() for line in log_out.splitlines() if line.strip()]
    diff_out = _git(repo, "diff", "--name-only", f"{base_commit}..{target_commit}")
    changed_files = [line.strip() for line in diff_out.splitlines() if line.strip()]
    return {
        "commitCount": len(commits),
        "commits": commits,
        "changedFiles": changed_files,
    }


def detect_moved_registered_tags(backend_repo, manifest_entries, remote_tags=None, check_recent=5):
    """检查最近几个已登记版本在上游的 tag 是否被前移/重指。"""
    moved = []
    for entry in manifest_entries[-check_recent:]:
        tag = entry.get("tag")
        recorded = entry.get("commit")
        if not tag or not recorded:
            continue
        if remote_tags is not None:
            current = remote_tags.get(tag)
            if not current:
                continue
        else:
            try:
                current = _git(backend_repo, "rev-parse", "--verify", f"{tag}^{{commit}}")
            except PreflightError:
                continue
        if current != recorded:
            moved.append({"tag": tag, "recordedCommit": recorded, "currentCommit": current})
    return moved


def inspect_remote_manifest_status(
    repo_root,
    current_tag,
    bumper,
    repo_ref=None,
    tv_remote=None,
    allow_local_tags=False,
    allow_unverified_remote=False,
):
    """核查当前已发布 TV 标签与 compatibility.json 覆盖状态；只接受真实 refs/tags 且与发布远端一致的标签。"""
    try:
        marketing_version, segment_versions = bumper.read_remote_manifest_segment(
            repo_root, git_ref=repo_ref
        )
    except bumper.CompatBumpError as error:
        return {
            "error": str(error),
            "publishedTagVerified": False,
            "segmentContainsBase": False,
            "canAutoUpdateRemoteManifest": False,
        }

    published_tag = f"v{marketing_version}"
    published_commit = None
    published_tag_source = None
    published_tag_verified = False
    tv_changed_files = None
    verification_error = None
    try:
        local_published_commit = _git(
            repo_root, "rev-parse", "--verify", f"refs/tags/{published_tag}^{{commit}}"
        )
        if allow_local_tags:
            published_tag_source = "local"
            published_commit = local_published_commit
        else:
            chosen_tv_remote, tv_remote_tags, published_tag_source = resolve_tag_source(
                repo_root,
                tv_remote,
                allow_local_tags=False,
                expected_identity=OFFICIAL_TV_IDENTITY,
                allow_unverified_remote=allow_unverified_remote,
                label="TV 发布",
            )
            remote_published_commit = tv_remote_tags.get(published_tag)
            if not remote_published_commit:
                raise PreflightError(
                    f"发布远端 {chosen_tv_remote!r} 不存在发布标签 refs/tags/{published_tag}"
                )
            if remote_published_commit != local_published_commit:
                raise PreflightError(
                    f"本地标签 refs/tags/{published_tag} ({local_published_commit[:9]}) "
                    f"与发布远端 {chosen_tv_remote!r} ({remote_published_commit[:9]}) 不一致"
                )
            published_commit = remote_published_commit

        target_ref = repo_ref or "HEAD"
        diff_out = _git(
            repo_root, "diff", "--name-only", f"{published_commit}..{target_ref}", "--", "MoviePilot-TV/"
        )
        tv_changed_files = [
            path.strip()
            for path in diff_out.splitlines()
            if path.strip() and path.strip() != "MoviePilot-TV/Models/BackendCompatibility.swift"
        ]
        published_tag_verified = True
    except PreflightError as error:
        verification_error = f"无法核验已发布 TV 标签 refs/tags/{published_tag} 及源码差异：{error}"

    segment_contains_base = current_tag in segment_versions
    can_auto_update = (
        published_tag_verified and segment_contains_base and tv_changed_files == []
    )
    info = {
        "marketingVersion": marketing_version,
        "publishedTag": published_tag,
        "publishedTagCommit": published_commit,
        "publishedTagSource": published_tag_source,
        "publishedTagVerified": published_tag_verified,
        "segmentVersions": segment_versions,
        "segmentContainsBase": segment_contains_base,
        "tvSourceChangedSincePublishedTag": tv_changed_files,
        "canAutoUpdateRemoteManifest": can_auto_update,
    }
    if verification_error:
        info["verificationError"] = verification_error
    return info


def _ensure_snapshot(dumper, backend_repo, tag, expected_commit, python_override, sites_so_override):
    """复用有效本地快照；缺失或对应 commit 已变化时按已核验 commit 重新生成，日志定向到 stderr。"""
    try:
        spec, provenance = dumper.load_snapshot_with_provenance(tag)
        if provenance.get("commit") == expected_commit:
            return spec, provenance, False
    except dumper.DumpError:
        pass
    python = dumper.find_python(backend_repo, python_override)
    sites_so = dumper.find_sites_so(backend_repo, sites_so_override, python)
    with contextlib.redirect_stdout(sys.stderr):
        dumper.generate(
            backend_repo,
            tag,
            python,
            sites_so,
            commit=expected_commit,
            log_stream=sys.stderr,
        )
    spec, provenance = dumper.load_snapshot_with_provenance(tag)
    return spec, provenance, True


def _run_contract_check(repo_root, snapshot_path, baseline_path, runtime):
    env = dict(os.environ)
    env.pop("TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT", None)
    env.pop("TEST_RUNNER_MOVIEPILOT_COMPAT_UPSTREAM_BASELINE", None)
    env["MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT"] = str(Path(snapshot_path).resolve())
    env["MOVIEPILOT_COMPAT_UPSTREAM_BASELINE"] = str(Path(baseline_path).resolve())
    command = [
        sys.executable,
        str(Path(repo_root) / "scripts" / "test-tvos.py"),
        "--runtime",
        runtime,
        "--only-testing",
        "MoviePilot-TV-Tests/UpstreamContractSnapshotTests/testSnapshotAgainstCatalogAndBaseline",
    ]
    result = subprocess.run(
        command,
        cwd=str(repo_root),
        env=env,
        capture_output=True,
        text=True,
    )
    combined = (result.stdout or "") + "\n" + (result.stderr or "")
    parsed = parse_contract_check_output(combined)
    outcome, error_reason = evaluate_contract_check_outcome(parsed, result.returncode)
    parsed["ran"] = True
    parsed["exitCode"] = result.returncode
    parsed["outcome"] = outcome
    parsed["passed"] = outcome == "passed"
    parsed["baseline"] = env["MOVIEPILOT_COMPAT_UPSTREAM_BASELINE"]
    if error_reason:
        parsed["errorReason"] = error_reason
    if outcome == "error":
        tail = [line for line in combined.strip().splitlines()[-12:] if line.strip()]
        parsed["errorTail"] = tail
    return parsed


def run_preflight(
    backend_repo,
    frontend_repo,
    repo_root=REPO,
    repo_ref=None,
    target_tag=None,
    fetch=False,
    remote=None,
    backend_remote=None,
    frontend_remote=None,
    tv_remote=None,
    allow_local_tags=False,
    allow_unverified_remote=False,
    skip_openapi=False,
    run_contract_check=False,
    runtime="27.2",
    python_override=None,
    sites_so_override=None,
    snapshots_dir=None,
):
    dumper = _load_script("dump_upstream_openapi", DUMPER_PATH)
    bumper = _load_script("bump_compat_version", BUMPER_PATH)
    if snapshots_dir is not None:
        dumper.OUTPUT_DIR = Path(snapshots_dir)

    backend_repo = Path(backend_repo).resolve()
    frontend_repo = Path(frontend_repo).resolve()
    if not _is_git_repo(backend_repo):
        raise PreflightError(f"上游后端仓库不存在或不是合法 Git 仓库：{backend_repo}")
    if not _is_git_repo(frontend_repo):
        raise PreflightError(f"上游前端仓库不存在或不是合法 Git 仓库：{frontend_repo}")

    chosen_be_remote, backend_remote_tags, backend_tag_source = resolve_tag_source(
        backend_repo,
        backend_remote or remote,
        allow_local_tags,
        OFFICIAL_BACKEND_IDENTITY,
        allow_unverified_remote,
        "后端",
    )
    chosen_fe_remote, frontend_remote_tags, frontend_tag_source = resolve_tag_source(
        frontend_repo,
        frontend_remote or remote,
        allow_local_tags,
        OFFICIAL_FRONTEND_IDENTITY,
        allow_unverified_remote,
        "前端",
    )

    # 远端权威标签已通过 resolve_tag_source 的 ls-remote --tags 获取；
    # 缺失提交对象由后续 _ensure_local_commit 按需执行 git fetch --no-tags 补齐，
    # 绝不对本地上游仓库执行会改写本地标签的 fetch --tags --force。
    _ = fetch

    consistency_errors = bumper.check_consistency(repo_root, git_ref=repo_ref)
    registry = bumper.read_registry_versions(repo_root, git_ref=repo_ref)
    current_tag = registry[-1]
    current_parsed = dumper.parse_stable_version(current_tag)
    manifest_entries = bumper.read_manifest_entries(repo_root, git_ref=repo_ref)
    moved_tags = detect_moved_registered_tags(
        backend_repo, manifest_entries, remote_tags=backend_remote_tags
    )
    remote_manifest_info = inspect_remote_manifest_status(
        repo_root,
        current_tag,
        bumper,
        repo_ref=repo_ref,
        tv_remote=tv_remote,
        allow_local_tags=allow_local_tags,
        allow_unverified_remote=allow_unverified_remote,
    )

    if backend_remote_tags is not None:
        all_tags = list(backend_remote_tags.keys())
    else:
        all_tags = dumper.list_tags(backend_repo)

    stable_tags = []
    for tag in all_tags:
        parsed = dumper.parse_stable_version(tag)
        if parsed is not None:
            stable_tags.append((parsed, tag))
    stable_tags.sort(key=lambda item: item[0])
    newer_stable = [tag for parsed, tag in stable_tags if parsed > current_parsed]

    if target_tag is None:
        if not newer_stable:
            blocking = [f"仓库当前版本状态不一致：{err}" for err in consistency_errors]
            return {
                "status": "blocked" if blocking else "up_to_date",
                "repoRef": repo_ref or "WORKTREE",
                "tagSources": {
                    "backend": backend_tag_source,
                    "frontend": frontend_tag_source,
                },
                "currentVersion": current_tag,
                "targetVersion": None,
                "newerStableTags": [],
                "movedRegisteredTags": moved_tags,
                "remoteManifest": remote_manifest_info,
                "consistencyErrors": consistency_errors,
                "blockingReasons": blocking,
            }
        target_tag = newer_stable[-1]
    else:
        target_parsed = dumper.parse_stable_version(target_tag)
        if target_parsed is None:
            raise PreflightError(f"--target 不是合法的官方稳定版本：{target_tag}")
        if target_parsed <= current_parsed:
            raise PreflightError(f"--target ({target_tag}) 必须高于当前最新登记版本 ({current_tag})")

    blocking_reasons = [f"仓库当前版本状态不一致：{err}" for err in consistency_errors]

    if backend_remote_tags is not None:
        if current_tag not in backend_remote_tags:
            raise PreflightError(f"远端 {chosen_be_remote!r} 不存在基准标签 {current_tag}")
        if target_tag not in backend_remote_tags:
            raise PreflightError(
                f"远端 {chosen_be_remote!r} 不存在官方发布标签 {target_tag}（拒绝信任仅存在于本地的标签）"
            )
        base_commit = _ensure_local_commit(
            backend_repo, chosen_be_remote, current_tag, backend_remote_tags[current_tag]
        )
        target_commit = _ensure_local_commit(
            backend_repo, chosen_be_remote, target_tag, backend_remote_tags[target_tag]
        )
    else:
        base_commit = dumper.resolve_commit(backend_repo, current_tag)
        target_commit = dumper.resolve_commit(backend_repo, target_tag)

    base_ver_info = dumper.read_version_info(backend_repo, base_commit)
    target_ver_info = dumper.read_version_info(backend_repo, target_commit)

    base_web_tag = base_ver_info["frontendVersion"]
    target_web_tag = target_ver_info["frontendVersion"]
    if not base_web_tag:
        blocking_reasons.append(f"基准后端 {current_tag} 的 version.py 缺少有效的 FRONTEND_VERSION")
    if not target_web_tag:
        blocking_reasons.append(f"后端 {target_tag} 的 version.py 缺少有效的 FRONTEND_VERSION")

    backend_range = _collect_git_range(backend_repo, base_commit, target_commit)
    backend_info = {
        "baseTag": current_tag,
        "targetTag": target_tag,
        "baseCommit": base_commit,
        "targetCommit": target_commit,
        "appVersion": target_ver_info["appVersion"],
        "commitCount": backend_range["commitCount"],
        "commits": backend_range["commits"],
        "changedFiles": backend_range["changedFiles"],
        "sensitiveDomains": classify_changed_files(
            backend_range["changedFiles"], BACKEND_SENSITIVE_RULES
        ),
    }

    frontend_info = {
        "baseTag": base_web_tag,
        "targetTag": target_web_tag,
        "baseCommit": None,
        "targetCommit": None,
        "commitCount": 0,
        "commits": [],
        "changedFiles": [],
        "sensitiveDomains": {},
    }
    if base_web_tag and target_web_tag:
        try:
            if frontend_remote_tags is not None:
                if base_web_tag not in frontend_remote_tags:
                    raise PreflightError(f"前端远端 {chosen_fe_remote!r} 不存在标签 {base_web_tag}")
                if target_web_tag not in frontend_remote_tags:
                    raise PreflightError(f"前端远端 {chosen_fe_remote!r} 不存在标签 {target_web_tag}")
                base_web_commit = _ensure_local_commit(
                    frontend_repo, chosen_fe_remote, base_web_tag, frontend_remote_tags[base_web_tag]
                )
                target_web_commit = _ensure_local_commit(
                    frontend_repo, chosen_fe_remote, target_web_tag, frontend_remote_tags[target_web_tag]
                )
            else:
                base_web_commit = dumper.resolve_commit(frontend_repo, base_web_tag)
                target_web_commit = dumper.resolve_commit(frontend_repo, target_web_tag)
            frontend_range = _collect_git_range(frontend_repo, base_web_commit, target_web_commit)
            frontend_info.update(
                {
                    "baseCommit": base_web_commit,
                    "targetCommit": target_web_commit,
                    "commitCount": frontend_range["commitCount"],
                    "commits": frontend_range["commits"],
                    "changedFiles": frontend_range["changedFiles"],
                    "sensitiveDomains": classify_changed_files(
                        frontend_range["changedFiles"], FRONTEND_SENSITIVE_RULES
                    ),
                }
            )
        except (dumper.DumpError, PreflightError) as error:
            blocking_reasons.append(f"配套前端标签解析失败：{error}")

    openapi_info = None
    contract_info = {"ran": False}
    if not skip_openapi:
        try:
            base_spec, _, base_generated = _ensure_snapshot(
                dumper, backend_repo, current_tag, base_commit, python_override, sites_so_override
            )
            target_spec, target_prov, target_generated = _ensure_snapshot(
                dumper, backend_repo, target_tag, target_commit, python_override, sites_so_override
            )
            diff = dumper.diff_snapshots(base_spec, target_spec)
            semantic_signals = []
            if diff["pathsRemoved"]:
                semantic_signals.append(f"移除了 {len(diff['pathsRemoved'])} 条路径")
            if diff["schemasRemoved"]:
                semantic_signals.append(f"移除了 {len(diff['schemasRemoved'])} 个 schema")
            if diff["securityChanged"]:
                semantic_signals.append("顶层 security 发生变化")
            openapi_info = {
                "baseSnapshot": str(dumper.snapshot_path(current_tag)),
                "targetSnapshot": str(dumper.snapshot_path(target_tag)),
                "generatedBase": base_generated,
                "generatedTarget": target_generated,
                "targetPathCount": len(target_spec["paths"]),
                "targetSchemaCount": len(target_spec["components"]["schemas"]),
                "targetSha256": target_prov["sha256"],
                "diff": diff,
                "hasDifferences": dumper.has_differences(diff),
                "semanticSignals": semantic_signals,
            }
            if semantic_signals:
                blocking_reasons.append("OpenAPI 出现高风险结构变化：" + "；".join(semantic_signals))
        except dumper.DumpError as error:
            blocking_reasons.append(f"OpenAPI 快照生成或对比失败：{error}")

        if run_contract_check and openapi_info is not None:
            contract_info = _run_contract_check(
                repo_root,
                openapi_info["targetSnapshot"],
                openapi_info["baseSnapshot"],
                runtime,
            )
            if contract_info["outcome"] in ("error", "contract_failure"):
                blocking_reasons.append(contract_info["errorReason"])
            elif contract_info["outcome"] == "review_only":
                for risky_kind in ("defaultChanged", "deprecated"):
                    count = contract_info["reviewsByKind"].get(risky_kind, 0)
                    if count:
                        blocking_reasons.append(
                            f"OpenAPIContractChecker 检出 {count} 条 {risky_kind} review，需人工确认行为语义"
                        )

    status = "blocked" if blocking_reasons else "ready_for_review"
    return {
        "status": status,
        "repoRef": repo_ref or "WORKTREE",
        "tagSources": {
            "backend": backend_tag_source,
            "frontend": frontend_tag_source,
        },
        "currentVersion": current_tag,
        "targetVersion": target_tag,
        "newerStableTags": newer_stable,
        "movedRegisteredTags": moved_tags,
        "remoteManifest": remote_manifest_info,
        "consistencyErrors": consistency_errors,
        "backend": backend_info,
        "frontend": frontend_info,
        "openapi": openapi_info,
        "contractCheck": contract_info,
        "blockingReasons": blocking_reasons,
    }


def format_markdown(report):
    lines = [f"# MoviePilot 上游兼容预检（{report['status']}）", ""]
    if not report.get("backend"):
        lines.append(
            f"- 当前已登记最新版本：`{report['currentVersion']}`"
            f"（来源：`{report.get('repoRef', 'WORKTREE')}`），上游无更新的稳定标签。"
        )
        if report.get("movedRegisteredTags"):
            lines.append("- **告警（已登记标签前移）**：")
            for item in report["movedRegisteredTags"]:
                lines.append(
                    f"  - `{item['tag']}`：`{item['recordedCommit'][:9]}` → `{item['currentCommit'][:9]}`"
                )
        if report.get("blockingReasons"):
            lines.append("")
            lines.append("## 机器硬阻断（禁止自动提登记 PR）")
            for reason in report["blockingReasons"]:
                lines.append(f"- {reason}")
        return "\n".join(lines)

    lines.append(
        f"- **后端跨度**：`{report['currentVersion']} → {report['targetVersion']}`"
        f"（`{report['backend']['baseCommit'][:9]}..{report['backend']['targetCommit'][:9]}`，"
        f"{report['backend']['commitCount']} 个提交）"
    )
    lines.append(
        f"- **配套前端跨度**：`{report['frontend']['baseTag']} → {report['frontend']['targetTag']}`"
        f"（{report['frontend']['commitCount']} 个提交）"
    )
    tag_sources = report.get("tagSources") or {}
    if tag_sources:
        lines.append(
            f"- **标签核验来源**：后端 `{tag_sources.get('backend')}` / 前端 `{tag_sources.get('frontend')}`"
        )
    if len(report["newerStableTags"]) > 1:
        lines.append(
            f"- **区间内全部新稳定标签**：{', '.join(f'`{t}`' for t in report['newerStableTags'])}"
        )
    if report["movedRegisteredTags"]:
        lines.append("- **告警（已登记标签前移）**：")
        for item in report["movedRegisteredTags"]:
            lines.append(
                f"  - `{item['tag']}`：`{item['recordedCommit'][:9]}` → `{item['currentCommit'][:9]}`"
            )

    remote_manifest = report.get("remoteManifest") or {}
    if remote_manifest:
        changed = remote_manifest.get("tvSourceChangedSincePublishedTag")
        changed_display = "无法核验" if changed is None else str(len(changed))
        lines.append(
            f"- **已发布 TV 远端清单（{remote_manifest.get('marketingVersion', '未知')}）**："
            f"发布标签已核验=`{remote_manifest.get('publishedTagVerified')}`，"
            f"包含上一版本=`{remote_manifest.get('segmentContainsBase')}`，"
            f"自发布 tag 以来 TV 业务源码改动数=`{changed_display}`"
        )
        if remote_manifest.get("verificationError"):
            lines.append(f"  - 警告：{remote_manifest['verificationError']}")

    if report["blockingReasons"]:
        lines.append("")
        lines.append("## 机器硬阻断（禁止自动提登记 PR）")
        for reason in report["blockingReasons"]:
            lines.append(f"- {reason}")

    openapi = report.get("openapi")
    if openapi:
        diff = openapi["diff"]
        lines.append("")
        lines.append("## OpenAPI 结构对比")
        lines.append(
            f"- 规模：{openapi['targetPathCount']} paths / {openapi['targetSchemaCount']} schemas"
        )
        lines.append(
            f"- 变更：+{len(diff['pathsAdded'])}/-{len(diff['pathsRemoved'])} paths，"
            f"+{len(diff['schemasAdded'])}/-{len(diff['schemasRemoved'])}/{len(diff['schemasChanged'])} schemas，"
            f"{len(diff['componentsChanged']) + len(diff['securityChanged'])} 其它组件，"
            f"{len(diff['operationsChanged'])} 变化操作"
        )

    contract = report.get("contractCheck") or {}
    if contract.get("ran"):
        lines.append("")
        lines.append("## TV 契约检查（UpstreamContractSnapshotTests）")
        if contract.get("outcome") == "error":
            lines.append(f"- 执行异常：{contract.get('errorReason')}")
        else:
            lines.append(
                f"- 结果：`{contract.get('outcome')}`；检查操作：{contract['checkedOperations']}；"
                f"failure：**{contract['failureCount']}**；review：**{contract['reviewCount']}**"
            )
            if contract["reviewsByKind"]:
                summary = "、".join(f"`{k}`: {v}" for k, v in contract["reviewsByKind"].items())
                lines.append(f"- review 分类：{summary}")

    lines.append("")
    lines.append("## 后端敏感域命中（辅助聚焦，不代替全量源码审查）")
    backend_domains = report["backend"]["sensitiveDomains"]
    if not backend_domains:
        lines.append("- 无敏感域文件变更")
    else:
        for domain, files in backend_domains.items():
            lines.append(
                f"- `{domain}`（{len(files)} 个文件）：{', '.join(f'`{f}`' for f in files[:8])}"
                + (f" 等共 {len(files)} 个" if len(files) > 8 else "")
            )

    lines.append("")
    lines.append("## 配套前端敏感域命中")
    frontend_domains = report["frontend"]["sensitiveDomains"]
    if not frontend_domains:
        lines.append("- 无敏感域文件变更")
    else:
        for domain, files in frontend_domains.items():
            lines.append(
                f"- `{domain}`（{len(files)} 个文件）：{', '.join(f'`{f}`' for f in files[:8])}"
                + (f" 等共 {len(files)} 个" if len(files) > 8 else "")
            )

    return "\n".join(lines)


def main(argv=None):
    dumper = _load_script("dump_upstream_openapi", DUMPER_PATH)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", type=Path, default=dumper.default_source("MoviePilot"), help="MoviePilot 后端仓库路径")
    parser.add_argument("--frontend", type=Path, default=dumper.default_source("MoviePilot-Frontend"), help="MoviePilot-Frontend 仓库路径")
    parser.add_argument("--repo-ref", help="读取指定 git ref（如 origin/main）上的当前登记状态，避免受本地分支影响")
    parser.add_argument("--target", help="指定目标后端稳定版本；省略时自动选择最新稳定 tag")
    parser.add_argument("--fetch", action="store_true", help="兼容参数：始终通过官方远端 ls-remote 核对标签，并按需 fetch --no-tags 补齐缺失提交对象，不改写本地标签")
    parser.add_argument("--remote", help="显式指定前后端远端名（省略时按官方仓库主机和路径自动匹配）")
    parser.add_argument("--backend-remote", help="单独指定后端远端名")
    parser.add_argument("--frontend-remote", help="单独指定前端远端名")
    parser.add_argument("--tv-remote", help="单独指定 MoviePilot-TV 发布远端名（用于核验已发布 TV 标签）")
    parser.add_argument("--allow-local-tags", action="store_true", help="仅离线调试：允许回退使用本地标签而不查远端")
    parser.add_argument("--allow-unverified-remote", action="store_true", help="仅测试/镜像调试：跳过官方 GitHub 主机和仓库路径校验")
    parser.add_argument("--skip-openapi", action="store_true", help="跳过 OpenAPI 快照生成与结构对比")
    parser.add_argument("--run-contract-check", action="store_true", help="运行 UpstreamContractSnapshotTests 并解析结果")
    parser.add_argument("--runtime", default="27.2", help="配合 --run-contract-check 使用的 tvOS runtime 版本")
    parser.add_argument("--python", help="生成快照用的 Python 解释器")
    parser.add_argument("--sites-so", help="Cython sites 模块 .so 路径")
    parser.add_argument("--snapshots-dir", type=Path, help="快照目录，默认 .upstream-contracts/")
    parser.add_argument("--repo-root", type=Path, default=REPO, help="MoviePilot-TV 仓库根目录")
    parser.add_argument("--json", action="store_true", help="以 JSON 格式输出结果")
    parser.add_argument("--output", type=Path, help="同时将结构化 JSON 写入指定文件")
    args = parser.parse_args(argv)

    if args.run_contract_check and args.skip_openapi:
        parser.error("--run-contract-check 不能与 --skip-openapi 同时使用")

    try:
        report = run_preflight(
            backend_repo=args.backend,
            frontend_repo=args.frontend,
            repo_root=args.repo_root,
            repo_ref=args.repo_ref,
            target_tag=args.target,
            fetch=args.fetch,
            remote=args.remote,
            backend_remote=args.backend_remote,
            frontend_remote=args.frontend_remote,
            tv_remote=args.tv_remote,
            allow_local_tags=args.allow_local_tags,
            allow_unverified_remote=args.allow_unverified_remote,
            skip_openapi=args.skip_openapi,
            run_contract_check=args.run_contract_check,
            runtime=args.runtime,
            python_override=args.python,
            sites_so_override=args.sites_so,
            snapshots_dir=args.snapshots_dir,
        )
        if args.output is not None:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(
                json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            print(format_markdown(report))
        return 1 if report["status"] == "blocked" else 0
    except (PreflightError, OSError, ValueError) as error:
        print(f"错误：{sanitize_text_urls(str(error))}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
