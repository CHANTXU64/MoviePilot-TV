# 上游 OpenAPI 版本差异矩阵

标准版矩阵按相邻登记版本比较接口定义，Lite 在下方单独列出。数据由 `scripts/dump-upstream-openapi.py` 从 `../MoviePilot` 的 tag 直接生成 OpenAPI 后逐版对比得到（截至 2026-12-30，标准版登记 47 个版本，其中 46 个可生成。Lite 登记 1 个版本，可生成）。

## 蓝光文件夹读取

TV 从支持应用内直连播放的 v3.2.6 起使用以下只读接口。目录配置来自 `GET /storage/directories`，按 `media_type`、`library_type_folder` 和 `library_category_folder` 确定查找范围。

| 请求 | 用途 |
| --- | --- |
| `POST /storage/list` | 查询本地文件及目录，普通账号可由本机的同服管理员登录代查 |
| `POST /storage/agent/list` | 核对单集 NFO 时由服务器核实目录和文件，Lite 没有此接口，不做这项核对 |
| `POST /storage/download` | 下载元数据并分段读取视频，验证 HTTP 206 和 Content-Range |

v3.3.5 起 TV 允许有文件管理权限的普通账号直接读盘。此前只使用管理员读盘权限。OpenAPI 只能检查请求与响应结构，不能验证目录授权、Range 和断线恢复。

## 怎么读

- 对比口径：只比接口定义，忽略 `description`/`title`/`examples` 这类**展示元数据**。只忽略出现在 schema 关键字位置的键；`properties` 里叫 `title`/`description`/`summary`/`content` 的是业务字段，照常参与比较，这些字段值里的 `default`/`const`/`enum` 也按原值比较。
- 自动生成的 `operationId` 不参与比较：FastAPI 的多方法路由（同一路径的 `GET`/`HEAD`）会按哈希种子在 `..._get`/`..._head` 之间翻面，它不是 HTTP 契约的一部分。生成时固定 `PYTHONHASHSEED=0`，同一 tag 重跑可复现。
- `+路径`/`-路径` 是路径级新增与移除；`改操作` 覆盖方法级变化（同一路径新增 `POST`、`HEAD` 也会算作变化）。
- `其它组件` 统计 `components` 里除 `schemas` 之外的部分（安全方案、公共参数、请求体等）以及顶层 `security` 的变化。认证方案改一个 header 名就会影响所有请求，所以这部分宁可多报也不能漏。
- `改 schema` 只统计类型、可空、必填、默认值这类结构变化，纯文案改动不计。
- 最后一列只列与本项目关系最大的存储/整理相关对象。
- 历史多版本快照不签入仓库，只在本地产出（标准版和 Lite 分别保留 `openapi-baseline.json` 和 `openapi-lite-baseline.json` 供离线测试使用）。每份快照旁的 `provenance-<tag>.json` 记录实际解析到的 commit 与 sha256；`--diff`、`--write-manifest` 与 Swift 快照入口读取时都会校验 sha256、tag 与文档 `info.version`，来路不明、改名或被改过的快照直接判失败。
- 每个版本的来源（tag / commit / sha256 / 规模）汇总在 `docs/upstream-openapi-manifest.json`，由 `--write-manifest` 生成；用例或矩阵需要追溯时看这份清单，不看本地缓存。
- 上游把 `v3.2.9` 标签前移过（`195747fae` → `b186df432`），也把 `v3.3.0` 标签前移过（`22de9825a` → `39e6617a9`，追加了 9 个修复/维护提交，包含 `APP_RESOURCE_SEARCH_ENABLE` 与 `/media/status` TMDB 回退，但未改变 HTTP OpenAPI schema）。本页与 `docs/upstream-openapi-manifest.json` 使用的都是前移后的构建；如果你手上的实例是早期构建，同一版本号的接口或行为可能与这里不同。上游也把 `v3.3.1` 标签前移过（`b7ceb95d4` → `2990dc7b3`，198 个提交、114 个合并，`FRONTEND_VERSION` 从 `v3.3.1` 变为 `v3.3.2`）；本页 v3.3.1 行保留首次登记快照，v3.3.2 行统计从 `b7ceb95d4` 到 `v3.3.2` 的完整增量。同理，v3.3.2 标签也已前移（`44f966f8e` → `f94db6ee8`，10 个提交、2 个合并，`FRONTEND_VERSION` 从 `v3.3.2` 变为 `v3.3.3`，这些提交属于 v3.3.3 的发布内容）；本页 v3.3.2 行保留首次登记快照，v3.3.3 行统计从 `44f966f8e` 到 `v3.3.3` 的完整增量。最近一次是 `v3.3.9` 标签在 `v3.3.10` 发布时前移（`33267bc0c` → `e17fbc14a`，2 个提交：`9009f92f7` 绿联登录预检改为只读响应头公钥、`e17fbc14a` 只改默认插件市场快照，`FRONTEND_VERSION` 仍为 `v3.3.9` 未变）；本页 v3.3.9 行保留首次登记快照，v3.3.10 行统计的是从 `33267bc0c` 到 `v3.3.10` 的完整增量。

## 标准版矩阵

| 版本 | paths | schemas | +路径 | -路径 | 改 schema | 其它组件 | 改操作 | 该版动到的存储/整理接口 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| v3.0.4 | 369 | 570 | — | — | — | — | — | 首个可生成版本（v2.15.6 无法生成） |
| v3.0.5 | 369 | 570 | 0 | 0 | 0 | 0 | 1 | — |
| v3.0.7 | 379 | 578 | 10 | 0 | 0 | 0 | 0 | — |
| v3.0.10 | 379 | 578 | 0 | 0 | 5 | 0 | 1 | — |
| v3.0.10-1 | 379 | 578 | 0 | 0 | 0 | 0 | 0 | — |
| v3.1.0 | 379 | 580 | 0 | 0 | 7 | 0 | 1 | `ManualTransferItem`、`ManualTransferPreviewItem`、`TransferManualReviewRequest` |
| v3.1.1 | 381 | 586 | 2 | 0 | 0 | 0 | 0 | `/api/v1/transfer/queue/page` |
| v3.1.2 | 381 | 586 | 0 | 0 | 1 | 0 | 2 | `ManualTransferItem` |
| v3.1.2-1 | 381 | 586 | 0 | 0 | 0 | 0 | 0 | — |
| v3.1.4 | 382 | 588 | 1 | 0 | 0 | 0 | 1 | — |
| v3.1.6 | 387 | 594 | 5 | 0 | 2 | 0 | 0 | — |
| v3.1.7 | 389 | 601 | 2 | 0 | 1 | 0 | 5 | — |
| v3.1.8 | 389 | 601 | 0 | 0 | 0 | 0 | 0 | — |
| v3.1.9 | 390 | 602 | 1 | 0 | 8 | 0 | 0 | `/api/v1/history/transfer/{history_id}/replan`、`ManualTransferItem`、`TransferHistory-Input` |
| v3.2.0 | 398 | 616 | 8 | 0 | 4 | 1 | 0 | `/api/v1/transfer/tasks/{task_id}/manual-review/discard`、`FileItem-Input`、`FileItem-Output` |
| v3.2.1 | 401 | 626 | 3 | 0 | 3 | 0 | 3 | — |
| v3.2.2 | 401 | 626 | 0 | 0 | 0 | 0 | 1 | — |
| v3.2.3 | 401 | 626 | 0 | 0 | 1 | 0 | 0 | — |
| v3.2.4 | 401 | 637 | 0 | 0 | 6 | 0 | 2 | `TransferHistory-Input`、`TransferHistory-Output` |
| v3.2.5 | 401 | 637 | 0 | 0 | 0 | 0 | 0 | — |
| v3.2.6 | 401 | 637 | 0 | 0 | 3 | 0 | 2 | `ManualTransferItem` |
| v3.2.7 | 414 | 657 | 13 | 0 | 1 | 0 | 1 | — |
| v3.2.8 | 415 | 658 | 1 | 0 | 1 | 0 | 0 | — |
| v3.2.9 | 416 | 659 | 1 | 0 | 1 | 0 | 1 | — |
| v3.2.10 | 423 | 673 | 7 | 0 | 3 | 0 | 3 | — |
| v3.2.11 | 423 | 673 | 0 | 0 | 0 | 0 | 0 | — |
| v3.2.12 | 425 | 673 | 2 | 0 | 2 | 0 | 6 | `/api/v1/transfer/name/preview` |
| v3.2.13 | 425 | 673 | 0 | 0 | 2 | 0 | 0 | — |
| v3.2.14 | 436 | 702 | 11 | 0 | 3 | 0 | 3 | — |
| v3.2.15 | 440 | 710 | 4 | 0 | 0 | 0 | 0 | — |
| v3.2.16 | 441 | 713 | 1 | 0 | 6 | 0 | 0 | — |
| v3.2.17 | 441 | 713 | 0 | 0 | 1 | 0 | 1 | — |
| v3.2.18 | 446 | 719 | 5 | 0 | 2 | 0 | 0 | — |
| v3.3.0 | 453 | 727 | 7 | 0 | 3 | 1 | 7 | `/api/v1/storage/instances`、`StorageOption` |
| v3.3.1 | 453 | 727 | 0 | 0 | 1 | 0 | 0 | — |
| v3.3.2 | 467 | 779 | 14 | 0 | 4 | 0 | 2 | `/api/v1/transfer/queue/all`、`TransferQueuePageData` |
| v3.3.3 | 468 | 779 | 1 | 0 | 0 | 0 | 0 | — |
| v3.3.4 | 474 | 816 | 6 | 0 | 10 | 0 | 8 | `/api/v1/system/notification/template/*`、`/api/v1/message/agent/{history-capabilities,sessions/prepare}`；`MediaEpisode.id` 变为 `int \| "tt…"` 联合 |
| v3.3.5 | 474 | 817 | 0 | 0 | 2 | 0 | 3 | `SiteOption`；`/api/v1/site/`、`/api/v1/site/media/{media_type}`、`/api/v1/site/rss` 响应改 `SiteOption \| Site` 联合 |
| v3.3.6 | 478 | 827 | 4 | 0 | 8 | 0 | 4 | — |
| v3.3.7 | 478 | 827 | 0 | 0 | 2 | 0 | 0 | `TransferHistory-Input`、`TransferHistory-Output` |
| v3.3.8 | 479 | 829 | 1 | 0 | 0 | 0 | 0 | — |
| v3.3.9 | 480 | 850 | 1 | 0 | 0 | 0 | 0 | — |
| v3.3.10 | 483 | 852 | 3 | 0 | 12 | 0 | 0 | `/api/v1/mediaserver/favorite`、`/api/v1/mediaserver/favorites`、`/api/v1/mediaserver/favorites/status`、`MediaServerItemDetail` |
| v3.4.0 | 489 | 874 | 6 | 0 | 13 | 0 | 5 | `/mediaserver/local-libraries`、`MediaServerLibrary`、`MediaServerMediaSource` |
| v3.4.1 | 489 | 874 | 0 | 0 | 0 | 0 | 0 | — |

v3.3.2 另外移除了 1 个 schema（`Subscription`）：`POST /message/webpush/subscribe` 的请求体改为 `WebPushSubscription`，路径未减；矩阵的 `改 schema` 列只统计结构变化，不含移除项。

v3.3.3 行的统计从首次登记提交 `44f966f8e` 的快照算起，与 `--tag v3.3.2` 生成结果逐字段一致。用它比对时若直接用上一轮提交的紧凑基线，会多报 1 条 `SubscriptionOwnerAccount` 结构变化——那份夹具里该 schema 缺少 `additionalProperties: false`（同版本完整快照里有），属于生成偏差；真实增量只有新增的 1 条路径。本轮基线已换成与 v3.3.3 完整快照逐字段一致的版本。

v3.3.4 另外移除了 10 个 schema 名：`ActionPosition`、`ActionRetry`、`WorkflowExecutionConfig` 加了 `extra="allow"` 后被 FastAPI 拆成 `-Input`/`-Output` 两份（属性逐字相同，只多一条 `additionalProperties`）；`AgentChatDisplaySaveRequest`、`AgentWebChatRequest`、`AgentWebChoiceRequest` 换成无类型 `Payload`；`AgentWebChatFile` 随请求体一起消失；三个 `Response_Agent*` 被 `Response_Union_*` 取代。路径没减。

v3.3.5 另外移除了 1 个 schema 名（`Response_List_Site__`）：`/site/`、`/site/media/{media_type}` 和 `/site/rss` 的响应从 `List[Site]` 改为 `List[SiteOption | Site]` 联合，新增 `SiteOption` 与 `Response_List_Union_SiteOption__Site___`，三个站点操作随之变化；路径没减。`SubscriptionOwnerAccount` 的「结构变化」是生成环境偏差：重新生成的 v3.3.4 与 v3.3.5 快照相同，上一轮提交的 v3.3.4 紧凑基线多带一个 `additionalProperties: false`，不是 v3.3.5 的接口改动。

v3.3.6 另外移除了 1 个 schema 名（`ContentType`）：`/system/notification/template/{template_type}/context`、`.../context/options`、`.../preview`、`.../test` 的 `template_type` 从枚举改为 `NotificationTemplateKey` 字符串，以支持 `pluginMessage:<插件ID>` 插件覆盖；路径没减。新增 4 条路径与 11 个 schema，其中 `/mediaserver/browse/index` 带 `MediaServerBrowseIndex*`，`MediaInfo-Input`/`MediaInfo-Output`/`ClassificationMediaFacts` 只新增可选 `keywords`。

v3.3.7 没有增删路径、schema 或操作：`TransferHistory-Input`/`-Output` 各新增 4 个可空可选字段（`episode_format`、`episode_detail`、`episode_offset`、`episode_part`），矩阵的 `改 schema` 因此为 2，其它组件、安全方案与操作数都未变。

v3.3.8 没有修改已有路径、操作或 schema：只新增 `GET /api/v1/douban/match/{tmdbid}/{type_name}` 与 `MediaCommentTarget`、`Response_MediaCommentTarget_` 两个 schema。TV 没有调用这条新路径，新增的豆瓣反查只供配套 Web 在 TMDB 详情缺豆瓣 ID 时补查评论；默认空结果也会静默降级，不影响既有 `/douban/interests`、`/douban/reviews` 请求。其余后端改动只有内部查询、默认设置白名单、媒体服务器适配和通知实现，OpenAPI 未发生变化。

v3.3.9 没有修改已有路径、操作或 schema：只新增 `GET /api/v1/annual-report`（仅超级管理员，只读聚合，`year` 默认 2026）与 21 个 `AnnualReport*`/`Response_AnnualReportData_` schema。TV 没有调用这条新路径，也没有对应页面或模型；其余后端改动是新增 XBTIT 站点解析器（只在站点显式声明该 schema 时使用）和版本号递增。`SubscriptionOwnerAccount` 在本轮快照比对里没有结构变化，与上一版快照的 `additionalProperties` 差异是生成环境的 pydantic 版本不同，不是上游改动。

v3.3.10 没有移除路径、操作或 schema：新增 `/api/v1/mediaserver/favorite`、`/api/v1/mediaserver/favorites`、`/api/v1/mediaserver/favorites/status` 三条媒体库收藏接口与 `ChannelScope`、`MediaServerFavoriteRequest` 两个 schema；12 个 schema 有结构变化，其中 `InteractionScope`/`ChannelScope` 的能力枚举从 4 项扩到 6 项（新增 `agent_chat`、`library`）、`ChannelAuthorizationData` 与 `ChannelSettingsView` 增加能力目录字段、`InteractionPolicy-Input`/`-Output`/`InteractionPolicyEdit` 增加 `allow_public_agent`、`AdmissionRule.scopes` 上限 4→6、`UserPermissions` 增加 `agent`、`MediaServerItemDetail` 增加 `favorite`。TV 不调用渠道、授权和收藏接口。经 MoviePilot 播放时会读 `/mediaserver/detail`，新增的可选 `favorite` 不解码也不影响播放；其余已用接口只有登录和当前用户的权限多了可选的 `agent`，请求参数没有变化。

v3.4.0 新增媒体库删除、成员壁纸、本地分库和规则草稿共 6 条路径，新增 22 个 schema，未移除路径、操作或 schema。已有操作中，播放页定位增加可选服务器名，媒体流 GET 和 HEAD 接受原生登录凭据，歌词查询可选片源，规则测试可选逐档解释。普通账号的最近入库、订阅日历及订阅类型权限收紧不体现在上述数字中。

v3.4.1 相对 v3.4.0 的接口定义没有任何变化：paths 与 schemas 数量相同，没有新增、移除或改动的路径、操作、schema，顶层 `security` 与 `components.securitySchemes` 也未变，唯一差别是 `info.version`。区间内 38 个后端提交全部是本地媒体库索引与观看记录的存储重构、内置规则正则收紧、订阅 outbox 事件载荷、mDNS 发布和各类适配器修复，均未改接口声明。

## 从标准版矩阵能直接看出的结论

1. **路径只增不删**：v3.0.4 → v3.4.1 全程 `-路径` 为 0，上游在路径层面是纯增量的。
2. **存储/整理真正变过的版本**：v3.1.0、v3.1.1、v3.1.2、v3.1.9、v3.2.0、v3.2.4、v3.2.6、v3.2.12、v3.3.0。其中 v3.3.0 是唯一一次动到"存储选择"语义的版本：新增 `/api/v1/storage/instances` 与 `StorageOption.id`，而 `storage` 字段类型仍是 `string | null`，旧类型别名继续被后端接受。
3. **v3.3.0 新增了一个安全方案**（`McpPersonalBearer`），TV 不使用 MCP，但这类变化现在会进 `其它组件`，不再被漏掉。
4. **方法级变化也真实存在**：v3.2.4 在既有路径上新增 `POST /api/v1/history/transfer`（整理历史外部登记），v3.2.14 新增 `HEAD /api/v1/mediaserver/stream`。只比路径集合会漏掉这类变化。
5. **热修复版本结构变化很小或为零**：v3.2.15、v3.3.1 的 `改操作` 为 0，v3.3.1 只有 `MetaInfo` 一个 schema 变化（新增可选字段，见下节实测）。登记仍按精确版本逐个确认。
6. `v2.15.6` 无法生成：该版本依赖 `zhconv_rs` 等旧编译依赖，现有 venv 不满足。v2 协议由 `BackendProtocol/MoviePilotV2` 整层替换，不在本矩阵的评价范围。

## 契约检查对 v3.3.0 的实测结果

把快照当成"后端实际文档"喂给测试目标里的 `OpenAPIContractChecker`，用的是同一套 TV 接口清单、例外表和分级规则（服务器端 OpenAPI 检查已移除，见 `docs/backend-compatibility-tests.md`）：

| 对比 | 检查操作数 | failure | review | info | blocking |
| --- | ---: | ---: | ---: | ---: | --- |
| v3.2.18 作 live、v3.2.18 作基线（自比对照） | 114 | 0 | 0 | 221 | false |
| **v3.3.0 作 live、v3.2.18 作基线（本次增量）** | 114 | **0** | **0** | 222 | **false** |
| v3.3.1 作 live、v3.3.0 作基线（热修复复核） | 114 | 0 | 6 | 222 | **true** |
| **v3.3.2 作 live、v3.3.1 作基线（本轮增量）** | 114 | **0** | **8** | 239 | **true** |
| **v3.3.4 作 live、v3.3.3 作基线（本轮增量）** | 114 | 345 | **1** | 244 | **true** |
| **v3.3.5 作 live、v3.3.4 作基线（本轮增量）** | 117 | 4 | 0 | 248 | **true** |
| **v3.3.6 作 live、v3.3.5 作基线（本轮增量）** | 117 | 0 | 38 | 250 | **true** |
| **v3.3.7 作 live、v3.3.6 作基线（本轮增量）** | 117 | **0** | **4** | 250 | **true** |
| **v3.3.8 作 live、v3.3.7 作基线（本轮增量）** | 117 | **0** | **0** | 251 | **false** |
| **v3.3.9 作 live、v3.3.8 作基线（本轮增量）** | 117 | **0** | **0** | 251 | **false** |
| **v3.3.10 作 live、v3.3.9 作基线（`develop` 接口目录）** | 139 | **0** | **4** | 245 | **true** |
| **v3.4.0 作 live、v3.3.10 作基线（本轮增量，`develop` 接口目录）** | 139 | **0** | **16** | 252 | **true** |
| **v3.4.1 作 live、v3.4.0 作基线（本轮增量）** | 141 | **0** | **0** | 250 | **false** |

结论：**v3.3.0 相对 v3.2.18 的整理/存储变化，契约检查判为兼容，不会红。** 与存储/整理相关的发现共 20 条，全部是 `unusedEndpoint`（TV 没有使用的整理类接口），属于 info 级。v3.3.1 则新增 `MetaInfo.content_variant` 等可选字段，被判 6 条 review，属于需要人工确认的变化。v3.3.2 的 8 条 review 全部是订阅归属字段，按已裁决的例外处理。v3.3.4 的 345 条 failure 全部来自同一处：上游把 `MediaEpisode.id` 从 `Optional[int]` 放宽成 `Optional[int | "tt…"]`（`e9f6e44fd`），检查器对 `integer|string` 联合相对纯 `integer` 基线必然判「超出可解码范围」，每个带 `MediaInfo`/`MediaSeason` 的响应各报一条。已核实 TV 的 `TmdbSeason` 只声明 7 个字段、没有 `episodes`，`next_episode_to_air`/`episode_groups` 全仓零引用，集列表走未改动的 `TmdbEpisode`（仍是 `int`），因此不构成解码风险；唯一待审查项是 `GET /site/rss` 新增可选 `media_type`，TV 不发送该参数，行为与基线一致。v3.3.5 的 4 条 failure 全部来自 `/site/`、`/site/rss` 的响应从 `List[Site]` 改成 `List[SiteOption | Site]` 联合（检查器对 anyOf 分支无法可靠匹配）；TV 的 `Site` 只要求 `id`/`name`，两分支都能解码，0 review。v3.3.10 的 4 条 review 都是新增的可选字段：登录、当前用户和用户列表的 `permissions.agent`，以及 `/mediaserver/detail` 的 `favorite`，TV 都不读取。检查操作数从 117 增到 139，是因为 `develop` 新接入了播放、媒体库、订阅日历等接口。

这说明契约检查只能抓住"破坏性"改动——路径消失、必有参数新增、类型/可空性反转。像 `storage` 从"类型"扩展为"实例 ID 或旧类型别名"这种**向后兼容的语义扩展**，schema 上仍然成立，检查器没有理由报错。

标准版基线已刷新到 **v3.4.1**（由 `--tag v3.4.1` 生成后按紧凑单行格式保存，2026-12-30；JSON 结构与 `.upstream-contracts/openapi-v3.4.1.json` 完全一致，因去掉空白分隔字节 sha256 与清单不同），默认对照对象就是它。基线要按版本推进：跨很多版本才刷新一次，会积累大量相对旧基线的发现。以后登记新版本时，用最新快照替换 `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`，并同步 `OpenAPIContractOfflineTests` 里钉住的基线版本号。各版本契约检查的 review 裁决见 `docs/backend-version-records.json` 里对应版本的核对记录。

## Lite 发行版

Lite 的 `info.version` 与标准版相同，快照和来源记录使用带 `lite-` 的完整发布标签。首次核对比较两个发行版同号发布包，此后按 Lite 自己的上一份基线核对。

| 比较对象 | paths | schemas | +路径 | -路径 | 改 schema | 其它组件 | 改操作 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 标准版 `v3.4.0` → `lite-v3.4.0` | 455 | 767 | 3 | 37 | 19 | 2 | 4 |

- 用标准版目录和基线检查 Lite，139 个操作报 18 项差异。Lite 缺少单条和批量 AI 重新整理，`GET /mediaserver/play/{itemid}` 也没有 `server` 参数。Lite 的 TV 操作目录据此只移除这两项写入和这个查询参数，`stream-info` 等取流请求仍须指定服务器和片源。
- 余下 15 项为可缺失的响应字段。登录、用户与用户列表的 `permissions.agent` 共 3 处，站点和 RSS 的 `render` 共 2 处。媒体库共 10 处，含 `server_type`、`index_state`、4 个音乐字段、3 处 `preview_only` 和 `compatible_source_id`。TV 不依赖这些字段存在，章节缺少预览标记时仍按正式章节处理。
- Lite 目录对照 Lite 基线检查 137 个操作，0 项失败、0 项待审，23 项覆盖缺口。没有增加全局例外。标准版仍检查 139 个操作。之后两个发行版的 v3.4.0 目录都加入媒体库收藏用的 3 个操作，标准版共 142 个，Lite 共 140 个。认证、订阅权限和媒体库实际范围另见版本核对记录。

## 重跑

```bash
python3 scripts/dump-upstream-openapi.py --list-tags
# 比较两边都要有快照；从空缓存开始时一次生成两个版本
python3 scripts/dump-upstream-openapi.py --tag v3.3.0 --tag v3.3.1
python3 scripts/dump-upstream-openapi.py --diff v3.3.0 v3.3.1 --filter storage
python3 scripts/dump-upstream-openapi.py --write-manifest   # 汇总来源清单
```

需要整表时，对登记表里的版本逐个 `--tag` 生成，再在同一发行版内按相邻顺序 `--diff`。`--diff` 只读本地快照，不需要上游检出。

边界：本矩阵只说明**接口定义层**是否兼容。语义层面的问题（例如同类型多存储实例下旧代码静默落到第一个实例）不会体现在这里，仍需版本门禁或行为用例判断。
