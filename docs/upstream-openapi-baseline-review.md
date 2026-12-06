# 旧基线裁决记录（v3.0.8 → v3.3.1）

契约基线从 v3.0.8（2026-10-23）刷新到 v3.3.1 之前，用旧基线对 v3.3.1 重放了一遍检查，得到 **4 个 failure + 85 个 review**（修复路径匹配缺陷后重放为 **1 个 failure + 84 个 review**）。本页逐类记录裁决，作为允许刷新基线的依据；数据可随时按文末命令重放。

## 4 个 failure（修复前；修复后 1 个）

| # | 发现 | 裁决 | 依据 |
| --- | --- | --- | --- |
| 1 | `GET /mediaserver/play/{itemid}` 的 `server_type` 相对旧基线被删除 | 不影响 | TV 侧该接口解码模型为 `MediaServerPlayLink`（`MediaLibraryAppLink.swift:129-135`），本身不解码 `server_type`（v3.1 起后端不再返回该字段，TV 从媒体服务器配置查类型） |
| 2 | `GET /media/mapping` 的 `query.media_id` 被判为新增必填 | 检查器缺陷，已修 | `OpenAPIPathIndex.pathsMatch` 允许"任意一侧是参数段"就算匹配，于是旧基线缺少 `/media/mapping` 时，拿 `/media/{media_id}` 去比较。新增 `templatesMatch`（静态段必须逐字相等，只允许参数段互配），`findPath` 与 `catalogMatches` 改用它 |
| 3 | `GET /media/mapping` 的 response 联合组合从 `oneOf` 变为 missing | 同上 | 比较对象本身错了 |
| 4 | 同上，联合类型无法可靠匹配分支 | 同上 | 同上 |

修复后按同一命令重放：**1 个 failure（第 1 条）+ 84 个 review**。路径匹配收紧后，静态接口不会再被同级动态接口顶替，这个缺陷同时消除了一类"接口被删除却仍匹配到别的模板"的漏报。

## 84 个 review（修复后实测；修复前 85 个）

| 类型 | 数量（修复后） | 裁决 |
| --- | ---: | --- |
| `newWritableField` | 79 | 新增可选响应字段/查询参数（`logo_language`、`item_type`、`played`、`unplayed_count`、`content_variant` 等；修复前 81 条中含 2 条因 `/media/mapping` 误配产生的假差异）。逐条看过，没有 `roundTripOmission` 一类的往返保存遗漏；TV 均按可选字段解码，不要求跟进 |
| `catalogMissing` | 4 | 旧基线里还没有的新接口：`GET /media/mapping`（修复前被误配到 `/media/{media_id}`，修复后正确归入此类）、`POST /media/mapping/match`、`GET /douban/interests/{doubanid}/{type_name}`、`GET /douban/reviews/{doubanid}/{type_name}`。TV 已在用，新基线已收录 |
| `defaultChanged` | 1 | **需要关注**：`POST /transfer/manual` 的 `body.scrape` 从 `default: false` 变为无默认值，描述改为"为空时跟随目标目录的刮削设置"。TV 在拿到目录设置时会显式传布尔（`ReorganizeViewModel.swift:934`），只有 `scrape = nil` 的路径语义从"不刮削"变成"跟随目录"。属于行为语义变化，不是结构破坏，记录在案，暂不改代码 |

## 结论

- 4 个 failure 中：1 个 TV 本身未解码该字段，3 个是检查器路径匹配缺陷（已修，修复后重放只剩 1 个 failure）；
- 84 个 review 中：83 个是可选字段或新接口，对 TV 无影响；1 个（`scrape` 默认值语义）是真实变化，已单独记录；
- 因此允许把基线推进到 v3.3.1。`scrape` 那条若需要跟进，另开一轮评估，不阻塞本次刷新。

## 重放

```bash
# 旧基线 = 刷新之前那次提交里的夹具
git show baf6b77^:MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json > /tmp/baseline-old.json

MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=.upstream-contracts/openapi-v3.3.1.json \
MOVIEPILOT_COMPAT_UPSTREAM_BASELINE=/tmp/baseline-old.json \
python3 scripts/test-tvos.py --runtime 27.2 \
  --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests
```

旧基线在 git 历史里，裁决所需的数据不会因为刷新而丢失。各版本的来源提交与快照哈希见 `docs/upstream-openapi-manifest.json`。
