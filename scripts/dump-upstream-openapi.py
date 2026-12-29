#!/usr/bin/env python3
"""从 MoviePilot 源码 tag 生成 OpenAPI 快照，不需要起容器，也不需要运行后端。

做法是只装配 FastAPI 应用和路由，不启动 Uvicorn：

    create_app() + init_routers(app) -> app.openapi()

这样拿到的文档覆盖后端 `/api/v1/openapi.json` 的静态路由部分，可用于回答"上游这一版
改了哪些接口/字段"。注意它是服务器文档的**真子集**：运行期安装的插件路由
（`/api/v1/plugin/*`）不会出现在生成文档里，所以生成快照不要和"从服务器实抓的文档"
互相做基线比较，否则插件路由会全部报成"移除路径"。历史多版本快照写进 `.upstream-contracts/`
（已被 Git 忽略），仓库只保留一份最新单版本契约基线供离线测试使用。

已知约束：`app/application/site/sites` 是 Cython 编译模块，git 里只有 `.pyi` 存根。
从本地 checkout 借一个已编译的 `.so` 即可导入；它只影响运行期逻辑，不参与路由与
schema 定义，所以快照仍然可信。没有可借的 `.so` 时加 `--sites-so <路径>`。

用法：
    python3 scripts/dump-upstream-openapi.py --list-tags
    python3 scripts/dump-upstream-openapi.py --tag v3.3.0
    python3 scripts/dump-upstream-openapi.py --tag v3.2.18 --tag v3.3.0
    python3 scripts/dump-upstream-openapi.py --diff v3.2.18 v3.3.0 --filter storage
    python3 scripts/dump-upstream-openapi.py --diff-baseline v3.3.2
    python3 scripts/dump-upstream-openapi.py --write-manifest
"""

import argparse
import ast
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


REPO = Path(__file__).resolve().parents[1]
OUTPUT_DIR = REPO / ".upstream-contracts"
DEFAULT_BASELINE = (
    REPO / "MoviePilot-TV-Tests" / "OpenAPI" / "Fixtures" / "openapi-baseline.json"
)
DUMP_TIMEOUT_SECONDS = 300
# 只忽略纯展示字段；类型、必填、可空、枚举、默认值、废弃标记一律参与比较。
# deprecated 是语义信号（项目内的 OpenAPIContractChecker 把它记为 review），不能当展示字段丢掉。
IGNORED_KEYS = frozenset(
    {
        "description",
        "title",
        "examples",
        "example",
        "summary",
        # 自动生成的标识：不受契约约束，且 FastAPI 多方法路由的取值受 PYTHONHASHSEED 影响。
        "operationId",
    }
)
# 这些键的值是数据本身（默认值、常量、枚举），不能当作 schema 继续剔除内部键。
VALUE_KEYS = frozenset({"default", "const", "enum"})
# 这些键下面的字典以"名字"为 key（属性名、类型名、状态码、媒体类型等），key 必须保留。
NAME_MAP_KEYS = frozenset({
    "properties",
    "patternProperties",
    "definitions",
    "$defs",
    "headers",
    "schemas",
    "responses",
    "callbacks",
    "links",
    "content",
    "parameters",
    "requestBodies",
    "securitySchemes",
})
HTTP_METHODS = frozenset(
    {"get", "put", "post", "delete", "options", "head", "patch", "trace"}
)

DUMP_DRIVER = """
import json
import sys

from app.factory import create_app
from app.startup.initializers.routers import init_routers

app = create_app()
init_routers(app)
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(app.openapi(), handle, ensure_ascii=False)
"""


class DumpError(RuntimeError):
    """上游快照生成失败。"""


def default_source():
    """默认上游路径；在独立 worktree 里运行时回退到主检出旁边的 MoviePilot。"""
    sibling = REPO.parent / "MoviePilot"
    if sibling.is_dir():
        return sibling
    try:
        common = subprocess.run(
            ["git", "-C", str(REPO), "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        fallback = Path(common).parent.parent / "MoviePilot"
        if fallback.is_dir():
            return fallback
    except (OSError, subprocess.CalledProcessError):
        pass
    return sibling


def git(source, *arguments):
    result = subprocess.run(
        ["git", "-C", str(source), *arguments],
        capture_output=True,
        text=True,
    )
    if result.returncode:
        raise DumpError(
            f"git {' '.join(arguments)} 失败：{(result.stderr or result.stdout).strip()}"
        )
    return result.stdout.strip()


def list_tags(source):
    output = git(source, "tag", "--list", "v*", "lite-v*", "--sort=-v:refname")
    return [line.strip() for line in output.splitlines() if line.strip()]


def resolve_commit(source, tag):
    try:
        return git(source, "rev-parse", "--verify", f"{tag}^{{commit}}")
    except DumpError as error:
        raise DumpError(f"上游仓库里没有 tag {tag}：{error}") from error


def find_python(source, override):
    if override is not None:
        if not Path(override).exists():
            raise DumpError(f"--python 指向的解释器不存在：{override}")
        return Path(override)
    for candidate in (source / ".venv" / "bin" / "python", source / "venv" / "bin" / "python"):
        if candidate.exists():
            return candidate
    raise DumpError(
        f"找不到 {source}/.venv 或 venv 里的 Python；先在该仓库装好依赖，或用 --python 指定"
    )


def interpreter_suffix(python):
    result = subprocess.run(
        [
            str(python),
            "-c",
            "import sysconfig; print(sysconfig.get_config_var('EXT_SUFFIX') or '')",
        ],
        capture_output=True,
        text=True,
    )
    return result.stdout.strip() if result.returncode == 0 else ""


def find_sites_so(source, override, python):
    if override is not None:
        path = Path(override)
        if not path.is_file():
            raise DumpError(f"--sites-so 指向的文件不存在：{path}")
        return path
    # 首次运行时这份 .so 只在本地 checkout 里，tag 树里没有；从最近的构建借。
    candidates = sorted((source / "app" / "application" / "site").glob("sites.*.so"))
    if not candidates:
        return None
    suffix = interpreter_suffix(python)
    matching = [candidate for candidate in candidates if suffix and candidate.name.endswith(suffix)]
    if matching:
        return matching[0]
    raise DumpError(
        f"找到的 sites 模块（{candidates[0].name}）与 {python} 的扩展后缀不匹配"
        f"（期望以 {suffix or '未知后缀'} 结尾）；用 --sites-so 指定匹配的模块"
    )


def extract_revision(source, revision, destination):
    archived = subprocess.run(
        ["git", "-C", str(source), "archive", "--format=tar", revision],
        capture_output=True,
    )
    if archived.returncode:
        detail = archived.stderr.decode("utf-8", "replace").strip()
        raise DumpError(f"git archive {revision} 失败：{detail}")
    extracted = subprocess.run(
        ["tar", "-xf", "-", "-C", str(destination)],
        input=archived.stdout,
        capture_output=True,
    )
    if extracted.returncode:
        detail = extracted.stderr.decode("utf-8", "replace").strip()
        raise DumpError(f"解包 {revision} 失败：{detail}")


def install_sites_module(tree, sites_so):
    if sites_so is None:
        return False
    target = tree / "app" / "application" / "site" / sites_so.name
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(sites_so, target)
    return True


def read_app_version(tree):
    version_file = tree / "version.py"
    if not version_file.is_file():
        return None
    try:
        module = ast.parse(version_file.read_text(encoding="utf-8"))
    except SyntaxError:
        return None
    for node in module.body:
        if not isinstance(node, ast.Assign):
            continue
        if not any(
            isinstance(target, ast.Name) and target.id == "APP_VERSION"
            for target in node.targets
        ):
            continue
        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
            return node.value.value
    return None


def dump_spec(tree, python):
    spec_path = tree.parent / "openapi.json"
    try:
        result = subprocess.run(
            [str(python), "-c", DUMP_DRIVER, str(spec_path)],
            cwd=str(tree),
            capture_output=True,
            text=True,
            timeout=DUMP_TIMEOUT_SECONDS,
            # 多方法路由（GET/HEAD 同一路径）的 operationId 受哈希种子影响；
            # 固定种子让同一 commit 的快照可复现。
            env={**os.environ, "PYTHONHASHSEED": "0"},
        )
    except subprocess.TimeoutExpired as error:
        raise DumpError(f"生成 OpenAPI 超过 {DUMP_TIMEOUT_SECONDS} 秒，已中止") from error
    if result.returncode or not spec_path.is_file():
        detail = (result.stderr or result.stdout).strip().splitlines()
        tail = detail[-6:] if detail else ["没有输出"]
        raise DumpError("装配 FastAPI 应用失败：\n" + "\n".join(tail))
    return json.loads(spec_path.read_text(encoding="utf-8"))


def validate_spec(spec, expected_version):
    if not isinstance(spec, dict):
        raise DumpError("OpenAPI 文档不是 JSON 对象")
    paths = spec.get("paths")
    components = spec.get("components")
    if components is not None and not isinstance(components, dict):
        raise DumpError("OpenAPI 文档的 components 不是 JSON 对象")
    schemas = (components or {}).get("schemas")
    if not isinstance(paths, dict) or not paths:
        raise DumpError("生成的文档没有 paths，装配没生效")
    if not isinstance(schemas, dict) or not schemas:
        raise DumpError("生成的文档没有 components.schemas")
    info = spec.get("info")
    if info is not None and not isinstance(info, dict):
        raise DumpError("OpenAPI 文档的 info 不是 JSON 对象")
    actual = (info or {}).get("version")
    if expected_version and actual != expected_version:
        raise DumpError(
            f"文档版本 {actual!r} 与期望的 {expected_version!r} 不一致，拒绝使用快照"
        )
    return actual


def write_atomically(path, payload):
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(handle, "wb") as stream:
            stream.write(payload)
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def snapshot_path(tag):
    if not tag or not tag.strip() or "/" in tag or "\\" in tag or ".." in tag:
        raise DumpError(f"不支持的 tag 名（为空、含路径分隔符或 ..）：{tag!r}")
    return OUTPUT_DIR / f"openapi-{tag}.json"


def generate(source, tag, python, sites_so):
    snapshot_path(tag)  # 先校验 tag 名，避免写到缓存目录之外
    commit = resolve_commit(source, tag)
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=f"mp-{tag.lstrip('v')}-"))
    try:
        tree = staging / "tree"
        tree.mkdir()
        extract_revision(source, commit, tree)
        borrowed = install_sites_module(tree, sites_so)
        expected = read_app_version(tree)
        spec = dump_spec(tree, python)
        version = validate_spec(spec, expected)
        payload = json.dumps(spec, ensure_ascii=False).encode("utf-8")
        target = snapshot_path(tag)
        write_atomically(target, payload)
        provenance = {
            "tag": tag,
            "commit": commit,
            "appVersion": version,
            "pathCount": len(spec["paths"]),
            "schemaCount": len(spec["components"]["schemas"]),
            "sha256": hashlib.sha256(payload).hexdigest(),
            "borrowedSitesModule": bool(borrowed),
            "generatedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        }
        write_atomically(
            OUTPUT_DIR / f"provenance-{tag}.json",
            (json.dumps(provenance, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
        )
        print(
            f"{tag}: {provenance['pathCount']} paths / {provenance['schemaCount']} schemas "
            f"-> {target}"
        )
        if not borrowed:
            print(
                f"{tag}: 未找到可借的 sites 编译模块；该版本不需要它时才能这样生成"
                "（需要时会在装配阶段报 ImportError）",
                file=sys.stderr,
            )
        return target
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def literal(node):
    """把 JSON 值转成可精确比较的形式：标量带上 JSON 类型，容器原样保留。

    Python 里 `False == 0`、`True == 1`，直接比较会把布尔与数字的互换判成相等。
    """
    if node is None:
        return ("null", None)
    if isinstance(node, bool):
        return ("bool", node)
    if isinstance(node, (int, float)):
        return (type(node).__name__, node)
    if isinstance(node, str):
        return ("str", node)
    if isinstance(node, list):
        return [literal(item) for item in node]
    if isinstance(node, dict):
        return {key: literal(value) for key, value in node.items()}
    return node


def signature(node, name_map=False):
    """去掉纯展示字段后的结构签名，用于判断"接口定义是否真的变了"。

    `name_map=True` 表示当前字典的 key 是对象名（`properties` 里的属性名、
    `definitions`/`schemas` 里的类型名等），必须原样保留——影视模型里 `title`、
    `description`、`summary` 本身就是业务字段，按名字一律剔除会漏掉它们的结构变化。
    """
    if isinstance(node, dict):
        result = {}
        for key, value in node.items():
            if not name_map and key in IGNORED_KEYS:
                continue
            if not name_map and key in VALUE_KEYS:
                # 默认值/常量/枚举是数据本身：原样保留结构，但标量仍按 JSON 类型打标签，
                # 否则 false → 0 这类类型变化会因为 True == 1 被判成相等。
                result[key] = literal(value)
                continue
            # 已经处在名字映射里时，key 是业务字段名；即使它恰好叫 content/responses，
            # 也不能因此把它自己的 schema 当成名字映射，否则字段里的 description 会漏忽略。
            result[key] = signature(value, name_map=(not name_map) and key in NAME_MAP_KEYS)
        return result
    if isinstance(node, list):
        # 列表项是值而不是名字；即使外层是名字映射（例如 parameters 列表），
        # 也不能把 name_map 带进元素，否则元素里的 description 会被当成字段名保留。
        return [signature(item, name_map=False) for item in node]
    return literal(node)


def unescape_json_pointer(token):
    """按 RFC 6901 解码 JSON Pointer 段（先 ~1 再 ~0）。"""
    return token.replace("~1", "/").replace("~0", "~")


def resolve_json_pointer(root, pointer):
    """按 JSON Pointer 解析文档内引用，返回 (是否命中, 目标节点)。"""
    if not isinstance(pointer, str):
        return False, None
    if pointer == "#":
        return True, root
    if not pointer.startswith("#/"):
        return False, None
    current = root
    for raw in pointer[2:].split("/"):
        token = unescape_json_pointer(raw)
        if isinstance(current, dict) and token in current:
            current = current[token]
        elif isinstance(current, list) and token.isdigit():
            index = int(token)
            if 0 <= index < len(current):
                current = current[index]
            else:
                return False, None
        else:
            return False, None
    return True, current


def parse_component_ref(ref):
    """把 '#/components/<section>/<name>' 解析为 (section, name)；其他引用返回 None。"""
    if not isinstance(ref, str) or not ref.startswith("#/components/"):
        return None
    parts = ref[len("#/components/") :].split("/")
    if len(parts) < 2 or not parts[0] or not parts[1]:
        return None
    return unescape_json_pointer(parts[0]), unescape_json_pointer(parts[1])


NON_REF_KEYS = frozenset({"default", "const", "enum", "example", "examples"})


def schema_reference_paths(spec, target_schemas):
    """反查旧快照中每个目标 schema 被哪些端点/Webhook 传递引用，并报告未解析 $ref。"""
    targets = set(target_schemas)
    if not targets:
        return {}, []

    refs_by_schema = {name: set() for name in targets}
    unresolved_refs = set()

    def resolve_ref(ref, local_scopes):
        hit, node = resolve_json_pointer(spec, ref)
        if hit:
            return True, node, ()
        if ref.startswith("#/$defs/") or ref.startswith("#/definitions/"):
            for index in range(len(local_scopes) - 1, -1, -1):
                scope = local_scopes[index]
                hit, node = resolve_json_pointer(scope, ref)
                if hit:
                    return True, node, local_scopes[: index + 1]
        return False, None, ()

    def trace_node(label, start_node):
        visited_refs = set()
        stack = [(start_node, (), False)]
        while stack:
            node, local_scopes, name_map = stack.pop()
            if isinstance(node, dict):
                next_scopes = (
                    local_scopes + (node,)
                    if not name_map
                    and (
                        isinstance(node.get("$defs"), dict)
                        or isinstance(node.get("definitions"), dict)
                    )
                    else local_scopes
                )
                if not name_map:
                    ref = node.get("$ref")
                    if isinstance(ref, str):
                        component = parse_component_ref(ref)
                        if (
                            component is not None
                            and component[0] == "schemas"
                            and component[1] in targets
                        ):
                            refs_by_schema[component[1]].add(label)
                        hit, target_node, target_scopes = resolve_ref(ref, next_scopes)
                        if hit:
                            ref_key = (id(target_scopes[-1]) if target_scopes else 0, ref)
                            if ref_key not in visited_refs:
                                visited_refs.add(ref_key)
                                stack.append((target_node, target_scopes, False))
                        else:
                            unresolved_refs.add(ref)
                for key, value in node.items():
                    if not name_map and (key == "$ref" or key in NON_REF_KEYS):
                        continue
                    child_name_map = (not name_map) and key in NAME_MAP_KEYS
                    stack.append((value, next_scopes, child_name_map))
            elif isinstance(node, list):
                for item in node:
                    stack.append((item, local_scopes, False))

    def expand_path_item(item):
        """展开 path item 上的直接 $ref 链，保留本地覆盖键并防止循环。"""
        merged = {}
        seen = set()
        chain = []
        current = item
        while isinstance(current, dict):
            chain.append(current)
            ref = current.get("$ref")
            if not isinstance(ref, str) or ref in seen:
                break
            seen.add(ref)
            hit, target = resolve_json_pointer(spec, ref)
            if not hit:
                unresolved_refs.add(ref)
                break
            if not isinstance(target, dict):
                break
            current = target
        for layer in reversed(chain):
            for key, value in layer.items():
                if key == "$ref":
                    continue
                if key == "parameters" and isinstance(value, list) and isinstance(merged.get(key), list):
                    merged[key] = merged[key] + value
                else:
                    merged[key] = value
        return merged

    def scan_path_collection(collection, prefix):
        if not isinstance(collection, dict):
            return
        for path, raw_item in collection.items():
            if not isinstance(raw_item, dict):
                continue
            item = expand_path_item(raw_item)
            path_shared = {
                key: value
                for key, value in item.items()
                if key.lower() not in HTTP_METHODS and key not in IGNORED_KEYS
            }
            methods = [
                (method, operation)
                for method, operation in item.items()
                if method.lower() in HTTP_METHODS
            ]
            if methods:
                for method, operation in methods:
                    label = f"{prefix}{method.upper()} {path}"
                    trace_node(label, operation)
                    if path_shared:
                        trace_node(label, path_shared)
            elif path_shared:
                trace_node(f"{prefix}{path}", path_shared)

    scan_path_collection(spec.get("paths"), "")
    scan_path_collection(spec.get("webhooks"), "WEBHOOK ")

    return (
        {name: sorted(refs_by_schema[name]) for name in sorted(targets)},
        sorted(unresolved_refs),
    )


def diff_snapshots(left, right, name_filter=None):
    """比较两份快照；只报新增/删除/结构变化，忽略描述类改动。"""

    def keep(name):
        return name_filter is None or name_filter.lower() in name.lower()

    left_paths, right_paths = left.get("paths") or {}, right.get("paths") or {}
    left_components = left.get("components") or {}
    right_components = right.get("components") or {}
    left_schemas = left_components.get("schemas") or {}
    right_schemas = right_components.get("schemas") or {}
    schemas_removed = sorted(s for s in set(left_schemas) - set(right_schemas) if keep(s))
    schemas_removed_refs, schemas_removed_unresolved = schema_reference_paths(
        left, schemas_removed
    )
    report = {
        "pathsAdded": sorted(p for p in set(right_paths) - set(left_paths) if keep(p)),
        "pathsRemoved": sorted(p for p in set(left_paths) - set(right_paths) if keep(p)),
        "schemasAdded": sorted(s for s in set(right_schemas) - set(left_schemas) if keep(s)),
        "schemasRemoved": schemas_removed,
        "schemasRemovedRefs": schemas_removed_refs,
        "schemasRemovedUnresolvedRefs": schemas_removed_unresolved,
        "schemasChanged": [],
        "componentsChanged": [],
        "securityChanged": [],
        "operationsChanged": [],
    }
    # schemas 之外的所有组件（安全方案、公共参数、请求体、响应等）同样参与比较：
    # 认证方案改一个 header 名就能影响所有请求，漏掉它等于假通过。
    for section in sorted(set(left_components) | set(right_components)):
        if section == "schemas":
            continue
        left_section = left_components.get(section) or {}
        right_section = right_components.get(section) or {}
        if not isinstance(left_section, dict) or not isinstance(right_section, dict):
            if keep(section) and signature(left_section) != signature(right_section):
                report["componentsChanged"].append(f"{section} 变化")
            continue
        for name in sorted(set(left_section) | set(right_section)):
            if not keep(name):
                continue
            if name not in left_section:
                report["componentsChanged"].append(f"{section}/{name} 新增")
            elif name not in right_section:
                report["componentsChanged"].append(f"{section}/{name} 移除")
            elif signature(left_section[name]) != signature(right_section[name]):
                report["componentsChanged"].append(f"{section}/{name} 变化")
    if name_filter is None and signature(left.get("security")) != signature(right.get("security")):
        report["securityChanged"].append("顶层 security 变化")
    for name in sorted(set(left_schemas) & set(right_schemas)):
        if not keep(name):
            continue
        if signature(left_schemas[name]) != signature(right_schemas[name]):
            report["schemasChanged"].append(name)
    for path in sorted(set(left_paths) & set(right_paths)):
        if not keep(path):
            continue
        methods = sorted(set(left_paths[path]) | set(right_paths[path]))
        for method in methods:
            if method in IGNORED_KEYS:
                continue
            left_operation = left_paths[path].get(method)
            right_operation = right_paths[path].get(method)
            if left_operation is None:
                report["operationsChanged"].append(f"{method.upper()} {path} 新增")
            elif right_operation is None:
                report["operationsChanged"].append(f"{method.upper()} {path} 移除")
            elif signature(left_operation) != signature(right_operation):
                report["operationsChanged"].append(f"{method.upper()} {path} 变化")
    return report


def has_differences(report):
    return any(report[key] for key in report)


def print_report(report):
    labels = {
        "pathsAdded": "新增路径",
        "pathsRemoved": "移除路径",
        "schemasAdded": "新增 schema",
        "schemasRemoved": "移除 schema",
        "schemasChanged": "结构变化的 schema",
        "componentsChanged": "其它组件变化（安全方案等）",
        "securityChanged": "全局认证要求变化",
        "operationsChanged": "变化的操作",
    }
    empty = True
    schema_refs = report.get("schemasRemovedRefs") or {}
    unresolved_refs = report.get("schemasRemovedUnresolvedRefs") or []
    for key, label in labels.items():
        items = report[key]
        if not items:
            continue
        empty = False
        print(f"{label}（{len(items)}）:")
        for item in items:
            if key == "schemasRemoved" and item in schema_refs:
                refs = schema_refs[item]
                if refs:
                    detail = "、".join(refs)
                elif unresolved_refs:
                    detail = "未找到直接/传递路径（存在未解析 $ref，分析不完整）"
                else:
                    detail = "无路径引用"
                print(f"  - {item}（旧基线引用：{detail}）")
            else:
                print(f"  - {item}")
        if key == "schemasRemoved" and unresolved_refs:
            print(
                f"  ! 注意：旧基线存在未解析 $ref，移除 schema 引用分析不完整：{'、'.join(unresolved_refs)}"
            )
    if empty:
        print("无结构差异（描述类改动已忽略）")


def version_sort_key(tag):
    """把 v3.2.9 / v3.2.9-1 排成可比较的键。"""
    lite = tag.startswith("lite-")
    body = tag.removeprefix("lite-").removeprefix("v")
    main, _, hotfix = body.partition("-")
    parts = tuple(int(part) if part.isdigit() else 0 for part in main.split("."))
    return (lite, parts, int(hotfix) if hotfix.isdigit() else 0, tag)


def load_snapshot_with_provenance(tag):
    """读取快照并校验来源、sha256 与结构；宁可报错也不放行无效快照。"""
    path = snapshot_path(tag)
    if not path.is_file():
        raise DumpError(f"缺少快照 {path}；先运行 --tag {tag}")
    provenance_path = OUTPUT_DIR / f"provenance-{tag}.json"
    if not provenance_path.is_file():
        raise DumpError(f"缺少 {provenance_path.name}，无法确认快照来源；拒绝使用未校验的快照")
    try:
        provenance = json.loads(provenance_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as error:
        raise DumpError(f"{provenance_path.name} 不是合法 JSON：{error}") from error
    if not isinstance(provenance, dict):
        raise DumpError(f"{provenance_path.name} 不是 JSON 对象")
    data = path.read_bytes()
    actual = hashlib.sha256(data).hexdigest()
    recorded = provenance.get("sha256")
    if not isinstance(recorded, str) or recorded != actual:
        raise DumpError(
            f"{tag} 快照与 provenance 记录的 sha256 不一致：记录 {recorded}，实际 {actual}；"
            "快照可能被修改过，重新用 --tag 生成"
        )
    if provenance.get("tag") != tag:
        raise DumpError(f"{provenance_path.name} 记录的 tag 是 {provenance.get('tag')!r}，与 {tag!r} 不符")
    try:
        spec = json.loads(data)
    except json.JSONDecodeError as error:
        raise DumpError(f"{path.name} 不是合法 JSON：{error}") from error
    validate_spec(spec, provenance.get("appVersion") or tag)
    return spec, provenance


def load_snapshot(tag):
    """读取快照并校验来源；宁可报错也不把无效快照当成"没有差异"。"""
    spec, _ = load_snapshot_with_provenance(tag)
    return spec


def load_baseline(path):
    """读取仓库基线快照（如 openapi-baseline.json）并校验基本结构与版本。"""
    if not str(path).strip():
        raise DumpError("基线快照路径不能为空")
    target = Path(path)
    if not target.is_file():
        raise DumpError(f"基线快照不存在：{target}")
    try:
        spec = json.loads(target.read_text(encoding="utf-8"))
    except json.JSONDecodeError as error:
        raise DumpError(f"基线快照 {target} 不是合法 JSON：{error}") from error
    version = validate_spec(spec, expected_version=None)
    if not isinstance(version, str) or not version.strip():
        raise DumpError(f"基线快照 {target} 缺少有效的 info.version，拒绝作为对比基线")
    return spec, version.strip()


def build_manifest():
    """汇总本地快照的来源清单；逐份复核 provenance 与 sha256，坏快照直接失败。"""
    entries = []
    for path in sorted(OUTPUT_DIR.glob("openapi-*.json")):
        tag = path.stem[len("openapi-"):]
        spec, provenance = load_snapshot_with_provenance(tag)
        commit = provenance.get("commit")
        if not isinstance(commit, str) or not commit.strip():
            raise DumpError(f"provenance-{tag}.json 缺少有效 commit，拒绝写入清单")
        actual_paths = len(spec["paths"])
        actual_schemas = len(spec["components"]["schemas"])
        recorded_paths = provenance.get("pathCount")
        recorded_schemas = provenance.get("schemaCount")
        if recorded_paths is not None and recorded_paths != actual_paths:
            raise DumpError(
                f"provenance-{tag}.json 记录的 pathCount ({recorded_paths}) 与实际 ({actual_paths}) 不符"
            )
        if recorded_schemas is not None and recorded_schemas != actual_schemas:
            raise DumpError(
                f"provenance-{tag}.json 记录的 schemaCount ({recorded_schemas}) 与实际 ({actual_schemas}) 不符"
            )
        entries.append(
            {
                "tag": tag,
                "commit": commit,
                "appVersion": provenance.get("appVersion") or spec["info"]["version"],
                "sha256": provenance["sha256"],
                "pathCount": actual_paths,
                "schemaCount": actual_schemas,
            }
        )
    entries.sort(key=lambda entry: version_sort_key(entry["tag"]))
    return {
        "generatedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "versions": entries,
    }


def write_manifest(target):
    manifest = build_manifest()
    if not manifest["versions"]:
        raise DumpError(f"{OUTPUT_DIR} 里没有可汇总的快照；先运行 --tag")
    target.parent.mkdir(parents=True, exist_ok=True)
    write_atomically(
        target,
        (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source", type=Path, default=default_source(), help="MoviePilot 仓库路径"
    )
    parser.add_argument("--tag", action="append", default=[], help="要生成快照的上游 tag，可重复")
    parser.add_argument("--list-tags", action="store_true", help="列出上游可用 tag 后退出")
    parser.add_argument(
        "--diff", nargs=2, metavar=("LEFT", "RIGHT"), help="比较两份已生成快照"
    )
    parser.add_argument(
        "--diff-baseline",
        metavar="TAG",
        help="与已生成的 TAG 快照比较，默认按标签选择标准版或 Lite 的仓库基线",
    )
    parser.add_argument(
        "--baseline",
        metavar="PATH",
        help="配合 --diff-baseline 使用，指定基线快照文件路径",
    )
    parser.add_argument(
        "--filter",
        help="只报告名称包含该子串的路径、schema 与组件（按对象名匹配，不看属性名；启用时跳过顶层 security）",
    )
    parser.add_argument(
        "--fail-on-difference", action="store_true", help="--diff 有结构差异时以 1 退出"
    )
    parser.add_argument(
        "--write-manifest",
        nargs="?",
        const=str(REPO / "docs" / "upstream-openapi-manifest.json"),
        metavar="PATH",
        help="把本地快照的来源清单写到 PATH（默认 docs/upstream-openapi-manifest.json）后退出",
    )
    parser.add_argument("--python", help="生成用的 Python 解释器，默认取上游 .venv")
    parser.add_argument("--sites-so", help="Cython sites 模块的 .so 路径，默认从上游 checkout 借")
    args = parser.parse_args(argv)
    modes = [
        name
        for name, enabled in (
            ("--tag", bool(args.tag)),
            ("--diff", bool(args.diff)),
            ("--diff-baseline", args.diff_baseline is not None),
            ("--list-tags", args.list_tags),
            ("--write-manifest", args.write_manifest is not None),
        )
        if enabled
    ]
    if len(modes) > 1:
        parser.error(f"{' 与 '.join(modes)} 不能同时使用")
    if not modes:
        parser.error("需要 --tag、--diff、--diff-baseline、--list-tags 或 --write-manifest")
    if args.baseline is not None and args.diff_baseline is None:
        parser.error("--baseline 只能与 --diff-baseline 一起使用")

    try:
        if args.write_manifest is not None:
            if not args.write_manifest.strip():
                raise DumpError("--write-manifest 路径不能为空")
            manifest = write_manifest(Path(args.write_manifest))
            print(f"清单已写出：{args.write_manifest}（{len(manifest['versions'])} 个版本）")
            return 0
        if args.diff:
            left, right = args.diff
            report = diff_snapshots(load_snapshot(left), load_snapshot(right), args.filter)
            print(f"{left} -> {right}")
            print_report(report)
            if args.fail_on_difference and has_differences(report):
                return 1
            return 0
        if args.diff_baseline is not None:
            baseline_path = args.baseline
            if baseline_path is None:
                baseline_path = (
                    DEFAULT_BASELINE.with_name("openapi-lite-baseline.json")
                    if args.diff_baseline.startswith("lite-")
                    else DEFAULT_BASELINE
                )
            baseline_spec, baseline_version = load_baseline(baseline_path)
            right_spec = load_snapshot(args.diff_baseline)
            report = diff_snapshots(baseline_spec, right_spec, args.filter)
            print(f"{baseline_version} (baseline) -> {args.diff_baseline}")
            print_report(report)
            if args.fail_on_difference and has_differences(report):
                return 1
            return 0
        source = args.source.resolve()
        if not source.is_dir():
            print(f"错误：上游仓库不存在：{source}", file=sys.stderr)
            return 2
        if args.list_tags:
            for tag in list_tags(source):
                print(tag)
            return 0
        python = find_python(source, args.python)
        sites_so = find_sites_so(source, args.sites_so, python)
        for tag in args.tag:
            generate(source, tag, python, sites_so)
        return 0
    except (DumpError, OSError, ValueError) as error:
        print(f"错误：{error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
