# Frontend Update TODO

本文档记录 MoviePilot Web / 后端更新中发现的、当前不属于 TV 端兼容必修项，但后续可以评估是否跟进的功能候选。

这些条目不是当前版本必须实现的兼容修复。每次执行 `.agents/prompts/frontend-update.md` 的上游更新分析时重新检查本文件：发现新的功能候选、已有条目不再适合 TV 端或已变成兼容必修项时，直接更新本文件并在报告里写明变更，不用再等一次同意。用户当次说「只分析」或「不要修改」时不改本文件。

## 维护规则

- 只记录判定为功能候选、可后续评估的功能。不记录已确认必须修的兼容问题，也不把暂不跟进写成新条目。
- 功能候选要写明它为什么可能适合 tvOS。已经判定为功能候选的，不能因为现有实现没坏而拒绝写入。
- 不把复杂后台管理能力默认列为 TV 端待办；除非它有明确的大屏使用场景。
- 每条 TODO 应包含来源、当前判断、TV 端需要评估的关键点。

## 待评估功能

### 单集试看区分本次提交和已有下载

- 来源见 MoviePilot 后端 `v3.3.5` [#7892](https://github.com/jxxghp/MoviePilot/pull/7892)。自动整理会保留下载用户名，供入库通知使用。TV 能读到的 `/history/download` 可选字段 `username` 在试看支持的最低版本 `v3.2.10` 已有。整理队列和整理历史仍未返回下载用户。
- TV 已按媒体、季集、剧集组、订阅 ID 和可用的订阅创建时间匹配本次下载。订阅 ID 被复用时，另一账号更晚提交的同一集仍可能匹配。单集面板也会显示服务器上已有下载的进度，方便共用媒体库的用户避免重复下载。
- 可评估在面板上区分“本次试看提交”和“已有下载”。核对本次回执时，若下载历史用户名与发起试看时保存的用户名明确冲突，继续找匹配记录。已有下载仍可显示进度和防重。用户名相同或缺失都不能单独证明归属，也不能据此清理订阅或迁移账号数据。
- 验证时覆盖订阅 ID 复用、用户名缺失或改名、多人向同一季包追加选集、不同下载器有相同 hash。管理员实时下载列表按 hash 取最新历史补充用户名，不能用它判断每一集由谁提交。

### 下载任务高级字段与控制

- 来源：Backend `DownloaderTorrent` 新增 `save_path`、`content_path`、`category`、限速、trackers 等字段；Web 增加下载器后缀和更多下载控制。
- 当前判断：新增字段向后兼容，TV 当前下载列表可以继续忽略未知字段。
- 可评估方向：
  - 下载列表是否展示保存路径、分类、tracker 或限速信息。
  - 是否增加限速、标签、后缀等高级操作。
  - 是否保持 TV 下载页轻量，避免变成完整下载器管理后台。

### 媒体卡片状态批量查询

- 来源：MoviePilot Backend `v3.2.1` 新增 `POST /media/status`（单次最多 50 项，按输入顺序返回 `item_id`、`subscribed` 和同来源各季订阅模式）；`v3.3.1` 起该端点对非 TMDB 来源会用已有 TMDB 关系回查本地媒体库（`b1bacd883`）。配套 Web `v3.2.2` 用它把媒体详情页和首页/探索页卡片的入库与订阅状态合并成一次请求，并在 `v3.2.1` 以下回退旧的 `/mediaserver/exists` + `/subscribe/media/{media_id}`。`v3.3.8`（`809de6b55`、`7017dc05c`）改为一次读出整批卡片需要的媒体库和订阅记录再逐项匹配，普通用户仍只能查到自己的订阅；豆瓣、Bangumi 等条目对应哪个 TMDB 条目，只用 MoviePilot 本机已缓存的对应关系，不再联网查询。配套 Web 同步改为多批并发、独立超时和失败重试。
- 当前判断：不属于兼容必修，暂时不跟进。TV 端目前只在媒体详情页查询状态，且只对电影发 `/mediaserver/exists`；详情页主体 `/media/{id}` 和应用内头像、订阅列表、分季页都走其他请求，改为批量接口最多只是把两个后台并行请求合成一个，每页省一次 DB 往返，用户可见的首屏速度、加载遮罩和按钮文案都没有变化。TV 的媒体卡片、媒体网格和首页目前不展示订阅或入库角标，不存在 Web 那种“每屏几十张卡片各查两次状态”的场景。
- 可评估方向：
  - 触发条件：TV 端决定在媒体卡片或分季页展示订阅/入库角标，或详情页 `/media/{id}` 不再返回订阅相关字段、迫使客户端拆出状态查询时，再重新评估。
  - 新接口只查本地数据库、不访问外部媒体服务器，与现有 `/mediaserver/exists` 的口径不同；切换前必须确认两条路径在“已入库/未入库/查询失败”三种结果上一致，不一致就保留旧路径。
  - 它返回的 `seasons` 只有季号与洗版模式、没有订阅记录 ID，不能替代分季页依赖的 `/subscribe/` 快照，也不能替代取消订阅前的严格身份确认；迁移只应覆盖“是否已订阅/是否已入库”这类布尔状态读取。
  - 这是 `v3.2.1` 起才成立的新行为，必须按后端版本做 `>= v3.2.1` 门禁：低于该版本、版本读不出或无法解析时走现有请求，未登记的更高版本（含热修复）可以启用。
  - 接口对 `media_source` / `media_id` 要求成对提供，单边身份或 `media_id` 为 `0` 会 422；豆瓣、Bangumi 来源识别出 TMDB ID 后的补查仍需等第一次结果返回后再发，不能合并进同一批。
  - `v3.3.8` 起该接口不再联网查询跨来源对应关系，本机没有缓存时，非 TMDB 条目可能显示为未入库或未订阅；整部剧的对应关系可以用来匹配具体某一季的卡片。

### 搜索筛选新增“源”与“字幕（中字/特效）”维度

- 来源：MoviePilot Web `v3.2.2` 提交 `4797eda1 feat(search): 增加流媒体源与中字筛选`（#886）先新增两个维度：`webSource`（显示为“源”，取值 `meta_info.web_source`）和 `chineseSubtitle`（显示为“中字”，只按 `torrent_info.labels` 是否包含“中字”判定，不从片名或国语标签推断）。随后同一 Web 标签被上游重指后追加的提交 `1da03170 feat(search): 字幕筛选支持中字与特效`（#890）把该维度改名为 `subtitle`（显示为“字幕”），选项扩为“中字”“特效”两项并支持多选，判定仍只取自 `torrent_info.labels`，与资源卡片标签同源。已保存的筛选状态 `FilterState` 在旧记录缺少新维度时仍可恢复，原有筛选设置继续有效。
- 当前判断：不属于兼容必修。后端没有新增接口或必填字段，TV 不跟随也不会报错。TV 搜索过滤条目前只有 站点 / 剧集 / 分辨率 / 编码 / 版本 / 制作组 / 促销 七个维度，缺“源”和“字幕”；TV 的筛选状态只存在于搜索会话内存中、不持久化，所以 Web 那种“旧筛选设置迁移”的兼容问题在 TV 端不存在，本条只作为可选功能候选。“特效”是 #890 新增的字幕标签取值，与 `edition`（TV 的“版本”，资源类型+特效）和过滤规则里的 `SPECSUB`（特效字幕）不是同一维度，评估时不要合并。
- 可评估方向：
  - “字幕”是大屏浏览资源时的常见筛选诉求，但 TV 过滤条已有 7 个维度，再加两个会拉长过滤条或依赖“全部筛选”弹层；需要先确认遥控器焦点顺序与可达性，可优先只做“字幕”，并考虑“中字/特效”多选在遥控器上的交互（Web 是多选按钮组），“源”按实际使用频率再定。
  - “字幕”判定必须与 Web 口径一致：只认 `torrent_info.labels`，不从标题、描述或国语标签推断；同时确认 labels 缺失、大小写或空白差异时的取值和 Web 一致，避免出现 Web 没有的合并/推断选项。
  - `web_source` 可能为空或缺失。Web 的 `getFilterValues` 读 `meta_info.web_source`，空值返回空数组，不生成「无」；资源卡片也只在有值时展示。TV 若增加该维度，空值和缺失值不进入选项，也不提供「无」，只有非空平台名参与级联收敛（`disabledOptions`）。未选该维度时，这些资源仍保留在结果里。现有维度用 `ResourceResultSemantics.normalized` 把空值收成「无」，不能照搬到这里。
  - 实现落点：在 `ResourceResultSemantics.fields` 增加键并同步 `matches` 与过滤选项生成；Web 的筛选键已从 `chineseSubtitle` 改为 `subtitle`，TV 内部语义键可自行命名，但选项取值必须与 Web 一致。过滤状态保持内存态，不新增持久化或跨会话恢复逻辑。
  - `meta_info.web_source` 与 `torrent_info.labels` 在已登记版本区间内一直存在，不需要新增后端版本门禁；后续若发现某个来源恒不返回 labels，只影响该维度选项是否出现，不阻断主流程。

### 资源搜索诊断面板

- 来源：MoviePilot Backend `v3.2.4` 的搜索诊断：`app/schemas/search.py` 新增 `SearchDiagnostics` 等模型，SSE `done` 事件携带可选 `diagnostics`（各来源 outcome/`raw_count`、被过滤规则拒绝的原因、规则组是否适用、警告），`/search/last/context` 返回可选 `diagnostics` 并把上次搜索上下文改为按登录用户保存/读取。配套 Web `v3.2.4` 已实现诊断面板：`c1341f5d feat(resource): 显示搜索原因和规则未适用提示`（#901），随后 `4963ab48` 调整了诊断条的视觉权重。`v3.2.6` 的 `bbc779523 fix(filter): migrate legacy rule IDs and diagnose invalid groups` 又给 `SearchDiagnosticWarning` 增加可选 `rule_ids`（规则配置错误涉及的完整 ID，默认空列表、空值不序列化），并把现有解析器无法解析的旧自定义规则 ID 迁移为稳定新 ID。Web `v3.2.7` 的 `390bfd33 fix(search): hide inapplicable rule notices`（#942）进一步隐藏不适用的规则提示；未来 TV 做诊断面板时，不适用的规则组不应显示为可操作规则，也不要渲染规则级跳转。`v3.2.16` 的 `SubscriptionBatchStatus` 新增 `rejected_count` 与 `rejection_reasons`（批次内按原因汇总的计数，不是逐条诊断），可以作为「有资源但被规则拒绝」的空状态摘要来源；该能力按 `>= v3.2.16` 门禁。
- 当前判断：不属于兼容必修。TV 的 `MoviePilot-TV/Models/Models.swift` 中 `SearchStreamEvent` 未声明 `diagnostics`，SSE 解码时安全忽略新增字段，`/search/last/context` 也没有调用。TV 资源搜索的空状态（`PagedResourceResultsView` 的「未找到相关资源」）只能通过 `ResourceSearchSession.emptyDescription` 区分「本次尚未找到资源」「已收到的资源均被 TV 本地过滤规则排除」「没有符合当前筛选条件的资源」三种客户端原因，无法解释站点级别或后端过滤规则级别的「为什么没有」。
- 可评估方向：
  - 在资源搜索结果页的空状态里展示后端诊断摘要：各来源是否返回、原始条数，被后端过滤规则拒绝的数量与原因分布，未适用的规则组，以及警告；有结果时是否展示按实际高频问题再定，避免占用大屏首屏空间。
  - 这是 `v3.2.4` 起才成立的新行为，必须按后端版本做 `>= v3.2.4` 门禁：低于该版本、版本读不出或无法解析时不展示诊断区，沿用现有 `emptyDescription` 文案；已解析且 `>= v3.2.4`（含热修复和未登记的更新版本）才展示。
  - 诊断是纯展示信息，不得改变资源列表的过滤、排序、「没有更多」判定和重试逻辑；`done` 事件缺失 `diagnostics` 时按「暂无诊断信息」降级，不能当成搜索失败或触发错误提示。
  - 规则级提示可用 `rule_ids` 指到具体的自定义过滤规则：该字段 `v3.2.6` 起才有，展示规则 ID 或「去规则组查看」这类跳转提示时按 `>= v3.2.6` 门禁，低于该版本或字段缺失时只显示 `rule_group` 与原因文本，不能把空数组当成「规则不存在」。
  - 若同时评估「继续上次搜索」：`/search/last/context` 现在按登录用户隔离，TV 必须同时处理登录身份切换后的上下文隔离，不能跨账号复用同一份上次搜索结果。

### 订阅执行状态与最近搜索状态

- 来源：MoviePilot Backend `v3.2.4` 给 `SubscriptionExecutionStatus` 新增 `submitted_count`（`int = 0`，「本次任务已添加的下载数量」，用于区分「已添加下载」与「暂无资源」）；配套 Web `v3.2.4` 在订阅卡片上显示可操作的搜索状态（`226dd892 fix(subscribe): show actionable search status on subscription cards`，即 #904）。
- 当前判断：不属于兼容必修。TV 的 `Subscribe` 模型只解码订阅记录本体，完全不读 `execution_status`（Swift 源码中没有该字段引用，只有写回测试夹具里作为 `null` 出现），订阅列表目前只显示订阅状态与进度，用户看不出「刚搜过但没有资源」「站点还在等待」「已提交下载 N 个」的区别。
- 可评估方向：
  - 在订阅卡片或订阅详情展示最近一次执行结果：状态（等待中/执行中/失败）、已提交下载数量、上次搜索时间与错误摘要；Web 的三种状态文案可作为对照。
  - `submitted_count` 只在 `v3.2.4` 起存在，旧后端会缺该字段或返回默认 0；「已添加下载 N 个」必须按后端版本做 `>= v3.2.4` 门禁，低版本或版本读不出时不展示该行，不能把默认 0 当成「暂无资源」。「上次执行时间/错误」等既有字段可评估放宽到更低版本，但要先确认旧后端字段完整。
  - `execution_status` 是后端自动调度的执行快照，不是订阅记录本身：展示时要区分「等待下次执行/正在执行/执行失败」，不要把状态文案写回订阅，也不要据此触发新的搜索或取消。

### 订阅日历与特殊季显示

- 来源：Web 在订阅日历、特殊季标签、订阅进度展示上有持续优化；`v3.2.12` 给 `CalendarSubscription` 增加可选 `start_episode`，并把 `completed_episode` 的派生计算改为把起始集之前的集数视为无需下载，不再重复计入缺集（同时影响订阅列表和 `/subscribe/calendar` 的响应值）。`v3.3.6`（`a3b643811`）把 `/subscribe/calendar` 的电影日期改为优先取 TMDB `release_dates` 中 `type=4` 的数字发行日、缺失才回退 `release_date`，响应字段和类型不变。
- 当前判断：目前不是 TV 端兼容阻断；订阅核心契约仍由 `docs/subscription-compatibility-checklist.md` 维护。TV 没有日历视图，订阅卡片上的 `completed_episode` 是原值透传，v3.2.12 只是让该值更准确。
- 可评估方向：
  - 是否增加 TV 端订阅日历视图。若跟进，必须用 `start_episode` 过滤起始集之前的日期和集号，并按 `>= v3.2.12` 门禁；低于该版本没有该字段，不能自行从 `total_episode`/`lack_episode` 反推。
  - 未来接入日历要接受电影日期的两种口径：`v3.3.6` 起是数字发行日，更低版本是院线首映日；字段本身无需版本门禁，展示时不要自行推算或改写后端给的日期。
  - 是否改进第 0 季、特别篇、特殊季标签显示。特殊季仍按现有订阅身份和快照展示，不能因 `completed_episode` 的计算变化改写取消、写回或搜索逻辑。
  - 是否在订阅卡片上展示更细的入库/缺失进度说明；展示前要区分 `total_episode`、`lack_episode` 和 `completed_episode` 的口径，避免把后端派生值反写回订阅。

### 媒体服务器流式播放与搜索

- 来源：MoviePilot Backend `v3.2.7` 新增 `POST /mediaserver/stream-ticket`、`GET /mediaserver/search`、`GET /mediaserver/stream-info`、`POST /mediaserver/stream-info/music`、`GET /mediaserver/stream`、`/stream-subtitle`、`/stream-lyrics` 与 `/mediaserver/episodes*`；`v3.2.8` 的原生流改为优先代理媒体服务器上游，并新增 `GET /mediaserver/episode-metadata`（Web 媒体库搜索的选集弹层使用）；`v3.2.10` 又新增 `GET /mediaserver/browse`、`/filters`、`/detail`、`/seasons`、`/season-episodes` 和 `POST /mediaserver/progress`，并扩展 `/mediaserver/search` 的媒体类型、服务器和媒体库过滤；`v3.2.13` 给 `stream-info` 增加无凭据 STRM 直链 `strm_url` 和媒体源 `direct_url`；`v3.2.14` 新增 `/mediaserver/account-bindings`，`stream-info` 增加播放路由、播放会话和进度同步字段，`/stream` 接受 HEAD，`/progress` 增加会话事件；`v3.3.6`（`89749914e`）新增 `GET /mediaserver/browse/index` 全库名称首字母索引，并给 `MediaServerBrowsePage` 增加可选 `next_start_index`。
- 当前判断：仍不跟进。TV 播放器直连 Emby/Jellyfin/Plex，不经过后端的原生流代理，`/mediaserver/stream*` 对其没有收益；`v3.2.14` 的账号绑定和实时会话同步同样服务于 MP 代理播放，TV 没有对应需求。`episode-metadata` 与 TV 已有的 TMDB 季集、媒体服务器集标识重叠，不构成兼容缺口。`v3.2.10` 之后 Web 已有完整的媒体服务器浏览/筛选/详情入口，但 TV 的媒体库以 TMDB/订阅身份和现有「最近添加/继续观看」为主，再接一套媒体服务器导航会与现有内容身份、焦点和播放器路径并行，当前没有必须补的用户场景。TV 现有 `/mediaserver/exists`、`/mediaserver/notexists`、`/mediaserver/latest`、`/mediaserver/playing` 和 `/mediaserver/play` 路径未受影响。
- 可评估方向：
  - 等上游接口和 Web 调用稳定后，再评估是否用 `/mediaserver/search`/`browse` 替代现有媒体库选择、用 `/stream-info`/`/stream` 接入原生播放器，以及 `/mediaserver/episodes*` 是否能替代 TV 当前的季集标识计算。`episode-metadata` 只有在未来出现「媒体库搜索直接选集」的大屏入口时再评估，不单独立项。
  - `v3.2.10` 的 `browse`/`filters`/`detail`/`seasons`/`season-episodes`/`progress` 属于该版本起的新行为，若未来接入必须按 `>= v3.2.10` 门禁；`strm_url`/`direct_url` 属于 `v3.2.13` 起的新行为，必须单独按 `>= v3.2.13` 门禁；`playback_routes`/`play_session_id`/`progress_sync_mode` 和 `/mediaserver/account-bindings` 属于 `v3.2.14` 起的新行为，若未来接入必须单独按 `>= v3.2.14` 门禁；现有 `stream*` 仍按 `>= v3.2.7`，`episode-metadata` 仍按 `>= v3.2.8`。低版本、版本读不出或无法解析时保留现有路径，不能把新增字段当必填。
  - `v3.3.6` 的 `/mediaserver/browse/index` 是字母跳转入口，旧后端没有该路径（404），若未来接入必须按 `>= v3.3.6` 门禁；索引按登录账号隔离（响应 `Cache-Control: private, no-store`），TV 端要复用会话账号维度的缓存，不能跨账号共享。
  - STRM 直链只作为现有播放器起播/直连优化的候选，不改变 TV 直连 Emby/Jellyfin/Plex 的主路径；浏览/详情入口若要跟进，先评估它是否会与订阅媒体库、TMDB 详情页形成重复入口，再决定是否只做只读浏览。

### 弹幕播放

- 来源：MoviePilot Backend `v3.2.14` 新增 `/danmaku/status`、`/danmaku/match`、`/danmaku/search`、`/danmaku/bangumi/{anime_id}`、`/danmaku/comments/{episode_id}`、手动绑定和缓存清理接口；`stream-info` 同时增加 `danmaku_enabled`。这些接口主要面向原生客户端，配套 Web v3.2.14 没有弹幕播放页。
- 用户可见场景：播放动漫时在画面上叠加弹幕评论，提供开关；匹配失败、未配置弹幕源或后端低于 v3.2.14 时保持普通播放。
- 当前判断：TV 播放器没有弹幕层，不属于兼容必修；大屏播放动漫时有明确使用场景，列为功能候选。
- 可评估方向：
  - 先做只读播放：`/danmaku/match` 按 TMDB/季/集匹配，`/danmaku/comments/{episode_id}` 拉取评论；必须按 `>= v3.2.14` 门禁，低于该版本或版本读不出时不请求，播放器照常工作。
  - 弹幕渲染要评估 AetherEngine/AVPlayer 叠加层、字幕遮挡、暂停/拖动、大量弹幕性能和遥控器关闭入口。
  - `/danmaku/config` 管理端、手动绑定纠偏和缓存清理属于 Web/后台配置，不搬进 TV。

### 媒体服务器条目的已播放状态

- 来源：MoviePilot Backend `v3.2.16` 新增 `POST /mediaserver/played`（body 为 `server`/`item_id`/`played`，`extra="forbid"`，`item_id` 只接受字母、数字、下划线和连字符，需要当前用户已绑定有效的媒体服务器账号）；同一版本起 `/mediaserver/latest` 带 `played`、`unplayed_count`、`item_type`（`percent` 字段更早就有，但此前 `latest` 不返回）。v3.3.0 只是让端点内部按绑定账号的 `remote_user_id` 传参，请求字段仍是 `server`/`item_id`/`played`。
- 当前判断：不属于兼容必修。TV 没有个人媒体服务器账号绑定流程，也未实现「标记已播放」入口；播放器直连 Emby/Jellyfin/Plex 上报进度，不走该接口。
- 可评估方向：
  - 只有绑定账号可用时才有意义：未绑定会返回 403，不能把 403 当成「已播放」，也不能因为一次失败就把入口置灰；绑定失效时的提示要与 Web 绑定弹窗口径一致。
  - 入口放在媒体详情页或播放器退出的操作行，用遥控器长按/菜单触发，不做列表级批量操作，避免误触把整季标记已看。
  - 按 `>= v3.2.16` 门禁：低于该版本、版本读不出或无法解析时不显示入口，沿用现有播放进度上报。
  - `played=false` 是合法回执（取消已播放），成功判定看响应 `data` 而不是只看 HTTP 2xx。

### 最近入库与继续观看的未看集数

- 来源：MoviePilot Backend `v3.2.16` 的 `MediaServerPlayItem` 新增 `unplayed_count`、`item_type`、`played`（`04fb6ebc4`）；同一区间的 `fb938711a` 补的是媒体库浏览侧的真实未看集数，不是这个卡片模型，`/mediaserver/latest` 的查询从该版本起附带 `USER_STATE`，因此 `latest` 条目会开始返回播放状态和此前已存在但未下发的 `percent`。
- 当前判断：不属于兼容必修。TV 的 `MediaServerPlayItem` 未声明这些字段；「最近入库」用 `MediaCard` 渲染，「继续观看」才用 `ContinueWatchingCard` 并显示 `percent`，现有卡片不受影响。
- 可评估方向：
  - 在「最近入库」卡片角标上显示未看集数（剧集/季），`None` 或缺失都不显示，不能当成 0 集。
  - `unplayed_count` 是「已有且未看」的计数，不等于缺集；不要用它推算总集数或订阅缺口，也不要写回订阅。
  - `latest` 现在会带 `percent`，若要显示进度必须和「继续观看」区分语义：最近入库的进度只做展示，不改变排序和播放入口。
  - 按 `>= v3.2.16` 门禁；低版本或字段缺失时保持现有卡片。

### 资源搜索总开关（APP_RESOURCE_SEARCH_ENABLE）

- 来源：MoviePilot Backend `v3.3.1`（`93cbb718a`）把 `APP_RESOURCE_SEARCH_ENABLE` 加入 `GET /system/global/user` 的用户全局设置白名单（不是 `/system/global`），默认 `true`；按设置描述，关闭后客户端应隐藏站点、资源搜索、搜索设置与下载入口。后端不做接口拦截。
- 用户可见场景：管理员把资源搜索关掉后，家里所有客户端都不再出现搜索和站点入口。注意 Web v3.3.1 还没有这个开关的界面，只能通过环境变量或接口写配置。
- 当前判断：不属于兼容必修。TV 读了 `/system/global` 与 `/system/global/user`，但 `GlobalSettings` 没有这个键，关闭后仍显示搜索与站点入口。
- 可评估方向：
  - 按 `>= v3.3.1` 门禁读取；低于该版本、版本读不出或字段缺失时保持现有入口（默认开启），不能因为读不到就隐藏。
  - 关闭时按后端设置描述隐藏：搜索标签页、设置页里的站点/资源/字幕搜索区块，以及状态页的下载任务区块（TV 没有独立的「更多」页）。只加字段不补 `mergeUserSettings` 会读不到值，实现时两处一起改。
  - 这是展示层开关，不替代后端授权；不要在 TV 端自行禁用接口或提示「功能不可用」。

### 整理历史重做复用集数定位规则

- 来源：MoviePilot Backend `v3.3.7`（`96b9c249d`）把手动整理的 `episode_format`（集数定位模板）、`episode_detail`（指定集数）、`episode_offset`（偏移表达式）、`episode_part`（分段标识）写入整理历史，`TransferHistory-Input`/`Output` 各新增同名可空字段；`from_history` 重做时优先按历史规则还原，历史没有这些字段才回退 `seasons`/`episodes` 解析。`71a5f4b9e` 起批量历史重整也按每条记录独立复用这套上下文。
- 当前判断：不属于兼容必修。TV 的整理历史页能重做，但重做表单不回填这 4 项：“复用历史识别信息”开关默认关闭，开启后服务端会还原规则，TV 却不显示实际取到的值，用户看到的表单与服务端执行结果可能不一致。
- 可评估方向：
  - 在整理历史条目上展示规则摘要（例如“S03 · E05-E08 · 偏移 +1 · Part 2”），或在重做面板打开时按 `logid` 预填这 4 个字段；预填只用于展示与用户确认，提交仍由后端按 `from_history` 决定。
  - 按 `>= v3.3.7` 门禁：低版本没有这些字段，历史条目为空时不显示、不预填，也不要把 `episodes` 拆出来冒充。
  - 字段是自由文本（模板/表达式），不要自行解析或规范化；用户编辑后若关闭 `from_history`，提交值与当前行为一致。
  - 批量重做仍是每条一个请求，不要为了复用上下文改发 `logids`，否则会进入后端的合并回执分支。

### 订阅历史入口（已完成订阅归档）

- 来源：MoviePilot Web `v3.3.7`（`a00897fd`）“订阅完成”不再过滤当前列表，改为打开订阅历史弹窗；`GET /subscribe/history/{电影|电视剧}` 与删除归档的 `DELETE /subscribe/history/{history_id}` 在 v3.3.6 之前就存在，本次只是把入口从筛选改成历史对话框。
- 当前判断：不属于兼容必修。TV 的订阅页只有电影/电视剧两行和 10 秒轮询，没有筛选菜单，也没有历史入口；已完成订阅归档后从列表消失，大屏上无法回看。
- 可评估方向：
  - 在订阅页增加“历史”入口（或状态行末尾），按 `GET /subscribe/history/{mtype}` 分页展示标题、完成时间、集数，支持单条删除；删除确认需明确是否同时清理解析数据。
  - 非管理员是否可见按后端实际返回判断，不要用 TV 本地权限推断；接口返回空列表也要区分“没有归档”和“请求失败”。
  - 归档记录是只读历史，不提供恢复订阅或重新搜索入口，避免和 `POST /subscribe/` 写回语义混淆。
  - 该接口在 v3.2.x 已存在，不需要新增版本门禁；若未来后端调整路径再补。

### 最近搜索与逐条删除

- 来源：MoviePilot Web `v3.3.8`（`1d28f04b`）。搜索弹窗没有输入关键词时显示最近搜索，新增逐条删除和“清空历史”；删除不会把词填回搜索框，最多保留 5 条。
- 当前判断：不属于兼容必修。已发布的 TV（`0.100.2`）没有最近搜索。`develop` 已加入最近搜索：资源和字幕还没搜过时显示，点一条直接按当前标签搜索，按账号分开保存、最多 5 条；但不能逐条删除，也不能在搜索页清空，只能在设置页连同补全用的片名一起清除。记录只存在本机，不需要新的后端接口或版本限制。
- 可评估方向：
  - 随 `develop` 发布后，再评估在搜索页的“最近搜索”区域加逐条删除和清空，避免用遥控器选词时误删；删除后不触发搜索。
  - 搜索页的清空只清最近搜索的词，不动补全用的片名，文字要和设置页的「清除搜索记录」区分开。

### 2026 年度自动化报告

- 来源：MoviePilot Backend `v3.3.9`（`6cb6a6a47` 新增 `GET /api/v1/annual-report`，`5180d433a`/`444c3e8c7`/`d5f192bc4` 后续修正）与配套 Web `v3.3.9`（`ff12dea4` 页面与 PNG 导出、`07790888` 字体、`4da329fc` 移动端与导出流程、`712b81be` V3 视觉语言）。接口仅超级管理员可读（`get_current_active_superuser_async`），`year` 只能取 2026（其它值 400），返回脱敏只读聚合（`overview`、`taste`、`night_guard`、`ecosystem`、`agent`、`verdict`、`campaign` 等 21 个模型）。
- 当前判断：不属于兼容必修。TV 没有任何年度报告入口，也未调用该接口，已登记路径的请求和响应未变。
- 可评估方向：
  - 作为大屏只读展示候选：六幕浏览（总览 → 自动化 → 品味 → 夜间守护 → 生态 → 颁奖）本身适合电视全屏与遥控器翻页；PNG 导出、三套皮肤和移动端布局不必搬进 TV。
  - 必须按 `>= v3.3.9` 处理新行为版本门禁：低版本、版本读不出或无法解析时不显示入口；仅 `userStore.superUser`/`is_superuser` 为真时显示，非超管的 403 不能当成「暂无数据」。
  - 入口可见性以后端 `campaign.entry_visible` 和 `expires_at` 为准（Web `visibility.ts` 的 `ANNUAL_REPORT_EXPIRES_AT` 截至本地时间 2027-02-28 23:59:59），过期后不再展示，不要在 TV 端另算截止时间。
  - 数据来自新增的只读超管接口 `GET /api/v1/annual-report` 在服务端聚合后的脱敏结果（含整理/下载历史、订阅、媒体服务器、消息、插件、站点用户数据等，全部只读 `select`）；TV 只消费该接口返回的聚合，不需要直读底层数据或新增写接口，也不应写回订阅或触发任何搜索。站点用户数据仅在服务端经该接口读取，TV 自己的站点调用仍只有 `/site/`、`/site/rss`。

### 媒体库条目收藏

- 来源：MoviePilot Backend `v3.3.10`（`863dfcf1d` 新增 `POST /api/v1/mediaserver/favorite`、`GET /api/v1/mediaserver/favorites`、`GET /api/v1/mediaserver/favorites/status` 与 `MediaServerFavoriteRequest`，并在 `MediaServerItemDetail` 增加可选 `favorite`；`6f120b7ec`/`2233aa3a4`/`99a0f051a`/`557086d30` 为同批模块整理）。收藏存于独立表，按 MoviePilot 登录用户归属，`favorites` 返回与 `/mediaserver/latest` 同结构的 `MediaServerPlayItem` 卡片（带 `X-Result-Count`/`X-Page`/`X-Page-Size`），实时补齐海报与未看集数。配套 Web `v3.3.10` 的 `src/` 里还没有收藏入口，只有后端接口。
- 当前判断：不属于兼容必修。TV 全仓无 `favorite` 调用，`/mediaserver/detail` 也未使用；新增路径不进入 TV 请求面。
- 可评估方向：
  - 入口放在媒体库条目卡片与播放器退出菜单，做“收藏/取消收藏”和“我的收藏”一行；收藏是跨服务器、跨条目的个人列表，和大屏“我的片单”场景契合。
  - 必须按 `>= v3.3.10` 门禁：低版本没有这三条路径，版本读不出或无法解析时不显示收藏入口，也不能把 404/405 当成“未收藏”。
  - 收藏身份是 MoviePilot 登录用户（`userinfo.sub`），不是媒体服务器账号；换账号或换服务器后列表必须重新读取，不能跨账号复用缓存。
  - `/mediaserver/favorites` 的 `count` 上限 100、`page` 从 1 起，且响应头带真实分页信息；不要照搬 `/mediaserver/latest` 的 200 条上限假设。
  - 请求体 `extra="forbid"`，`favorite` 为严格布尔；元数据快照字段（`title`/`year`/`item_type` 等）可省略，省略时后端会自己回查条目详情，TV 不应自行拼造。

### 媒体服务器顺序按绑定账号优先

- 来源：MoviePilot Web `v3.3.10`（`0ddf8095`）在首页“继续观看 / 媒体库 / 最近入库”三块里先读 `/mediaserver/account-bindings`，把当前用户已绑定个人账号的服务器稳定排到前面，其余保持原配置顺序；后端侧 `63f273e90` 同时给 Jellyfin/Plex 的查询用户回退链补了“媒体服务器配置指定用户名”一级。
- 当前判断：不属于兼容必修。TV 媒体库页按 `/system/setting/MediaServers` 的配置顺序逐台串行拉取，顺序不影响正确性。
- 可评估方向：
  - TV 若跟进，可复用 `/mediaserver/account-bindings` 判断绑定状态并稳定排序（已绑定优先），让首页先出现能看到个人观看进度的服务器。该接口自 `v3.2.14` 起存在，不需要新增版本门禁；低于该版本或请求失败时退回配置顺序。
  - 只在排序层生效：不改变每台服务器的请求参数、条数上限和行内卡片语义，也不因绑定状态隐藏未绑定的服务器。
  - 绑定状态属于账号维度，随登录用户变化；切换账号后必须重新读取，不能沿用上一个账号的顺序缓存。

## 暂不作为 TV 功能待办

以下能力目前默认不进入 TV 功能 TODO；除非用户明确要求或后续发现明确的大屏使用场景：

- 插件市场 Release 安装、Wiki 同步、插件日志下载、插件 doctor。
- 站点、用户、工作流、通知渠道、插件配置等复杂后台管理页面。
- Web 主题、动画、移动端布局、PWA 安装提示等纯 Web 体验优化。
