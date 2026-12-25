# MoviePilot 后端版本兼容维护

## 规则

- 兼容按**精确版本**登记，登记表是 `MoviePilot-TV/Models/BackendCompatibility.swift` 中的 `BackendCompatibilityRegistry.current`。
- 登记标准：对照官方源码（后端标签及其 `version.py` 指定的配套 Web 版本），确认 TV 实际调用的接口、返回字段、权限和订阅写回没有受影响，即可登记。**不要求真实后端实测**；真实后端兼容测试（`docs/backend-compatibility-tests.md`）只是可选的补充手段。
- 未登记的版本不推断为兼容。App 只在后端版本**低于最早登记版本**时弹一次提示；比最新登记版本新、落在登记版本之间但未登记、读不出版本号都不弹窗。用户确认后，同一服务器的同一后端版本不再提示，新增登记也不会让已确认的版本重新弹窗。
- 弹窗只有“版本过低”一种：标题为“MoviePilot 后端版本过低”，正文写明当前后端版本和最早兼容版本。设置页 Logo 下方最多两行状态：后端已登记或没有版本号时不显示；文案面向可能不知道有 MoviePilot 服务器的家人用户，写成“当前连接的……可能有兼容性问题”：比登记新显示“当前连接的是较新的 MoviePilot vX.Y.Z”，中间未登记显示“未经测试”，低于最低版本另加“建议升级”，拿到了版本号却解析不了显示“无法识别当前连接的 MoviePilot 版本”。状态区只影响展示，不改变任何功能可用性；读取失败或加载中不显示，避免一次网络抖动挂出吓人的状态。
- 版本号只识别官方稳定版本：三段数字加可选的正整数热修复后缀，例如 `v3.0.10 < v3.0.10-1 < v3.1.0`。beta 等其他后缀按“无法识别”处理。
- 已知缺陷的功能、版本范围与文案集中在 `BackendCapabilities.knownDefects`，入口和发送前检查共用 `capability(for:version:)`。上次确认的版本命中缺陷时，临时查询失败仍保留拦截。没有可用版本时按未知放行。版本恢复后由用户重新发起，客户端不自动重放。
- 旧的“后端版本|最低版本”确认记录在读取时迁移为版本 ID，升级 App 不会重复提示已经确认的同一版本。
- 不按版本复制接口或模型。只有某个功能在确定的版本范围内有已证实的上游缺陷时，才按版本阻止该功能，规则见 `.agents/engineering-invariants.md` 的“已知缺陷版本门禁”。
- v2 与 v3 的媒体身份属于协议级差异（单值媒体键 → 成对参数），不适用上面的“不复制接口”条款：v2 请求形状集中在 `MoviePilot-TV/Services/BackendProtocol/MoviePilotV2/`，由 `BackendEndpointBuilding` 在 `APIService` 之外整体替换，业务代码不感知版本；删除该目录即可退出 v2 兼容，步骤见“v2 后端协议适配”。新增取值或新能力的可用性门禁（如新整理方式 `reflink`）按 `>= 目标版本` 在入口显隐，读不出或低于目标版本时不展示，可解析且 `>=` 目标版本（含热修复和尚未登记的更新版本）仍展示；这类门禁不做接口复制，也不适用缺陷门禁的“未知放行”。只在某个版本起才成立的新功能、新入口或提示，按同一文档的“新行为版本限制”处理：已解析的更低版本不得走这条新行为。破坏性副作用确认在版本缺失或无法解析时仍提示。

单集试看入口最低要求 v3.2.10。试看依赖 MoviePilot PR 7505（`b8c3465de`）在复用季包时按目标追加选集并记录本次受理。官方在 2026-11-21 将 `v3.2.9` 标签从 `195747fae` 前移至 `b186df432`，早期安装的构建缺少修复，两种构建都报告 `v3.2.9`。按「新行为版本限制」，TV 从可区分的 `v3.2.10` 起显示入口。登记表与 v3.2.6、v3.2.7 核对记录里提到的单集试看 v3.2.6 门禁是原先的开放版本，已由本段取代。

未识别资源「继续下载」自 MoviePilot v3.0.0 起（提交 `0069d04b1`，PR #6356，同时引入请求参数 `allow_unrecognized` 与响应字段 `requires_confirmation`）。TV 按 `BackendVersion.supportsReading` 判断是否显示确认框。用户确认后，只有本轮核实支持该参数才带 `allow_unrecognized` 提交。旧版或没有可用版本时不弹确认，仍显示后端的「无法识别媒体信息」。

复用订阅时，MoviePilot v3.0.0（`773d84906`）到 v3.0.4 的 `POST /subscribe/fork` 声明响应数据为空，却返回创建结果中的订阅 ID，可能在创建成功后响应校验失败。v3.0.5（修复提交 `2e2a037`）将响应声明改为与 ID 数据一致。

## 上游 OpenAPI 快照对比

不用升级服务器、也不用起容器，就能看清上游某一版实际改了哪些接口和字段：`scripts/dump-upstream-openapi.py` 从 `../MoviePilot` 的 tag 里装配 FastAPI 应用（`create_app()` + `init_routers()`）后直接 dump `app.openapi()`。它覆盖 `/api/v1/openapi.json` 的静态路由部分，是服务器文档的**真子集**：运行期安装的插件路由（`/api/v1/plugin/*`）不在其中。因此生成快照不要和从服务器实抓的文档互相做基线，否则插件路由会整批报成移除路径。

```bash
python3 scripts/dump-upstream-openapi.py --list-tags
python3 scripts/dump-upstream-openapi.py --tag v3.3.0 --tag v3.2.18
python3 scripts/dump-upstream-openapi.py --diff v3.2.18 v3.3.0 --filter storage
```

- 历史多版本快照写到 `.upstream-contracts/`（已被 Git 忽略），每份附 `provenance-<tag>.json` 记录 tag、commit、`sha256`、path/schema 数量，不随仓库签入；仓库仅保留一份最新单版本契约基线 `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json` 供离线测试使用。
- 前置条件：本地 `../MoviePilot` 有 `.venv` 或 `venv`，且能借到一个 `app/application/site/sites.*.so`（该模块是 Cython 编译产物，git 里只有 `.pyi`）。它只影响运行期逻辑，不参与路由与 schema 定义。
- `--diff` 比较路径、方法、`components` 全部子项（含安全方案、公共参数、请求体）和顶层 `security`；只忽略处在 schema 关键字位置的展示元数据（`description`/`title`/`examples` 等），报路径与方法的新增/移除、类型/可空/必填/默认值和 `deprecated` 变化；`properties` 里同名的业务字段照常比较。`--filter` 按对象名（路径/`schema`/组件名）过滤，不看属性名，启用时跳过顶层 `security`。加了 `--fail-on-difference` 时存在结构差异就以 1 退出，可用于脚本或 CI。
- 边界：这只能证明**接口定义层**是否兼容。语义层面的坑（例如同类型多实例存储下旧代码落错实例）不会体现在 schema 里，仍要靠版本门禁或行为用例判断。
- 已生成的逐版差异见 `docs/upstream-openapi-matrix.md`。仓库里的契约基线已刷新到 v3.3.10；再登记新版本时用最新快照替换 `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`，并同步 `OpenAPIContractOfflineTests` 里钉住的版本号。

## 远端兼容清单

仓库根目录的 `compatibility.json` 让已发布的 TV 不发新版也能在设置页显示新验证的 MoviePilot 版本。它只影响设置页的「最新兼容 MoviePilot 版本」和 Logo 下方的后端状态；功能可用性、已知缺陷门禁和首页「版本过低」弹窗只看内置的 `BackendCompatibilityRegistry.current`。

- 格式：`{"segments":[{"tvVersion":"0.100.2","compatibleMoviePilotVersions":["v3.3.7","v3.3.8","v3.3.9"]}]}`。`tvVersion` 写三段，对应一个 TV 版本。客户端还认两段写法（`0.100`、`0.100.x`）作整段兜底，但不再使用，不要写。
- 设置页显示的是内置登记表加上本机 TV 版本那一段的合集。内置登记表里已有的版本不用写；远端只能增加，不能让内置版本变成未登记。低于内置最早版本的号不生效。
- 发版时为新 TV 版本加一段，只写本版内置登记表的最新版本（与 `AppChangelog` 的 `compatibleMoviePilotVersion` 一致）。自动登记（`.agents/prompts/auto-compat-pr.md`）只在这一段已有上一个登记版本时，才往里追加新版本。
- 拉到本机版本的段时，客户端用这一段的数组整体替换上次的远端结果，所以只追加，不改、不删已有的号：把 `["v3.3.7","v3.3.8"]` 改成 `["v3.3.9"]` 就等于撤销了 v3.3.8。撤销远端追加的错误登记：从这一段删掉那个号，客户端下次拉取后就不再显示。
- 远端没有本机版本的段、拉取失败或格式错误时，客户端沿用上次成功拉到的结果；从没拉到过就只用内置登记表。所以旧 TV 版本的段可以在发版时删掉，已拉取过的设备不受影响；例外是撤销过登记的段，删掉后没来得及拉到撤销的设备会一直显示错误版本，这种段先保留。
- 清单从 `main` 读取，改动走普通分支和 Pull Request，合并后才生效。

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
4. 删除登记表和 `docs/backend-version-records.json` 里的 `v2.15.6`、README「MoviePilot 版本」段落的最低版本（改回 v3.0.4）、本文件「不按版本复制接口」下方的 v2 例外条款与本节的表格，`.agents/prompts/release.md` 和 `docs/subscription-compatibility-checklist.md` 里的 v2 下限，以及 `SystemVersionInfoTests`/`MoviePilotV2EndpointsTests` 里的 v2 断言。

`APIService` 只调用协议能力位（`supportsMediaSourceCatalog`、`mediaServerExistsHitIsSuccessFlag`、`includesDetailTitleFallback`），删掉 v2 实现后自动走 v3 的默认值，不需要逐处清理。

## 跟进一个新版本

1. 按 [上游更新分析](../.agents/prompts/frontend-update.md) 固定核对范围。从上一条记录的 `commit` 和 `webCommit` 分别查到目标后端及其配套 Web 的提交。上游移动标签时仍从登记时的提交起算。
2. 判断差异是否影响 TV 实际用到的接口、字段和写回。没有影响，就在登记表里加上这个精确版本，并在 `docs/backend-version-records.json` 末尾加一条；有影响，先适配再登记。
3. 同步 README 的版本说明和 `SystemVersionInfoTests` 的最新版本、边界断言。运行 `python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests`，检查登记记录与内置登记表逐项一致、提交哈希格式正确。

定时任务自动检测新版本并提登记 PR 的流程见 `.agents/prompts/auto-compat-pr.md`。
