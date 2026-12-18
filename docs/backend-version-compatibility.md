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
- 已生成的逐版差异见 `docs/upstream-openapi-matrix.md`。仓库里的契约基线已刷新到 v3.3.7；再登记新版本时用最新快照替换 `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`，并同步 `OpenAPIContractOfflineTests` 里钉住的版本号。

## 远端兼容清单

仓库根目录的 `compatibility.json` 按 TV 补丁版本记录这个版本验证过的 MoviePilot 精确版本。TV 在设置页拉取它，MoviePilot 没有接口变化时，不发新版 TV 也能更新“最新兼容 MoviePilot 版本”。

- 格式：`{"segments":[{"tvVersion":"0.99.2","compatibleMoviePilotVersions":["v3.2.15","v3.2.16"]}]}`。`tvVersion` 写三段是精确匹配，写两段（`0.99`、`0.99.x`）是整段兜底。精确匹配优先，同一个版本段只写一次。数组里只追加已验证的号，不要用新号覆盖旧号。
- 远端有本段就以远端为准：客户端拉到本机 TV 版本的段时，用这一段的数组整体替换本机结果，所以数组必须列全这个 TV 版本所有已验证的号，漏写等于撤销。
- 撤销错误登记：从对应段的数组里删掉那个号、保留这一段，客户端下次成功拉取后就会撤销；数组清空表示全部撤销，回到内置登记表。段已经被清理掉的老 TV 版本，要撤销时把这一段加回来、只列正确的号。
- 远端没有本段才沿用本机：结果按 TV 版本分桶保存，远端只保留最近 3 个 TV 版本或最近 2 个月的条目，已缓存精确段的客户端会保留上次结果，包括空数组。为了让旧客户端也保留撤销，只要还有覆盖它的兜底段，就保留精确段。格式错误、版本号解析不了或拉取失败时同样保留上次成功结果。从未成功拉取的设备使用内置登记表，已拉取的设备在离线时可以继续使用缓存。
- 旧缓存未记录命中的是精确段还是兜底段。同一个 TV 版本继续使用已有缓存时，按精确段保留原结果，直到拉到该版本的新精确段。升级到别的 TV 版本会使用对应的版本缓存。
- 只影响展示：设置页那行“最新兼容 MoviePilot 版本”和 Logo 下方的后端状态使用合并后的展示用登记表；功能可用性、已知缺陷门禁和首页“版本过低”弹窗仍只看 `BackendCompatibilityRegistry.current`。
- 合并范围：远端数组里不低于内置最早版本的号都会并入展示用登记表，既能登记比内置最新版本更新的号，也能补登内置表遗漏的中间版本或热修复版本。低于内置最早版本的号不生效，避免设置页和“版本过低”弹窗说法矛盾。内置登记表里没有、远端数组也没列的中间版本仍按未登记显示。
- 兼容清单按 TV 版本单独计时。成功检查、返回 404 或清单里没有本机版本时，下一次检查间隔为 3 小时。网络失败或数据无效时，至少等 1 小时。选中设置页或留在设置页回到前台时，已到检查时间就会拉取。使用同一缓存桶的设置页复用在途请求，升级 App 后新版本首次进入设置页会立即检查。
- 设置页检查 App 更新时，已确认有安装包或 Release 返回 404 会按 3 小时间隔检查。IPA 尚未就绪、请求失败或数据无效时，至少等 1 小时。
- 清单从 `main` 分支读取，合并到 `main` 后才对外生效。验证完新 MoviePilot 版本后，只需改这个文件，不需要发新版 TV，但仍走普通分支和 Pull Request。
- 每发一个 TV 补丁版，在发布的版本信息改动里为它补一行，随版本号一起直接写入 `main`。上一个 TV 版本登记的号不能无条件抄过来，要先确认本版实际改动没有破坏对应 MoviePilot 版本，流程见 `.agents/prompts/release.md`「兼容清单维护」。想一次覆盖整段，可以额外写一条两段的兜底记录。

## 已登记版本

| 后端标签 | 官方提交 | 配套 Web | 说明 |
| --- | --- | --- | --- |
| v2.15.6 | 684e76e5184525db6df1a627d327d3356064783c | v2.15.6 | 最后一条 v2 线；媒体身份仍是单值 `source:id`、订阅搜索/重置是 GET、媒体搜索/识别数据源参数为 `source`，由 `MoviePilotV2Endpoints` 适配；v2 的订阅更新不会因身份变化重置进度 |
| v3.0.4 | e195cc164fc8ff869ffee0ea44a49c7ec475310c | v3.0.4 | TV 在 v3.0.0–v3.0.4 禁止复用订阅，避免创建成功后因响应校验失败而重复提交 |
| v3.0.5 | ce3489ae75ff06119f076550f72df57e6f92a6bf | v3.0.5 | 上游修复复用订阅（提交 2e2a037） |
| v3.0.7 | e2e6ff0dc467fe13ceb9dba8e32573edbf352d86 | v3.0.7 | 新增 GitHub 授权，调整插件文件、设置脱敏和订阅刷新的季号回落；TV 调用的接口和返回格式不变 |
| v3.0.10 | 82eeef1681801da98e433bf3c0a9bf04147b8564 | v3.0.10 | 调整刮削剧集组、图片代理信任主机、网络测试、音乐整理判定和插件；TV 调用的接口和返回格式不变 |
| v3.0.10-1 | 0aa857173f77de31c7c8d9d2e12052d99f37bcc1 | v3.0.10 | 订阅查询的跨来源回退扩展到 TMDB 和无年份影视；TV 一直按 Web 附带标题和年份，请求不需改动 |
| v3.1.0 | 0a7368bce8d28f60ee795b38da0ac7a844c7e085 | v3.1.0 | 整理预览新增来源存储字段，TV 按存储区分路径相同的预览项；旧版本响应仍能解码 |
| v3.1.1 | 6ff7dd86a14c403b0e408f778aa3174e13e15ef1 | v3.1.2 | 修复订阅可选设置清空及暂停项已接纳搜索，公开存储与站点响应脱敏，增加种子链接续签和图片重试；TV 已有写回与读取可继续沿用 |
| v3.1.2 | d208e7b38a94f58ccfd4c88c4f134916da9a24b2 | v3.1.2 | 与 v3.1.2-1 的公开 API 和模型一致；TV 保留旧流式资源搜索，订阅、下载和整理沿用现有合同 |
| v3.1.2-1 | 161fabbf831135c6f5fb14fa9d4900bd0740eb6b | v3.1.2 | 新增订阅逐页补全与断点恢复、可选手动资源分页及目录别名，修复分页并发和 Jellyfin 合集查询；TV 原搜索模式、订阅操作和路径写入继续兼容 |
| v3.1.4 | 09f62ff87e196df9e39a6422f23c23860610d96a | v3.1.4 | 新增登录限流，调整订阅身份转换、暂停与补全搜索，修复下载凭据、空白目录及站点冷却；TV 现有接口继续沿用，跨来源订阅状态保留下述 Web 共同限制 |
| v3.1.6 | dd4d83a00933d21772709212dc24d1b80f0e48ad | v3.1.6 | 订阅进度与首次整包下载由后端调整，并新增活动与执行日志；TV 现有接口继续沿用，不登记 v3.1.5。官方标签后来从 `bc1cae80` 改到当前提交，差异只有插件市场快照和 Telegram 通知排版 |
| v3.1.7 | 1f7bddc8372d7ff63d10122efb2b0873b2bfd499 | v3.1.7 | 下载任务查询与启停改为要求管理权限，与 TV 现有入口一致；勋章和站点冷却不进入 TV 调用，豆瓣短评影评由 TV 从 v3.2.1 起接入 |
| v3.1.8 | 015df3826503329f3b185847bd8a3e0b13c8559f | v3.1.8 | 修复热门订阅年份整数导致的 500，媒体服务器新增调用方可控查询投影；TV 现有接口继续沿用，整理 AI 接管与 reflink 见 v3.1.9 |
| v3.1.9 | 811503b709f6207ee12ce17fd3a1a113effee723 | v3.1.9 | 订阅分类写回修正（保留自定义文本分类）、整理 AI 接管与 replan、reflink 整理方式和订阅批次下载来源统计；TV 现有接口与写回继续兼容，整理面板按后端版本追加 reflink 选项，历史标签已识别。此前误记的 `50cfcbe` 是同一父提交上的另一份插件市场快照，不在标签历史上；当前标签相对它多了音乐双语艺名与标题别名匹配，插件市场快照也不同，TV 无对应入口 |
| v3.2.0 | 94b0681cfc62d2e6b6577594f9ad6ae1e6aa5478 | v3.2.0 | 订阅新增身份唯一约束（目标身份已被占用时拒绝修改并回滚、修改身份字段重置订阅进度、迁移不删除历史重复记录）、整理链路按文件大小与修改时间校验并转人工复核、下载与媒体服务器内部加固、新增小组件与 App Push；TV 现有接口、写回和成功响应继续兼容，无新增 TV 入口 |
| v3.2.1 | daa9212ba161d4573baf3744e2f13b99c2a90516 | v3.2.2 | 新增媒体状态批量查询与订阅日历窗口端点、插件文档入口和种子缓存分页，订阅与搜索性能调整，安全与存储内部加固；TV 已调用接口的参数、返回结构和写回均未变，新增媒体状态/订阅日历端点 TV 暂不调用，并自该版本起在媒体详情页接入豆瓣短评/影评（见下节） |
| v3.2.2 | c609abc782978eb81efe1da1dcf259bd3ff6e635 | v3.2.2 | 自动发现整理跳过已有持久任务、重放与旧整理结果兼容、站点重定向失败不再中止请求、插件 Release 镜像下载、Agent 执行账号与命令回执、AppPush 全量投递及依赖安全升级；标签于 2026-10-31 重指后追加订阅严格身份匹配、共享站点流控与频控错误、整理缺元数据安全结算、API 权限收紧与存储绑定校验、AppPush 正文/海报保留、插件市场默认列表刷新，Web 同步追加 7 个提交（含字幕筛选“中字/特效”）；TV 已调用接口的参数、返回结构和写回均未变，无新增 TV 入口（见下节） |
| v3.2.3 | 5662004dca2be1151de7b50784e3aca6a81544d5 | v3.2.3 | 站点分类返回保留文本标识并跳过搜索参数、下载缺失季集按所选剧集组重新计算、Web 智能助手临时附件按用户隔离、插件市场默认仓库新增一个来源、数据库操作技能改用 psycopg 3 同步引擎；TV 已调用接口的参数、返回结构和写回均未变，无新增 TV 入口（见下节） |
| v3.2.4 | 3b156a545f14fea0285cd3ed3ea4aa49d97faa57 | v3.2.4 | 搜索诊断（SSE `done` 与 `/search/last/context` 可选 `diagnostics`、上次搜索上下文按用户隔离）、整理历史外部登记（`GET /history/transfer` 可选 `origin` 参数与管理员 `POST /history/transfer`）、订阅执行状态新增默认值 `submitted_count`、Emby 系媒体库同步分页、日志 SSE keepalive 与文件日志保留异常堆栈、设置目录去掉源码行号；TV 已调用接口的参数、返回结构和写回均未变，无新增 TV 入口（见下节） |
| v3.2.5 | 4ed5fa079897e4b02615abb01b78efc1d1272cae | v3.2.5 | 站点 HTTPS 重定向保留 Cookie、HDChina RSS 链接发现更新、Agent 选择回执时间戳与历史兼容导入、浏览器空闲会话回收、Transmission 瞬态 RPC 重试、整理保留 115/通用远端覆盖文件名、下载合集断档集号避免幽灵进度、Emby 剧集范围扩展上限、事件 outbox 隔离、LLM 请求超时、插件启动恢复事务归属与插件市场默认快照；该版本 `app/api`/`app/schemas` 零变化，TV 已调用接口的参数、返回结构和订阅写回均未变，无新增 TV 入口（见下节） |
| v3.2.6 | 9afe190cdc22ffbd680b40925d26dec1ddb22bd4 | v3.2.7 | 季集列表返回 TMDB 单集 ID、`/mediaserver/exists` 返回条目所属服务器、搜索诊断告警带规则 ID、图片代理新增可选 `maxWidth`/`quality` 并改私有缓存、音乐手动整理新增曲目对齐与最终目录、Jellyfin 附加库类型专用路由、站点长限速改为延后、订阅身份转换与整包下载范围内部修正；`app/api` 零路由增删，schema 只有可选新增与默认值调整，TV 已调用接口的既有字段、必填项和订阅写回均未变；TV 的 `since v3.2.6` 能力门禁（应用内播放、本轮新增的媒体服务器卡片缩略）据此登记生效；单集试看当时也按 v3.2.6 开放，现已改为 v3.2.10 起（见上文），首页媒体服务器卡片海报开始按版本追加 `maxWidth`（见下节） |
| v3.2.7 | 742533080577622dd91efd786b96104e847e4eda | v3.2.7 | 新增非 TMDB 来源到 TMDB 的共享映射 `/media/mapping`、统一通知渠道授权 `/authorization/*`、媒体服务器流式播放/搜索/单集标识接口、渠道路径的下载可见性与整理历史 AI 重做人工身份授权；订阅身份查询新增可选 `episode_group` 过滤与共同 TMDB 身份回退；TV 接入共享映射（`>= v3.2.7`），其余新增端点无 TV 入口，媒体服务器新端点等待上游成熟后再评估（见下节） |
| v3.2.8 | b88c7295d9a4711c87478f9d6307762c8ca73233 | v3.2.8 | 原生媒体流改为优先代理媒体服务器上游、新增单集展示元数据端点、媒体状态返回可选所属服务器、插件市场索引失败返回 424、站点认证空参数明确拒绝，以及订阅媒体库查询失败保留、无年份剧集别名消歧、SVG 海报、远端整理恢复和 IMDb 集号父剧集解析等内部修正；TV 已调用接口的参数、返回字段和订阅写回未变，无新增 TV 入口，仅登记版本（见下节） |
| v3.2.9 | 195747fae33353bdd0d113b3bb9331b98ae13eef | v3.2.9 | 新增 `POST /media/mapping/match`（共享映射未命中后按需查找）、知识库集中存储、通知原生图片/文件与分渠道限制、音乐候选/歌单/播放队列、StarSpace RSS、同步盘客户端和 Discord 绑定等；`app/schemas/subscribe.py` 无 diff，订阅路由、身份与写回未变。TV 自该版本起在 `GET /media/mapping` 未命中后，对豆瓣、Bangumi、AniList 条目调用 Match，没有结果或失败时回退名称识别（见下节） |
| v3.2.10 | 36f88df7900fd0c3c8fed419767ef7c3d25c37f6 | v3.2.10 | 媒体服务器新增统一浏览/筛选/三级详情/轨道与进度 API，`stream-info` 增媒体源、断点与时长字段；`MediaInfo` 增 `logo_language`、全局设置增 `TMDB_LOCALE`，新增 WebPush 公钥、站点请求头校验与 ColaPT/Fanart/解析修正；TV 已用的 `latest`/`playing`/`exists`/`play` 路由未变，新增字段可选。单集试看入口自该版本起开放（见上文） |
| v3.2.11 | b80965ef921534dc9a4e476c6a3a9a557111ba7c | v3.2.11 | 按真实登录用户收紧 WebAgent/Web 聊天权限；`/download/` 对仅有全局 `manage`、但没有 `manage.downloading`/`search.resource`/`subscribe` 的用户返回 403，`/history/download` 同步按权限收敛；`POST /message/web` 绑定真实用户；`GET /message/web` 仍只依赖 token。TV 从该版本起仅在 `/download/` 返回官方 `用户权限不足` 时显示无下载管理权限并停止轮询，其他 403 仍按普通失败重试（403 语义仅 v3.2.11+） |
| v3.2.12 | 505dc910119bf931aad1d473d65d121ac32fa059 | v3.2.12 | 数据库历史/订阅/消息分页改为正整数校验，消息历史新增 `/message/history` 并保留 `/message/web` 兼容入口，日历增 `start_episode`，订阅完成集数计算修正，下载增 TMDB 身份转换与待确认受理，整理增名称/目录预览；TV 列表分页 page 从 1 开始，但整理记录 mutation 前校验由 `count=-1` 改为按目标正数分页定位（见下节），订阅/下载写回与返回字段未变 |
| v3.2.13 | 0caa7fc3935d8b958a49b671bb06c4472f5f6e70 | v3.2.13 | `stream-info` 增无凭据 STRM 直链 `strm_url`/`direct_url`；修复目录整理字节统计、仅解析集数时的种子重试/告警、未上映缺集释放；TV 不调用 `stream-info`，已用播放/下载/整理请求与返回字段未变 |
| v3.2.14 | d644a9e904893f243d347fb266054636f68d321d | v3.2.14 | 媒体服务器新增个人账号绑定、实时会话同步、直连路由和弹幕接口，`/stream` 支持 HEAD；下载待确认按同实例历史核验、一次性集数探测改为瞬时冷却、搜索跳过过期分页；订阅名称/类型校验增强。TV 已用 `/mediaserver/play/{itemid}`、下载、整理、订阅和搜索请求与返回字段未变，新接口无 TV 入口 |
| v3.2.15 | 750b4c4f4881a8fe32f689bddf2413552bdd89df | v3.2.15 | 新增只读插件小组件端点（`GET /plugin/widgets/meta`、`/plugin/widgets/{plugin_id}`）与插件小组件架构门禁，精简 LLM 提供商预设，Bangumi 图片代理地址改写，消息读取按用户可见范围对齐，修复订阅资源冷却后的搜索空转与手动重试，rclone 渐进式 Range 流与远端临时文件清理。TV 已用接口和返回字段未变，插件小组件无 TV 入口 |
| v3.2.16 | aa638c06179bc6ec0fa50df810b2b0088d424091 | v3.2.16 | 新增 `POST /mediaserver/played` 手动标记已播放、版本感知播放章节、用户维度最近观看计数，`/mediaserver/latest` 开始附带 `USER_STATE` 并返回 `item_type`/`played`/`unplayed_count`；订阅筛选短标签展开为等价正则并新增批次拒绝统计；媒体服务器绑定密钥持久化、SMB 并发读取、多来源评分透传；Jellyfin 最新入库改按入库时间、补齐真实未看集数。TV 存的就是展开后的正则、只解码已用字段，`latest` 新增字段向后兼容 |
| v3.2.17 | de733bd30e18cbc919b495b65a9fd2d5ca55ebd0 | v3.2.17 | 订阅活动支持起止时间筛选（`since`/`until` 与 `days` 互斥），Plex 请求标识保留，插件旧 API 路由声明保留，Docker 停机等待 supervisor。TV 不调用订阅活动接口，已用请求与返回字段未变 |
| v3.2.18 | ec3887f6ce94308e6fab131318f21ea1256dea5a | v3.2.18 | 音乐艺人规范名与稳定别名、原生通行密钥协议与迁移、插件默认侧栏权限（先收紧后回退）、SMB 同名覆盖重命名、TriMeMedia 图片鉴权、订阅活动无归属回收与完成/删除竞态修复。TV 已用接口与写回字段未变，通行密钥无 TV 入口 |
| v3.3.0 | 22de9825a2f700e3fa56217eec10420a4675c6e7 | v3.3.0 | 存储全链路改为多实例并以实例 ID 为准（旧类型别名等价配置首实例），正在观看与媒体库列表严格使用个人绑定令牌、允许无密码绑定，新增 `/mediaserver/chapter-image`、`/storage/instances`、`/mcp/keys`，代理流透传客户端 UA、推送通知带来源图标、工作流分享缓存 60s TTL。TV 已改用实例引用提交整理目标并同步转移历史显示；新增接口无 TV 入口 |
| v3.3.1 | b7ceb95d48e3b3bb8f44b9f69d63cb1f0fdb3c74 | v3.3.1 | 存储快照别名校验修正、非 ASCII 类型补确定性实例 ID，整理前解析存储别名；`/media/status` 增加 TMDB 关系回退；`MetaInfo` 新增可选 `content_variant`；用户全局设置新增 `APP_RESOURCE_SEARCH_ENABLE`；其余为订阅/搜索/识别性能修复。TV 已用接口与字段未变 |
| v3.3.2 | 44f966f8e2ce125f21e26b68ea8e7156603bf91f | v3.3.2 | 订阅归属改为按 `owner_identity` 核对并新增 `/subscribe/ownership/*` 与 Web 确认入口，旧订阅回填不上时非管理员暂不可见；通知渠道/授权配置重构；整理队列新增 `/transfer/queue/all`；`MUSIC_ENABLE` 过滤音乐来源，WebPush 订阅请求体改为 `WebPushSubscription`。TV 已用接口与字段未变，新增字段可选 |
| v3.3.3 | 50a780670081f9341c16c2f5d1aaa85ca328a1c1 | v3.3.3 | 下载任务归属改存内部表（`downloadtask`）、下载器不再打 `mp-task` 标签，下载列表改为按下载器+Hash 绑定账号；`MUSIC_SITE_ACCESS_ENABLE` 让关闭音乐后仍可保留纯音乐站点访问；共享订阅与热门订阅的海报/背景图按实例 TMDB 图片域名归一；新增通知图片中转 `/system/img/{proxy}/{token}`；Telegram/群晖 Chat 投递失败重试与去重提示；`orjson` 换成 `meteorjson[orjson]`。TV 已用接口与字段未变，新增路径无 TV 入口 |
| v3.3.4 | a8fabea877b0035b702809347a6973367e953eed | v3.3.4 | 通知模板结构化（`NotificationTemplates` 改为 title/text/rich_message 对象，保存须带 `expected_revision`）并新增 `/system/notification/template/*` 四个端点；Agent 对话新增历史协商端点、请求体放宽、响应改联合类型；`MediaEpisode.id` 放宽为 `int \| "tt…"`（保留 IMDb 单集 ID）；新增音乐搜索/订阅站点独立配置（`MusicIndexerSites`、`MusicRssSites`）与 `/site/rss` 可选 `media_type`；新增订阅省略 `search_interval` 时按媒体类型继承默认周期；`POST /storage/list` 增加可选 `case_sensitive`；删除类端点改为断开即释放上游连接。TV 已用接口、字段与写回均未变 |
| v3.3.5 | 82e42ff179ebdc5d5f34583d987326c0de087630 | v3.3.5 | REST 操作改为按网页功能权限校验（搜索、下载、整理、历史、存储、站点、刮削等一批端点改用 `require_web_operation` / `require_operation_token`）；`/site/`、`/site/media/{media_type}`、`/site/rss` 的响应改为 `List[SiteOption \| Site]`，无 `site.get` 的用户只拿到精简选项，普通 RSS 列表可含停用站点；搜索、字幕、SSE 与 `/search/last/context` 不再回传 `site_cookie`；通知渠道连接表单新增可选 `configured_fields`；刮削覆盖策略把历史 `always` 归一为 `overwrite`。TV 搜索在当前凭据下尚未核实版本时先试 `/site/`，仅在确认旧版权限拒绝时改用 `/site/rss` |
| v3.3.6 | 359f112a7741a30a927db1d2075f01ed7aa6e663 | v3.3.6 | 媒体分类规则支持按标题与来源关键词匹配（`MediaInfo`、`ClassificationMediaFacts` 新增可选 `keywords`）；TMDB 剧集组按 `order` 合并同一逻辑集并重编集号；新增媒体服务器全库首字母索引 `/mediaserver/browse/index`，`MediaServerBrowsePage` 增可选 `next_start_index`；通知模板支持 `pluginMessage:<插件ID>` 插件覆盖与 `/system/notification/template/plugin/types`；新增 MCP 审计 `/mcp/audit`、鸿蒙 AppPush `/notification/app/harmony`；`CookieData.uuid` 放宽为 1–128 位字母数字下划线连字符；非法媒体类型参数由 500 改为 400；整理历史批量重做还原季/集、Jellyfin 刷新多版本路径、订阅日历优先数字发行日、种子缓存按站点压缩等内部修正。TV 已用接口、字段与写回未变 |
| v3.3.7 | 85082f966d397984b6c0925b81ba8751efe96ad8 | v3.3.7 | 整理历史保存并复用集数定位模板、指定集数、偏移表达式和分段标识（`TransferHistory` 输入输出各新增 4 个可空字段），批量历史重整按每条记录独立复用上下文；种子缓存分页与订阅候选改为逐站读取，响应缓存与推荐海报缓存可选压缩，路由、拼音、日期与图片依赖延迟加载；北洋园用户统计改按当前账号栏解析，新增 StageAbove 站点适配。TV 已用接口、字段与写回未变 |

v3.2.10 的源码核对以当前 v3.2.9 标签 `b186df432` 为基准；表中 v3.2.9 的 `195747fae` 是首次登记时的标签提交，官方后来前移，差异见上文单集试看说明。同理，表中 v3.3.0 的 `22de9825a` 为 2026-12-03 首次登记时的标签提交，官方后来前移至 `39e6617a9`（纳入了 9 个后续修复/维护提交，包含下节 v3.3.1 记录的存储别名修正、`/media/status` 回退与 `APP_RESOURCE_SEARCH_ENABLE`，未改变 TV 已用 HTTP 契约；`docs/upstream-openapi-manifest.json` 记录的是前移后的 `39e6617a9`；若后续按版本门禁接入 `APP_RESOURCE_SEARCH_ENABLE`，仍须以 `v3.3.1` 为起点以兼容早期 `v3.3.0` 构建）。

v3.3.1 的标签也被上游前移：首次登记的 `b7ceb95d4` 现在指向 `2990dc7b3`，相隔 198 个提交（114 个合并），`version.py` 的 `FRONTEND_VERSION` 从 `v3.3.1` 变为 `v3.3.2`。这些提交属于 v3.3.2 的发布内容，不是 v3.3.1 的修补；本轮核对以首次登记提交 `b7ceb95d4` 为起点全量覆盖。若日后把前移区间内的新能力（订阅归属确认、音乐总开关、整理队列批量停止）接成门禁，起始版本必须定为 `v3.3.2`，不能写成 `v3.3.1`。

v3.3.2 的标签同样被上游前移：首次登记的 `44f966f8e` 现在指向 `f94db6ee8`，相隔 10 个提交（2 个合并），`version.py` 的 `FRONTEND_VERSION` 从 `v3.3.2` 变为 `v3.3.3`。这些提交属于 v3.3.3 的发布内容，不是 v3.3.2 的修补；本轮以首次登记提交 `44f966f8e` 为起点全量覆盖这 10 个提交。若日后把前移区间内的新能力（`MUSIC_SITE_ACCESS_ENABLE`、下载任务归属内部表）接成门禁，起始版本必须定为 `v3.3.3`，不能写成 `v3.3.2`。

订阅数据结构（`app/schemas/subscribe.py`）在 v3.0.4 到 v3.1.0 之间一致。保存订阅的写回规则写在 `SubscriptionWriteDTO.swift` 的注释和 `docs/subscription-compatibility-checklist.md` 中。

v3.1.1 未新增订阅字段，扩展了可选设置空字符串的显式清空语义；TV 继续省略未修改字段，并以 `null` 明确清空。其配套 Web v3.1.2 增加手动资源搜索续页入口，但目标后端尚未返回该入口依赖的 `sources` 页状态，TV 继续使用原有搜索合同。

v3.1.2 与 v3.1.2-1 均精确登记为兼容，配套 Web 均为 v3.1.2。TV 在 v3.1.2 继续使用原流式搜索及 HTTP 回退；手动分页从 v3.1.2-1 起启用，每次继续搜索只加载下一页，音乐媒体搜索仍走旧协议。两版本之间的改动涉及手动搜索并发与预览、无服务端页码的站点结果切片、整理完成事件、Agent 依赖注入和 Telegram 日志，公开 API 与模型没有变化，不需要额外的 TV 接口适配。订阅补全策略和检查点由后端管理，不进入 TV 的订阅写回；下载仍可传已有路径或存储 URI。

### v3.1.4 核对范围与边界

对照官方后端 [v3.1.2-1 → v3.1.4](https://github.com/jxxghp/MoviePilot/compare/v3.1.2-1...v3.1.4) 及各标签 `version.py` 指定的 Web [v3.1.2 → v3.1.4](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.2...v3.1.4)。Web 基准提交为 `f3699b154df93a52445a5ef6130535bcf57f22cf`，目标提交为 `23220e062d6d23c08b8be63271ffac3f6a06a085`。本次只新增目标精确版本 v3.1.4，不推断 v3.1.3 或未登记热修复版本兼容。

- **认证**：连续密码登录失败新增 `429` 和 `Retry-After`，异常包装仍为 `success:false`、本地化 `message`、`data:null`。TV 现有处理会显示错误、保留会话与保存的凭据，自动续期沿用已有退避；没有新增按 `Retry-After` 倒计时的 UI。明确密码拒绝、MFA、`/user/current` 失效信号和权限字段未变，MFA 仍仅提示不支持。CORS 调整不改变原生客户端的认证请求。
- **订阅**：schema、公共可写字段、分享/Fork、完整列表、查询和删除范围未变。识别源配置为 TMDB 时，后端会尝试将豆瓣、Bangumi 等非 TMDB 影视订阅转换为 TMDB 身份；失败时沿用原身份。暂停会在安全边界停止自动搜索和后续下载提交，显式手动补搜仍可执行且不恢复订阅。TV 继续按订阅业务 ID 操作并强制刷新，不自行改写身份或运行状态。
- **上游共同限制**：配套 Web 的详情和卡片分季状态仍用当前媒体的 `media_source + media_id` 精确匹配 `/subscribe/`。身份转换后，从原来源页面进入时可能看不到对应分季的已订阅状态；媒体级查询的标题/年份回退也没有扩展为删除合同。TV 保留现有匹配与严格取消目标规则，不新增跨来源猜测。可从订阅列表按记录管理转换后的订阅；此登记不表示该上游限制已修复。
- **搜索与下载**：共享搜索游标上限从每来源 100 页收紧为 20 页，自动订阅的普通 IMDb 精确搜索可对持续不匹配的来源提前停止；整季缺失仍完整收集后参与择优。手动分页 API、SSE 终态及 `can_continue` 合同未变，TV 不自行判断服务端是否搜尽。Milkie 适配输出现有资源结构；下载补齐同源站点凭据、空白保存路径采用默认目录、限流冷却均由后端执行，下载列表身份和删除文件参数未变。
- **图片、媒体与整理**：Bangumi 日历封面改为 HTTPS，媒体类型额外接受英文别名，原中文值仍有效；图片代理及媒体服务器返回结构未变。未处理的整理执行异常转入既有人工复核状态，手动整理、预览和历史请求格式未变；TV 不新增后台复核管理入口。
- **可选 Web 功能**：订阅来源徽标、文件详情与排序、下载卡片和整理历史布局不属于运行兼容必修项；助手形象、歌词简化、插件及工作流管理也不进入本次 TV 适配。后续功能候选文件保持不变。

### v3.1.6 核对范围与边界

对照官方后端 [v3.1.4 → v3.1.6](https://github.com/jxxghp/MoviePilot/compare/v3.1.4...v3.1.6) 及各标签 `version.py` 指定的 Web [v3.1.4 → v3.1.6](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.4...v3.1.6)。Web 基准提交为 `71171ff2a5173cf6d188f747560a18a13d30f7e0`，目标提交为 `1190bb880ad49734c97364db4bdd381d98f7bfd7`。此前登记记录的 Web 提交 `23220e06` 是官方 v3.1.4 标签的父提交，中间只多了发布历史展示；本次审查已覆盖这段差异。只新增目标精确版本 v3.1.6，不推断 v3.1.5 或未登记热修复版本兼容。

- **认证**：`POST /login/access-token` 与 `/user/current` 未改。明确密码拒绝、MFA、token 失效和权限字段保持 v3.1.4 的信号；新增文案只用于订阅活动与日志的 404。MFA 仍仅提示不支持。
- **订阅**：`Subscribe` 公共字段、写回排除、分享/Fork、完整列表、媒体查询、删除、搜索和重置的请求与成功响应未变。检查已有媒体时，电视剧部分入库也会写回进度。尚无已有剧集的普通电视剧首次下载先尝试完整包，失败后再按集；站点流控按限流窗口退避。这些都在后端任务内完成，搜索响应仍只表示受理。新增的活动分页和执行日志不进入 TV 调用。
- **搜索、下载与整理**：手动资源搜索的 SSE、分页参数和 `can_continue` 未变。下载列表身份、删除文件参数和手动整理请求未变。电影整理历史在目标路径未知时不再当作全部版本，只影响 webhook 删除定位。成功通知聚合、音乐封面和本地封面开关不改变 TV 的历史列表或整理请求。
- **识别与图片**：名称识别失败时仍返回空的 `media_info`，并额外带上解析元数据。TV 只读取 `media_info`，成功判断与配套 Web 一致。非 TMDB 且识别源也不是 TMDB 时，后端不再用 TMDB 补图；Bangumi 等来源在已有 TMDB 辅助信息时补齐缺失的语言和国家。图片代理路径未变，TV 继续使用后端返回的图片地址。
- **媒体库与其他**：跨来源入库匹配要求标题和年份唯一对应。Jellyfin 变更限于 webhook 路径缓存。插件 ID 额外允许下划线。系统更新新增合并下载与一次重启，社区勋章和 LLM API Route 不进入 TV。`API_DOCS_ENABLE` 默认仍关闭。兼容测试要求文档端点可用，JSON 404 记为失败，不再跳过。

### v3.1.7 核对范围与边界

对照官方后端 [v3.1.6 → v3.1.7](https://github.com/jxxghp/MoviePilot/compare/v3.1.6...v3.1.7) 及各标签 `version.py` 指定的 Web [v3.1.6 → v3.1.7](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.6...v3.1.7)。Web 基准提交为 `1190bb880ad49734c97364db4bdd381d98f7bfd7`，目标提交为 `809631cd707ef34190df90efa83285d2dac96691`。只新增目标精确版本 v3.1.7，不推断未登记热修复版本兼容。

- **认证**：`POST /login/access-token` 的 401 文案、`X-MFA-Required` 和 `/user/current` 的失效路径未改。令牌缺少主体时按认证失败处理，正常登录令牌不受影响。MFA 仍仅提示不支持。英文文案只新增订阅分享参数不完整，不进入登录匹配表。
- **订阅**：`Subscribe` 公共字段、默认值、写回排除、分享/Fork、完整列表、媒体查询、删除、搜索和重置的请求与成功响应未变。洗版电视剧的新集改用普通过滤规则，发生在后端搜索任务内；`POST /subscribe/search/{id}` 仍只表示受理。分享参数不完整时返回 `success:false`，TV 不调用该分享写入。配套 Web 的订阅列表不再让洗版状态盖住暂停、待定和进度，TV 本来就按记录状态操作，不复制这套列表筛选。
- **热门订阅**：v3.1.7 的 `GET /subscribe/popular` 把共享统计里的 `year` 转成整数后写入 `MediaInfo.to_dict()`，响应模型 `year` 仍是可选字符串。FastAPI 校验失败，异常被收成 `500`、消息为「未知错误」。电影和电视剧、带或不带 `sort_type` 都会这样。配套 Web 的热门订阅页调用同一接口。这是后端缺陷，TV 不做单独转换。该缺陷已在 v3.1.8 的 `4f98486e` 中修复，从登记 v3.1.8 起不再出现。
- **下载**：`GET /download/`、开始、暂停和删除改为要求 `permissions.manage` 或超级用户。TV 这些入口已经只对管理权限开放。添加下载、字幕下载、下载器列表和保存路径仍是已登录用户。任务字段、状态默认值和删除参数未变。Transmission 排队状态只影响下载器内部过滤。
- **搜索、图片与媒体库**：手动资源搜索和字幕搜索的 SSE、分页参数与 `can_continue` 未变。站点长冷却在本轮达到 3 次、单次至少 10 分钟后跳过该来源，由后端执行。Emby 主图 URL 在有封面标签时追加 `tag` 查询参数；TV 继续使用返回的地址，并用与 `encodeURIComponent` 等价的编码交给图片代理。Plex 继续观看不再为缺字段逐条拉详情，响应结构未变。媒体识别、季信息和图片代理路径未变。
- **可选 Web 功能**：媒体详情在有豆瓣 ID 时展示短评和影评，接口为 `GET /douban/interests/{id}/{type}` 与 `GET /douban/reviews/{id}/{type}`；这两个接口自 v3.1.7 就已存在，TV 只在 v3.2.1 上验收过，从 v3.2.1 起才接入（见 v3.2.1 小节），更低版本仍不展示也不请求。社区勋章增加后台刷新标记，不进入 TV 调用。`API_DOCS_ENABLE` 默认仍为关闭。兼容测试要求文档端点可用，JSON 404 记为失败，不再跳过。

### v3.1.8 核对范围与边界

对照官方后端 [v3.1.7 → v3.1.8](https://github.com/jxxghp/MoviePilot/compare/v3.1.7...v3.1.8) 及各标签 `version.py` 指定的 Web [v3.1.7 → v3.1.8](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.7...v3.1.8)。Web 基准提交为 `809631cd707ef34190df90efa83285d2dac96691`，目标提交为 `8a97f5c0a02d64a216dd7d04f7ca9b836c45cadf`。只新增目标精确版本 v3.1.8，不推断未登记热修复版本兼容。

- **订阅与热门订阅**：`GET /subscribe/popular` 把共享统计的 `year` 还原为字符串（`4f98486e`），v3.1.7 记录的 500 缺陷不再出现；Transmission 选集回退的同批修复只影响下载器内部。订阅 schema、公共可写字段、分享/Fork、搜索和重置的请求与响应未变。
- **媒体服务器**：新增调用方可控的查询投影（`MediaServerField`、`MediaServerQueryOptions`，`bf4ef421`），由调用方按内容组裁剪远端字段；`MediaServerPlayItem` 与 `/mediaserver/exists` 的 `data.item` 字段未变。`/latest|/playing|/library` 的失败仍是 502 并带明确文案（v3.1.5 起即如此），TV 按通用非 2xx 展示。未声明支持投影的插件媒体服务器会被降级回全字段查询。
- **其他**：文件管理器跳过本地列目录期间消失的子项、音乐歌词侧车 umask、自动整理同步本地封面、Agent 图资源归属集中管理。TV 不调用文件管理器和音乐整理入口，现有接口与返回格式未变。

### v3.1.9 核对范围与边界

对照官方后端 [v3.1.8 → v3.1.9](https://github.com/jxxghp/MoviePilot/compare/v3.1.8...v3.1.9) 及各标签 `version.py` 指定的 Web [v3.1.8 → v3.1.9](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.8...v3.1.9)。Web 基准提交为 `8a97f5c0a02d64a216dd7d04f7ca9b836c45cadf`，目标提交为 `795c975850289ac2e0146b18c05cf63541cb352a`。只新增目标精确版本 v3.1.9，不推断未登记热修复版本兼容。

- **订阅**：`0a429cd8` 把 `media_category` 和 `media_category_id` 加入可清空可选字段，并把“文本分类表单带回空稳定 ID、同时提交非空路径”按旧路径输入处理，避免分类规范化误判为清空。TV 的 `SubscriptionWriteDTO.encodeCategory` 在分类路径变化时只发送 `media_category` 并省略旧 `media_category_id`，路径未变时才按 ID 变化单独发送，不会出现“空 ID + 非空路径”组合，因此不触发该分支。TV 调用的订阅 schema、写回、分享/Fork、搜索和重置未变；`SubscriptionBatchStatus` 新增的 `downloads`/`download_counts` 只出现在 TV 不调用的批次与活动接口。共享 `Context` 增加可选 `subscription_download`（提交类型、全集洗版、新增和升级集数；非订阅下载为空）。Web 只在订阅活动/执行对话框里显示下载类型。TV 搜索和识别仍只解码 `media_info`、`torrent_info`、`meta_info`，不展示该字段；OpenAPI 基线已登记。
- **搜索与媒体**：SSE 事件字段、分页参数与 `can_continue` 未变；`9d534d19` 让完整包优先于初始分片返回，结果顺序由后端决定；`453a9568` 让声明的 TMDB 请求超时真正生效；字幕签名在“有 enclosure 但站点 ID 非整数”时直接报错，正常结果的站点 ID 必为整数；`4df028d4` 修正副标题中被否定的季集号识别。媒体识别与刮削字段未变。
- **媒体服务器**：`04e7cebb` 在 Emby 投影中请求生产年份；查询投影仍是新增可选能力，`MediaServerPlayItem` 与 `NotExistMediaInfo` 字段未变，`/mediaserver/exists` 无结果仍返回 `{}`，`/mediaserver/latest` 的卡片字段裁剪不影响 TV 已有键。
- **整理与下载**：`17a866f4` 恢复失败整理的 AI 接管；`/history/transfer/{id}/ai-redo` 在已有接管时返回 `success:false` 和原因，TV 按 success/message 展示；后端新增 `POST /history/transfer/{history_id}/replan`（保留原任务与证据、只允许无文件副作用的识别失败重规划），TV 不调用；`POST /history/transfer/{history_id}/cleanup-resolved` 在 v3.1.7 已存在，同样不调用。整理方式新增 `reflink`（`114c2ceb`、`8b5e5364`、`e3d32e49`），后端 `transfer_type` 仍是自由字符串；TV 按 `>= v3.1.9` 的版本门禁在整理面板追加“引用链接”（版本读不出或低于 v3.1.9 时不展示，避免旧后端预览通过、提交执行时才报“不支持的整理方式”），历史模式标签的 `reflink` 显示不做门禁。`4bf11c32` 在选集前后确认 Transmission 状态、`d57af797` 对零新增交付的重复种子退避，均在后台执行。
- **站点、图片与系统**：`842320a2`、`ec7e4acf`、`2c0f1ac9` 保留 MTorrent 角色名和可空分享率、按站点协议路由连通性检查，返回结构未变；`38d7ca3f` 图片跳转校验沿用已配置的非公网放行网段，局域网 Emby 图片更易成功；`ec922865` 系统更新要求镜像系统基线 `MIN_SYSTEM_BASELINE='2026-01-01'`，只影响 `/system/update*`，TV 无更新入口；`85af231b` 部署 secrets 只在部署层；`c85f9b26`、`75ee313f`、`14b9ea6d` 属 Agent/LLM 内部。
- **暂不跟进**：订阅活动/执行日志、整理人工复核队列页、插件版本历史、站点统计弹窗、四个刮削设置开关、音乐双语艺名与标题别名匹配（`5fc4f2ef`）、依赖/CI/发布流程，TV 均无对应入口或端点调用。

### v3.2.0 核对范围与边界

对照官方后端 [v3.1.9 → v3.2.0](https://github.com/jxxghp/MoviePilot/compare/v3.1.9...v3.2.0) 及各标签 `version.py` 指定的 Web [v3.1.9 → v3.2.0](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.1.9...v3.2.0)。Web 基准提交为 `795c975850289ac2e0146b18c05cf63541cb352a`，目标提交为 `32d881f0f863c309f3b99ad6866e3d5eb2bca689`。只新增目标精确版本 v3.2.0，不推断未登记热修复版本兼容。

- **订阅**：`951cdc5` 为 `subscribe` 新增派生的 `identity_key`（唯一索引 `uq_subscribe_identity_key`，迁移 `c9e2f6a04173_subscription_identity`；历史重复记录保留，键为 NULL，不删除数据）。目标身份已被占用时，`PUT /subscribe/` 返回 HTTP 200、`success:false` 和「目标媒体身份已有订阅，当前修改已取消」，事务回滚，不会部分写入；TV 编辑 Sheet 已按 `success`/`message` 展示，冲突仍由后端判定、不新增客户端预判。身份由 `type`、`media_source`+`media_id`、`season`、`episode_group`、`music_type` 组成，修改任一身份字段会重置订阅进度；这是 v3.2.0 起的副作用。TV 在编辑已有订阅且这些字段发生变化时，仅当后端版本可解析且 `>= v3.2.0`（含热修复和尚未登记的更新版本），或版本缺失、无法解析时，保存前才二次确认「进度与搜索状态将被清空」，确认后才提交。已解析且低于 v3.2.0 时直接保存。新建订阅不弹。`GET /subscribe/media/{media_id}` 仍未按 `episode_group` 过滤，与配套 Web 保持同一查询和删除范围。订阅公开 schema、公共可写字段、分享/Fork、搜索和重置未变。
- **搜索与媒体**：`bcbf79f` 让音乐媒体搜索按 `page*count` 作为上限、`/media/scrape` 返回 `success`/`message`、推荐结果按 `media_type` 过滤（过滤在 Agent 推荐路径，`/recommend/source` 只返回来源描述，TV 不调用被过滤的接口）；`tmdbapi._project_search_results` 不再按本地化标题二次过滤。TV 的资源搜索、媒体搜索和推荐来源请求未变。
- **下载与字幕**：`598d166` 的 `/download/subtitle` 只在站点与字幕 URL 同源时下发 `site_cookie`；qBittorrent 5.3、rTorrent/Transmission 修复和 `/download/` 列表、启停、删除参数未变。下载链的严格来源模式只供小组件使用，TV 普通列表行为不变。
- **整理与转移**：`transhandler.__assert_file_identity` 对本地存储要求大小和优先纳秒级的修改时间证据，缺少证据抛 `StorageQueryError`（转人工复核），证据不一致抛 `TransferExecutionConflictError`；TV 手动整理和历史重做经 `logid` 读取后端快照，v3.1.9 的本地适配器已写 `modify_time`。冲突或人工复核最终返回 `success:false` 和「整理任务已转入人工复核，请打开整理队列查看详情」，不是 500，TV 按 success/message 展示。`POST /transfer/tasks/{task_id}/manual-review/discard` 和既有复核端点 TV 不调用；批量还原补 `episode_group`、dashboard 采样重构不改变 TV 读取的响应结构。
- **媒体服务器与其他**：`last_played_date` 改用 `datetime.fromisoformat`、Emby 展开 `IndexNumber..IndexNumberEnd`、Plex 空摘要保护、缓存按 `server_identity` 隔离、`/mediaserver/notexists` 合并多服务器已确认剧集；TV 读取的字段未变，结果更准。新增 `Message.poster`、`NotificationConf.type`/App Push 渠道和 `/widget/*` 端点，TV 均无调用。登录与权限信号未变，`MIN_SYSTEM_BASELINE` 仍为 `2026-01-01`。
- **暂不跟进**：小组件端点与 `mpw_` 凭据、App Push 渠道与通知实例、消息海报图、整理人工复核队列与放弃端点、插件市场与站点统计等后台能力，TV 均无对应入口或端点调用。

### v3.2.1 核对范围与边界

对照官方后端 [v3.2.0 → v3.2.1](https://github.com/jxxghp/MoviePilot/compare/v3.2.0...v3.2.1) 及各标签 `version.py` 指定的 Web [v3.2.0 → v3.2.2](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.0...v3.2.2)。Web 基准提交为 `ba5883fc29f70202771d06b32b90c06851ca40d2`，登记当时的 v3.2.2 标签目标提交为 `3e92547ba85c7d4f9fb350a9ed14626812510840`（上游已于 2026-10-31 重指该标签，现行目标为 `7c695cf7`，差异与补充核对见下一节）。后端 `v3.2.1` 的 `FRONTEND_VERSION` 为 `v3.2.2`，与发布提交 `c30b861a3` 里的 `v3.2.1` 不同，这里以标签内 `version.py` 为准。只新增目标精确版本 v3.2.1，不推断未登记热修复版本兼容。

- **订阅**：`/subscribe/`（省略 `page`/`count` 仍返回完整快照）、`PUT /subscribe/` 的 `exclude_unset=True` 裁剪、`/subscribe/media/{media_id}` 的精确身份与标题年份回退、`/subscribe/{id}`、状态、搜索、重置、Fork 和 `/subscribe/shares` 的参数、owner 范围与响应 envelope 均未变；`app/schemas/subscribe.py` 与该次提交的数据库迁移没有变化，v3.2.0 的身份唯一约束和「修改身份字段重置进度」继续适用，TV 已有的 `>= v3.2.0` 确认门禁不受影响。新增 `GET /subscribe/calendar`（日期窗口不超过 93 天、分页最多 200 条，返回精简日历事件），TV 没有订阅日历页，不调用。`GET /subscribe/list` 的 API_TOKEN 校验从可空依赖改为必填依赖，TV 从不对该端点外发 `token` 查询参数。
- **搜索与媒体**：`/search/title/stream`、`/search/media/{media_id}/stream`、`/search/subtitle/*` 的事件字段与 `can_continue` 未变，`/search/recommend/*` 只是合并取状态、去掉 `check_only` 的缓存读取；`/media/status` 是新增的可选批量端点（最多 50 项，`media_source`/`media_id` 必须成对且不能为 `0`，只查本地库、不访问外部媒体服务器），TV 详情页仍用 `/mediaserver/exists` + `/subscribe/media/{media_id}`，是否切换到批量端点记在 `docs/frontend-update-todo.md`。`/recommend/source`、`/discover/*` 与 TMDB 组合接口未变。
- **下载、整理与站点**：`/download/*`、`/download/subtitle` 的字段与参数未变，TTG 签名下载链接识别（`is_expiring_download_url`）、115 嵌套目录变更检测、绿联海报墙 `null` 列表容错和下载临时文件不再触发未稳定告警都在后端内部执行，只会提高现有路径成功率。`app/chain/storage.py` 的严格查询新增 `FileItemQueryResult` 区分「已确认不存在」与「本提供方不支持」，`/history/transfer*`、`/transfer/*` 的响应结构未变，整理失败仍走 `success:false` + `message`。`/site/{id}/userdata` 新增可选 `latest_seeding_only`（默认 `false`，保持旧合同），TV 不传该参数。
- **系统、认证与其他**：登录限流、`/user/current`、MFA 提示、`/system/global`、`/system/env`、图片代理和权限信号未变，`MIN_SYSTEM_BASELINE` 仍为 `2026-01-01`；Redis 缓存键日志遮盖凭据、事件 handler 所有权释放、SQLite 凭据表访问校验和 nginx keepalive 都是部署侧加固。新增 `/plugin/readme/{plugin_id}`（插件文档入口）与插件市场快照同步，`torrents/cache` 新增可选分页、`title`/`site` 筛选和 `brief` 投影，TV 均无对应入口。
- **豆瓣短评/影评（TV 新增入口）**：`GET /douban/interests/{doubanid}/{type_name}` 与 `GET /douban/reviews/{doubanid}/{type_name}` 自 v3.1.7 就存在，分页参数只有 `start`（条目偏移）和 `count`，只要求登录令牌，v3.1.7 到 v3.2.3 之间路由、参数和返回结构都没有变化。TV 目前只在 v3.2.1 后端上验收过这个入口，所以从 v3.2.1 起开放；以后在更低版本验收通过后只需下调门槛。TV 在媒体详情页追加一个「短评 / 影评」区块，用胶囊切换分类，默认短评；与 Web `MediaCommentView` 一致的是：进入详情页只拉短评第一页（不参与首屏预载），影评等用户切过去才请求，分页参数为 `start`（条目偏移，取此前各批实际返回的条数，与 Web 的已加载条数一致）与 `count = 10`，累计返回达到 `total` 即不再请求。以下是 TV 针对遥控器另加的行为，Web 没有：短评确认为空时自动改看影评；两类都为空时整块隐藏；后端没给 `total` 时以空批次判终；首屏请求失败或被取消时，状态卡后面显示「重试」按钮；已有内容时加载更多失败，行尾显示「重试」按钮（连续失败到上限后移动焦点不会再请求）；后端低于 v3.2.1、版本读不出、没有豆瓣 ID 或媒体类型不是「电影/电视剧」时不展示入口且不发请求；豆瓣头像经后端图片代理加载，不在客户端拼接豆瓣 CDN 地址。这是新行为版本限制，不是已知缺陷门禁。
- **暂不跟进**：`POST /media/status` 批量状态、`/subscribe/calendar` 订阅日历、插件文档入口、种子缓存分页与筛选、站点做种明细投影、Agent 技能与 MCP 工具改动，TV 均无对应入口或端点调用。

### v3.2.2 核对范围与边界

对照官方后端 [v3.2.1 → v3.2.2](https://github.com/jxxghp/MoviePilot/compare/v3.2.1...v3.2.2) 及各标签 `version.py` 指定的 Web [v3.2.2 → v3.2.2](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.2...v3.2.2)（基准提交 `3e92547ba85c7d4f9fb350a9ed14626812510840`，目标提交 `7c695cf767a69349b8e8db7a7d5da5a100e804f9`）。上游在 v3.2.2 发布后强制重指了该标签：后端由 `f2857c35b2a6b10134a843dfa216560f1e0d3d2c` 改为 `c609abc782978eb81efe1da1dcf259bd3ff6e635`（共同父提交 `9aab7c0f4`，追加 12 个提交的修复与安全加固），Web 从 `3e92547b` 先线性追加 7 个提交到 `a533457e`，再追加 `1f574a4f`（#897）与 `7c695cf7`（#898）到现行标签；两个标签的 `FRONTEND_VERSION` 仍为 `v3.2.2`，本节按重指后的完整内容核对。#897 只在关于页展示 iOS 安装版本统计，#898 只让 Web/iOS 原生壳在目录请求失败后重试，并为 `media/source`、`system/module-catalog` 的客户端请求加 8 秒超时，都不改变 TV 使用的接口或字幕筛选。只新增目标精确版本 v3.2.2，不推断未登记热修复版本兼容。

- **订阅**：`/subscribe/`、`PUT /subscribe/` 的 `exclude_unset=True` 裁剪、`/subscribe/media/{media_id}`、`/subscribe/{id}`、状态、搜索、重置、Fork 与 `/subscribe/shares` 的参数、owner 范围、响应 envelope 与写回均未变，`app/schemas/subscribe.py` 和数据库迁移没有变化，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。`app/chain/subscribe/match.py` 改为严格核对候选自身的媒体身份与类型，冲突时直接拒绝，属于后端自动匹配策略，不改变 `/subscribe/search/{id}` 的请求与返回结构。`/subscribe/share/{id}` DELETE 与 `/subscribe/follow` 收紧为 manage 用户权限，TV 只调用 `/subscribe/shares` 与 `/subscribe/fork`，不涉及这两个端点。
- **搜索与媒体**：`/search/*`、`/media/*`、`/mediaserver/*`、`/recommend/*`、`/discover/*` 与图片代理未变；`app/runtime/rate.py`、`app/application/site/throttle.py` 新增的共享站点流控只在后端限制请求速率，搜索与下载的请求/响应结构不变，限流时仍按现有错误处理。`app/schemas/token.py` 只给令牌增加可选 `agent_channel`/`agent_channel_user`，普通登录、`/user/current` 和 TV 的凭据刷新不需要解析令牌载荷。
- **下载、整理与站点**：`/download/*`、`/history/transfer*`、`/transfer/manual` 的请求与响应结构未变。`app/chain/transfer/workflow.py` 新增的「自动发现整理跳过已有持久任务」按 `not (manual or preview or recovery_admission)` 排除手动整理、预览和历史重做，TV 这三条路径都在排除范围内；`app/application/transfer/jobs.py` 允许整理任务在 `task.meta` 为空时重放（`__get_meta_id`、`add_task` 的参数调整），只影响后端整理队列内部记录，TV 不调用 `/transfer/queue`。`586a4f595` 让元数据缺失的整理失败安全结算，`/history/transfer` 的字段和 `success:false` + `message` 失败语义不变，TV 的 `TransferHistory` 除 `id/status` 外均为可选解码。`6ca7b294a` 增加共享站点流控与频控错误原因。限流在下载链内消化：`download_torrent` 与 `_get_torrent_content` 接住 `RateLimitExceededException` 并收成错误字符串，`POST /download/` 与 `POST /download/add` 在 `download_single` 没有下载 ID 时仍返回原来的 `success: false` 与「任务添加失败」，不新增 HTTP 500，也不把限流原文返回给客户端。请求与响应结构未变，Web 与 TV 都只看到既有失败提示。站点 HTTP 适配器的 GET 改为逐跳跟随重定向，重定向缺少目标、目标无效、出现环路或超过跳数上限时只记录告警并返回空，不再抛错中断 CookieCloud 同步等批量流程；TV 读取的 `/site/`、`/site/rss` 响应结构未变。`/history/download` 的 DELETE 与 `/transfer/queue` 的 DELETE 收紧为 manage 用户权限，TV 均不调用。
- **系统、认证与其他**：登录、MFA 提示、`/system/global`、`/system/env`、`/system/progress`、图片代理和 `MIN_SYSTEM_BASELINE`（仍为 `2026-01-01`）未变；`914abf627`、`674c4aef6`、`80a76dee5` 收紧 `/message`、`/storage/*`、`/agent/*` 以及存储管理操作的权限并绑定目标，TV 不调用这些端点。`a9c992d9b`、`d8fbabaa6` 只保留 AppPush 通知的完整正文与海报，TV 没有 AppPush 通道；`c609abc78` 只刷新插件市场默认仓库列表（`PLUGIN_MARKET` 在 v3.2.1 已存在），`/system/global` 白名单投影与 `/system/setting/*` 结构不变；新增的 `PLUGIN_INSTALL_FROM_RELEASE`、`PLUGIN_RELEASE_TIMEOUT` 只出现在后端配置与插件市场安装路径，不通过 `/system/global` 外泄。
- **Web 配套**：`3e92547b..a533457e` 的 7 个提交已按当时范围核对。其中 `1da03170 feat(search): 字幕筛选支持中字与特效`（#890）把资源搜索字幕筛选从 `chineseSubtitle` 改名为 `subtitle`，选项由「中字」扩为「中字/特效」并支持多选；TV 没有该筛选维度，不影响运行，候选记录在 `docs/frontend-update-todo.md`。其余提交（浅色主题媒体卡片对比度、Web 系统更新按钮文案与忙碌态、AppPush 绑定重启保留、Web 原生壳搜索导航 sheet 清理、系统更新按钮避免重复状态文案、插件作者主页头像兼容）均为 Web 界面或后台能力，TV 无对应入口。其后的 #897、#898 见本节开头，不改变 TV 合同。
- **暂不跟进**：Agent 执行身份与回执、AppPush 全量投递与通知正文/海报、插件 Release 镜像安装、站点重定向加固、存储管理与 API 权限收紧、插件市场默认列表，TV 均无对应入口或端点调用；Web 的字幕筛选（中字/特效）与其余 Web 界面调整作为功能候选记录在 `docs/frontend-update-todo.md`。

### v3.2.3 核对范围与边界

对照官方后端 [v3.2.2 → v3.2.3](https://github.com/jxxghp/MoviePilot/compare/v3.2.2...v3.2.3) 及各标签 `version.py` 指定的 Web [v3.2.2 → v3.2.3](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.2...v3.2.3)。后端基准提交 `c609abc782978eb81efe1da1dcf259bd3ff6e635`，目标提交 `5662004dca2be1151de7b50784e3aca6a81544d5`（`git log` 10 个提交）；Web 基准提交 `7c695cf767a69349b8e8db7a7d5da5a100e804f9`，目标提交 `12555631ce5346dddffab2cfa329da7c8d8bf996`（2 个提交）。核对前用 `git ls-remote` 复核：后端 `v3.2.2`/`v3.2.3` 与 Web `v3.2.2`/`v3.2.3` 的标签哈希与上方登记的提交一致，没有再次重指。后端 `v3.2.3` 的 `FRONTEND_VERSION` 为 `v3.2.3`。只新增目标精确版本 v3.2.3，不推断未登记热修复版本兼容。

- **订阅**：`/subscribe/`、`PUT /subscribe/` 的 `exclude_unset=True` 裁剪、`/subscribe/media/{media_id}`、`/subscribe/{id}`、状态、搜索、重置、Fork 与 `/subscribe/shares` 的参数、owner 范围、响应 envelope 与写回均未变，`app/schemas/subscribe.py` 与数据库迁移没有变化，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。`app/chain/download/existence.py` 的缺失季集重算只在请求携带剧集组时按该组重新识别季集结构（此前直接复用可能来自默认排序的季集），属于后端下载存在性判断的内部修正，不改变 `/subscribe/*`、`/download/*` 的请求与返回结构；TV 订阅写回携带的 `episode_group` 继续按原字段发送，行为只会更准确。
- **搜索与媒体**：`/search/*`、`/media/*`、`/mediaserver/*`、`/recommend/*`、`/discover/*`、`/site/`、`/site/rss` 与图片代理未变；`git diff` 中没有新增路由方法。`app/schemas/site.py` 唯一的模型改动 `SiteCategory` 只被 `/site/category/{site_id}` 引用，不在 `/site/` 或 `/site/rss` 的响应里。
- **站点分类（TV 未调用）**：`GET /site/category/{site_id}` 的 `SiteCategory.id` 从 `int` 放宽为 `int | str`（数字字符串仍按整数返回、纯文本标识保留原值），并跳过 `field`/`delimiter`/`param` 等搜索参数、按配置顺序合并去重。TV 只调用 `/site/` 与 `/site/rss`，没有站点分类入口，不涉及该端点。
- **系统、认证与其他**：登录、MFA 提示、`/system/global`、`/system/env`、`/system/progress`、图片代理与 `MIN_SYSTEM_BASELINE`（仍为 `2026-01-01`）未变。`aea8cf11c` 给 Web 智能助手临时附件的上传与下载补上登录用户归属校验（挂在 `/message/agent` 前缀下），TV 没有 Agent 入口，不调用。插件市场默认列表新增一个仓库来源并同步默认快照（`PLUGIN_MARKET` 默认值；该键只在 `/system/setting/public/PLUGIN_MARKET` 对普通用户只读，`/system/global` 白名单不含它，TV 都不调用），数据库操作技能改用 psycopg 3 同步引擎、站点技能文档措辞调整也是技能或部署侧变化。
- **Web 配套**：Web `7c695cf7 → 12555631` 只有 2 个提交：`d8f27bf5 chore(release): prepare frontend v3.2.3` 只改版本号；`12555631 fix: keep health check summary readable in light mode` 只调整 Web 系统模块测试页健康检查摘要的浅色主题配色与文字颜色。TV 没有 Web 的系统健康检查页和模块测试入口，不涉及。
- **暂不跟进**：`/site/category/{site_id}` 文本分类标识、Web 智能助手附件用户隔离、插件市场默认仓库与快照同步、psycopg 3 同步引擎、Web 系统模块测试页浅色主题调整，TV 均无对应入口或端点调用；本轮没有需要写进 `docs/frontend-update-todo.md` 的新增功能候选。

### v3.2.4 核对范围与边界

对照官方后端 [v3.2.3 → v3.2.4](https://github.com/jxxghp/MoviePilot/compare/v3.2.3...v3.2.4) 及各标签 `version.py` 指定的 Web [v3.2.3 → v3.2.4](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.3...v3.2.4)。后端基准提交 `5662004dca2be1151de7b50784e3aca6a81544d5`，现行目标提交 `3b156a545f14fea0285cd3ed3ea4aa49d97faa57`（26 个提交）；Web 基准提交 `12555631ce5346dddffab2cfa329da7c8d8bf996`，现行目标提交 `e241fb529dc29764ebbac21035a939f480cd9512`（31 个提交）。核对时点 2026-11-06，用 `git ls-remote` 复核：后端与 Web 的 `v3.2.4` 现行哈希与本节一致，配套 Web 的 `package.json` 版本为 `3.2.4`。后端 `v3.2.4` 的 `FRONTEND_VERSION` 为 `v3.2.4`。只新增目标精确版本 v3.2.4，不推断未登记热修复版本兼容。

**上游多次重指记录**：v3.2.4 发布后两端标签都被重指，本节按重指后的完整内容核对。

- **后端**：发布提交为 `52203041f`（`chore(release): publish v3.2.4 with frontend v3.2.4`）。发布后的标签先为 `40f1a4b8d035fc075c557c8df72912fff7023b38`，2026-11-05 上游强移为现行的 `3b156a545f14fea0285cd3ed3ea4aa49d97faa57`。两者共同父提交是发布提交 `52203041f`，旧的 `40f1a4b8d` 已不在新链上；新链在发布提交后追加 `f9c010fc9`「插件启动恢复事务归属」（#7297），并重做了插件市场快照同步（`3b156a545`，同步自 `MoviePilot-Wiki@4a5f28ecda2b`）。`version.py` 的 `APP_VERSION`/`FRONTEND_VERSION` 仍为 `v3.2.4`。
- **Web**：`4234cb5f`（2026-11-03 核对时的标签）→ `a2500713b`（2026-11-04 核对时）→（2026-11-05）`c6fc6562` →（2026-11-06 核对时）`e241fb529dc29764ebbac21035a939f480cd9512`，每次均为线性追加（前一个提交都是后一个的祖先），重指后 `package.json` 版本仍为 `3.2.4`。

- **订阅**：`/subscribe/`、`PUT /subscribe/` 的 `exclude_unset=True` 裁剪、`/subscribe/media/{media_id}`、`/subscribe/{id}`、状态、搜索、重置、Fork 与 `/subscribe/shares` 的参数、owner 范围、响应 envelope 与写回均未变，订阅端点、写回与数据库迁移均未变，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。该文件唯一的模型改动是给 `SubscriptionExecutionStatus` 追加带默认值的 `submitted_count`（`int = 0`，「本次任务已添加的下载数量」，用于区分「已添加下载」与「暂无资源」），TV 不解码 `execution_status`，旧后端缺该字段时也不影响。`92195a2b8 fix(subscribe): match explicit cumulative episode ranges`（#7294）只让后端在自动搜索后按「显式累计集号」（如 `E01-E03` 与其累计写法）匹配本地已有剧集，属后端匹配策略，不改变 `/subscribe/*`、`/download/*` 的请求参数与返回结构；`5de950fb7`（失败站点不再拖住订阅下载）与 `9eaaf5f71`（整理入库后及时同步订阅事实以修复日历入库状态）都在后端调度层执行。
- **搜索与媒体**：`/search/*`、`/media/*`、`/recommend/*`、`/discover/*`、`/site/`、`/site/rss` 与图片代理的既有字段、分页参数和 `can_continue` 合同未变，`git diff` 中没有删除或改名路由。新增的是搜索诊断：`app/schemas/search.py` 增加 `SearchDiagnostics` 等嵌套模型，SSE `done` 事件携带可选 `diagnostics`（各来源 outcome/`raw_count`、被过滤规则拒绝的原因、规则组是否适用、警告），`/search/last/context` 返回可选 `diagnostics`，并把「上次搜索上下文」从全局改为按登录用户保存/读取（`_save_user_search_context`/`async_last_search_context(user_id)`）。TV 的 `SearchStreamEvent` 未声明 `diagnostics`，解码时安全忽略新增字段；TV 不调用 `/search/last/context`。`565631f15 fix(mediaserver): paginate Emby family library synchronization`（#7295）只改后端拉取 Emby 系媒体库的分页实现，`/mediaserver/latest`、`/mediaserver/exists`、`/mediaserver/notexists` 的请求与返回字段未变。
- **整理历史**：`68cfc377e feat(history): register externally completed transfers`（#7293）给 `GET /history/transfer` 增加可选 `origin=external` 过滤参数（不传时行为与旧版一致），并新增仅管理员可用的 `POST /history/transfer`（登记外部复制/硬链接/移动事实，只写历史，不操作文件、下载器或订阅）。`TransferHistory` 新增可选 `origin`、`registration`（审计与核验说明），TV 的 `TransferHistory` 除 `id/status` 外均为可选解码，未知字段不会导致解码失败。`26f066df5`（跳过整理的文件不再记录为入库成功）等属后端判定。TV 现有的手动整理、历史重做、AI 接管与 `replan` 路径的请求和 `success`/`message` 语义未变。
- **下载、识别与种子**：`dc9eab695 fix(download): respect configured directory priority`（#7282）只改后端选择目录时的优先级；`6c17ba4fa fix(torrent): follow first-download confirmation redirects`（#7258）让下载链跟随首次下载确认跳转，`POST /download/`、`POST /download/add` 与下载列表的请求/返回结构不变；`e3e5184d4 fix(anilist): persist Chinese titles and use official API`（#7261）与 `c4e1caeb3 fix(metainfo): align Python title recovery with Rust 0.3.13`（#7265）只影响后端识别、中文标题回填与元数据恢复，TV 读取的媒体与资源字段未变；`d1ca29a9f` 只是内核输出测试。
- **系统与日志**：`system.py` 的日志 SSE 把空字符串心跳编码为 `: keepalive` 注释行，并给响应加 `Cache-Control: no-store`、`X-Accel-Buffering: no`，普通日志行仍是 `data: <line>`；TV 没有日志页，不调用 `/system/logging`。`e550ec6dd`（文件日志保留异常堆栈）、`c301783bc`（空闲系统/插件日志流保活）都在后端执行。设置目录 `ddcaf0ead` 去掉 `source_line` 元数据（`/system/setting/*` 的 `source` 只保留 `file`，设置键与值结构不变），TV 只读取 `/system/setting/public/Storages`、`MediaServers`、`Directories`、`IndexerSites`、`UserFilterRuleGroups`、`CustomFilterRules` 的设置值，不解析 `source` 元数据。登录、MFA 提示、`/system/global`、`/system/env`、`/system/progress`、图片代理与 `MIN_SYSTEM_BASELINE`（仍为 `2026-01-01`）未变。
- **插件与部署**：`83243d241`、`f9c010fc9` 的插件生命周期准入与启动恢复事务归属、`91029be05`（强制更新时重读该插件所在市场的索引）、插件市场快照同步（默认仓库列表）、`app/runtime/config.py` 的配置解析调整都在后端与插件运行时内部，TV 没有插件管理入口，不调用 `/plugin/*`。
- **Web 配套**：Web `v3.2.3 → e241fb52` 共 31 个提交，可归为三类：搜索诊断展示（`c1341f5d feat(resource): 显示搜索原因和规则未适用提示`，即 #901，随后 `4963ab48` 调整诊断条视觉权重）；订阅卡片搜索状态（`226dd892 fix(subscribe): show actionable search status on subscription cards`，即 #904）；其余为 Web 原生壳、插件页、日志页、整理与文件浏览器交互（Shift 范围选择 `2f6c1271`/`e25aca7d`/`a2500713`、插件卡片列表 `#925`、日志流重连 `c4ea39d4`、日历入库状态 `049beb39`、模块联邦构建工具 `e241fb52`、App 推送 Logo `f3925044`）与订阅卡片配色/文案调整。TV 是原生 SwiftUI 实现，不加载 Web 资源，Web 的界面与构建工具改动不影响 TV 运行；其中搜索诊断与订阅执行状态两条因对应后端字段存在，记为功能候选。
- **暂不跟进**：外部整理登记（`POST /history/transfer`，管理员操作，Web 也还没有对应 UI）、整理历史与文件浏览器的 Shift 范围选择（Web 键盘/鼠标交互）、插件生命周期与前端 SDK、WebAgent 会话状态、订阅日历入库状态展示、日志页、模块联邦构建工具与 App 推送 Logo，TV 均无对应入口或端点调用。
- **必须修与功能候选**：整段 26 个后端提交与 31 个 Web 提交核对后，TV 已调用端点没有删除、改名或必填收紧，订阅写回契约未变，因此必须修 = 无。两个候选写入 `docs/frontend-update-todo.md`：① 搜索诊断面板（SSE `done.diagnostics` 与 `/search/last/context`，Web #901）；② 订阅执行状态展示（`submitted_count` 与 `execution_status`，Web #904）。两者都只能从后端 `>= v3.2.4` 启用（新行为版本限制），低于该版本或版本读不出时不展示对应入口。
- **验证边界**：本轮为源码与契约对照，未运行真实后端兼容测试；OpenAPI 基线不需要变更，新增内容均为可选字段或新端点，TV 已用端点的既有字段与必填项未变。

### v3.2.5 核对范围与边界

对照官方后端 [v3.2.4 → v3.2.5](https://github.com/jxxghp/MoviePilot/compare/v3.2.4...v3.2.5) 及各标签 `version.py` 指定的 Web [v3.2.4 → v3.2.5](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.4...v3.2.5)。后端基准提交 `3b156a545f14fea0285cd3ed3ea4aa49d97faa57`，目标提交 `4ed5fa079897e4b02615abb01b78efc1d1272cae`（27 个提交）；Web 基准提交 `e241fb529dc29764ebbac21035a939f480cd9512`，目标提交 `fad61c3ed951d09504694d21e462f8ef99a9f342`（3 个提交）。核对时点 2026-11-09，用 `git ls-remote` 复核：后端与 Web 的 `v3.2.4`/`v3.2.5` 现行哈希与上方登记一致，没有再次重指，配套 Web 的 `package.json` 版本为 `3.2.5`。后端 `v3.2.5` 的 `FRONTEND_VERSION` 为 `v3.2.5`，`MIN_SYSTEM_BASELINE` 仍为 `2026-01-01`。只新增目标精确版本 v3.2.5，不推断未登记热修复版本兼容。

- **接口与订阅契约（零变化）**：`git diff v3.2.4 v3.2.5 -- app/api/ app/schemas/` 为空——没有新增、删除或改名路由，没有 schema 字段变化；`app/schemas/subscribe.py` 在 v3.2.4 追加 `submitted_count` 后继续未变，数据库迁移与订阅写回也未变，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。
- **站点与 RSS**：`82e2ea52c fix(site): preserve cookies when redirecting to HTTPS` 只在后端站点链跟随 HTTPS 重定向时保留 Cookie；`0851b373d fix(rss): update HDChina RSS link discovery for its reopened site` 只改后端 RSS 链接发现逻辑；`a87c00532 fix(indexer): parse cspt dashboard traffic metrics` 与 `app/modules/indexer/parser/nexus_php.py` 只改站点解析器。TV 调用的 `/site/`、`/site/rss` 请求与返回字段未变。
- **浏览器与 Agent**：`17478f782 fix(browser): reap idle sessions without subsequent requests`（#7313）、`263ae3fbc fix(llm): retain finite provider request timeouts`（#7312）、`db07e6ff0`/`b3a422818` 的选择回执时间戳保留与历史兼容导入延迟（#7314）都在后端内部实现；TV 没有 Agent 与浏览器入口，不调用 `/agent/*`。
- **下载与整理**：`9b326f5fc` 合集断档集号避免幽灵进度（#7307）、`0dc25fa6f`/`c1f9c9435` 保留 115 与通用远端覆盖文件名（#7306）、`9719948ad` Transmission 瞬态 RPC 重试、`app/chain/download/batch.py` 与 `app/application/transfer/execution.py` 的集号补齐与写入调整都属下载/整理内部实现；`POST /download/`、`POST /download/add`、`/download/*`、`/history/transfer*` 的请求与返回结构未变。
- **媒体服务器与事件运行时**：`dd43022cd fix(mediaserver): cap Emby episode range expansion`（#7299）只限制后端同步 Emby 系媒体库时的剧集范围扩展；`054119e88 fix(event): isolate durable broadcast handler delivery`（#7300）与 `app/startup/*` 的组合、outbox 和生命周期调整都在后端事件运行时内部。`/mediaserver/latest`、`/mediaserver/exists`、`/mediaserver/notexists` 的请求与返回字段未变。
- **插件与部署**：`f9c010fc9` 插件启动恢复事务归属（#7297）与 `4ed5fa079` 插件市场默认快照同步都在后端与插件运行时内部；TV 没有插件管理入口，不调用 `/plugin/*`。
- **Web 配套**：Web `v3.2.4 → v3.2.5` 只有 3 个提交：`c78efcf4 chore: release frontend v3.2.5` 只改版本号；`0ce11df4 fix(theme): keep light glass prompts readable` 与 `fad61c3e test(theme): satisfy overlay style lint` 只调整浅色玻璃提示的可读性及其测试。TV 是原生 SwiftUI 实现，不加载 Web 资源，不涉及。
- **暂不跟进**：本轮 27 个后端提交与 3 个 Web 提交均为内部修复、测试与部署变更，没有新增 TV 可用的功能或入口；`docs/frontend-update-todo.md` 本次不新增条目，v3.2.4 登记时写入的搜索诊断面板与订阅执行状态展示两个候选继续有效。
- **必须修与版本门禁**：`app/api`/`app/schemas` 零变化、订阅写回契约未变，必须修 = 无；本轮不触发新的版本门禁，v3.2.4 的两个候选继续按后端 `>= v3.2.4` 的新行为版本限制执行。
- **验证边界**：本轮为源码与契约对照，未运行真实后端兼容测试；OpenAPI 基线不需要变更。

### v3.2.6 核对范围与边界

对照官方后端 [v3.2.5 → v3.2.6](https://github.com/jxxghp/MoviePilot/compare/v3.2.5...v3.2.6) 及各标签 `version.py` 指定的 Web [v3.2.6 → v3.2.7](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.6...v3.2.7)。后端基准提交 `4ed5fa079897e4b02615abb01b78efc1d1272cae`，现行目标提交 `9afe190cdc22ffbd680b40925d26dec1ddb22bd4`（77 个提交，含 14 个合并提交）；Web 基准提交 `6422aea3a7b64a81efa73d7b908c88c8bc763ea1`，核对时现行目标提交 `b07eb8ae2ed970796be2d4088c8719ddb03ebbd3`（`6422aea3..b07eb8ae` = 20 个提交）。核对时点 2026-11-16，用 `git ls-remote` 复核：后端 `v3.2.5`/`v3.2.6` 的现行哈希与本节一致；Web `v3.2.7` 于 2026-11-16 多次前移：首发 `e61ba24d`（6 个提交）→ `8226a60a`（+13）→ 核对时现行 `b07eb8ae`（+1），`package.json` 始终为 `3.2.7`；追加内容均为 Web 界面、主题与 iOS 原生壳改动，不影响后端契约。后端 `v3.2.6` 的 `FRONTEND_VERSION` 为 `v3.2.7`，`MIN_SYSTEM_BASELINE` 仍为 `2026-01-01`。只新增目标精确版本 v3.2.6，不推断未登记热修复版本兼容。复现提示：上游标签会被强移，本地克隆的 `v3.2.6` 可能仍停在首发 `44606a00`——按它跑 `git diff v3.2.5 v3.2.6 -- app/schemas/` 会得到 +14/−2 而不是本节的 +40/−2；复现前先强制 fetch 标签，或直接用本节记录的 SHA。

- **后端标签重指记录**：v3.2.6 发布后标签被重指，本节按重指后的完整内容核对。发布提交为 `da327ae96`（`chore(release): publish v3.2.6 with frontend v3.2.6`）。首发标签为 `44606a00`（`build(plugin-market): sync default from MoviePilot-Wiki@5fc2614c`），父提交就是发布提交，内容只有市场快照；2026-11-14 上游强移为现行的 `9afe190c`，与首发链的共同父提交仍是发布提交 `da327ae96`。新链在发布提交后追加 15 个代码与文档提交——音乐手动对齐 `b6b57a30d`（#7401）、音乐最终目录继承 `4fa05876f`（#7403）、Jellyfin 附加库类型专用路由 `691b7d84a`（#7396）、FluxTorrent 兼容层 `d411ad4c8`/`0d3302f2f`/`bbe05fb16`（#7393）、存储悬空符号链接修复 `d1c34c1b5`（#7398）、FUSE ctime 容差 `647c5f4da`（#7397）、站点长限速延后 `e9bc8ee2d`（#7399）、Soup Sieve 升级 `dd15f241e`（#7402）等——并重生成市场快照 `9afe190c`（`MoviePilot-Wiki@00e07d3c5bbe`），合计 16 个提交。其中 `b6b57a30d` 把 `FRONTEND_VERSION` 从 `v3.2.6` 改为 `v3.2.7`，因为 Web v3.2.7 已发布；`APP_VERSION` 与 `MIN_SYSTEM_BASELINE` 未变。
- **接口与订阅契约（零路由变化）**：`app/api` 的 `@router.*` 装饰器集合两端完全相同，没有新增、删除或改名路由（端点函数体内有实现变化，见下各项）。`app/schemas/` 只有 4 个文件、+40/−2，全部是可选新增或默认值调整：`TmdbEpisode.id`、`SearchDiagnosticWarning.rule_ids`、`MediaServerExistsData.item` 的键说明、`ManualTransferItem` 的音乐字段与 `scrape` 默认值，没有必填字段收紧。`git diff v3.2.5 v3.2.6 -- app/schemas/subscribe.py` 为空，`/subscribe/*` 的请求、返回 envelope 与写回未变，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。该版本新增的唯一数据库迁移 `a7383c1d9e20_filter_rule_ids` 只重写 `systemconfig` 里的 `CustomFilterRules`/`UserFilterRuleGroups`（为现有解析器无法解析的旧自定义规则 ID 分配稳定新 ID，并同步规则组里的引用），注释明确不清理规则组、订阅或全局配置，订阅表结构与写入不受影响。
- **搜索诊断（可选 `rule_ids`）**：`bbc779523 fix(filter): migrate legacy rule IDs and diagnose invalid groups` 给 `SearchDiagnosticWarning` 增加可选 `rule_ids`（默认空列表，空值不序列化），列出规则配置错误涉及的完整 ID；规则配置错误本身经 `UserFilterRuleGroups` 的设置值返回。TV 的 `SearchStreamEvent` 未声明 `diagnostics`，SSE 解码安全忽略该字段；TV 不调用 `/search/last/context`。面板候选记录在 `docs/frontend-update-todo.md`。
- **TMDB 单集 ID（TV 已接入）**：`7ff4244b3 feat(tmdb): 季集列表返回 TMDB 单集 ID`（#7331）给 `TmdbEpisode` 增加可选 `id`；按剧集组返回时 `episode_number` 是组内序号，`id` 仍指向原来那一集。TV 的 `TmdbEpisode.id` 早已按可选解码（`MoviePilot-TV/Models/EpisodePlayback.swift`），集身份从 v3.2.6 起才依赖它把服务器文件对应到具体单集，低版本没有该字段时不提供对应能力。
- **入库条目所属服务器（TV 已接入）**：`4620ceacd feat(mediaserver): 入库查询返回条目所属服务器`（#7332）让 `/mediaserver/exists` 的 `data.item` 额外返回 `server`（条目所属媒体服务器配置名称）；标识只在所属服务器内唯一，旧缓存缺少服务器名称时省略该键、不输出空值。TV 的 `APIService.fetchMediaServerItemRef` 读取这个可选键，与 `id` 取自同一条记录。
- **下载与订阅的内部修正**：`549f3f32d fix(subscribe): retry identity conversion during metadata checks` 让后端在检查已有媒体时重试订阅身份转换；`020064274 fix(download): 完整覆盖整包只下载订阅范围内的剧集`（#7361）让整季包只取订阅范围内的集；`6d9cf0608 fix(download): accept unique video for mapped single episode` 处理「累计集号映射为季集后，种子文件名仍保留原始集号」导致唯一视频被判为未找到目标集的问题；`e72830204 fix(download): report indirect ticket failures without blacklisting`、`e93029693`（u115 限速冷却不再占用工作线程 3600 秒）都在后端搜索、匹配与下载链内部。`/subscribe/*`、`/download/*` 的请求与返回结构未变。
- **音乐与整理**：`b6b57a30d feat(music): add manual alignment and destination controls`（#7401）给 `ManualTransferItem` 增加可选 `music_track_match`（`strict`/`ignore_duration`/`sequential`，默认 `strict`）与 `music_target_path`，并校验音乐专用选项不能用于影视整理、曲目对齐方式要求选中音乐专辑、最终目录必须是绝对路径且不含 `..`；`4fa05876f`（#7403）让音乐最终目录继承整理默认值，`c488952b2`/`2e495e812`/`2e0fc4864` 调整音乐曲目覆盖策略、在线碟片结构与专辑曲目覆盖，`647c5f4da`（#7397）容忍 FUSE 挂载的 ctime 漂移，`d1c34c1b5`（#7398）在重传时修复悬空符号链接，`1fd174366` 处理 CAA 封面 500 时回退原始图片。**`ManualTransferItem.scrape` 的默认值由 `false` 改为 `null`（为空时跟随目标目录的刮削设置）**，只影响省略该字段的调用方：TV 的整理请求一直显式发送 `scrape`，未调整时编码为 `null`，而 `app/chain/transfer/plan.py` 的 `need_scrape` 在两个版本都把 `task.scrape is None` 解释为「冻结目标目录开关」，因此 TV 的请求语义和结果都没有变化。TV 没有音乐整理入口，新增的音乐字段不解码也不发送。
- **图片代理缩略（TV 已接入）**：`8e9e89c63 fix(image): request media thumbnails with identity-aware caching`（#7326）让 `GET /system/img/{proxy}` 接受可选 `maxWidth`（`1..2048`）与 `quality`（`0..100`），仅在传入时改写上游 Emby/Jellyfin 的 `/Items/{id}/Images/{Primary|Backdrop|Thumb}` 地址（`ImageHelper.thumbnail_url` 按路径正则识别，其他图片协议原样返回），不传时保持原图语义；响应缓存头由 `public` 改为 `private`，并增加 `Vary: Cookie, Authorization`，避免带凭据的图片被共享缓存复用。TV 经该端点的路径有三条：`displayImageURL` 的 Bangumi 代理（`/system/img/1?imgurl=&cache=`）与豆瓣域名（`/system/img/0?imgurl=`，人物头像同源），以及 `APIService.getMediaServerPosterImageURL` 无条件走的 `/system/img/0?imgurl=&use_cookies=true`——后者是首页媒体服务器「最近内容」卡片海报，原始地址正是 Emby/Jellyfin 的 `Items/{id}/Images/Primary`，所以缓存头变化也落在这条既有路径上，不只是 Bangumi/豆瓣。`/system/cache/image` 不接受这两个参数；TMDB 海报直连或经缓存路径，都不受缩略参数影响。本轮给卡片海报接上 `maxWidth`（见下「必须修与版本门禁」），`quality` 不传，沿用上游默认画质。请求宽度取 `MediaCard.posterThumbnailMaxWidth(for:)`，与客户端降采样后实际保留的像素一致：`posterProcessor` 的 `DownsamplingImageProcessor` 按卡片点数长边降采样，`posterContent` 没传 `.scaleFactor`，Kingfisher 默认 1.0，所以当前是 384。请求更大的像素会被客户端扔掉，只多花下载和解码；本轮收益是下载字节与解码开销，不是清晰度，位图大小与内存占用不变。提高客户端降采样分辨率（传 `.scaleFactor`）会让 4K 卡片变清晰，但每卡解码后内存约 4 倍，属于独立的视觉改动，未在本轮调整；那时要同步调这个请求宽度。
- **Jellyfin、站点、插件与其他**：`691b7d84a`（#7396）只改后端访问 Jellyfin 附加库类型时使用的路由；`e9bc8ee2d`（#7399）让长时间本地限速改为延后而非在请求内阻塞等待。`app/api/endpoints/site.py` 只把 `site_rules.extract_domain` 换成 `app.application.site.protocol.site_domain`，`/site/`、`/site/rss` 的请求与返回字段未变。插件静态文件改为 `FileResponse` 并支持 ETag、修改时间条件请求与 `304`，插件配置命令依赖补 `read_config`（Agent 重置配置前读取现值，见 `6bc19a59c`；TV 无插件管理入口，不调用 `/plugin/*`）。FluxTorrent（`6166968f4`/`d411ad4c8`/`0d3302f2f`）、Piggo（`8dc4b0811`/`a0e27c442`）、HDArea（`18fe2ea38`）是新增站点适配与资源标签映射，Soup Sieve 升级只影响后端依赖，`dcdebe366` 让过滤/字幕模块不再探活即报告可用；TV 的站点列表与搜索继续按现有字段解码。
- **Web 配套**：Web `v3.2.6 → v3.2.7` 核对时 20 个提交。首发 6 个：`b6a3328c` 文档整理、`1620e4eb` 设计令牌与插件作者卡片、`b4e8a0eb` 版本号、`b404e433 feat(music): add manual alignment and final directory options`（#939）、`edf0554a` 工作流对比度与日历控件、`e61ba24d fix(plugin): avoid full market lookup for project links`（#940）。2026-11-16 又两次前移共追加 14 个：先是 `8226a60a` 修 workflow、媒体详情操作按钮与布局（`222e9b55`/`85c24fb5`/`f708424f`/`5659e308`/`25c76307`）、`d26bcc43 feat(ios): connect media library playback`（iOS 原生壳的媒体库播放）、`886faf7b` 登录输入对比度、`e2ecb399`/`a8a0aec0` 整理记录与日期展示、`923ed1f9`/`dbad909a`/`e6101ba5` 输入框描边与主题配色（13 个），随后 `b07eb8ae fix(ui): use icons for workflow card nodes`（工作流卡片图标，1 个）。全部是 Web 界面、主题与 iOS 原生壳改动。TV 是原生 SwiftUI 实现，不加载 Web 资源，不涉及。
- **必须修与版本门禁**：77 个后端提交与 20 个 Web 提交核对后，`app/api` 零路由增删、schema 只有可选新增与默认值调整、订阅写回契约未变，因此必须修 = 无。TV 有三处 `since v3.2.6` 的能力门禁，登记后兼容警告才对得上：`InAppPlaybackAvailability.minimumBackendVersion`（应用内播放，按集播放依赖季集列表的 TMDB 单集 ID）、`EpisodeTrialAvailability.minimumBackendVersion`（单集试看，依赖整季包只下载订阅范围内的集），以及本轮新增的 `MediaServerImageThumbnail.minimumBackendVersion`（首页媒体服务器卡片海报追加 `maxWidth`，取卡片降采样保留的像素长边，当前 384，上限 2048；门禁结果随 `settings` 算一次缓存，不在图片 slot key 里重复解析版本）。三者都按「新行为版本限制」执行：已解析且 `>= v3.2.6`（含热修复和尚未登记的更新版本）才启用，低于该版本、版本读不出或无法解析时不展示入口或不追加参数。另有两处**可选解码，不是门禁**：`TmdbEpisode.id` 与 `/mediaserver/exists` 的 `item.server` 在所有版本都按可选读取，现已分别用于 `EpisodeMatching` 的集身份和 `PlaybackCoordinator` 的服务器选择与撞号判定；低版本缺字段时由应用内播放门禁挡在前面，不要给解码本身再加版本判断。详情页「跳转媒体库」（仅管理员）也按 `item.server` 在媒体服务器配置里定服务器类型，不加版本门禁：缺字段（v3.2.6 以前）时只在已启用的服务器都是同一类型时显示按钮，混合部署时不显示，不猜类型；`/mediaserver/play` 的 `server_type` 在各版本都不是类型（v3.0 填配置名，v3.1 起被返回模型滤掉），不能拿来用。卡片海报与详情入口共用 `MediaServerPlayItem.imageURLs`，详情冷加载拿它当全屏背景兜底，因此只有卡片传像素宽度，详情入口保持原图。
- **暂不跟进**：音乐手动整理与音乐最终目录、Jellyfin 内部路由、FluxTorrent/Piggo/HDArea 等新站点适配、UberLLM 与 cheapaimodel 等 LLM provider、Agent 插件配置保护与回执重放、通知与模块探活调整、Web 的界面/主题/iOS 壳改动，TV 均无对应入口或端点调用。
- **新增候选**：本轮在 `docs/frontend-update-todo.md` 更新一条：在既有「### 资源搜索诊断面板」条目里补充 v3.2.6 起诊断告警带 `rule_ids`，按 `>= v3.2.6` 门禁展示规则级提示。原「图片代理缩略参数」候选本轮已实现（首页媒体服务器卡片海报按 `>= v3.2.6` 追加 `maxWidth`），条目已从 TODO 删除。把 `displayImageURL` 那条的媒体服务器图片从 `/system/cache/image` 换成 `/system/img/{proxy}` 会改变磁盘缓存语义，不在本轮范围，本轮也不另立候选。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试；OpenAPI 基线不需要变更，新增内容均为可选字段、新查询参数或后端内部实现，TV 已用端点的既有字段与必填项未变。本轮新增的卡片缩略改动已在 tvOS 27.2 Simulator 上跑定向回归（`ImageProxyEncodingTests`、`DynamicSourceBehaviorTests`、`SystemVersionInfoTests`、`OpenAPIContractCatalogIntegrityTests`，73 个用例 0 失败），未跑三版本矩阵；缩略图的实际画质、字节收益与真机表现未验收。

### v3.2.7 核对范围与边界

对照官方后端 [v3.2.6 → v3.2.7](https://github.com/jxxghp/MoviePilot/compare/v3.2.6...v3.2.7) 及各标签 `version.py` 指定的 Web [v3.2.6 → v3.2.7](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.6...v3.2.7)。后端基准提交 `9afe190cdc22ffbd680b40925d26dec1ddb22bd4`，目标提交 `742533080577622dd91efd786b96104e847e4eda`（44 个提交，含合并提交；发布提交为 `ff5e78588`，标签末端的 `742533080` 只追加插件市场快照）；Web 基准提交 `b07eb8ae2ed970796be2d4088c8719ddb03ebbd3`，目标提交 `90b36d2989eb2a483388bdd4fbf280e2ca6508bd`（16 个提交）。核对时点 2026-11-20，按仓库内提交对象核对。后端 `v3.2.7` 的 `FRONTEND_VERSION` 为 `v3.2.7`，`MIN_SYSTEM_BASELINE` 仍为 `2026-01-01`。只新增目标精确版本 v3.2.7，不推断未登记热修复版本兼容。

- **接口与契约（新增路由）**：`app/api` 新增 `/media/mapping`、`/authorization/`（GET/POST）、`/authorization/binding`、`/authorization/{member_id}`，以及 `/mediaserver/stream-ticket`、`/mediaserver/search`、`/mediaserver/stream-info`、`/mediaserver/stream-info/music`、`/mediaserver/stream`、`/mediaserver/stream-subtitle`、`/mediaserver/stream-lyrics`、`/mediaserver/episodes`、`/mediaserver/episodes/{itemid}/{season}`。`app/schemas` 新增 `mapping.py`、`authorization.py`，`mediaserver.py` 增加流式播放/搜索模型与播放条目可选 `year`，`token.py` 增加渠道授权字段，`exception.py` 增加存储操作不确定错误，`exports.py` 同步导出；`app/schemas/subscribe.py` 无 diff，`/subscribe/*` 路由未增删。`/subscribe/media/{media_id}` 查询新增可选 `episode_group` 过滤与共同 TMDB 身份回退（见下条）；`/media/status` 的批量状态查询也按类型过滤并加入共同 TMDB 身份回退，TV 目前不调用该端点。`/download/` 增加渠道成员只读自己任务的路径，`/history/transfer/{history_id}/ai-redo` 启动时登记一次性人工身份授权；管理员调用与响应 envelope 未变。
- **共享映射（TV 已接入）**：`bb1ced76c feat(media): 共享并缓存非 TMDB 到 TMDB 的转换关系`（#7440）新增 `GET /media/mapping`，`a2f19dd37 fix(media): send shared mappings as JSON`（#7442）修正中心响应的 JSON 读取。查询为已认证的只读关系查询：`media_source` 只接受非 TMDB 来源，`media_id` 长度 1–256 且拒绝 `"0"`，`type` 可选 `movie`/`tv`，`season` 可选 0–10000，`extra="forbid"`；响应 envelope 的 `data` 为 `MediaMapping` 或 `null`，字段为原身份 `media_source`/`media_id`/`type`/`season` 与 `tmdb_id`/`tmdb_type`/`tmdb_season`，电影不得带季号。后端只查本地缓存或中心已有关系，不做名称匹配；共享识别关闭、未配置 `MP_SERVER_HOST`、未命中或中心故障时返回 `null`。后端查询总预算 0.8s，命中缓存 3600s、未命中 600s、故障冷却 30s；Web 以 1500ms、静默、跳过连接状态的方式查询。
- **TV 共享映射接线**：新增 `MoviePilot-TV/Models/MediaMapping.swift`、`APIService.fetchMediaMapping` 与会话级 `SessionScope.mediaMappingCache`（命中/未命中均缓存 600s）。`MediaActionHandler.sharedTMDBTarget` 统一做映射校验和目标构造，预载与点击共用：`MediaPreloadTask` 在名称识别前先查映射并把完整目标写入 `tmdbTarget`，详情页和长按菜单优先直接使用该目标；预载未命中时才回退名称识别，点击阶段仍保留 `getTMDBJumpTarget` 的兜底映射。映射按 `BackendVersionGate.isAvailable(since: "v3.2.7")` fail-closed；只接受与请求 `media_source`/`media_id`/`type` 回显一致、`tmdb_id > 0`、`tmdb_type` 为 `movie`/`tv` 的结果，TMDB 目标是电影时清空季号，剧集优先使用 `tmdb_season`。季号与后端客户端同规则：回显了另一季的结果不用；带季号查询返回 `season: null` 的整剧关系仍可用作跳转目标，但没确认来源季对应 TMDB 哪一季，不带选季提示。TMDB 业务 ID 按 `MediaIdentifier.validNumericIdentifier` 处理，`tmdb_id == 0` 不再同时绕过映射和名称识别。映射只补「TMDB 详情」跳转目标，不改变原来源身份、原季集、订阅和搜索；「搜索资源」入口显式跳过映射，避免辅助查询拖慢主流程。低于 v3.2.7、版本读不出或映射失败时回退原有名称识别，不弹映射失败提示。「默认打开 TMDB 详情」只对主来源是豆瓣、Bangumi、AniList 的条目生效，需要共享映射和按需识别/上报 API（v3.2.9 起）；低于 v3.2.9、版本读不出或无法解析时不启用，直接打开原来源详情页，默认跳转不额外发识别请求。默认入口不使用名称识别猜测。
- **订阅身份查询**：`/subscribe/media/{media_id}` 先按原生身份查询，携带 `mtype` 时按类型过滤，再按季号与可选 `episode_group` 过滤；原生未命中且 `mtype` 为电影/电视剧时，按共同 TMDB 身份查询跨源订阅，最后才保留标题/年份回退。TV 状态查询继续携带 `mtype`、标题和年份，因此可能命中同一 TMDB 下的跨源订阅；取消订阅仍用 `includeVideoMetadataFallback: false` 的精确原生身份查询，不把状态查询回显的跨源 `media_source`/`media_id` 当作删除目标。TV 不传 `episode_group`，新参数只在调用方明确指定时生效；该接口的媒体级删除未命中时仍返回 `success:true` 的既有行为不变。
- **媒体服务器流式接口（暂不跟进）**：新增的 `/mediaserver/stream-ticket`、`/mediaserver/search`、`/mediaserver/stream-info`、`/mediaserver/stream`、字幕/歌词与 `/mediaserver/episodes` 系列接口需要票据、Range、重定向主机校验和额外的播放器接线，TV 现有 `/mediaserver/exists`、`/mediaserver/notexists`、`/mediaserver/latest` 等调用未变。本轮不在 TV 契约目录登记这些端点，也不作为功能候选实现；仅在 `docs/frontend-update-todo.md` 记录「等待上游成熟后再跟进」。
- **渠道授权与权限**：`914481ad2 feat(auth): unify notification channel authorization` 新增渠道成员授权与审批接口，渠道内部令牌通过 `agent_authorization_id`/`agent_operation` 在下游每次请求重新校验权限；普通登录令牌没有这些字段，仍按原用户解析。TV 只使用普通用户登录，不调用 `/authorization/*`，也不接触渠道内部令牌。`GET /download/` 的渠道路径只影响渠道成员，管理员仍看全局任务；TV 现有管理权限路径不变。
- **整理、搜索与内部修正**：`30edd8ec1 fix(transfer): allow one manual AI replan beyond retry budget`（#7425）允许人工 AI 重做突破自动重试预算，`_grant_manual_identity_authorization` 在启动分析时登记一次性身份修正授权，整理历史请求/响应结构未变，TV 的 AI 重做入口继续可用。`28e9e2e65 fix(search): 翻页失败时保留已获取的搜索结果`、`d747eba31 fix(cache): back off repeated async Redis reads`、`7a030f5b2 fix(storage): 核验 115 上传回调并隔离不确定结果`、`103589ab8 fix(subscribe): deduplicate subscriptions across media sources`、订阅刷新调度与搜索分页内部修正都不改变 TV 已用请求和返回字段；115 上传不确定结果转为人工复核，TV 不新增自动重放。
- **Web 配套**：16 个提交中与职责边界相关的有 `e4b9affc feat(media): link source details to shared TMDB matches`（#943，详情页用共享映射补 TMDB 外链）、`390bfd33 fix(search): hide inapplicable rule notices`（#942，隐藏不适用的规则提示）、`06c8a4b1 feat(auth): add unified notification channel approval`（渠道授权 UI）、`1d084c48 fix(proxy): preserve public host for native media streams`（原生流地址反代主机）和 `90b36d29 fix(resource): align search diagnostics columns`；其余为剧集详情布局、工作流预览、用户卡菜单与授权图标等 Web/iOS 原生壳改动，locale 三个文件合计 +170。TV 是原生 SwiftUI，不加载 Web 资源；页面层不跟进。
- **必须修与门禁**：必须修 = 共享映射接入。新增唯一门禁 `since v3.2.7`（`MediaMapping` 查询），按「新行为版本限制」执行：已解析且 `>= v3.2.7`（含热修复和未登记更新版本）才发起请求，低于该版本、版本读不出或无法解析时不走映射并回退名称识别。v3.2.6 的应用内播放、单集试看与媒体服务器缩略图门禁不变，不能因为登记表前移而改成更低或更高起始版本；媒体服务器新端点没有 TV 调用，不新增门禁。
- **新增候选与不跟进**：`docs/frontend-update-todo.md` 在既有「资源搜索诊断面板」补入 `390bfd33`（隐藏不适用的规则提示），并新增媒体服务器流式接口「等待上游成熟后再跟进」；`/media/mapping` 本轮已实现，不再列为候选。`/authorization/*`、媒体服务器流式端点、Web 的渠道审批与原生壳改动不进入 TV 功能待办。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试。OpenAPI 基线 `openapi-baseline.json`（v3.0.8）不需要变更；`/media/mapping` 仅在 `>= v3.2.7` 的契约目录返回，避免对旧基线报 `pathMissing`。共享映射的命中/`data:null`/`success:false`/版本门禁、预载映射优先、`tmdb_id == 0` 归一和「搜索资源」跳过路径已在 tvOS 27.2 Simulator 定向验证：`MediaMappingTests` 8 个、`TMDBJumpAlertCallSiteTests` 2 个、`TMDBJumpAlertPolicyTests` 3 个、`MediaPreloadPermissionTests` 23 个、`MediaDetailViewHeaderActionTests` 49 个、`TMDBDetailPreloadTests` 6 个，均 0 失败，单版本 Debug 构建通过。完整套件未跑，三版本矩阵未跑；真实中心映射需要同时启用 `MEDIA_RECOGNIZE_SHARE` 并配置 `MP_SERVER_HOST`，本轮未连真实中心验收。

### v3.2.8 核对范围与边界

对照官方后端 [v3.2.7 → v3.2.8](https://github.com/jxxghp/MoviePilot/compare/v3.2.7...v3.2.8) 及各标签 `version.py` 指定的 Web [v3.2.7 → v3.2.8](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.7...v3.2.8)。后端基准提交 `742533080577622dd91efd786b96104e847e4eda`，目标提交 `b88c7295d9a4711c87478f9d6307762c8ca73233`（38 个提交，含合并提交；发布对齐提交为 `fd0c8c066`，`version.py` 将 `APP_VERSION`/`FRONTEND_VERSION` 同步到 `v3.2.8`，标签末端 `b88c7295d` 只追加插件市场快照）；Web 基准提交 `282b52b7b9fa94c42d1b01c19ca89608e64226cb`，目标提交 `ac4db5264a791291b3819ab9967fdecd442cc2d6`（5 个提交，含合并提交）。旧 v3.2.7 节记录的 Web 目标 `90b36d29` 现已落在 v3.2.8；当前 v3.2.7 标签为 `282b52b7`，本轮按当前标签核对，不改写旧节。核对时点 2026-11-20，按仓库内提交对象核对。只新增目标精确版本 v3.2.8，不推断未登记热修复版本兼容。

- **接口与契约（新增与行为变化）**：`app/api` 新增 `/mediaserver/episode-metadata`（按 `itemid`、`season` 和可选 `server` 返回单集展示信息）；`/mediaserver/stream`、`/mediaserver/stream-info` 等原生流改为优先代理媒体服务器上游，并把上游 405/501 映射为 501、拒绝 HTML/JSON 非媒体流；`/media/status` 增加可选 `server`（`app/schemas/media.py`），`/mediaserver/exists` 的 `item.id`/`item.server` 语义未变；插件市场索引不可用时返回 424；`/site/auth` 对空认证参数返回明确失败。`app/schemas/subscribe.py` 无 diff，`/subscribe/*` 路由未增删，TV 已用的搜索、详情、媒体服务器 `latest`/`exists`/`notexists`、下载、整理、站点和订阅端点参数/返回结构未变。
- **媒体服务器原生流与单集元数据（暂不跟进）**：TV 的播放器直连 Emby/Jellyfin/Plex，当前不调用 `/mediaserver/stream*`；`/mediaserver/episode-metadata` 主要服务 Web 媒体库搜索的选集弹层，TV 已有 TMDB 季集和媒体服务器集标识，不构成兼容缺口。本轮不把这两个能力加入 TV 契约目录，不新增功能入口；若未来接入，`episode-metadata` 必须按 `>= v3.2.8` 门禁，原生流则继续沿用 v3.2.7 的起点与现有回退，不能把未登记版本当已支持。
- **订阅与搜索内部修正**：`ea4d3cada`/`4020a1428` 把媒体库查询失败与“未找到”区分开，订阅补全显式要求失败时跳过本轮，默认路径仍保持既有行为；`378156b1e`/`545a879f7` 加强无年份电视剧别名的年份证据；`1206913e0` 恢复远端已移动未改名的整理任务；`cd11bbe3b` 支持 SVG 海报；`491fe8df8` 把 IMDb 单集号解析到父剧集；插件市场镜像回退、Agent 拒绝文案、LLM 思考级别和下载存在性内部调整均不改变 TV 写回。
- **Web 配套**：`1d084c48 fix(proxy): preserve public host for native media streams`、`90b36d29 fix(resource): align search diagnostics columns`、`31cc2225 fix(ios): unify search filter and episode sheets`（新增 `MediaEpisodePickerDialog`，详情页与媒体库搜索共用选集布局）、`ac4db526 fix(user): simplify channel authorization search and refresh entry` 及合并提交。改动集中在 Web 搜索结果页、选集弹层、渠道授权和原生流反代；TV 是原生 SwiftUI，不加载 Web 资源，页面层不跟进。
- **必须修与门禁**：必须修 = 无。v3.2.8 没有改变 TV 已调用接口的既有字段、必填项或订阅写回，因此只登记版本，不新增任何能力门禁；v3.2.7 的共享映射 `since v3.2.7` 门禁保持不变。`/mediaserver/episode-metadata` 与原生流端点没有 TV 调用，不进入契约目录。
- **新增候选与不跟进**：`docs/frontend-update-todo.md` 的「媒体服务器流式播放与搜索」补充 v3.2.8 原生流与 `episode-metadata` 现状，仍不作为 TV 功能待办；插件市场 424、站点认证、Web 选集弹层和渠道授权搜索均不进入 TV TODO。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试。版本登记和提示逻辑在 tvOS 27.2 Simulator 上做定向验证：`python3 scripts/test-tvos.py` 单版本 Debug 构建 `BUILD SUCCEEDED`，`SystemVersionInfoTests` 10 个用例、`OpenAPIContractCatalogIntegrityTests` 5 个用例均 0 失败。完整套件、三版本矩阵和真实中心未跑。

### v3.2.9 核对范围与边界

对照官方后端 [v3.2.8 → v3.2.9](https://github.com/jxxghp/MoviePilot/compare/v3.2.8...v3.2.9) 及各标签 `version.py` 指定的 Web [v3.2.8 → v3.2.9](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.8...v3.2.9)。后端基准提交 `b88c7295d9a4711c87478f9d6307762c8ca73233`，目标提交 `195747fae33353bdd0d113b3bb9331b98ae13eef`（33 个提交，含合并提交；`version.py` 将 `APP_VERSION`/`FRONTEND_VERSION` 同步到 `v3.2.9`）；Web 基准提交 `ac4db5264a791291b3819ab9967fdecd442cc2d6`，目标提交 `db17d9cb349e1024e3f9190c0e888704cb62c8ab`（23 个提交）。核对时点 2026-11-20，按仓库内提交对象核对。只新增目标精确版本 v3.2.9，不推断未登记热修复版本兼容。

- **接口与契约（新增按需查找）**：`app/api` 本轮唯一新增是 `POST /media/mapping/match`（`app/api/endpoints/media.py`），请求模型 `MediaMappingMatchQuery` 要求 `media_source`、`media_id`、`type`（仅 `movie`/`tv`），`season` 可选且电影不允许带季号；成功响应为 `Response(success=True, data=MediaMapping | null)`。后端先读共享关系与本地 600 秒记录，未命中再按条目去重后查找，`MATCH_LIMIT=4`、`MATCH_TIMEOUT=180.0`，查找忙/失败/不可用分别映射 429/502/503。`app/schemas/subscribe.py` 无 diff，`/subscribe/*` 路由未增删，TV 已用的订阅、搜索、详情、下载、整理和媒体服务器端点参数/返回结构未变。
- **TV 接入（v3.2.9 起）**：TV 把 Match 当作识别手段（豆瓣等来源没有集信息，播放要靠 TMDB），不是 Web 那样的手动链接。没有有效 `tmdb_id` 的影视条目预热只查询 `GET /media/mapping`，请求超时为 1.5 秒，命中和未命中都短暂缓存。实际打开详情页或主动选择「TMDB详情页」时，已有映射未命中或查询失败才发 `POST /media/mapping/match`；只对后端有内置转换的来源发（`app/chain/media/projection.py` 的 `_PROJECTION_RULES`：豆瓣、Bangumi、AniList，后两者只接受纯数字 ID），其他来源交给插件转换事件、通常返回 `null`，TV 直接名称识别。客户端与 Web 一样只等 60 秒。TV 默认在打开主来源为豆瓣、Bangumi、AniList 的条目时先进入原来源详情页，在详情页加载画面里请后端确认 TMDB 关系，最多等 5 秒；确认到就在同一个导航条目内切换到 TMDB 详情，无结果、失败、超时或离页则继续显示原来源详情页，迟到结果不再改页。默认入口只接受条目自带的 TMDB 编号或后端共享映射/按需查找确认的结果，不用名称识别猜测；名称识别仍只用于手动「TMDB详情页」。来源季号先由映射确认对应 TMDB 季，并要求映射回显所请求的来源季；确认不到、回显不一致或只拿到整剧关系时回原来源页。这个默认行为只在共享映射与按需识别/上报 API 可用（v3.2.9 起且版本可解析）时启用；更低版本、版本读不出或无法解析时直接打开原来源详情页，默认跳转不额外发识别请求。设置 > 详情页可关闭「默认打开 TMDB 详情」，原来源页仍保留「TMDB详情页」入口。Match 返回 `data: null`（例如 `_season_unlisted`：豆瓣第 2 季在 TMDB 默认剧集组里没有）、回显身份不一致、429/502/503、超时或网络失败，都回退原有名称识别；名称识别也没有结果时，主动跳转才提示「未识别到此媒体的TMDB信息」。打开详情后的识别结果写回预载：映射结果用于跳转和预载目标详情，电影订阅补查只认同类型、无季号的精确记录并按记录 ID 取消（媒体级 DELETE 不分电影与剧集）；名称识别结果只用于跳转（与映射一样记下分季卡片的季号，跳转目标页按卡片季号选季、没有这一季时回到默认季），可能猜中同名同年的另一部，电影等直接订阅的条目不用它补查订阅状态、填新建订阅的 `tmdbid` 或取消订阅；详情页取消订阅只按条目自己的身份找订阅，剧集在分季卡片里按季取消，也不用它；长按「TMDB详情页」时现场识别的目标同样带卡片季号。订阅状态查询仍与 Web 一样附带片名、年份，由后端做同名同年回退，属上游行为。原来源找不到可安全取消的记录时，提示用户到订阅列表里取消。打开详情后的名称识别用完整详情的片名和年份，只从分季卡片沿用季号。名称识别“没有结果”的结论只用于同一片名、年份和类型：卡片简称没识别到时，按下 TMDB 会用完整详情的正式片名再识别一次。v3.2.9 以前的版本照旧在预载时对豆瓣、Bangumi、AniList 条目做名称识别；插件等其他来源在任何版本都不静默识别，只在用户按下 TMDB 时识别。识别期间详情页 TMDB 按钮转圈，按下会等这次识别的结果，不显示查找过程或失败类别。明确的目标季号传给 TMDB 剧集行选季，包含第 0 季。原来源订阅状态独立加载并保留原身份。「搜索资源」等显式跳过共享映射的入口与纯标题条目沿用名称识别。
- **版本门禁**：新增 `supportsMediaMappingMatch`，按 `BackendVersionGate.isAvailable(since: "v3.2.9")` 判定；已解析的更低版本、版本缺失或无法解析时完全不发 Match，保持原有 `GET /media/mapping` → 名称识别行为。契约目录只在 `>= v3.2.9` 登记 `POST /media/mapping/match`，v3.2.7 的 GET 条目和 `since v3.2.7` 门禁不变。Web 配套 v3.2.9 标签本身还没有 Match 的页面消费提交（`c3c0301b` 在后续分支），TV 按后端已发布的接口契约接入，不以 Web 入口是否存在为条件。
- **其余后端变化（暂不跟进）**：知识库集中存储与检索、通知原生图片/文件及分渠道限制、音乐候选/歌单/播放队列、StarSpace RSS、同步盘客户端、Discord 绑定、私信与站点适配等，均无 TV 调用链或大屏入口；TV 的通知、媒体库、订阅和播放路径不受影响。`/mediaserver/exists`、`/media/status`、`/site/test` 等 TV 已用端点的字段与语义未变。
- **Web 配套**：知识库实验室开关、原生音乐队列/封面、原生媒体卡片动作、主题与视觉调整、站点测试范围、插件多实例和智能助手面板高度等改动集中在 Web 界面或 iOS 原生壳；TV 是独立 SwiftUI 实现，不加载 Web 资源，页面层不跟进。
- **必须修与候选**：必须修 = 无；本轮 Match 接入是用户明确要求的识别能力替换，不是上游破坏性变更。`docs/frontend-update-todo.md` 无需新增候选：Match 已实现，知识库、音乐、通知原生附件、StarSpace、同步盘和 Discord 均不适合当前 tvOS 媒体浏览路径。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试。已在 tvOS 27.2 Simulator 上完成单版本 Debug 构建和定向回归：`python3 scripts/test-tvos.py` 构建通过；`SystemVersionInfoTests` 10 个、`OpenAPIContractCatalogIntegrityTests` 6 个、`APIServiceCompatibilityEndpointTests` 40 个、`MediaMappingTests` 27 个、`TMDBJumpAlertPolicyTests` 3 个，均 0 失败。完整套件、三版本矩阵和真实后端兼容测试未跑；Match 的 180 秒预算与真实后端忙/失败状态只按源码契约核对，未做真实中心压测。

### v3.2.10 核对范围与边界

对照官方后端 [v3.2.9 → v3.2.10](https://github.com/jxxghp/MoviePilot/compare/v3.2.9...v3.2.10) 及各标签 `version.py` 指定的 Web [v3.2.9 → v3.2.10](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.9...v3.2.10)。后端基准提交 `b186df432f2f1657f2e2e70e1fdedf78b4f3bde8`（当前 v3.2.9 标签），目标提交 `36f88df7900fd0c3c8fed419767ef7c3d25c37f6`（32 个提交，无合并；`version.py` 将 `APP_VERSION`/`FRONTEND_VERSION` 同步到 `v3.2.10`）；Web 基准提交 `dbad4059d158eca46b667db359951ce049563fb8`，目标提交 `88078c906bae09231ede02596a651afee7c5e59b`（9 个提交）。核对时点 2026-11-25，按仓库内提交对象核对。只新增目标精确版本 v3.2.10，不推断未登记热修复版本兼容。

- **接口与契约**：`app/api/endpoints/mediaserver.py` 新增统一媒体服务器浏览/筛选、三级详情、轨道选择和播放进度回传；`GET /mediaserver/search` 可按媒体类型、服务器和媒体库筛选，并可返回电影；`GET /mediaserver/stream-info` 新增媒体源标识、服务端断点、时长和服务端外挂字幕，响应模型的新字段均可选。`MediaInfo` 新增可选 `logo_language`，用户全局设置新增 `TMDB_LOCALE`；`GET /system/env` 排除 `VAPID_PRIVATE_KEY`，新增 `GET /message/webpush/public-key`。站点请求头去空白并返回明确错误、ColaPT 索引器、Fanart TV 回退、TMDB 语言选择和季目录/集偏移解析等修正都在后端内部。
- **TV 影响**：TV 只调用 `GET /mediaserver/latest`、`/mediaserver/playing`、`/mediaserver/exists`、`/mediaserver/play/{itemid}` 和 `/mediaserver/notexists`，这些路由在本版本没有改写；新增媒体服务器字段都是可选，旧 TV 解码不受影响。全局设置新增键不会被现有 `GlobalSettings` 当成必填，`logo_language` 只是详情可选字段。没有必须修。
- **门禁与候选**：单集试看的 `>= v3.2.10` 门禁已经实现，登记 v3.2.10 后旧版提示消失，入口行为不变；本轮不新增其它版本门禁。媒体服务器浏览、详情和进度回传与 TV 现有「最近添加/继续观看」窄路径不同，暂不跟进。
- **Web 配套**：Web v3.2.10 的卡片/设置视觉、插件版本历史、UGREEN 配置、媒体卡片入库状态和 WebPush 动态公钥都在 Web 或浏览器侧；TV 不加载 Web 资源，页面层不跟进。
- **必须修与候选**：必须修 = 无。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试；版本登记由 tvOS 27.2 Simulator 的 `SystemVersionInfoTests` 覆盖（见本节末）。

### v3.2.11 核对范围与边界

对照官方后端 [v3.2.10 → v3.2.11](https://github.com/jxxghp/MoviePilot/compare/v3.2.10...v3.2.11) 及各标签 `version.py` 指定的 Web [v3.2.10 → v3.2.11](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.10...v3.2.11)。后端基准提交 `36f88df7900fd0c3c8fed419767ef7c3d25c37f6`，目标提交 `b80965ef921534dc9a4e476c6a3a9a557111ba7c`（6 个提交，无合并；`version.py` 同步到 `v3.2.11`）；Web 基准提交 `88078c906bae09231ede02596a651afee7c5e59b`，目标提交 `fde4743b304367dd3ef60d7f0cfd5d1c50397e17`（9 个提交）。核对时点 2026-11-25。只新增目标精确版本 v3.2.11。

- **接口与契约**：`app/api/dependencies/auth.py` 的 `get_current_download_viewer` 改为允许超级用户或具备 `manage.downloading` 的用户查看全局下载；仅有 `search.resource` 或 `subscribe` 的用户可查看本人下载；其余用户返回 403。`GET /download/` 对非全局用户只返回自己发起的任务，`GET /history/download` 按同一权限规则收敛。`POST /message/web` 从仅超级用户改为任意激活用户，并绑定真实用户 ID；`GET /message/web` 仍只依赖 token，WebAgent/Web 聊天按实时用户权限收紧。`app/schemas` 无 diff，`/download/clients` 仍只依赖 `verify_token`。
- **TV 修复（必须修）**：TV 的下载任务页收到 `/download/` 的 403 后，原先按普通失败每 3 秒重试并提示「加载失败」，会被误读成 App 不支持下载监控。本轮在 `DownloadTaskViewModel` 增加 `supportsDownloadPermissionState`（起始 v3.2.11）和 403 识别：APIService 先用 `/user/current` 探测认证状态，只有探测成功、确认 token 仍有效，且 403 消息为官方 `用户权限不足` 时，才把 403 归为已确认的业务拒绝（`APIError.confirmedForbidden`）；门禁通过时保留「下载任务」入口，显示「当前账号无下载管理权限」，停止轮询；切走再切回只重试一次。探测失败、探测返回无法确认语义的 403，或其他 403（如反向代理/WAF 单独拦截 `/download/`）仍按普通失败重试。v3.2.10 及更早、版本缺失或无法解析时继续沿用原失败重试，不显示权限提示。`/history/download` 只被试看路径使用，而试看要求管理员，因此不需要额外门禁。
- **Web 配套**：Web v3.2.11 的 Agent 诊断入口、玻璃主题、工作台/发现页样式和超级用户命令限制都在 Web 侧；TV 独立实现，不加载 Web 资源。Agent 权限收紧不改变 TV 已用的接口。
- **必须修与候选**：必须修 = 下载 403 语义；已在本分支修复，并补上 `/user/current` 探测确认、官方 `用户权限不足` 文案匹配与“探测失败/反代 403 仍重试”的回归测试，本轮继续收口分类边界。无新增候选。
- **验证边界**：403 修复的验证是 tvOS 27.2 的 `DownloadTaskViewModelTests` 与 `SystemSessionBehaviorTests` 定向用例 0 失败；本轮登记只复核源码契约，未连真实后端。

### v3.2.12 核对范围与边界

对照官方后端 [v3.2.11 → v3.2.12](https://github.com/jxxghp/MoviePilot/compare/v3.2.11...v3.2.12) 及各标签 `version.py` 指定的 Web [v3.2.11 → v3.2.12](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.11...v3.2.12)。后端基准提交 `b80965ef921534dc9a4e476c6a3a9a557111ba7c`，目标提交 `505dc910119bf931aad1d473d65d121ac32fa059`（36 个提交，含 1 个合并提交；`version.py` 同步到 `v3.2.12`）；Web 基准提交 `fde4743b304367dd3ef60d7f0cfd5d1c50397e17`，目标提交 `4275a827932d5bc6890684e29d3485146fb62972`（9 个提交）。核对时点 2026-11-25。只新增目标精确版本 v3.2.12。

- **接口与契约**：数据库历史分页（`/history/download`、`/history/transfer`）、订阅历史和消息历史改用正整数校验，`page=0`、负数或非整数会在进入处理前返回 422；消息历史新增 `GET /message/history`，旧 `GET /message/web` 保留为同行为的兼容入口并切换为 `MessageHistoryItem` 响应。`CalendarSubscription` 新增可选 `start_episode`；订阅 `completed_episode` 的派生计算把起始集之前的集数计入完成，不改变字段类型和写回。下载新增非 TMDB 身份转 TMDB 与「已受理未确认」状态机，属于后端内部；整理新增名称/目标目录预览端点；站点默认 User-Agent、`@global` 自定义词和若干元数据解析修正均不改 TV 已用请求/响应形状。
- **TV 影响**：TV 的列表分页 page 从 1 开始，试看下载历史固定 `page=1`；但 `TransferHistoryViewModel` 在删除、批量删除、整理前校验和 AI 重做前用 `count=-1` 拉全表，v3.2.12 会直接返回 422。本轮已改为 `count=100` 的正数分页，只在分页中定位待操作记录，找到全部目标即停，不再按 `total` 拼接完整快照；空页、跨页 `total` 变化或重复记录都按未知变化拒绝，避免把请求期间变化的列表误当成一致快照。旧版本同样支持正数分页，因此不新增版本门禁。TV 不调用 `/subscribe/history` 和 `/message/*`，消息响应模型变化不影响现有页面。订阅 `completed_episode` 仍是可选展示字段，TV 按原值显示；订阅写回字段、下载请求和整理历史返回结构未变。`/transfer/name/preview` 是新增端点，TV 未调用。
- **Web 配套**：Web v3.2.12 的订阅/日历跳过集数、站点 User-Agent、发现页筛选、媒体卡片换行、插件市场分页、音乐自动对齐等改动集中在 Web 页面；TV 不使用 Web 资源，页面层不跟进。
- **必须修与候选**：必须修 = 整理记录 mutation 前校验的 `count=-1`（v3.2.12 起返回 422）；已在本分支修复并补目标命中即停、空页/总数变化回归测试。整理名称预览、消息历史和下载待确认状态机暂不进入 TV 路径。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试；分页修复由 tvOS 27.2 的 `TransferHistoryViewModelTests` 覆盖（含第二页目标、第一页命中即停、空页和总数变化），未做真实后端 422 探针。

### v3.2.13 核对范围与边界

对照官方后端 [v3.2.12 → v3.2.13](https://github.com/jxxghp/MoviePilot/compare/v3.2.12...v3.2.13) 及各标签 `version.py` 指定的 Web [v3.2.12 → v3.2.13](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.12...v3.2.13)。后端基准提交 `505dc910119bf931aad1d473d65d121ac32fa059`，目标提交 `0caa7fc3935d8b958a49b671bb06c4472f5f6e70`（7 个提交，无合并；`version.py` 同步到 `v3.2.13`）；Web 基准提交 `4275a827932d5bc6890684e29d3485146fb62972`，目标提交 `eb4ac5a9878b3875a31841fabb219b0a4949f02b`（1 个提交，仅版本号）。核对时点 2026-11-25。只新增目标精确版本 v3.2.13。

- **接口与契约**：`GET /mediaserver/stream-info` 的响应新增可选 `strm_url`，媒体源新增可选 `direct_url`，用于无内嵌凭据的 HTTP(S) STRM 直链；普通文件或需要代理鉴权的流仍返回 `None`，现有 `content_url` 和播放路径不变。下载批量读取种子时关闭仅解析集数场景的重试/告警，搜索在剩余缺集均未上映时释放已覆盖集，目录整理补累计字节数；这些都在后端下载、搜索和整理内部，不改变 TV 请求或返回字段。
- **TV 影响**：TV 不调用 `/mediaserver/stream-info`，现有应用内播放仍走 `/mediaserver/play/{itemid}` 和内容/字幕代理；新增字段不会被解码，旧路径不受影响。没有必须修，也没有新增版本门禁。
- **Web 配套**：Web v3.2.13 只有版本号提交，没有页面行为变化。
- **必须修与候选**：必须修 = 无。STRM 直链可作为后续播放优化候选，但本轮不接入。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试；未新增 TV 运行时代码。

**登记验证**：在 tvOS 27.2 Simulator 上运行 `python3 scripts/test-tvos.py --runtime 27.2 --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests`，`SystemVersionInfoTests` 10 个用例 0 失败。未运行 `--full` 三版本矩阵、未连真实后端、未做 UI 视觉验收。

### v3.2.14 核对范围与边界

对照官方后端 [v3.2.13 → v3.2.14](https://github.com/jxxghp/MoviePilot/compare/v3.2.13...v3.2.14) 及各标签 `version.py` 指定的 Web [v3.2.13 → v3.2.14](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.13...v3.2.14)。后端基准提交 `0caa7fc3935d8b958a49b671bb06c4472f5f6e70`，目标提交 `d644a9e904893f243d347fb266054636f68d321d`（31 个提交，含 2 个合并提交；`version.py` 同步到 `v3.2.14`）；Web 基准提交 `eb4ac5a9878b3875a31841fabb219b0a4949f02b`，目标提交 `98a71572f98858289459eabd37d543e73f9737d8`（8 个提交）。核对时点 2026-11-26。只新增目标精确版本 v3.2.14。

- **接口与契约**：媒体服务器新增 `/mediaserver/account-bindings`，`stream-info` 增加可选的播放路由、播放会话和进度同步字段，`/mediaserver/progress` 增加 `started` 会话事件，`/mediaserver/stream` 接受 HEAD；新增 `/danmaku/*` 匹配、评论、绑定和缓存接口。TV 不调用这些端点，且新增 JSON 字段均为可选。`app/api/endpoints/download.py`、`history.py`、`media.py`、`system.py`、`user.py`、`login.py` 的 Diff 为空；下载待确认按同一下载器实例匹配历史、一次性集数探测失败改为瞬时冷却、搜索跳过过期分页和 Piggo 链接解析均在后端内部完成，不改变 TV 的请求或成功响应。
- **订阅**：`POST/PUT /subscribe/` 对空白 `name` 和非法 `type` 增加明确校验，非法值返回 `success:false` 和中文错误，不再抛 500；TV 始终发送合法“电影/电视剧”类型，创建、编辑和错误展示路径不受影响，订阅 schema、媒体身份和写回契约未变。
- **TV 影响**：TV 现有应用内播放仍走 `/mediaserver/play/{itemid}`，该路由及其响应未变；`/mediaserver/latest`、`/playing`、`/exists`、`/notexists`、`/clients`、`/download*`、`/history/*`、`/subscribe*`、`/search/title` 和 `/system/global` 的 TV 已用字段未变。没有必须修，也没有新增版本门禁。
- **Web 配套**：Web v3.2.14 新增个人资料页媒体服务器账号绑定、插件独立联邦宿主、设置页 LLM 代理开关和移动端插件 SDK；这些页面 TV 不使用，不构成 TV 兼容问题。
- **必须修与候选**：必须修 = 无。弹幕播放列为功能候选并写入 `docs/frontend-update-todo.md`；媒体服务器账号绑定、实时会话/直连路由、插件宿主、插件版本/hash 和 LLM 代理开关暂不跟进。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试；未新增 TV 运行时代码。

**登记验证**：在 tvOS 27.2 Simulator 上运行 `python3 scripts/test-tvos.py --runtime 27.2 --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests`，`SystemVersionInfoTests` 10 个用例 0 失败。未运行 `--full` 三版本矩阵、未连真实后端、未做 UI 视觉验收。

### v3.2.15 → v3.3.0 核对范围与边界

对照官方后端 [v3.2.14 → v3.3.0](https://github.com/jxxghp/MoviePilot/compare/v3.2.14...v3.3.0) 及各标签 `version.py` 指定的 Web [v3.2.14 → v3.3.0](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.2.14...v3.3.0)。后端基准提交 `d644a9e904893f243d347fb266054636f68d321d`，目标提交 `22de9825a2f700e3fa56217eec10420a4675c6e7`（82 个提交）；区间内 v3.2.15、v3.2.16、v3.2.17、v3.2.18 四个正式版本的发布提交（`chore(release): publish ...`）都在目标提交历史内；四个标签的标签提交本身都是 `build(plugin-market): sync ...`，相对其父提交只改 `app/runtime/config.py` 的内嵌市场数据（父提交不一定是发布提交）；它们的发布提交都在目标提交历史内，因此一次源码核对同时登记这五个精确版本。Web 仓库有 `v3.2.14`–`v3.2.19` 的标签，本次按后端各标签 `version.py` 指定的区间整体核对，没有逐标签复现。Web 目标提交 `c630c799`（29 个提交）。核对时点 2026-12-03。

- **存储契约（本轮唯一必须修）**：`Storages` 配置改为多实例，返回项新增 `id`；`FileItem.storage`、`TransferDirectoryConf` 的 `storage`/`library_storage`、整理与转移历史接口的存储字段都接受实例 ID，旧类型别名等价于配置里的首个同类型实例（`app/application/storage.py` 的 `get_storage_id`）。TV 原来只按 `type` 选择和显示，同类型多实例时无法区分并静默落到首实例；本轮给 `StorageConf` 增加 `id` 与 `reference`，整理目标存储按实例引用提交，目的目录按「路径 + 存储实例」区分（同一路径挂在多个存储下时标题带存储名，切换存储会重新对齐路径），转移历史同时按 `id` 和 `type` 建显示名，跨存储时不再提供硬链接、软链接和引用链接（v3.3.0 以下仍会显示这些选项：旧后端跨存储同样只支持复制/移动，保留只是不改旧版 UI，提交时不会立刻被拒，而是在执行阶段失败，后台整理会先返回受理，失败要去转移历史里看）；历史重做按后端 `_resolve_manual_transfer_source_fileitems` 的规则取源存储（成功且方式含 `move` 的记录用 `dest_storage`），避免把同存储判成跨存储。
- **媒体服务器**：`/mediaserver/latest` 从 v3.2.16 起附带 `USER_STATE`，条目新增 `item_type`/`played`/`unplayed_count`（`percent` 字段更早就存在，但此前 `latest` 不返回）；`POST /mediaserver/played` 与版本感知播放章节同为 v3.2.16 起。v3.3.0 新增 `/mediaserver/chapter-image`，并把 `playing`/`library` 改为严格使用个人绑定令牌：已绑定但凭据失效时返回 403（`_browse_user_options`），未绑定仍按用户名回退。TV 不解析新增字段、也未实现账号绑定，所以「最近入库」请求与渲染不变；但 Web 绑定过期后 TV 的「继续观看」整行会进入失败态且无法在 TV 上自助恢复，这是 v3.3.0 的已知限制。
- **订阅与搜索**：端点未变；后端把界面短标签展开为等价正则，TV 发送的本来就是展开后的正则，`normalize_filter_pattern` 对已展开表达式原样返回，运行期匹配只是放宽了 HDR/SDR/DV 的词边界。`SubscriptionBatchStatus` 新增批次级拒绝统计，`SubscriptionActivityPage` 新增日期筛选标记，都是向后兼容的可选字段。
- **认证与其他**：`/login/access-token`、`/user/current` 未改；通行密钥改动集中在 `mfa.py`，TV 仍不支持 MFA/通行密钥。`/message/*` 收紧为按用户可见范围返回，TV 未调用消息接口。插件小组件、MCP 密钥、推送图标、音乐艺人规范名均无 TV 入口。
- **必须修与候选**：必须修 = 存储实例引用（本轮已修）。功能候选 =「媒体服务器条目的已播放状态」和「最近入库与继续观看的未看集数」写入 `docs/frontend-update-todo.md`，并把批次拒绝统计补进既有「资源搜索诊断面板」条目。章节缩略图、多来源评分、订阅活动日期筛选、MCP、通行密钥、音乐、推送、消息暂不跟进。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试。

**登记验证**：在 tvOS 27.2 Simulator 上运行 `python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests --only-testing MoviePilot-TV-Tests/ReorganizeViewModelTests --only-testing MoviePilot-TV-Tests/TransferHistoryViewModelTests --only-testing MoviePilot-TV-Tests/CompatibilityManifestTests --only-testing MoviePilot-TV-Tests/CompatibilityManifestServiceTests --only-testing MoviePilot-TV-Tests/AppUpdateTests --only-testing MoviePilot-TV-Tests/PermissionScopedLoadViewModelTests`，7 个套件共 134 个用例 0 失败（含随登记表推进需要同步改动的 App 更新与远端清单用例，以及整理目录按存储过滤的用例）。`--full` 在 tvOS 18.5 / 26.5 / 27.2 上各 2864 个用例 0 失败；未连真实后端、未做 UI 视觉验收。

### v3.3.0 → v3.3.1 核对范围与边界

对照官方后端 [v3.3.0 → v3.3.1](https://github.com/jxxghp/MoviePilot/compare/v3.3.0...v3.3.1) 及各标签 `version.py` 指定的 Web [v3.3.0 → v3.3.1](https://github.com/jxxghp/MoviePilot-Frontend/compare/v3.3.0...v3.3.1)。后端目标提交 `b7ceb95d48e3b3bb8f44b9f69d63cb1f0fdb3c74`（28 个提交），Web 目标提交 `3db5e9f6`（4 个提交）。核对时点 2026-12-06。

- **存储**：`StorageSnapshot` 两处修复——`from_payload` 的 ASCII 校验改为只对真实实例 ID 生效（`c286157b8`），`__init__` 在「非 ASCII 类型且缺少 id」时补确定性 legacy id（`c76323f56`）；`/system/setting/public/Storages` 的投影未变（v3.3.0 起已返回 `id`），TV 的实例引用契约不受影响，整理执行侧受益。
- **整理**：`transhandler` 在源清理前解析存储别名（`b32519dd6`），属后端执行细节；`content_variant` 成为一等语义（`ecc01f559`），影响 latest 版本清理与订阅入库同步，TV 不读取该字段。
- **媒体与搜索**：`/media/status` 在来源未入库时用已有 TMDB 关系回查（TV 未调用该端点）；`MetaInfo` 新增可选 `content_variant`。区间其余提交为订阅 RSS、识别、搜索、站点缓存、数据库与转移历史的内部修复（含「失败且无目标记录允许删除」这类放宽），`app/api`、`app/schemas` 的改动只涉及 `media.py`、`system.py`、`context.py`、`event.py`、`exports.py`、`types.py`，TV 的请求与返回字段未变。
- **设置**：`APP_RESOURCE_SEARCH_ENABLE`（默认 true）加在 `GET /system/global/user` 的白名单（`get_user_global_setting`），不是 `/system/global`；TV 两个端点都读，新增键是可选字段。
- **Web 配套**：v3.3.1 的 4 个 Web 提交（手动复核面板重做、资源页返回保留结果、MediaCard 状态查询、下载器 Windows 路径）都没有 TV 对应页面，不构成兼容问题。
- **必须修与候选**：必须修 = 无。功能候选 =「资源搜索总开关」写入 `docs/frontend-update-todo.md`（按 `>= v3.3.1` 门禁）。人工复核面板、音乐身份事件、内容变体暂不跟进。
- **验证边界**：契约部分为源码对照，未运行真实后端兼容测试。

**登记验证**：在 tvOS 27.2 Simulator 上运行 `scripts/test-tvos.py --runtime 27.2 --only-testing MoviePilot-TV-Tests/SystemVersionInfoTests --only-testing MoviePilot-TV-Tests/AppUpdateTests --only-testing MoviePilot-TV-Tests/CompatibilityManifestTests --only-testing MoviePilot-TV-Tests/CompatibilityManifestServiceTests --only-testing MoviePilot-TV-Tests/ReorganizeViewModelTests --only-testing MoviePilot-TV-Tests/EpisodePlaybackTests`，6 个套件共 103 个用例 0 失败。本轮按用户要求直接推送，未运行 `--full` 三版本矩阵；未连真实后端、未做 UI 视觉验收。

### v3.3.1 → v3.3.2 核对范围与边界

对照官方后端 [b7ceb95d4...v3.3.2](https://github.com/jxxghp/MoviePilot/compare/b7ceb95d4...v3.3.2)（自首次登记提交起的实际范围，203 个提交；其中 `v3.3.1` 标签前移区间 198 个提交、114 个合并）及 Web [3db5e9f6...dca773e3](https://github.com/jxxghp/MoviePilot-Frontend/compare/3db5e9f6...dca773e3)（18 个提交）。后端目标提交 `44f966f8e2ce125f21e26b68ea8e7156603bf91f`，Web 起点 `3db5e9f6aa41da5e13ca8267371196732e0ab6aa`、目标提交 `dca773e386c7697beb4384769ff57109666c2021`。核对时点 2026-12-08。

- **认证与权限**：新增通知渠道/连接/凭据/规则与授权批量接口（`/notification/channels/*`、`/authorization/batch`）。订阅归属改为后端按 `owner_identity` 核对，新增 `GET /subscribe/ownership/accounts` 与 `PUT /subscribe/ownership/{kind}/{record_id}`；迁移 `62c91ad8b057` 只把用户名能唯一映射到单个本地账号的旧记录回填，回填不上的旧订阅对非管理员暂不可见，直到管理员在 Web 确认归属。TV 不调用消息、通知、授权和归属确认接口；订阅列表路径与字段未变，新增的 `ownership_pending`/`ownership_revision` 是可选响应字段，TV 模型未声明，解码时忽略。非管理员历史订阅暂时不可见与 Web 行为一致，按上游设计接受。
- **订阅写回**：`ownership_pending`/`ownership_revision` 列入 `PUBLIC_WRITE_EXCLUDED_FIELDS`，公共创建/更新接口不接受写入；TV 的 `SubscriptionWriteDTO` 不发送这两个字段，`PUT /subscribe/` 请求体新增字段为可选。
- **整理与存储**：`/transfer/queue` 形状未变；新增 `DELETE /transfer/queue/all`，`GET /transfer/queue/page` 增加可选 `pending_total`（`TransferQueuePageData`）；TV 仍只用 `/transfer/queue` 的既有字段，未跟进批量停止。
- **媒体与设置**：`MediaServerItemDetail` 新增可选 `part_count`/`parts`（TV 不调用该详情接口）；`MUSIC_ENABLE` 关闭后 `/media/source`、`/recommend/source`、`/mediaserver/library` 过滤音乐类型，TV 只取影视来源；`/system/setting/Notifications` 改走渠道配置兼容层，TV 读取的 `public/*`、`MediaServers`、`UserFilterRuleGroups` 等设置未变。WebPush 订阅请求体由 `Subscription` 改为 `WebPushSubscription`/`WebPushKeys`，TV 不调用 `/message/*`。
- **Web 配套**：v3.3.2 的 18 个 Web 提交包括渠道设置与通知规则重构、音乐总开关、深色主题、整理队列“全部停止”、订阅活动日期显示修正和订阅归属确认弹窗；这些页面没有 TV 对应入口。Web 普通账号同样按 `ownership_pending` 过滤，归属确认由管理员在 Web 完成。
- **必须修与候选**：必须修 = 无。功能候选 = 无新增必跟项；新增能力均为 Web/管理员侧或后端内部，TV 现有入口不变。
- **`compatibility.json`**：追加到 `0.100.0` 段。`v0.100.0` 标签（`d704b7a1`）存在，该段原本已包含 `v3.3.1`；对照标签源码，`v0.100.0` 的订阅写回、`/transfer/queue`、媒体服务器等 TV 生产代码没有为 v3.3.2 改动过（标签之后只有播放器、设置文案与 v3.3.1 登记等无关提交），发布版不依赖本轮未发布的 TV 改动。
- **验证边界**：契约部分为源码与 OpenAPI 对照；`UpstreamContractSnapshotTests` 对 v3.3.2 快照报 0 failure、8 条 `newWritableField`（全部是归属字段，已按“TV 不声明、后端禁止公共写入”裁决）、20 条覆盖缺口、239 条信息；未运行真实后端兼容测试，未做 UI 视觉验收。

**登记验证**：`python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf` 执行 3063 个用例、1 个跳过、0 失败（跳过的是未提供 `MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT` 的上游快照用例；契约检查已用 v3.3.2 快照单独跑过）；未连真实后端、未做 UI 视觉验收。

### v3.3.2 → v3.3.3 核对范围与边界

对照官方后端 [44f966f8e...v3.3.3](https://github.com/jxxghp/MoviePilot/compare/44f966f8e...v3.3.3)（34 个提交，含 7 个合并；其中 `v3.3.2` 标签前移区间 10 个提交、2 个合并）及 Web [dca773e3...678e79b0](https://github.com/jxxghp/MoviePilot-Frontend/compare/dca773e3...678e79b0)（3 个提交）。后端目标提交 `50a780670081f9341c16c2f5d1aaa85ca328a1c1`，Web 起点 `dca773e386c7697beb4384769ff57109666c2021`、目标提交 `678e79b074d72b2ed6bd8d493bdc6b9381a64355`。核对时点 2026-12-11。

- **认证与权限**：登录、`/user/current`、权限字段和错误文案零变化（`app/api/endpoints/login.py`、`user.py` 在区间内无提交）。`/download/` 的可见范围逻辑未改，但本人任务匹配从下载器标签换成内部绑定表（见下条）。
- **下载任务归属**：`app/application/download/tasks.py` 改为从新表 `downloadtask`（迁移 `9b7a2e4c6d81`）按 `owner_identity` + 下载器 + Hash 判定归属，不再往下载器写 `mp-task-` 标签；无 `manage.downloading` 的用户只看到本人提交的任务，判据从标签变为内部表，响应结构与字段未变。TV 下载列表只解码 `hash`/`title`/`state`/`progress`/`media` 等既有字段，不读标签、不推断归属，继续沿用。迁移只回填最近一次明确新建的归属，重复执行不重放旧历史；旧版带 `task_reference` 的历史继续有效。
- **订阅与分享图片**：`GET /subscribe/shares` 与 `GET /subscribe/popular` 返回的 `poster`/`backdrop` 改为按当前实例 `TMDB_IMAGE_DOMAIN` 归一（仅改写 `image.tmdb.org`/`images.tmdb.org` 主机，其它来源原样返回）。TV 取到完整 URL 后由 `displayImageURL` 处理：开启图片缓存时统一走后端 `/system/cache/image`，未开启时保留原样，因此改为实例域名后仍可显示；TV 只是展示，不依赖主机名做判断。字段名、类型、分页与响应包裹均未变。
- **站点与音乐开关**：新增 `MUSIC_SITE_ACCESS_ENABLE`，关闭 `MUSIC_ENABLE` 后仍可保留纯音乐站点访问（签到、账号状态刷新）。`/site/`、`/site/rss` 的权限与返回结构未变；TV 的站点列表、订阅站点选择不受影响，TV 也不读这个新设置。
- **通知与消息**：新增 `/system/img/{proxy}/{token}` 通知图片中转（群晖 Chat 限时凭证），Telegram 持久通知连接阶段失败重试，任务结果投递失败改为每类每天提示一次。TV 不调用 `/message/*`、通知渠道和图片中转接口；`/system/img/0`、`/system/img/1`、`/system/cache/image` 三个 TV 在用的图片路径行为未变。
- **依赖与内部结构**：`orjson==3.12.0` 换成 `meteorjson[orjson]==3.13.0`（保留 `import orjson` 兼容导入），`app/doctor/dependencies.py` 增加一条探测；Emby 剧集搜索改为按已配置用户查 `emby/Users/{user}/Items`；torrent 候选索引缓存复用、无年份续集别名匹配、TMDB 年份回退不缓存等均为订阅/搜索内部性能与正确性修复。均不影响 TV 已用 HTTP 契约。
- **Web 配套**：3 个 Web 提交为群晖连接「查看详情」开关、音乐关闭时保留站点访问的设置项与三语文案、以及版本号升到 3.3.3；都是设置页能力，无 TV 对应入口。
- **必须修与候选**：必须修 = 无。功能候选 = 无；下载归属、音乐站点访问、通知图片中转都是后端内部或 Web 管理侧能力，TV 现有入口不变。
- **`compatibility.json`**：追加到 `0.100.0` 段。`v0.100.0` 标签（`d704b7a1`）存在，该段原本已包含 `v3.3.2`；对照标签源码，那版 TV 的下载列表只解码既有字段、不读下载器标签，站点与订阅分享请求也未变，兼容 `44f966f8e` 到 `v3.3.3` 的完整区间，不依赖本轮之后未发布的 TV 改动。
- **验证边界**：OpenAPI 对照为 `44f966f8e`（`v3.3.2` 首次登记提交，`--tag v3.3.2` 重新生成）→ `v3.3.3`，新增 1 条路径（`/api/v1/system/img/{proxy}/{token}`），schema 结构零变化，无删路径、无删 schema、顶层 `security` 未变；契约检查 0 failure、0 条待审查、18 条覆盖缺口、240 条信息。上一轮的紧凑基线漏掉了 `SubscriptionOwnerAccount.additionalProperties`，直接用它比对会多报 1 条 schema 变化；本轮已用重新生成的 v3.3.3 快照替换，基线不再带这份偏差。未运行真实后端兼容测试，未做 UI 视觉验收。

### v3.3.3 → v3.3.4 核对范围与边界

对照官方后端 [50a78067...v3.3.4](https://github.com/jxxghp/MoviePilot/compare/50a78067...v3.3.4)（69 个提交，含 16 个合并）及 Web [678e79b0...9170b375](https://github.com/jxxghp/MoviePilot-Frontend/compare/678e79b0...9170b375)（31 个提交）。后端目标提交 `a8fabea877b0035b702809347a6973367e953eed`，Web 起点 `678e79b074d72b2ed6bd8d493bdc6b9381a64355`、目标提交 `9170b3752da5d2288a4ffd22eb4ff78f95f9d4a9`。核对时点 2026-12-15。`v3.3.3` 未被上游前移，反向区间 `v3.3.4..50a78067` 只有一个 `build(plugin-market)` 快照提交。

- **单集 ID（`MediaEpisode.id`）**：上游 `e9f6e44fd` 把 `MediaEpisode.id` 从 `Optional[int]` 放宽为 `Optional[int | "tt…"]`，让 IMDb 来源的单集 ID 不再被 response_model 丢掉。出现位置只有 `MediaSeason.episodes[].id`、`MediaInfo.next_episode_to_air.id`、`MediaInfo.episode_groups[].episodes[].id`，TV 的 `TmdbSeason`（`Models.swift:215-261`）只声明 7 个字段、不含 `episodes`，另两处全仓零引用；集列表与按集播放走 `GET /tmdb/{tmdbid}/{season}` 的 `TmdbEpisode`，其 `id` 本次未改（仍 `Optional[int]`）且 TV 用 `try?` 容错解码。写回经 `rawPayload` 原样往返，不重编码 `episodes`。`CalendarSubscription` 新增的 `media_source`/`media_id` 属纯新增可选字段，它唯一的持有者 `GET /subscribe/calendar` TV 从未调用（`TVAPIContract.swift` 目录、`dynamicFamilies`、全部 Swift 源码三处均无）。
- **通知模板与 Agent**：`6e40cfc31`（带 `!` 的破坏性变更）把 `NotificationTemplates` 从字符串模板改为 `title/text/rich_message` 对象，保存必须携带 `expected_revision`，并新增 `/system/notification/template/{type}/context(/options)`、`/preview`、`/test` 四个超管端点；`POST /system/setting/{key}` 的 200 响应由 `Response[None]` 放宽为 `Response[JsonObject]`。TV 只 `GET /system/setting/{key}`、从不 POST（`makeRequest` 默认 GET，`setSetting/updateSetting/saveSetting` 全仓零命中），也不读 `NotificationTemplates`，`get_setting` 本身区间内未改。Agent 侧 `cd15d724d`/`1b025fd42` 新增 `/message/agent/history-capabilities`、`/message/agent/sessions/prepare`，并将既有 `/message/agent/*` 的请求体退成无类型 `Payload`、响应改联合类型；TV 无任何 `/message/*` 调用。删掉的 10 个 schema 名里，`ActionPosition`/`ActionRetry`/`WorkflowExecutionConfig` 是 `extra="allow"` 导致的 `-Input`/`-Output` 拆分（属性逐字相同），其余是 Agent 请求/响应模型改名，TV 也不调用 `/workflow/*`。
- **音乐站点与 `search_interval`**：`9a746a631`/`680d8cc5e` 新增 `MusicIndexerSites`/`MusicRssSites` 与 `GET /site/rss` 可选 `media_type`。TV 固定请求 `/site/rss` 不带该参数，走的仍是基线分支（`RssSites` + `is_active=None`；`app/db/oper/site.py` 区间零改动，`is_active=None` 不加启用过滤），`Site` 只声明 7 个字段。`8eef8a303` 让 `POST /subscribe/` 在省略 `search_interval` 时不再写 NULL、改按识别出的媒体类型继承 `Default{Tv,Movie,Music}SubscribeConfig.search_interval`；TV 的 `SubscribeRequest` 本就不含该字段（键不出现），配套 Web 的新建订阅同样不发，两端行为一致，且 TV 无该字段的编辑入口。
- **存储、下载与媒体流**：`00a7938da` 给 `POST /storage/list` 加可选 `case_sensitive`（默认 false，与旧 `re.IGNORECASE` 等价），docstring 所称的「先匹配再分页」经逐行比对在 v3.3.3 就已成立（`_list_files` 语句顺序未动、`response.py` 区间零 diff），TV 不调用该端点。`0eddc5835` 在目标季分集未知时不再判「已全部入库」，TV 的 `/mediaserver/notexists` 在常见场景响应不变（仍 `[]`），少报缺集的场景配套 Web 表现完全相同。`706a2e3e6`/`2ee6976b7` 在断线时确定性释放媒体流与 SSE 迭代器，但 `build_sse_response` 只服务 `/message/agent/*`、`/openai/*`、`/anthropic/*`（TV 都不用），TV 的四个搜索流与进度流是 `search.py`/`system.py` 里手写的 `StreamingResponse`，`search.py` 区间零 diff，帧格式与终止时机未变。`0c03e38b9` 让 `use_cache` 为假时不写磁盘缓存（TV 发 `/system/img/0` 从不带 `cache=true`，响应字节不变）；`8fb9b8584` 修正 Jellyfin 合集分类与计数，TV 不调用 `/mediaserver/library`。
- **订阅季号推断**：`8f230eca`/`41a71fa6` 让电视剧在调用方未给 `season` 时按季首播年推断，并在跨来源转 TMDB 年份不符时拒绝转换。TV 对电视剧从不发 `season: nil`（`canDirectlySubscribe` 排除电视剧，分季页 `prepareSubscription(seasonNumber:)` 传必填 `Int`，试看 `season: Int` 非可选），配套 Web 同样逐季显式传季号。
- **Web 配套**：31 个 Web 提交集中在通知模板编辑器与预览、Agent 历史恢复、音乐站点配置、日历卡片跳详情、用户管理卡片与错误页改版；TV 没有管理端设置编辑、Agent 对话、订阅日历页与音乐订阅链，属既有产品边界。
- **必须修与候选**：必须修 = 无。功能候选 = 无新增必跟项；Agent 历史、通知模板、音乐站点、日历卡片跳转都是 Web/管理端能力或 TV 明确不做的音乐链。
- **`compatibility.json`**：追加到 `0.100.1` 段。`v0.100.1` 标签（`a701d46f`）存在，该段原本已包含 `v3.3.0`–`v3.3.3`；对照标签源码，那版 TV 的订阅写回、站点/订阅列表、搜索 SSE、媒体服务器与图片路径都没有为 v3.3.4 改动过，兼容 `50a78067` 到 `v3.3.4` 的完整区间，不依赖本轮之后的 TV 改动。
- **验证边界**：OpenAPI 对照为 `50a78067`（`v3.3.3` 登记提交）→ `v3.3.4`，新增 6 条路径、47 个 schema、删 10 个 schema 名、10 个 schema 结构变化、8 个操作变化，无删路径，`securitySchemes` 与顶层 `security` 未变；契约检查 345 failure（全部来自 `MediaEpisode.id` 联合类型）、1 条待审查（`/site/rss` 新增可选 `media_type`）、21 条覆盖缺口、244 条信息，已逐项交独立子代理审批，11 项全部 `APPROVAL: PASS`。未运行真实后端兼容测试，未做 UI 视觉验收。

### v3.3.4 → v3.3.5 核对范围与边界

对照官方后端 [a8fabea8...v3.3.5](https://github.com/jxxghp/MoviePilot/compare/a8fabea8...v3.3.5)（14 个提交，含 2 个合并）及 Web [9170b375...1f79b1bf](https://github.com/jxxghp/MoviePilot-Frontend/compare/9170b375...1f79b1bf)（6 个提交）。后端目标提交 `82e42ff179ebdc5d5f34583d987326c0de087630`，Web 起点 `9170b3752da5d2288a4ffd22eb4ff78f95f9d4a9`。Web 的 `v3.3.5` 标签从 `f0335fe2` 前移至 `1f79b1bf8ab145ed9186f2c3efb2c9ebe354d90b`。核对时点 2026-12-18。后端 `v3.3.4` 未被上游前移，反向区间 `v3.3.5..a8fabea8` 只有一个 `build(plugin-market)` 快照提交。

- **REST 操作按网页功能权限校验**（`a62d26666`，PR #7884）。`require_web_operation`、`require_web_operation_async` 和 `require_operation_token` 按操作表校验权限，功能键缺省时继承分类。资源搜索和字幕搜索要求 `search.resource`，添加下载要求 `search.resource` 或 `subscribe`，管理下载要求 `manage.downloading`。`/download/clients` 和 `/download/paths` 从只验 token 收紧为要求 `search.resource`、`subscribe` 或 `manage.downloading`，前者也接受 `manage.site` 或 `manage.workflow`。整理历史、队列和名称查询要求 `manage.history`。手动整理按 `logid` 或 `logids` 重整历史时要求 `manage.history`，直接整理文件时要求 `manage.filemanager`。TV 通过 `AccessPolicy` 的 `canSearchResources`、`canAddDownload`、`canManageDownloads`、`canViewHistory` 和 `canTransfer(fromHistory:)` 控制入口和操作；应用内播放（含 `EpisodeResolver` 单集匹配读取 `/history/transfer`）当前仅对超管开放，不受该收紧影响。TV 未调用 `storage.*`、`/media/scrape`、`/workflow/*`、`/mediaserver/stream-ticket`、`/search/last` 和 `/search/recommend`。
- **站点列表按用途区分范围**，`/site/` 允许 `search.resource`、`subscribe` 或 `manage.site`，`/site/media/{media_type}` 允许 `manage.site` 或 `search.resource`，`/site/rss` 要求 `manage.site`、`subscribe` 或 `manage.workflow`。三个端点都能返回完整站点或精简的 `SiteOption {id, name, is_active}`，TV 的 `Site` 可以解码两者。无 `manage.site` 的普通账号通过 `/site/` 只取得启用站点。只有权限和响应内容都能证明返回了完整配置时，`AccessPolicy.searchSiteRange` 才允许按新列表裁剪选择。普通 `/site/rss` 仍按 `RssSites` 限制范围，可能包含停用站点，订阅编辑只展示启用项。
- **搜索响应去掉 `site_cookie`（`a62d26666`）**：搜索结果、字幕结果、SSE 事件与 `/search/last/context` 不再返回 `site_cookie`。TV 的 `TorrentInfo`/`SubtitleInfo` 均用可选字段（`decodeIfPresent`），只在添加下载/下载字幕时原样透传，为 nil 时省略该键；后端下载链按站点配置自行补 Cookie（`_with_site_credentials`、`_prepare_subtitle_download` 在 v3.3.4 已存在），TV 不用它做判断或取资源。配套 Web 同样只透传。
- **自动整理保留下载用户名**（[`b6277df38`](https://github.com/jxxghp/MoviePilot/pull/7892)）。即使已预载媒体信息，整理任务也会从下载历史补齐用户名，供入库通知使用。TV 试看用的 `/transfer/queue` 和 `/history/transfer` 仍不返回下载用户。`/history/download` 和 `/download/` 原有的 `username` 仍为可选字段。管理员可见全局下载，实时列表按 hash 取最新历史补充用户名，无法据此确定共享季包中每一集的提交人。已把[单集试看区分本次提交和已有下载](frontend-update-todo.md#单集试看区分本次提交和已有下载)列为功能候选。
- **其他变动**涉及通知渠道连接表单 `ChannelConnectionForm` 新增可选 `configured_fields`，以及 `ScrapingPolicy.normalize` 把历史 `always` 归一为 `overwrite`。TV 不调用 `/message/*` 与通知渠道接口，也不读刮削策略。`MediaEpisode`、订阅、媒体服务器、图片代理、登录与 `/user/current`、SSE 帧格式均无变化。通知模板变量、Agent 上传续聊、qqbot 网关重连都在 TV 调用链之外。
- **配套 Web** 的 6 个提交涉及通知渠道密钥状态提示、前端版本号更新、全站字号适配、Agent 历史会话恢复、插件市场筛选搜索和 QQ 群聊上下文开关。搜索和订阅编辑的站点请求未变，未发现需要新增的 TV 功能候选。
- **TV 的资源和字幕搜索** 从 v3.3.5 起使用 `/site/`，纯搜索账号访问 `/site/rss` 会收到 403。已确认旧版且无管理权限时沿用 `/site/rss`。同一凭据下刷新版本暂时失败时保留上次的站点来源。当前凭据下尚未核实版本时，`AccessPolicy.searchSiteSource` 先选 `/site/`，只有请求通道核实的业务 403 或 v2.15.6 的 400“用户权限不足”才允许回退到 `/site/rss`。凭据核验失败、超时、限流、服务端错误和解码失败均保留原错误。订阅站点子集不能代表全部启用站点，版本或账号待核实时也不裁剪已保存的站点选择。
- **`compatibility.json`**：**未追加** v3.3.5 到 `0.100.1` 段。已发布标签 `v0.100.1`（`a701d46f`）只解析 4 个分类级权限键（`UserPermissions.swift`），站点列表只在 `canAccess(.manage)` 时走 `/site/`、否则走 `/site/rss`；v3.3.5 收紧 `site.rss` 后，只有 `search` 权限的非管理员账号会 403，而本轮 `searchSiteSource` 修复只在未发布分支，等下一版 TV 发布后再追加。
- **验证边界**：OpenAPI 对照为 `a8fabea8`（`v3.3.4` 登记提交）→ `v3.3.5`，路径数 474 不变，新增 2 个 schema（`SiteOption`、`Response_List_Union_SiteOption__Site___`）、移除 1 个（`Response_List_Site__`）、2 个 schema 结构变化（`ChannelConnectionForm` 新增可选 `configured_fields` 是真实变化；`SubscriptionOwnerAccount` 是生成环境偏差，重新生成的 v3.3.4 快照同样没有 `additionalProperties: false`）、3 个操作变化（`/site/`、`/site/media/{media_type}`、`/site/rss`），无删路径，顶层 `security` 与 `securitySchemes` 未变；契约检查 4 failure（全部是 `/site/`、`/site/rss` 的联合响应无法比对，已核实 `[Site]` 两侧分支均可解码）、0 review、19 条覆盖缺口、248 条信息，已交独立子代理逐项审批：REST 权限 PASS、`site_cookie` PASS、站点联合响应 BLOCK（触发上述 `searchSiteSource` 修复）。未运行真实后端兼容测试，未做 UI 视觉验收。

### v3.3.5 → v3.3.6 核对范围与边界

对照官方后端 [82e42ff...v3.3.6](https://github.com/jxxghp/MoviePilot/compare/82e42ff179ebdc5d5f34583d987326c0de087630...359f112a7741a30a927db1d2075f01ed7aa6e663)（44 个提交，含 3 个合并）及 Web [1f79b1bf...a2e4487c](https://github.com/jxxghp/MoviePilot-Frontend/compare/1f79b1bf8ab145ed9186f2c3efb2c9ebe354d90b...a2e4487c0fad3843e694452b77012a22bfd320b7)（6 个提交）。后端目标提交 `359f112a7741a30a927db1d2075f01ed7aa6e663`，Web 起点 `1f79b1bf8ab145ed9186f2c3efb2c9ebe354d90b`。核对时点 2026-12-18。后端 `v3.3.5` 未被上游前移，反向区间 `v3.3.6..82e42ff` 只有该标签的 `build(plugin-market)` 快照提交，核对起点仍是 `82e42ff`。

- **TMDB 剧集组合并**（`81db2aaba`，PR #7922）。`GET /tmdb/{tmdbid}/{season}?episode_group=...` 把同一 `order` 的多条单集合并为一个逻辑集，`episode_number` 重排 1..N，`id` 取首条原单集，`name` 用 ` / ` 连接、`overview` 用空行连接、`runtime` 累加、`air_date` 取最早、`still_path` 取第一条；没有 int `order` 的组仍按旧方式编号。`GET /media/group/seasons/{group_id}` 的 `episode_count` 同步变成合并后条数。TV 的 `TmdbEpisode` 只取 `id`/`episode_number`/`season_number` 等既有字段，字段集合与类型未变；合并后集号仍然唯一，`EpisodeMatching` 的 `episodeNumber` 索引和 `id` 作为播放身份的假设继续成立。Web 的集列表和已入库判断用同一请求、同一字段，表现一致。**用户可见差异**：同一逻辑集里第二个原单集不再有独立行，已整理文件按新编号会前移；这是上游修正重复行的数据语义变化，Web 同样如此，TV 不需要改代码或加门禁，也无法单方面补回。
- **媒体分类关键词**（`f3f8007ae`）。`MediaInfo` 与 `ClassificationMediaFacts` 新增可选 `keywords`，TMDB/Douban/Bangumi/AniList 投影统一成去重字符串列表。TV 的 `MediaInfo` 按 `CodingKeys` 逐字段解码，未知键忽略，同时在 `rawPayload` 保留原始 JSON 并在写回时带回，`/mediaserver/notexists`、订阅写回等路径不会丢字段或变形；TV 不展示标签，也不参与后端分类规则计算。
- **非法媒体类型改 400**（`4ae491555`）。`/media/{media_id}`、`/search/*`、`/site/resource/{site_id}`、`/tmdb/*/similar|recommend|credits`、`/douban/*` 的非法 `type_name`/`mtype` 从 500 改为 400“不支持的媒体类型”，合法取值集合不变。TV 的 `type_name`/`mtype` 都来自 `电影`/`电视剧` 或后端回包，正常路径不触发；只有客户端自己构造非法类型时少一次按 5xx 的重试。
- **批量重做历史还原季集**（`82e6985bc`）。`POST /transfer/manual` 在 `logids` + `from_history=true` 时额外还原 `season`/`episode_detail`，单条历史对 `S01-S02` 之类文本不再抛 500。TV 的整理面板虽然提供“复用历史识别信息”开关，但批量重做会把多选历史拆成每条 `logid` 一个请求，不发送 `logids`，因此只走未被新增批量逻辑覆盖的单条还原分支；合法季集文本的结果与 v3.3.5 相同，请求与响应形状未变。
- **站点响应时间口径**（`b11b68007`）。`/site/` 的 `seconds` 改为按截断后条数求平均。TV 的 `Site` 不读 `seconds`，站点列表和搜索站点选择不受影响。
- **投影年份回退**（`147535bd1`）。TMDB→豆瓣匹配在季没有 `air_date` 时回退 `first_air_date`。TV 的 `/media/mapping/match` 方向是“非 TMDB → TMDB”，不经过被改函数；即便经过，也只是年份由缺失变可用。
- **种子缓存与候选索引**（`061917c19`、`0b9fccc43`、`4ad345ecf`、`694ec15bc`）。种子缓存改按站点 zlib 压缩，订阅候选索引按站点缓存，并把标题兜底限制为“没有任何身份”的候选。`/subscribe/*`、`/subscribe/execution/*` 接口文件本区间零改动，TV 只读取搜索/批次结果，不感知缓存格式；带身份但与订阅不符的候选不再参与标题兜底，Web 与 TV 拿到同一结果。
- **订阅轮次清理**（`b169895e3`）。`DATA_CLEANUP_ENABLE` 打开时按终态滚动删除旧订阅轮次，默认关闭，且保留仍有未终止搜索任务的轮次。TV 轮询的是刚创建的批次，默认不受影响。
- **媒体服务器首字母索引**（`89749914e`）。新增 `GET /mediaserver/browse/index`，`MediaServerBrowsePage` 增可选 `next_start_index`，`RefreshMediaItem` 增可选 `season`/`episode`。TV 不使用 `/mediaserver/browse*`，现有 `/mediaserver/latest|playing|exists|notexists|play` 未变；已把字母索引补进[媒体服务器流式播放与搜索](frontend-update-todo.md#媒体服务器流式播放与搜索)候选。
- **通知模板与渠道**（`5dcd27fe7`、`d2740d03b`、`5dd9538fe` 及 Web `8ce4342e`）。`ContentType` 不再作为模板端点参数 schema，改由 `NotificationTemplateKey` 字符串接收并支持 `pluginMessage:<插件ID>`；新增插件类型目录和鸿蒙 AppPush。TV 没有 `/system/notification/template/*`、`/notification/*` 目录或模型，后续也不会因枚举删除受影响。TV 本地提示条与这些接口无关。
- **订阅日历数字发行日**（`a3b643811`）。`/subscribe/calendar` 的电影日期优先取 `release_dates` 中 `type=4` 的最早日期，缺失才回退 `release_date`；字段与响应模型未变。TV 不调用该端点，已在[订阅日历与特殊季显示](frontend-update-todo.md#订阅日历与特殊季显示)补充口径变化。
- **其他内部修正**涉及 Jellyfin 多版本刷新、NFO 写入后刷新媒体服务器、音乐默认分类、整理成功通知聚合、重命名模板 Jinja 沙箱、Agent/MCP/QQ/AppPush、数据库维护与插件市场快照。它们只改变后台动作或 TV 不调用的通道；TV 的整理记录、媒体服务器回包、登录与权限没有变化。
- **配套 Web** 的 6 个提交全部是通知模板/插件类型编辑、QQ 定时任务结果开关与 Agent 历史面板，没有 discover、订阅、整理或播放页面改动，不存在“Web 改了用法而 TV 没跟”的入口差异。
- **`compatibility.json`**：**未追加** v3.3.6。已发布的 `v0.100.1` 段本来就没有 v3.3.5；该版 TV 仍按 `canAccess(.manage)` 选择 `/site/` 或 `/site/rss`，v3.3.5 收紧 `site.rss` 后只有 `search` 权限的非管理员账号会 403，而对应的 `searchSiteSource` 修复只在未发布的 `develop`。v3.3.6 没有改变站点权限语义，不能把已发布版标成兼容；等包含该修复的 TV 版本发布后再追加。
- **验证边界**：OpenAPI 对照为 `82e42ff`（`v3.3.5` 登记提交）→ `v3.3.6`，路径数 474 → 478，新增 4 条路径（`/mcp/audit`、`/mediaserver/browse/index`、`/notification/app/harmony`、`/system/notification/template/plugin/types`）、新增 11 个 schema、移除 `ContentType`、8 个 schema 结构变化（A01 `keywords` 与 A02 模板键、A03 browse、A04 CookieData 等）、4 个操作变化，无删路径，顶层 `security` 与 `securitySchemes` 未变；契约检查 0 failure、38 review（全部是 `MediaInfo` 系响应新增可选 `keywords`）、21 条覆盖缺口、250 条信息，已交独立子代理逐项审批：A01–A05 全部 PASS；独立行为审查 11 个 B 项全部 PASS。未运行真实后端兼容测试，未做 UI 视觉验收。

### v3.3.6 → v3.3.7 核对范围与边界

对照官方后端 [359f112a...v3.3.7](https://github.com/jxxghp/MoviePilot/compare/359f112a7741a30a927db1d2075f01ed7aa6e663...85082f966d397984b6c0925b81ba8751efe96ad8)（13 个提交，无合并）及 Web [a2e4487c...ae0046d6](https://github.com/jxxghp/MoviePilot-Frontend/compare/a2e4487c0fad3843e694452b77012a22bfd320b7...ae0046d696bda24ff82a3b1295ed3b31aa0474d2)（4 个提交）。后端目标提交 `85082f966d397984b6c0925b81ba8751efe96ad8`，Web 起点 `a2e4487c0fad3843e694452b77012a22bfd320b7`。核对时点 2026-12-18。

- **整理历史集数规则**（`96b9c249d`）。手动整理把 `episode_format`/`episode_detail`/`episode_offset`/`episode_part` 落库，`TransferHistory` 输入输出各新增同名可空字段；`from_history` 复用时优先按历史规则还原，历史没有这些字段才回退 `seasons`/`episodes` 解析。TV 的整理面板走单 `logid` 路径并调用同一还原函数，只有“历史由 v3.3.7+ 写入且开启复用”时结果变化；关闭复用或旧记录仍按原表单，请求与回执形状未变。Web 的整理弹窗用同一开关、同一语义。
- **批量历史重整逐条复用**（`71a5f4b9e`）。`logids` 请求改为逐条还原、按上下文分组执行，多组时合并 `summary`/`items`/`message`。TV 全仓不发送 `logids`，批量重做拆成每条 `logid` 一个请求，单组时后端原样返回，不进入合并分支。
- **种子缓存与订阅候选**（`81be4cb5d`）。`/torrent/cache` 改为逐站读取当前窗口，`count`/`sites`/`total`/`site_names` 口径不变，`page` 与 `count` 任一传入即按分页返回（缺省为第 1 页和默认页大小），两个都省略才返回全量；订阅匹配改为惰性单站候选与打包快照，身份路由跳过条件与旧 `_reconcile_candidate_media` 等价。TV 不调用 `/torrent/*`，订阅匹配结果由后端决定，Web 与 TV 看到同一批资源。
- **路由、依赖与缓存延迟加载**（`c4268755a`、`45f3db94d`、`732220bb1`、`04cfccbf7`、`46e34dc04`、`93d6c57d6`）。`init_routers` 只按固定字面前缀预筛，命中后仍交原 `matches`，方法校验、HEAD/OPTIONS、尾斜杠 307 与 `root_path` 均保留；`PIL`/`pillow_avif`、`pyquery`、`dateparser`、Agent 编排与站点索引改为延迟导入；内存响应缓存增加可选压缩，读写两侧解码后返回等价对象。TV 的 `/api/v1/*` 路径、图片代理与响应字段都不受这些实现变化影响。
- **日期与标题解析**（`732220bb1`、`46e34dc04`）。严格 ISO 日期文本改走标准库 `fromisoformat`，其余文本仍按限定语言交给原解析器；`media_title_initial` 改用内嵌单字表与双字词例外表，只服务媒体服务器首字母索引。TV 的发布时间展示、排序和 `/media/*` 请求都不依赖这两处。
- **站点与索引适配**（`33ae68965`、`94ce9e922`）。北洋园用户统计改从当前账号栏读取上传量、魔力、活动和做种/下载数；新增 StageAbove（Bearer Token API）站点解析与搜索。TV 只使用 `/site/` 与 `/site/rss` 的 `id`/`name`/`domain`/`url` 等既有字段，不调用 `/site/userdata`，站点模型未变。
- **图片校验位置**（`732220bb1`）。`pillow_avif` 移入 `get_image_mime_type` 后再导入 `PIL`，仍随校验一起注册 AVIF；`/system/img`、`/system/cache/image` 的响应与校验强度不变。
- **其他内部项**：调度器关停时的插件任务清理保护、插件市场默认索引快照、音乐/Agent/QQ 通道微调。它们只影响后台动作或 TV 不调用的通道。
- **配套 Web** 的 4 个提交全部是订阅卡片玻璃采样、通知模板悬浮预览、“订阅完成”改为打开订阅历史弹窗与版本号，没有 `src/api/`、订阅状态枚举或 `/subscribe/` 请求参数变化；TV 没有这些界面，`/subscribe/` 与写回路径未受影响。
- **`compatibility.json`**：**未追加** v3.3.7。已发布的 `v0.100.1` 段仍缺 v3.3.5 的站点权限修复（该版 TV 按 `canAccess(.manage)` 选择 `/site/`），不能把已发布版标成兼容 v3.3.7；等包含该修复的 TV 版本发布后再追加。
- **验证边界**：OpenAPI 对照 `v3.3.6`（`359f112a`）→ `v3.3.7`（`85082f966`），路径 478 不变、schema 827 不变，仅 `TransferHistory-Input`/`-Output` 各新增 4 个可空可选字段，无增删路径、操作、组件或安全方案；契约检查 117 个接口，0 failure、4 review（上述新增可选响应字段）、19 条覆盖缺口、250 条信息，review 已逐项确认不影响 TV；独立行为审查 B01–B06 全部 PASS。未运行真实后端兼容测试，未做 UI 视觉验收。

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

请求体不分版本：v2 的 `MediaInfo` 仍有 `source` 与 `tmdb_id`/`douban_id`/`bangumi_id`/`anilist_id`，TV 一直同时写出这些字段（v3 才有的 `media_source`/`media_id` 是额外键，v2 忽略），因此 `/download/`、`/download/subtitle`、`/mediaserver/notexists` 的写回形状不变（`/download/subtitle` 的 `media_source` 取值仍受 v2 的枚举限制，见下）；`/subscribe/` 因 v2 是整条替换，改走完整快照，见下。

### v2.15.6 核对范围与边界

对照官方后端 [v2.15.6](https://github.com/jxxghp/MoviePilot/tree/v2.15.6)（提交 `684e76e5184525db6df1a627d327d3356064783c`，`version.py` 的 `APP_VERSION`/`FRONTEND_VERSION` 均为 `v2.15.6`）与配套 Web [v2.15.6](https://github.com/jxxghp/MoviePilot-Frontend/tree/v2.15.6)（提交 `6a4af6668331db935d8a2bc845d130d584e8fa74`）。只登记这一个精确版本；v2.15.0–v2.15.5 仍提示版本过低，v3.0.0–v3.0.3 未登记。

- **认证与版本**：`/login/access-token`、`/user/current` 字段未变（v2 的 `Token` 是 v3 的超集，多一个 `wizard`）；`/system/global` 仍返回 `BACKEND_VERSION`，TV 据此在本机解析出 v2 后改用旧协议。
- **媒体**：详情、季信息、搜索、识别、入库检查和字幕搜索按上表适配。v2 详情按单值键查询，并像 Web 一样带 `title`/`year`：旧探索插件只提供列表或转换事件、原生 ID 识别失败时，后端可以用标题/年份走名称识别兜底；v3 不发送这两个参数。订阅查询另外带 `title`/`mtype`，标题回退成立。`MediaSeason` 只有 v3 字段的子集，TV 的 `TmdbSeason` 全可选。
- **媒体库「继续观看」**：`GET /mediaserver/playing` 在 v2.15.6 已存在，参数 `server`/`count` 和 `MediaServerPlayItem` 字段（含可选 `percent`）与 v3 兼容；TV 媒体库页的「继续观看」行可直接使用。
- **搜索 SSE**：`/search/media/{mediaid}/stream`、`/search/title/stream` 及字幕流的事件类型仍是 `replace`/`heartbeat`/`error`/`done` 加 `items`、`stage`，TV 的 `SearchStreamEvent` 解码未变。
- **订阅**：`GET /subscribe/`、`GET /subscribe/media/{mediaid}`（含按标题回退）、`DELETE /subscribe/media/{mediaid}`、`PUT /subscribe/`、`POST /subscribe/`、`POST /subscribe/fork` 的公共可写字段与 v3 一致，`SubscribeShare` 也已有 `media_source`/`media_id`。v2 的 `PUT /subscribe/` 是整条替换（`to_public_write_payload()` 全量 dump，没有 v3 的 `exclude_unset`），TV 在 v2 上改为提交完整快照，避免只改一个字段却把站点、保存路径和过滤组清空；v2 也不会因身份变化清空进度，所以不弹「修改季或剧集组会重置进度」。
- **下载与整理**：`/download/`、`/download/subtitle`（v2 已接受 `media_source`/`media_id`）、`/history/transfer`、`/history/download` 的响应字段是 v3 的子集，TV 全部按可选字段解码。
- **插件来源的下载/字幕**：v2 的 `/download/add`、`/download/subtitle` 用 `Literal` 限定四个内置来源，插件来源或 `imdb`/`tvdb` 来源会被 422 拒绝；配套 Web 在 v2 上同样受限，TV 不额外兜底。
- **不进入 v2 的入口**：豆瓣短评/影评、共享媒体映射、应用内播放、单集试看、手动资源分页、reflink 整理都按已知起始版本门禁隐藏；v2 上取消订阅走媒体级 `DELETE`，不会误用 v3 的分页和映射能力。
- **主屏货架（Top Shelf）**：货架详情依赖成对媒体身份，v2 上不启用；设置页隐藏「主屏显示内容」，已保存的选择保留，换回 v3 后恢复。切服时 session 先于 settings 发布，货架只在设置确实属于当前账号时才用它判断版本，旧账号的设置不参与。
- **降级项**：`/media/source` 目录在 v2 不存在，TV 直接跳过请求，来源选择器保留内置来源；`/mediaserver/exists` 只能按 TMDB ID 或标题判断，v2 用 `success` 表示命中，TV 把未入库当正常结果，不再报错；响应没有 `server` 字段，多服务器配置下无法确认条目归属；插件来源的媒体身份在 v2 没有成对参数，详情靠标题/年份名称识别兜底，仍识别不到才返回空详情，订阅查询退回标题匹配。
- **版本读取失败**：`BACKEND_VERSION` 缺失或无法解析时，读请求以 v3 形状为主，并启用 v2 读兜底：详情额外带 `title`/`year`（v3 忽略这两个参数），`/mediaserver/exists` 把 v2 的 `success=false` 解释为未入库；`/media/search`、`/media/recognize` 仍使用 v3 的 `media_source`，实际为 v2 时这两项要等版本到达后恢复。兜底也意味着未解析且实际为 v3 时，`success=false` 会按未入库而不是错误处理。订阅写回直接拒绝：v2 的 `PUT /subscribe/` 是整条替换，v3 只写提交字段；版本未知时猜哪种都会改坏数据（猜 v2 会把编辑器里的旧草稿整条写回，猜 v3 会清空 v2 的站点和保存路径），所以 `APIService.saveSubscription` 由 `UnresolvedBackendEndpoints.subscriptionUpdateBody` 抛 `backendVersionUnavailable`，不发请求，订阅编辑页提示「正在读取后端版本，请稍后重试」。按媒体删除订阅（`DELETE /subscribe/media/{key}`）同样拒绝：v2 收到 v3 形状 `/subscribe/media/42?media_source=themoviedb&season=2` 时，`parse_media_key("42")` 解析不出来源，退回按原值 `mediaid == "42"` 匹配旧订阅且不按季号过滤，没删到也返回 `success=true`，删到的可能是别的订阅、还会连带多季；因此 `UnresolvedBackendEndpoints.mediaSubscriptionDeleteEndpoint` 抛 `backendVersionUnavailable`，不发请求。按订阅 ID 删除（`DELETE /subscribe/{id}`）两个版本同形，不受影响。`fetchSettings` 在 `/system/global` 解码成功后、合并 `/system/global/user` 之前就应用版本，因此基础设置一到，保存和后续搜索已按正确协议执行；只有基础设置本身失败或超时才进入拒绝路径。已知 v2 仍提交完整快照，但不再额外发送 v3 的 `media_category_id`；v2 的整条替换语义保留，服务端目标在编辑期间被别的客户端改动时，后保存者仍会覆盖整条记录，与 Web v2 的行为一致。
- **验证边界**：契约部分为源码对照，没有可用的 v2.15.6 真实后端。已在 tvOS 27.2 Simulator 上完成单版本构建与定向测试；合并 main 后最终共 460 个用例 0 失败，其中兼容定向 240 个：`SystemVersionInfoTests` 10 个、`MoviePilotV2EndpointsTests` 9 个、`TopShelfManagerTests` 30 个、`APIServiceCompatibilityEndpointTests` 50 个、`SubscribeSheetViewModelTests` 77 个（以上 176 个，后两个套件同时覆盖 v3 回归与 v2 门禁），`SubscriptionWriteDTOTests` 15 个、`SubscribeModelCompatibilityTests` 9 个（共 24 个），以及合并主分支后的 `ContinueWatchingDisplayTests`、`HomeContinueWatchingRowTests` 40 个；主分支本次新增/改动的详情页、订阅 Tab、货架启动等套件 220 个。完整套件、三版本矩阵和真实后端兼容测试未跑。

### 删除 v2 支持

1. 删除目录 `MoviePilot-TV/Services/BackendProtocol/MoviePilotV2/`（含 `UnresolvedBackendEndpoints` 和全量快照写回）。
2. 把 `BackendEndpoints.resolve` 的函数体改成 `return V3BackendEndpoints()`，并删掉未知版本的 `UnresolvedBackendEndpoints` 分支；把 `APIService.backendEndpoints` 的初始值改成 `V3BackendEndpoints()`。
3. 删除 `TopShelfManager` 的 `isAvailableForCurrentBackend`、`settingsProfileKey`、`currentSessionSettings`、`updateBackendAvailability(backendVersion:)` 和相关 guard（含设置回调传入新版本的那处），把 `SystemView` 恢复成 `if canConfigureRecommendations { topShelfSettings }`。
4. 删除登记表的 `v2.15.6` 行、README「MoviePilot 版本」段落的最低版本（改回 v3.0.4）、本文件「不按版本复制接口」下方的 v2 例外条款与本节的表格/小节，`.agents/prompts/release.md` 和 `docs/subscription-compatibility-checklist.md` 里的 v2 下限，以及 `SystemVersionInfoTests`/`MoviePilotV2EndpointsTests` 里的 v2 断言。

`APIService` 只调用协议能力位（`supportsMediaSourceCatalog`、`mediaServerExistsHitIsSuccessFlag`、`includesDetailTitleFallback`），删掉 v2 实现后自动走 v3 的默认值，不需要逐处清理。

## 跟进一个新版本

1. 取目标后端标签和它 `version.py` 里的配套 Web 版本，与上一个登记版本对比差异。
2. 判断差异是否影响 TV 实际用到的接口、字段和写回。没有影响，就在登记表里加上这个精确版本，并在上表补一行；有影响，先适配再登记。
3. 同步 README 的版本说明和 `SystemVersionInfoTests` 中的登记表断言，运行仓库的模拟器构建和测试。

定时任务自动检测新版本并提登记 PR 的流程见 `.agents/prompts/auto-compat-pr.md`。
