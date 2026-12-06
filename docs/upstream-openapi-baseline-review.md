# 旧基线裁决记录（v3.0.8 → v3.3.1）

契约基线从 v3.0.8（2026-10-23）刷新到 v3.3.1 之前，用旧基线对 v3.3.1 重放了一遍检查，得到 **4 个 failure + 85 个 review**。本页逐类记录裁决，作为允许刷新基线的依据；数据可随时按文末命令重放。

## 4 个 failure

| # | 发现 | 裁决 | 依据 |
| --- | --- | --- | --- |
| 1 | `GET /mediaserver/play/{itemid}` 的 `server_type` 相对旧基线被删除 | 不影响 | TV 侧 `server_type: MediaServerType?` 且用 `decodeIfPresent` 解码（`Models.swift:1562`、`:1619`）；`MediaLibraryAppLink.swift:130` 已说明 v3.0 之后后端不再提供类型 |
| 2 | `GET /media/mapping` 的 `query.media_id` 被判为新增必填 | **待查** | TV 目录里该参数标了 `alwaysSent: true`（`TVAPIContract.swift:643`），与"TV 未总是发送"的判定矛盾；疑似检查器在基线缺少该接口时的匹配问题。新基线下该发现不再出现 |
| 3 | `GET /media/mapping` 的 response 联合组合从 `oneOf` 变为 missing | 基线停滞的产物 | 旧基线没有该接口的完整响应声明，无法逐分支比较 |
| 4 | 同上，联合类型无法可靠匹配分支 | 基线停滞的产物 | 同上 |

## 85 个 review

| 类型 | 数量 | 裁决 |
| --- | --- | --- |
| `newWritableField` | 81 | 新增可选响应字段/查询参数（`logo_language`、`item_type`、`played`、`unplayed_count`、`content_variant` 等）。TV 均按可选字段解码，不要求跟进 |
| `catalogMissing` | 3 | 旧基线里还没有的新接口：`POST /media/mapping/match`、`GET /douban/interests/{id}/{type}`、`GET /douban/reviews/{id}/{type}`。TV 已在用，新基线已收录 |
| `defaultChanged` | 1 | **需要关注**：`POST /transfer/manual` 的 `body.scrape` 从 `default: false` 变为无默认值，描述改为"为空时跟随目标目录的刮削设置"。TV 在拿到目录设置时会显式传布尔（`ReorganizeViewModel.swift:934`），只有 `scrape = nil` 的路径语义从"不刮削"变成"跟随目录"。属于行为语义变化，不是结构破坏，记录在案，暂不改代码 |

## 结论

- 4 个 failure 中：1 个已由 TV 的可选解码适配，2 个是旧基线缺接口导致的比较产物，1 个是检查器匹配的待查项；
- 85 个 review 中：84 个是可选字段或新接口，对 TV 无影响；1 个（`scrape` 默认值语义）是真实变化，已单独记录；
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

旧基线在 git 历史里，裁决所需的数据不会因为刷新而丢失。
