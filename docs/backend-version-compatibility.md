# MoviePilot 后端版本兼容维护

## 规则

- 兼容按**精确版本**登记，标准版用 `MoviePilot-TV/Models/BackendCompatibility.swift` 中的 `BackendCompatibilityRegistry.current`，Lite 用 `BackendCompatibilityRegistry.lite`。`docs/backend-version-records.json` 分别在 `versions` 和 `liteVersions` 留存对应发布标签、后端提交和配套 Web 提交。
- 登记标准：对照官方源码（后端标签及其 `version.py` 指定的配套 Web 版本），确认 TV 实际调用的接口、返回字段、权限和订阅写回没有受影响，即可登记。**不要求真实后端实测**；真实后端兼容测试（`docs/backend-compatibility-tests.md`）只是可选的补充手段。
- 未登记的版本不推断为兼容。仅高于最新登记版本、处于登记空档或无法识别版本号时，设置页显示可能的兼容风险，不弹窗。设置页 Logo 下方最多显示一行后端状态和一行 TV 更新提示。
- 后端低于最早登记版本时，弹出「MoviePilot 后端版本过低」，写明当前后端版本和最早兼容版本，建议升级后端。用户确认后，同一服务器的同一后端版本不再提示，新增登记也不会让已确认的版本重新弹窗。
- 后端达到本机 TV 的不兼容起点，且 GitHub 最新正式版比本机更新、带可下载的 IPA 时，先检查目标 TV 的规则。若后端也达到目标版本的不兼容起点，设置页保留本机的红字警告，不推荐该更新，也不弹窗。否则弹出「建议更新 MoviePilot-TV」，提示用户在原安装渠道查看更新。各渠道上架时间可能不同。
- 更新提醒无需进入设置页，其他弹窗或全屏播放结束后再显示。确认后，同一服务器、后端版本、本机 TV 版本和目标 TV 版本的组合不再提醒。用户仍可继续使用。
- 版本号只识别官方稳定版本：三段数字加可选的正整数热修复后缀，例如 `v3.0.10 < v3.0.10-1 < v3.1.0`。beta 等其他后缀按“无法识别”处理。
- 已知缺陷的功能、版本范围与文案集中在 `BackendCapabilities.knownDefects`，入口和发送前检查共用 `capability(for:version:)`。上次确认的版本命中缺陷时，临时查询失败仍保留拦截。没有可用版本时按未知放行。版本恢复后由用户重新发起，客户端不自动重放。
- 旧的“后端版本|最低版本”确认记录在读取时迁移为版本 ID，升级 App 不会重复提示已经确认的同一版本。
- 不按版本复制接口或模型。只有某个功能在确定的版本范围内有已证实的上游缺陷时，才按版本阻止该功能，规则见 `.agents/engineering-invariants.md` 的“已知缺陷版本门禁”。
- v2 与 v3 的媒体身份属于协议级差异（单值媒体键 → 成对参数），不适用上面的“不复制接口”条款：v2 请求形状集中在 `MoviePilot-TV/Services/BackendProtocol/MoviePilotV2/`，由 `BackendEndpointBuilding` 在 `APIService` 之外整体替换，业务代码不感知版本；删除该目录即可退出 v2 兼容，步骤见“v2 后端协议适配”。新增取值或新能力的可用性门禁（如新整理方式 `reflink`）按 `>= 目标版本` 在入口显隐，读不出或低于目标版本时不展示，可解析且 `>=` 目标版本（含热修复和尚未登记的更新版本）仍展示；这类门禁不做接口复制，也不适用缺陷门禁的“未知放行”。只在某个版本起才成立的新功能、新入口或提示，按同一文档的“新行为版本限制”处理：已解析的更低版本不得走这条新行为。破坏性副作用确认在版本缺失或无法解析时仍提示。

单集试看入口最低要求 v3.2.10。试看依赖 MoviePilot PR 7505（`b8c3465de`）在复用季包时按目标追加选集并记录本次受理。官方在 2026-11-21 将 `v3.2.9` 标签从 `195747fae` 前移至 `b186df432`，早期安装的构建缺少修复，两种构建都报告 `v3.2.9`。按「新行为版本限制」，TV 从可区分的 `v3.2.10` 起显示入口。登记表与 v3.2.6、v3.2.7 核对记录里提到的单集试看 v3.2.6 门禁是原先的开放版本，已由本段取代。

未识别资源「继续下载」自 MoviePilot v3.0.0 起（提交 `0069d04b1`，PR #6356，同时引入请求参数 `allow_unrecognized` 与响应字段 `requires_confirmation`）。TV 按 `BackendVersion.supportsReading` 判断是否显示确认框。用户确认后，只有本轮核实支持该参数才带 `allow_unrecognized` 提交。旧版或没有可用版本时不弹确认，仍显示后端的「无法识别媒体信息」。

复用订阅时，MoviePilot v3.0.0（`773d84906`）到 v3.0.4 的 `POST /subscribe/fork` 声明响应数据为空，却返回创建结果中的订阅 ID，可能在创建成功后响应校验失败。v3.0.5（修复提交 `2e2a037`）将响应声明改为与 ID 数据一致。

## MoviePilot Lite

- Lite 的后端与前端发布标签都有 `lite-` 前缀。本轮核对 `lite-v3.4.0`，两个版本字段仍是 `v3.4.0`。`/system/global` 的 `APP_EDITION` 为 `lite`，标准版没有这个字段。登录账号、权限和数字版本继续走原有流程，设置页管理员读取的 `/system/env` 只用于展示。
- 两个发行版独立核对。标准版的远端兼容数组不扩展 Lite 已验证范围。旧版 TV 的不兼容起点仍按原清单处理，v0.100.2 的订阅细分权限问题同时影响两个发行版。
- `lite-v3.4.0` 仅提供外部媒体服务器，`/mediaserver/play/{itemid}` 没有 `server` 参数，仍逐台查找，返回地址必须核对目标。单条与批量 AI 重新整理接口均不存在。普通整理、搜索、订阅和外部媒体服务器使用现有接口。
- 同一账号在两个 v3.4.0 发行版间切换时，TV 读到新的基础设置后重新核对服务器目录和详情页播放入口。切到 Lite 会停用已打开的本地库页面，切回标准版后按账号可见范围重新列出本地库，需从新目录进入。未变化的外部服务器保留原有连接和库列表。

## 媒体库收藏

- TV 从标准版及 Lite v3.4.0 起开放媒体库收藏。v3.3.10 已有收藏接口，v3.4.0 起列表卡片增加可选的 `favorite`。版本未知或当前账号不能浏览媒体库时隐藏入口。内置本地库仅限标准版。
- 与官方手机 App 共用 MP 账号的收藏。列表不指定服务器，读取状态和写入时指定服务器配置名及条目编号。长按「继续观看」中的单集只操作这一集。详情页优先使用来源卡片，推荐、搜索等入口采用入库查询明确返回的服务器和条目。未入库或来源不明时不显示爱心。
- MP 分开保存 Plex 的数字编号和路径编号。TV 将 `123` 和 `/library/metadata/123` 显示为同一条收藏，任一编号已收藏时不再新增另一条。新增用数字编号，取消时按实际存在的编号分别删除。
- 自定义剧集组的季收藏优先采用同一媒体库、同一整剧副本已确认的文件归属。没有确认结果时沿用唯一的 TMDB 默认季映射，确认文件跨多个媒体库季时隐藏季收藏按钮。面板标明实际收藏的媒体库季，多个分组指向同一季时共用收藏状态。
- 单集收藏沿用播放面板匹配的文件。关闭应用内播放后仍可收藏季和单集，TV 通过当前账号的媒体库浏览接口核对默认分季和剧集组分季，按需读取详情确认单集编号。
- 写入提交目标状态，只有 `success` 为真且 `data` 等于目标状态才算成功。结果不明时不自动重发，重新读取状态。仅本地库把 `/favorites/status` 的 404 视为条目已删除。外部库的状态接口只查收藏记录，季和单集面板新增收藏前还需核对季目录或文件详情。目标变化时不提交，取消已有收藏无需原文件在线。
- 管理员的系统设置不含内置本地库，TV 从 `/mediaserver/clients` 补入。临时读取失败时可沿用未过期的缓存，明确拒绝访问时撤下本地库。

## 上游 OpenAPI 快照对比

不用升级服务器、也不用起容器，就能看清上游某一版实际改了哪些接口和字段：`scripts/dump-upstream-openapi.py` 从 `../MoviePilot` 的 tag 里装配 FastAPI 应用（`create_app()` + `init_routers()`）后直接 dump `app.openapi()`。它覆盖 `/api/v1/openapi.json` 的静态路由部分，是服务器文档的**真子集**：运行期安装的插件路由（`/api/v1/plugin/*`）不在其中。因此生成快照不要和从服务器实抓的文档互相做基线，否则插件路由会整批报成移除路径。

```bash
python3 scripts/dump-upstream-openapi.py --list-tags
python3 scripts/dump-upstream-openapi.py --tag v3.3.0 --tag v3.2.18
python3 scripts/dump-upstream-openapi.py --diff v3.2.18 v3.3.0 --filter storage
```

- 历史多版本快照写到 `.upstream-contracts/`（已被 Git 忽略），每份附 `provenance-<tag>.json` 记录 tag、commit、`sha256`、path/schema 数量，不随仓库签入；仓库在 `MoviePilot-TV-Tests/OpenAPI/Fixtures/` 中为标准版保留 `openapi-baseline.json`，为 Lite 保留 `openapi-lite-baseline.json`。
- 前置条件：本地 `../MoviePilot` 有 `.venv` 或 `venv`，且能借到一个 `app/application/site/sites.*.so`（该模块是 Cython 编译产物，git 里只有 `.pyi`）。它只影响运行期逻辑，不参与路由与 schema 定义。
- `--diff` 比较路径、方法、`components` 全部子项（含安全方案、公共参数、请求体）和顶层 `security`；只忽略处在 schema 关键字位置的展示元数据（`description`/`title`/`examples` 等），报路径与方法的新增/移除、类型/可空/必填/默认值和 `deprecated` 变化；`properties` 里同名的业务字段照常比较。`--filter` 按对象名（路径/`schema`/组件名）过滤，不看属性名，启用时跳过顶层 `security`。加了 `--fail-on-difference` 时存在结构差异就以 1 退出，可用于脚本或 CI。
- 边界：这只能证明**接口定义层**是否兼容。语义层面的坑（例如同类型多实例存储下旧代码落错实例）不会体现在 schema 里，仍要靠版本门禁或行为用例判断。
- 已生成的逐版差异见 `docs/upstream-openapi-matrix.md`。标准版契约基线已刷新到 v3.4.1，Lite 的契约基线已刷新到 v3.4.0。再登记时只替换目标发行版的基线，按发布标签更新来源清单并核对 `OpenAPIContractOfflineTests`。

## 远端兼容清单

仓库根目录的 `compatibility.json` 让已发布的 TV 刷新设置页的兼容信息和全局更新提醒。清单不改变功能可用性、已知缺陷门禁或「版本过低」弹窗。

- 格式：`{"segments":[{"tvVersion":"0.100.2","compatibleMoviePilotVersions":["v3.3.7","v3.3.8","v3.3.9"]}]}`。`tvVersion` 写三段，对应一个 TV 版本。客户端还认两段写法（`0.100`、`0.100.x`）作整段兜底，但不再使用，不要写。
- 设置页合并内置登记表与本机 TV 版本段中的兼容数组。已内置的版本不用重复填写，低于内置最早版本的登记不生效。「最新兼容 MoviePilot 版本」只取低于不兼容起点的最高已登记版本，连内置版本也遵守这一限制。没有符合条件的版本时显示「暂无」。
- 发版时为新 TV 版本加一段，只写本版内置登记表的最新版本（与 `AppChangelog` 的 `compatibleMoviePilotVersion` 一致）。自动登记（`.agents/prompts/auto-compat-pr.md`）只在这一段已有上一个登记版本时，才往里追加新版本。
- 拉到本机版本的段时，客户端用这一段的数组整体替换上次的远端结果，所以只追加，不改、不删已有的号：把 `["v3.3.7","v3.3.8"]` 改成 `["v3.3.9"]` 就等于撤销了 v3.3.8。撤销远端追加的错误登记：从这一段删掉那个号，客户端下次拉取后就不再显示。
- 远端没有本机版本的段、拉取失败或格式错误时，客户端沿用上次成功拉到的结果。从没拉到过就只用内置登记表。发版时保留撤销过登记的段，以及配置过不兼容起点的段，确保新安装的设备能取得规则、旧设备能收到撤销。
- 清单从 `main` 读取，改动走普通分支和 Pull Request，合并后才生效。

### 标明首个不兼容版本

确认某个已发布 TV 版本从某版 MoviePilot 起存在兼容问题后，在该 TV 的精确段设置 `incompatibleMoviePilotFrom`。以下为虚构示例。

```json
{
  "tvVersion": "1.2.3",
  "compatibleMoviePilotVersions": ["v4.0.0"],
  "incompatibleMoviePilotFrom": "v4.1.0"
}
```

- 此例中 TV 1.2.3 连接 MoviePilot v4.1.0、v4.1.0-1 或更高版本时，若有可推荐的 TV 新版就会弹窗。v4.0.1 仅超出已验证范围，仍只在设置页提示。
- 若 TV 1.2.4 也从 MoviePilot v4.1.0 起不兼容，应给两版分别标明起点。TV 1.2.3 不会推荐 1.2.4。之后发布 1.2.5 时，按 1.2.5 自己的规则判断。未标记的新版仍可提示更新，这不代表已经验证兼容。
- 起点须按该 TV 版本实际使用的接口和官方源码确认。不能从最后一个兼容版本、缺少登记或自动审查未通过推算。兼容数组里不要同时列出起点及以上的版本。新 TV 版本单独判断，不继承上一段的起点。
- 设置页只在已确认的 MP 版本命中时标红。只有历史版本时，连接页注明「上次确认」，设置首页不显示后端风险结论。管理员读到的环境版本可用于设置页展示，凭据被拒绝或更换后降为历史版本。全局弹窗仍以基础设置确认的版本为准。
- 本机和目标版本各自保留上次有效的规则。撤销时保留该段，删除字段或填 `null`。下次刷新后，若撤销的是本机限制，「最新兼容 MoviePilot 版本」恢复按内置和远端登记的合集显示。若撤销的是目标版本限制，该版本可重新被推荐。已发布且尚未实现此功能的客户端会忽略这个字段。
- 启动、登录、回前台、切换标签和后端版本变化时，TV 按需同时检查兼容清单和 GitHub 最新发布。设置页和全局弹窗共用同一轮结果，等两项都返回后再判断。清单加载失败时，不用旧规则推荐刚发现的新版。
- 一轮检查结束后，两项通常都在三小时后可重查。任一请求失败或 IPA 尚未上传时，一小时后两项一起重查。

## 登记记录

每个已登记版本一条，放在 `docs/backend-version-records.json`，按版本从旧到新排列：

- `tag`、`commit`（登记时的官方 40 位提交）、`web`（该标签 `version.py` 的 `FRONTEND_VERSION`）、`summary`（一句话说明改了什么、TV 受不受影响）。
- `webCommit`：本次核对到的配套 Web 目标提交（40 位）。新登记须填写，早期记录可能缺失。
- `notes`：可选，标签被上游前移等补充说明。
- `review`：可选。`range` 是核对区间，`body` 是逐条核对结论，一条一项，内容是 Markdown 文本。

按需查一条，不要整份读：

```bash
jq '.versions[] | select(.tag == "v3.3.5")' docs/backend-version-records.json   # 某个版本
jq '.versions[-1]' docs/backend-version-records.json                             # 最新一条
jq -r '.versions[] | "\(.tag)\t\(.summary)"' docs/backend-version-records.json   # 一览
```

## v2 后端协议适配（v2.15.6）

MoviePilot v3.0.0 把媒体身份从单值键 `source:id`（`/media/tmdb:123` 或 `?mediaid=tmdb:123`）改成成对参数 `media_source` + `media_id`，并把订阅搜索/重置从 `GET` 改成 `POST`。这是协议级差异，不按功能逐个加版本分支：

- `MoviePilot-TV/Services/BackendProtocol/BackendEndpointBuilding.swift`：请求形状协议、v3 实现和选择入口；`APIService` 只按 `BACKEND_VERSION` 选实现，业务代码不感知版本。
- `MoviePilot-TV/Services/BackendProtocol/MoviePilotV2/`：v2 的全部差异（单值媒体键、`mediaid` 季信息、`tmdbid` 入库检查、`source` 数据源参数、GET 订阅搜索/重置）。

| 请求 | v2.15.6 | v3.0.4+ |
| --- | --- | --- |
| `GET /media/{mediaid}` | `/media/tmdb:12345?type_name=…&title=…&year=…` | `/media/12345?media_source=themoviedb&type_name=…` |
| `GET`/`DELETE /subscribe/media/{mediaid}` | `/subscribe/media/tmdb:12345?season=1` | `/subscribe/media/12345?media_source=…&season=1` |
| `GET /search/media/{mediaid}/stream` | `/search/media/tmdb:12345/stream` | `/search/media/12345/stream?media_source=…` |
| `GET /search/subtitle/media/{mediaid}/stream` | `/search/subtitle/media/tmdb:12345/stream` | 同上，换成成对参数 |
| `GET /media/seasons` | `mediaid` 单值 | `media_source` + `media_id` |
| `GET /mediaserver/exists` | `tmdbid` / title / year / season | 成对身份 + title / year / season |
| `GET /media/search`、`GET /media/recognize` 数据源 | `source` | `media_source` |
| `POST /subscribe/search/{id}`、`POST /subscribe/reset/{id}` | `GET` | `POST` |

请求体不分版本：v2 的 `MediaInfo` 仍有 `source` 与 `tmdb_id`/`douban_id`/`bangumi_id`/`anilist_id`，TV 一直同时写出这些字段（v3 才有的 `media_source`/`media_id` 是额外键，v2 忽略），因此 `/download/`、`/download/subtitle`、`/mediaserver/notexists` 的写回形状不变（`/download/subtitle` 的 `media_source` 取值仍受 v2 的枚举限制，见 `docs/backend-version-records.json` 里 v2.15.6 的核对记录）；`/subscribe/` 因 v2 是整条替换，改走完整快照，见同一条核对记录。

### 删除 v2 支持

1. 删除目录 `MoviePilot-TV/Services/BackendProtocol/MoviePilotV2/`（含 `UnresolvedBackendEndpoints` 和全量快照写回）。
2. 把 `BackendEndpoints.resolve` 的函数体改成 `return V3BackendEndpoints()`，并删掉未知版本的 `UnresolvedBackendEndpoints` 分支；把 `APIService.backendEndpoints` 的初始值改成 `V3BackendEndpoints()`。
3. 删除 `TopShelfManager` 的 `isAvailableForCurrentBackend`、`settingsProfileKey`、`currentSessionSettings`、`updateBackendAvailability(backendVersion:)` 和相关 guard（含设置回调传入新版本的那处），把 `SystemView` 恢复成 `if canConfigureRecommendations { topShelfSettings }`。
4. 删除登记表和 `docs/backend-version-records.json` 里的 `v2.15.6`、`README.md`「使用要求」和 `docs/manual/faq.md`「版本要求」的最低版本（改回 v3.0.4）、本文件「不按版本复制接口」下方的 v2 例外条款与本节的表格，`.agents/prompts/release.md` 和 `docs/subscription-compatibility-checklist.md` 里的 v2 下限，以及 `SystemVersionInfoTests`/`MoviePilotV2EndpointsTests` 里的 v2 断言。

`APIService` 只调用协议能力位（`supportsMediaSourceCatalog`、`mediaServerExistsHitIsSuccessFlag`、`includesDetailTitleFallback`），删掉 v2 实现后自动走 v3 的默认值，不需要逐处清理。

## 跟进一个新版本

1. 按 [上游更新分析](../.agents/prompts/frontend-update.md) 固定核对范围。从上一条记录的 `commit` 和 `webCommit` 分别查到目标后端及其配套 Web 的提交。上游移动标签时仍从登记时的提交起算。
2. 判断差异是否影响 TV 实际用到的接口、字段和写回。没有影响，就在登记表里加上这个精确版本，并在 `docs/backend-version-records.json` 末尾加一条；有影响，先适配再登记。
3. 同步 `README.md`「使用要求」（与版本徽章）、必要时的 `docs/manual/faq.md`「版本要求」，以及 `SystemVersionInfoTests` 的最新版本、边界断言。运行 `python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests`，检查登记记录与内置登记表逐项一致、提交哈希格式正确。

定时任务自动检测新版本并提登记 PR 的流程见 `.agents/prompts/auto-compat-pr.md`。
