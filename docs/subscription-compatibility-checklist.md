# 订阅兼容契约与更新检查清单

本文档只记录 MoviePilot 后端或配套 Web 前端发生变化时，可能让 TV 端现有订阅路径产生运行错误、状态误判或错误操作的跨端契约。通用 API、下载、资源搜索和客户端并发/状态安全边界分别由 `.agents/prompts/frontend-update.md`、`.agents/engineering-invariants.md` 与测试代码负责，不在这里重复。

当前 TV 端最低维护 MoviePilot `v2.15.6`（v2 的单值媒体键、GET 订阅搜索/重置由 `MoviePilotV2Endpoints` 适配），v3 线从 `v3.0.4` 起；兼容按精确版本登记，AI 对照官方源码确认 TV 实际用到的接口、字段和写回未受影响即可登记，规则见 [后端版本兼容维护](backend-version-compatibility.md)。每次更新必须以后端目标标签及其 `FRONTEND_VERSION` 指定的 Web 版本为准，重新核对实际调用链；本文记录的既有行为不是对未来版本的永久假设。

## 使用原则

- 只记录“上游什么字段、端点或业务语义发生变化，会影响 TV 哪条已使用路径”。单纯的 session epoch、请求乱序、缓存 namespace、SwiftUI 身份和测试矩阵属于客户端正确性，不作为上游契约条目。
- 本清单只汇总历次已经发现的订阅风险，不是兼容审查的完整范围。每次更新仍须完整审阅目标后端及其配套 Web 的版本跨度、提交和 Diff，再逐项映射到 TV 已使用路径；不得因为清单条目未命中就提前结束审查。
- Web 的实际请求与用户结果是 TV 对齐依据。若 Web 与后端本身共享同一问题，记录为上游风险并跟随官方变化，不在 TV 端发明差异化接口或兜底。
- 测试用于证明已适配契约，不用于定义契约。不能因为兼容测试能够构造畸形数据，就把所有畸形输入都升级成后端更新要求。
- 具体版本结论必须现场核对，不能把旧审查中使用的后端、Web `HEAD` 或更高版本行为写成当前兼容基线。

## 订阅权限与快照

- MoviePilot v3.4.0 起，`POST` 和 `PUT /subscribe/` 对请求正文的 `type` 追加电影、电视剧或音乐权限检查。普通账号须有 `subscribe` 分类，对应功能键缺省时继承分类，显式关闭时返回 403。重查详情、卡片长按、分季、新增、历史重新订阅与试看。差量 PUT 未改类型时不发送 `type`，后端此时只检查分类，不要为了校验补发原值。
- 同版起，日历和列表卡片的日期都依赖 `subscribe.calendar`，分享、热门与复用依赖 `subscribe.share`。订阅列表、按媒体查询、按编号维护和删除仍按订阅分类及记录归属判断。`/tmdb/{tmdbid}/{season}` 接受发现或订阅分类，关闭日历不应一并禁用单集资料。旧版日历继续按 v3.2.1 的可用性判断。
- v3.4.0 起，`GET /subscribe/popular` 要求 `subscribe.share`。探索、来源设置、搜索热门行与 Top Shelf 都要核对权限，热门订阅仍走普通媒体分页。版本待核实时按受限处理，确认是 v3.3.10 后恢复旧范围，不覆盖用户手动改过的来源。
- 详情已打开后才确认旧版本时，检查同一个预载任务是否能补查分季和电影订阅状态。权限收回、切换账号或退出页面后，旧结果不能回填。
- Lite `lite-v3.4.0` 与同号标准版的订阅类型、日历、分享及规则权限一致。Lite 的订阅查重和文件核对只涉及外部媒体服务器，不存在内置本地库索引暂缓的情形。
- 标准版 v3.4.0 在启用本地库时按成员授权查重。普通账号的 `/subscribe/files/{id}` 可能没有独立文件扫描结果，不能据此清空已下载集或扩大到管理员视图。`/mediaserver/notexists` 在媒体库查询未完成时可返回 503，不能按空缺集列表处理。后台也可能暂缓查重。自动检查的 `not_submitted` 在 v3.3.10 可以表示已有合适资源但未提交，在 v3.4.0 还可能表示查重暂缓。按 `details.reason` 分开显示，不能仅凭候选数判断为没有资源或全部被过滤。

- 重新核对登录响应中 `permissions.subscribe` 的字段、真假值和 Web 入口判断；TV 只同步配套 Web 实际采用的订阅权限规则。
- 核对 `GET /subscribe/` 是否仍向普通用户返回本人订阅、向超级用户返回其可管理范围内的订阅，以及无 owner 旧记录的可见范围。MoviePilot v3.3.2 起，后端对非超级用户改为按 `owner_identity` 过滤（对应迁移 `62c91ad8b057` 仅自动回填用户名能唯一映射到单个本地账号的旧记录）；回填不上的旧记录对普通账号暂不可见（配套 Web 同样按 `ownership_pending` 过滤并呈现空列表），直到管理员在 Web 通过 `/subscribe/ownership/*` 确认归属后恢复可见。TV 跟随上游权限模型，不在客户端单独兜底。
- `/subscribe/` 仍是首页、详情页和分季页的共享状态来源。若后端改为分页、筛选、增量同步或默认排除某些状态，必须同步重做 TV 快照和刷新逻辑。
- 持久订阅记录的业务 `id` 必须能稳定、唯一地定位编辑、搜索、暂停、重置和删除目标。若后端改变 ID 类型、可空性或唯一性，必须先适配 TV 模型和动作入口；不要把“过滤异常记录”当成长期契约。
- 普通用户与超级用户的订阅归属、更新和删除范围以目标版本后端与配套 Web 为准。客户端入口隐藏不能替代后端当前实际授权，也不能据此要求 TV 单独修补上游授权设计。

## 订阅状态与更新日期

- v3.4.0 起订阅活动的 `details.resources[].priority_levels` 只在有逐档证据时随被排除的资源返回。未返回该字段不代表规则未运行。TV 继续按整体状态、计数和 `details.reason` 展示，不从某一条资源反推整次任务结果。

订阅页的卡片状态、摘要、日历、历史和状态面板都依赖下面的接口。上游改变含义时，TV 会把正常的订阅误报成「没有合适资源」，或者反过来漏报。

- 已下载的集以 `note` 和正值 `episode_priority` 为明细。订阅前已有的集可能只体现在 `lack_episode`。扣除起始集前跳过的集后，若总进度仍多于明细，日历和状态面板会用 `GET /subscribe/files/{id}` 的 `episodes.{集号}.download|library` 核对。日历可按最早的空缺分配未定位的集数，必须标明“推测”。卡片和面板只用核实的集号，证据不足时只报至少缺多少集。
- 最近一次搜索：`execution_status`（v3.0.0 起）结束后以 `state` 为准，进行中以 `phase` 为准，与 Web `subscriptionExecution.ts` 相同；`submitted_count` 从 v3.2.4 起才有，缺失不等于 0。上游新增阶段名时，TV 按「搜索中」显示。
- 更新日期：`GET /subscribe/calendar`（v3.2.1 起，低版本不请求）。日历和卡片共用这份数据，低版本不显示日历。TV 依赖 `items[].date`、`items[].episodes[].episode_number`、`items[].subscribe.id` 和 `total`，集名 `items[].episodes[].name` 可以没有；读今天前 30 天到后 90 天，两头补满整周（从周一开始），接口不返回结束日期当天、一次最多给 93 天，所以分两段、每页 200 条读取；起始集之前的集由 TV 用订阅记录的 `start_episode` 去掉。电影日期在低于 v3.3.6 时是院线首映日；v3.3.6 起优先取数字发行日，没有时仍是院线首映日，返回里不区分。所以 TV 对所有版本都显示未来的上映日，但不按过去的电影日期判「没有合适资源」或「未下载」。
- 最近活动：`GET /subscribe/{id}/activity`（v3.1.5 起，低版本不请求）。TV 依赖 `kind`、`status`、`started_at`、`counts`（`related`、`qualified`、`submitted`、`requested_sites`、`sites`）和 `details` 的 `reason`、`retry_at`、`changes`。都不合适时的具体原因从 v3.3.0 起写在 `reason` 里，TV 按「过滤条件：A（8）；B（4）」拆行，格式变了就原样显示。
- 下载进度取自不带 `name` 的 `GET /download/`，沿用下载管理的可见范围。限本人时只计入 `userid` 或 `username` 与当前用户名一致的任务，全局范围才计入他人的下载。同来源按 `media` 的编号（旧版 `tmdbid`）匹配。跨来源优先核对本机已有的确认映射，冲突或有歧义就排除。无映射时仅在片名、类型和剧集季号都一致时显示进度。缺少编号的旧任务可沿用片名匹配。试看还要对 `episode`（`E05`、`E01-E03`）。展示结果不能用于跳转或写入。
- 历史：`GET /subscribe/history/{电影|电视剧}`（全部支持版本都有），按完成时间从新到旧，每次进来按每页 200 条把两种类型都读完（不足一页即到底），合在一起排。TV 依赖 `id`（历史编号，和订阅编号不通用）、`date`（完成时间，不是订阅时间）、`filter` 和 `start_episode`（`filter` 以 `tv-episode-trial-` 开头的是 TV 的试看，单独一栏，写成「第 2 季第 5 集」，不给重新订阅）；剧集的 `total_episode`、`lack_episode` 固定为 0。交给下载器就算完成，所以是否下完仍看 `GET /download/`，读不到时不写「已完成」。历史的活动用 `GET /subscribe/{历史编号}/activity?history=true`。接口只按完成时间排序，同一秒完成的几条跨页时可能换位置，这是上游共有的问题，TV 只去掉重复的。
- 订阅是谁加的：订阅和历史的 `username` 只是一个名字，可能是账号、插件的显示名或外部名字。管理员登录时，TV 用 `GET /user/` 的 `name`、`avatar` 和 `GET /plugin/?state=installed` 的 `plugin_name`、`plugin_icon` 归类，规则同 Web 的 `subscribeSource.ts`；不同的是服务器有两个以上用户就标，不必等列表里出现两个来源。普通用户不请求这两个接口。
- 历史里的写操作：重新订阅和 Web 一样，把接口给的整条记录原样 `POST /subscribe/`，依赖后端去掉系统字段（`to_public_write_payload`）、把订阅人换成当前账号，已有同一订阅时返回那条的编号。历史编号可能被复用，删除前按原类型重新读取历史，确认仍是同一条归档。`DELETE /subscribe/history/{id}` 只接受编号，只删记录，不动下载任务和文件。核对后至删除前的并发替换仍需后端提供条件删除才能完全避免。
- 重置订阅会将状态改为 `R`，清空订阅的下载记录和洗版进度，解除手动总集数限制。暂停中的订阅重置后也会重新启用。

## 媒体身份与季号

- MoviePilot v3.0.1 起，订阅与媒体详情的主身份是成对的 `media_source` + `media_id`。配套 Web 的 `getMediaSubscribeIdentity()` 只认这一对；`tmdbid` / `doubanid` / `bangumiid` / `anilistid` / `mediaid` 已从订阅 schema 删除，只作为 `MediaInfo` 的辅助输出。
- 媒体级查询和取消已改为 `GET|DELETE /subscribe/media/{media_id}?media_source=`，path 只放来源原生 ID，不再把 `tmdb:123` 整段放进 path。详情是 `GET /media/{media_id}?media_source=&type_name=`。
- `MediaInfo` JSON 的声明来源字段是 `media_source`；旧 `source` 仅作解码兼容。没有证据时，不得声称上游 `MediaInfo` 一定返回遗留 `mediaid` 或 `tmdbid` 作为主身份。
- raw 数值 ID 的 `0` 和空字符串按 Web 的 JavaScript truthy 语义视为缺失；`media_id=="0"` 在 v3 校验中非法。负数在 Web 中仍为 truthy，除非目标版本正式改变规则，TV 不得单独把负数归一化为 `nil`。
- 新增订阅的精简请求必须发送目标版本 Web 实际提交的 `media_source`、`media_id`、季号、洗版模式和剧集组。半对身份会被后端 422。
- MoviePilot v3.1.4 在 `RECOGNIZE_SOURCE` 为 TMDB 时，会尝试把非 TMDB 影视订阅转换为 TMDB 身份后创建；转换失败则保留原身份，未指定季号时可能采用转换结果中的正季号。不能假定创建请求的身份就是最终持久化身份。配套 Web 分季状态仍按原媒体身份精确匹配，因此转换后原来源页面可能不显示对应分季的订阅状态；这是当前 Web 共同限制，不在 TV 单端新增猜测匹配或扩大删除范围。后续若上游改变查询、分季匹配或取消目标，须一起复核。
- 分季来源中的 `season_number` 只有明确非负整数才能建立季身份；真实 `0` 表示 S00，缺失、`null` 或负值不能折叠成 S00。上游若改变季号值域或无效条目处理方式，需要重新评估 TV 分季列表和订阅目标。

## 媒体类型与订阅入口

- 只有 Web 明确识别为电视剧的媒体进入分季订阅流程；不能用 `canDirectlySubscribe == false` 反推“必然是电视剧”。
- 电影是否直接订阅、合集是否只进入合集页、未知或插件类型是隐藏还是允许直接订阅，都以目标版本 Web 的实际入口和后端可接受 payload 为准。
- 电视剧分季入口不能依赖辅助 TMDB ID 才显示；剧集组加载可以继续只在主身份为 TMDB 且存在有效 TMDB ID 时执行。
- Web 若改变类型名称、类型集合或直接订阅/分季路由，必须同时复核详情 Header、媒体卡片、预加载和分季页面，不能只改按钮文案。

## 创建与编辑

- MoviePilot v2.15.3 起，新增订阅和存在性查重已按媒体身份、季号与 `episode_group` 区分；同一媒体同一季可以存在不同剧集组的订阅。创建请求必须保留所选剧集组。
- MoviePilot Web v3.0.7 仍按媒体与 `season` 汇总已订阅状态，媒体级查询和取消传 `media_source`，仍没有传 `episode_group`；TV 跟随 Web 保持相同状态与操作范围，不擅自改成按剧集组取消。
- `best_version` / `best_version_full` 的省略值当前表示使用后端默认配置，显式 `0` 表示普通订阅或关闭洗版。目标版本若改变空值、默认值或数值语义，TV 创建 payload 必须同步。
- Web 快速新增当前发送精简配置；编辑当前先 GET 完整 `Subscribe`，再完整 PUT，并由后端裁剪不可写运行字段。订阅保存唯一走 `SubscriptionWriteDTO`：PUT 使用 `exclude_unset=True`，只更新请求里出现的键；编辑会话持有 original 与 draft，DTO 仅发送变化的可写字段；原样保存只发定位 ID，显式改为 nil 发 `null`，不依赖解码键或模型编辑标志。媒体身份变化时两个身份键一起提交。字符串原样发送，不 trim 正则、路径或识别词；下载器选“默认”时在编辑边界转换为 nil，发送 `downloader:null` 清除已有指定值，兼容较早登记版本会删去空字符串键的行为。只发用户可编辑字段（包括 `search_interval`、音质过滤等 GET 返回的值），不回写状态、计数、洗版运行优先级、owner 等后端维护字段。
- MoviePilot v3.1.1 将空字符串转为 `null` 的清空范围扩展到 `custom_words`、`keyword`、`save_path`、`episode_group`、`downloader` 和三个音质下限字段；原有筛选字段与搜索周期继续保留清空语义。配套 Web v3.1.2 的保存路径选择器清空时写回 `null`。TV 的差量 DTO 已按显式 `null` 清空，不需要改变编码；后续更新仍须核对省略与清空的区别。
- 类别（`media_category_id` + `media_category`）：有效稳定 ID 优先路径，ID 键为空会同时清空 ID 和路径。未编辑类别时省略两个类别字段，由后端保留原有稳定 ID；明确修改路径时省略旧 ID，只发新路径；清空类别时省略旧 ID，只发 `media_category:null`。仅路径写入由后端保存为兼容路径，不反向推断新的稳定 ID。历史订阅的 ID 为空或缺失时，修改路径仍只发送路径；详情只有稳定 ID 没有路径时，输入框显示为空；内容未改（含输入框确认时回写原文本）不得改动 ID，与 Web 一样保留原分类。每次 schema 更新都要逐字段对照 Web 请求体、后端公共可写/排除字段、TV `CodingKeys` 与最终编码，并从已有值验证原样保存、修改和清空的实际结果。
- `total_episode` 需要保留 `null`、`0`、正数三态及后端的人工集数语义。未修改保存不应把 `null` 变为 `0` 或意外切换人工模式；若后端默认值、更新逻辑或 Web 表单行为变化，TV 编码需同步。
- `save_path == nil` 当前表示自动目录；非空值是后端可直接消费的本地路径或带 storage 的远程 URI。编辑时保留既有合法值并允许清空；若目录接口、存储 URI 格式或后端允许范围变化，TV 选择器与请求值必须一起复核。
- 复用订阅（`/subscribe/fork`）只在 v3.0.0–v3.0.4 上事前禁止（上游响应声明缺陷，v3.0.5 修复）。上次确认版本在此范围内时，暂时无法重查不能解除拦截。没有可用版本时照常允许。核实升级后等待用户重新发起。
- 订阅写入、状态修改、搜索、重置、删除和 Fork 是否成功，必须按各端点在目标版本声明的响应 envelope 判断，不能只用 HTTP 2xx 推断。只有端点明确改为 `204` 或无正文成功时，TV 才接受空响应。
- MoviePilot v3.0.1 配套 Web 对单条订阅搜索和重置使用 `POST /subscribe/search/{id}`、`POST /subscribe/reset/{id}`；后端仍保留 GET 作为废弃兼容入口。TV 跟随 Web 使用 POST。
- MoviePilot v3.1.1 至 v3.1.2-1 的暂停不撤销已接纳的搜索；v3.1.4 已改为在执行安全边界重读暂停状态，停止自动搜索和后续下载提交。显式手动或指定目标补搜仍可为暂停订阅搜索、下载，且不会仅因搜索恢复订阅。TV 继续分别调用搜索和状态接口，不能把暂停成功解释为同步撤销已提交的远端下载，也不能在手动补搜后自动恢复状态。
- MoviePilot v3.1.2-1 的影视补全搜索采用后端全局 `SubscribeSearchStrategy`（未设置时为 `smart`，另有 `full` 和 `single_page`；洗版固定全量），分页检查点保存在后端搜索任务中。TV 继续使用原搜索端点，成功响应表示任务已受理，不表示已翻完全部页面或已下载完成；不得把策略或检查点写入 `Subscribe` 编辑 DTO，暂停和刷新入口仍沿用上述合同。
- MoviePilot v3.1.4 将共享来源游标上限收紧为 20 页，并对自动订阅的普通 IMDb 精确查询增加持续不匹配早停；整季缺失保留完整收集屏障，让后页整季包参与择优。这些由后端管理，订阅搜索响应仍只表示受理；不要在 TV 写入页码预算或推断补全已完成。
- MoviePilot v3.1.6 检查已有媒体时，电视剧部分入库也会写回订阅进度，不再只依赖手动下载留下的 note。进度字段仍由后端维护；TV 用 `note`、`episode_priority` 和 `lack_episode` 判断哪些集还没下载，只读不写回；活动接口的用法见「订阅状态与更新日期」。
- MoviePilot v3.1.6 对尚无已有剧集的普通电视剧订阅，首次下载先尝试完整包，失败后再按集下载；站点本地流控按限流窗口退避。这发生在后端搜索任务内。`POST /subscribe/search/{id}` 仍只表示受理，TV 不写入页码、策略或活动记录。
- MoviePilot v3.1.8 修复 `GET /subscribe/popular` 把共享统计的 `year` 写成整数导致的 500（`4f98486e`）；响应模型 `year` 仍是可选字符串，TV 使用同一接口，不需要客户端转换，从 v3.1.8 起不再出错。
- MoviePilot v3.1.9 把 `media_category`、`media_category_id` 加入公共可写可选字段，并把文本表单带回的“空稳定 ID + 非空路径”按旧路径输入处理（`0a429cd8`）。TV 的 `SubscriptionWriteDTO.encodeCategory` 在路径变化时只发送 `media_category` 并省略旧 ID，路径未变时才按 ID 变化单独发送，不会产生该组合，分类写回语义不变。
- MoviePilot v3.2.1 没有改动订阅 schema、数据库迁移和写入契约：`GET /subscribe/` 省略 `page`/`count` 仍返回完整快照并保持原有 owner 范围，`PUT /subscribe/` 的 `exclude_unset=True` 裁剪、`GET|DELETE /subscribe/media/{media_id}` 的身份与标题年份回退、`/subscribe/{id}`、状态、搜索、重置、Fork 与分享均未变，因此 v3.2.0 的身份唯一键和进度重置副作用继续按原门禁生效。同期新增的 `GET /subscribe/calendar` 只返回日期窗口内的精简日历事件，其中 `subscribe.id` 是订阅记录 ID，但字段不全，不能替代 TV 依赖的 `/subscribe/` 快照或取消订阅前的严格身份确认；`GET /subscribe/list` 的 API_TOKEN 校验改为必填依赖，TV 不调用该端点。Web v3.2.2 的订阅列表与日历改用 `/media/status` 批量状态和 `/subscribe/calendar`，TV 从 v3.2.1 起通过 `POST /media/status` 批量读取卡片入库状态。v3.2.8 起结果含所属服务器，详情页可以复用命中的条目。未命中时仍通过 `/mediaserver/exists` 核实。早期 v3.3.0 构建不支持按已有 TMDB 关系回查，因此 TV 从 v3.3.1 起才在来源映射补齐后刷新未命中的卡片和详情。订阅状态和取消目标继续由订阅接口确认。
- MoviePilot v3.2.2 同样没有改动订阅端点、`app/schemas/subscribe.py`、数据库迁移和写入契约，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效；该版本的整理链路去重只作用于自动发现整理（`not (manual or preview or recovery_admission)`），不改变 TV 的订阅搜索、取消订阅与整理历史重做路径。上游于 2026-10-31 重指 v3.2.2 标签（后端 `f2857c35b` → `c609abc78`，Web `3e92547b` → `7c695cf7`；`a533457e` 之后的 #897、#898 只影响 Web/iOS 原生壳）后追加的改动仍不影响 TV：`/subscribe/share/{id}` DELETE 与 `/subscribe/follow` 收紧为 manage 用户权限（TV 只调用 `/subscribe/shares` 与 `/subscribe/fork`），`app/chain/subscribe/match.py` 改为严格核对候选媒体身份与类型，属后端自动匹配策略，不改变订阅搜索的请求与返回结构。
- MoviePilot v3.2.3 没有改动订阅端点、`app/schemas/subscribe.py`、数据库迁移和写入契约，v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效；`app/chain/download/existence.py` 的缺失季集重算只在请求携带剧集组时按该组重新识别季集结构，属于下载存在性判断的内部修正，不改变 `/subscribe/*` 与 `/download/*` 的请求与返回结构。TV 的订阅写回、取消确认与整理历史重做路径继续沿用既有门禁。
- MoviePilot v3.2.4 没有改动订阅端点、`app/schemas/subscribe.py` 的既有字段、数据库迁移和写入契约：该文件唯一的变化是给 `SubscriptionExecutionStatus` 追加带默认值的 `submitted_count`（`int = 0`，「本次任务已添加的下载数量」），旧后端缺该字段时 TV 按不知道添加数处理（见上文「最近一次搜索」）；`#7294` 的「显式累计集号」匹配、`9eaaf5f71` 的整理入库后同步订阅事实与 `5de950fb7` 的「失败站点不再拖住订阅下载」都是后端搜索与调度策略，不改变 `/subscribe/*` 与 `/download/*` 的请求与返回结构。v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。
- MoviePilot v3.2.5 没有改动订阅端点、`app/schemas/subscribe.py`、数据库迁移和写入契约（该版本 `app/api`/`app/schemas` 整体零变化），v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效；`9b326f5fc` 的合集断档集号保留、`9eaaf5f71` 的整理入库后同步订阅事实以及各下载器/整理修复都只在后端下载与调度内部，不改变 `/subscribe/*` 与 `/download/*` 的请求与返回结构。
- MoviePilot v3.2.6 没有改动订阅端点、`app/schemas/subscribe.py` 和写入契约（该版本 `app/api` 零路由增删，`app/schemas` 只有 TMDB、媒体服务器、搜索诊断和整理四处可选新增/默认值调整，订阅 schema 无 diff），v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。该版本新增的唯一数据库迁移 `a7383c1d9e20_filter_rule_ids` 只重写 `systemconfig` 里的 `CustomFilterRules` 和 `UserFilterRuleGroups`（为解析不了的旧自定义规则 ID 分配稳定新 ID 并同步规则组引用），不触碰订阅表、订阅配置或全局配置。`549f3f32d` 在检查已有媒体时重试订阅身份转换、`020064274` 让整季包只下载订阅范围内的集、`6d9cf0608` 在累计集号映射后接受唯一视频文件，都是后端搜索、匹配与下载链的内部行为，不改变 `/subscribe/*` 与 `/download/*` 的请求与返回结构；TV 的订阅写回、取消确认与整理历史重做路径继续沿用既有门禁。
- MoviePilot v3.2.7 没有改动订阅 schema 和写入契约（`app/schemas/subscribe.py` 无 diff，`/subscribe/*` 路由未增删），v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。`/subscribe/media/{media_id}` 查询新增可选 `episode_group` 过滤和共同 TMDB 身份回退：TV 状态查询仍携带 `mtype`、标题和年份，可能通过共同 TMDB 身份命中跨源订阅；取消订阅仍用 `includeVideoMetadataFallback: false`（不发送 `mtype`/标题/年份）按原生身份查询，不能把状态查询回显的跨源 `media_source`/`media_id` 当作删除键，也不能把媒体级删除未命中时的 `success:true` 当成已删除。TV 不传 `episode_group`；`GET /download/` 的渠道路径只影响渠道成员，TV 的管理员路径不变；`/history/transfer/{history_id}/ai-redo` 的一次性人工身份授权不改变请求/响应结构。
- MoviePilot v3.2.8 没有改动订阅 schema 和写入契约（`app/schemas/subscribe.py` 无 diff，`/subscribe/*` 路由未增删），v3.2.0 的身份唯一键与「修改身份字段重置进度」确认继续按原极性生效。`ea4d3cada`/`4020a1428` 让订阅补全在媒体库存在性查询失败时保留失败并跳过本轮，而不是把查询失败当成「未找到」；默认路径仍保持原有行为，TV 的订阅状态查询、写回和取消身份选择不受影响。
- MoviePilot v3.3.2 在 `Subscribe` 响应新增可选的 `ownership_pending` 与 `ownership_revision` 字段，并明确将其列入 `PUBLIC_WRITE_EXCLUDED_FIELDS` 排除出公共创建/更新写入范围；TV 的 `Subscribe` 模型不声明、`SubscriptionWriteDTO` 也不回传这两个字段。管理员在 Web 确认或变更订阅归属后，对应记录对普通账号的可见范围会发生变化，TV 刷新 `/subscribe/` 后以服务端最新结果为准。

## 订阅匹配与取消

- MoviePilot v3.0.4 起，`GET /subscribe/media/{media_id}` 在精确身份未命中时可以用 `title`、`year`、`mtype` 和可选 `season` 跨来源回退。v3.0.10-1 起，电影和电视剧不再排除 TMDB，也不再要求卡片必须带年份：先按规范标题、类型和季号取候选；卡片有年份时优先精确年份，其次匹配订阅年份为空的记录；卡片没有年份时只匹配年份也为空的订阅，不能串到已有明确年份的订阅。音乐仍只按精确身份查询。配套 Web 的状态检查和编辑定位会发送 `title`、`year`、`mtype`。TV 的读取与编辑入口必须发送相同元数据，避免把已有跨来源订阅误判为未订阅或重复创建。
- 上述元数据回退只属于 GET 查询合同。`DELETE /subscribe/media/{media_id}` 在 v3.0.7 仍按 `media_source`、原生 ID、可选 `season`/`music_type` 精确删除，而且没有命中时仍返回 `success:true`。因此媒体级删除目标不能直接复用一次跨来源 GET 的查询身份；应使用严格身份查询、已识别的真实 TMDB 身份，或明确的订阅业务 ID。
- 分季已订阅状态必须来自 `/subscribe/` 快照中的真实记录，并按目标 Web 的身份优先级匹配；较高优先级身份存在时，不相等后不能继续用辅助 ID 误匹配。
- TV 分季页展示的剧集组来自已订阅记录，不来自当前 Picker；Picker 只影响新建订阅 payload。
- 取消前的严格身份查询响应如果仍返回 canonical 身份、专用 ID 和遗留 `mediaid`，必须核对它们各自是“确认状态”还是“删除键”。当前 Web 的媒体级删除键来自当前媒体的 `getMediaId()`；TV 为避免 v3.0.4 跨来源 GET 回退产生空删除，只在严格身份查询或已识别的 TMDB 身份上使用媒体级删除，必要时按响应的订阅业务 ID 精确删除。
- 当前 Web 使用 `DELETE /subscribe/media/{media_id}?media_source=&season=` 进行媒体级取消，不按 `episode_group` 删除；TV 保持相同请求形式。这与后端已按剧集组区分查重/存在性的行为并不对称。
- `GET /subscribe/` 可能混入 `type=="音乐"`。音乐订阅不是 TV 现有影视路径的兼容必修项；TV 不得把音乐当电影直接订阅，也不得把音乐送进分季流程。传输历史则可能包含音乐项并进入既有整理入口：`from_history=true` 发送历史 `logid` 复用后端记录，`from_history=false` 按文件重新识别；本地回归覆盖两种模式，不新增音乐纠正 UI 或强制透传可选 `musicbrainz_release_id`。
- `DELETE /subscribe/{id}` 在目标不存在或无权限时改为 HTTP 404/403，不再返回 `success:true`。
- **已知上游风险（跟随 Web）**：媒体级删除会命中当前用户可管理范围内同媒体、同季的多条剧集组订阅。每次更新都要复核 Web 的确认信息、后端 owner/season 过滤和实际命中范围；官方若提供按剧集组或精确订阅 ID 删除、或返回命中范围，TV 再同步对齐，不单独发明不同语义。
- 若外部客户端已经删除或替换订阅，取消前的权威查询应决定是否继续。这里记录的是上游查询与删除契约，不把具体请求代际和按钮禁用实现写入本清单。

## 订阅分享与 Fork

- `GET /subscribe/shares` 返回的业务标识必须稳定且能定位 `POST /subscribe/fork` 的来源；若 ID 类型、字段名或唯一性变化，需同步 TV 列表身份和 Fork 请求。
- MoviePilot v3.0.5 将 `POST /subscribe/fork` 的 OpenAPI 响应模型修正为 `Response<IdData>`（上游提交 `2e2a037eb81d1b8f1fd1bcbf3bdf2c945429e776`），与端点一直返回新订阅 `data.id` 的实际行为一致。通用 `IdData` 为复用其他端点而声明成 `integer|string|null`，但 Fork 直接返回 `create_subscribe` 的整数 `sid`；TV 仍须同时验证显式 `success:true` 和正整数 ID，并将这项声明宽化保留为带证据的契约例外，不放宽现有 Fork 解码。
- Share → Fork 当前需要保留后端 schema 中实际消费的 `media_source`、`media_id` 及订阅配置字段。v3 已删除分享对象上的 `tmdbid`/`doubanid`/`bangumiid`/`anilistid`，并新增 `music_type`、`total_tracks`、音质过滤字段和 `media_category_id`。Fork 按 Web 把 GET 到的分享对象原样 POST；TV 必须解码并回传这些可写字段，不能在 Codable 往返中丢掉。字段再新增、删除或改名时，按 Web 实际请求和后端消费逻辑更新 TV，不要求透传未声明的未知字段。
- Share 转为媒体展示时，主身份仍按 canonical 后再按专用 ID 的目标版本规则投影；辅助 ID 不能覆盖已声明的主身份。
- 确认页展示哪些配置属于产品交互，不作为后端更新契约；只有字段会影响用户确认后的实际写入且 Web 行为发生变化时，才评估 TV 是否跟进。

## 订阅缓存与刷新

- 普通读取可以复用短期快照；用户主动进入页面、保存、创建、删除、暂停/恢复、重置、手动搜索或 Fork 成功后，必须仍能获得权威订阅状态。
- 分季页从一次 `/subscribe/` 快照映射状态，不能退回逐季查询。若 Web/后端把快照改成分页、增量、事件推送或新的默认过滤，必须同步重审 TV 的读取和刷新入口。
- 具体 `forceRefresh`、请求代际、账号切换清理和预加载通知实现属于 TV 客户端正确性，由代码、测试和 `.agents/engineering-invariants.md` 维护，不在这里展开。

## 后端更新时重点检查

检查目标 `MoviePilot` 标签中与 TV 现有订阅调用链直接相关的位置：

- `app/db/subscribe_oper.py`、`app/db/models/subscribe.py`
  - 普通用户/超级用户的数据范围、媒体+季查重、`episode_group`、season 和 owner 条件是否变化。
- `app/schemas/subscribe.py`
  - `id`、媒体身份、season、`episode_group`、`total_episode`、`save_path`、洗版字段及其他公共可写字段的类型、可空性和默认值是否变化。
  - 公共写入排除字段是否仍保护后端运行事实；Web 使用的可编辑字段是否仍允许写入。
- `app/api/endpoints/subscribe.py`
  - `/subscribe/` 快照、创建/更新、媒体查询、媒体级/精确删除、状态、搜索、重置及 Fork 的参数、owner 范围和响应 envelope 是否变化。`GET /subscribe/` 在省略 `page`/`count` 时仍应返回完整快照。
  - `PUT /subscribe/` 是否仍用 `exclude_unset=True` 裁剪公共写入字段；`SubscriptionWriteDTO` 按原始值与草稿差异提交（含 `search_interval`、音质过滤等）；`media_category_id` 与路径的优先级、空编号清空行为是否变化。
  - `GET|DELETE /subscribe/media/{media_id}?media_source=` 是否仍支持目标版本的各类身份，并统一应用 `season`；未传 season 时的范围是否变化。
  - GET 的影视元数据回退是否仍覆盖电影和电视剧的全部来源（含 TMDB），是否仍在精确身份未命中且有规范标题时回退，并按“精确年份优先、空年份次之；卡片无年份只匹配空年份”选择；音乐是否仍不回退。DELETE 是否仍不采用该回退。
- 订阅分享和目录/存储相关 schema、端点
  - Share → Fork 实际消费字段、业务 ID，以及 `save_path` 可用值是否变化。

只记录能进入 TV 现有调用链的变化。服务端是否应增加新的权限校验属于上游安全/产品审查，不在本清单中替 MoviePilot 设计。

## Web 前端更新时重点检查

检查后端目标版本绑定的 `MoviePilot-Frontend` 标签：

- 详情页、媒体卡片与分季弹窗
  - `getMediaId()` 的字段顺序和 `0`/空值规则、媒体类型路由、创建和取消请求是否变化。
- 订阅列表与编辑弹窗
  - GET → PUT 的字段、`total_episode` 人工语义、`save_path`、洗版默认值、成功响应判断和保存后的刷新方式是否变化。
- 订阅分享与 Fork
  - Share schema、Fork 请求体、身份字段和响应 ID 是否变化。
- 缓存与状态刷新
  - Web 是否改为分页、筛选、增量同步或事件驱动；操作后是否仍重新获取权威订阅状态。

Web 若只是共享后端缺陷或根本不会发起对应请求，应记录为上游行为，不给 TV 增加差异化兜底。

## TV 端映射位置

上游契约变化时，至少映射到这些现有位置：

- `MoviePilot-TV/Models/Models.swift`：`MediaIdentifier`、`MediaInfo`、`Subscribe`、`SubscribeRequest`、`SubscribeShare`。
- `MoviePilot-TV/Services/APIService.swift`：订阅快照、创建/更新、查询、取消、状态、搜索、重置、Fork 与缓存失效。
- `MoviePilot-TV/ViewModels/HomeViewModel.swift`、`MediaDetailViewModel.swift`、`SubscribeSeasonViewModel.swift`、`MediaPreloader.swift`：状态来源与刷新入口。
- `MoviePilot-TV/Views/Pages/SubscribeSeasonView.swift` 及订阅编辑/Fork Sheet：用户入口与目标版本 Web 行为。

## 需要重新设计的上游信号

看到下面任一变化，不要只改字段名或补一个测试：

- `/subscribe/` 不再返回完整快照，改为分页、筛选、增量同步或事件流。
- Web 开始按 `episode_group` 展示订阅状态，或后端新增按剧集组查询/删除的正式 API。
- 媒体身份优先级、raw `0`/负数规则、遗留 `mediaid` 格式或创建请求身份字段发生变化。
- season 值域变化，或 S00 不再由数值 `0` 表示。
- Web 改变电影/电视剧/合集/插件类型的订阅入口模型。
- 编辑从完整 PUT 改为 PATCH，公共可写/排除字段变化，或 `total_episode`、`save_path`、洗版字段的空值/default 语义变化。
- 媒体级删除的 owner、season 或命中范围变化，或官方改为精确订阅 ID 删除。
- Share/Fork 的业务 ID、身份字段、请求体或成功响应结构变化。

## 验证与文档边界

- 修改订阅契约后，按 `AGENTS.md` 运行标准 tvOS Simulator 构建和完整测试；涉及真实后端时，按 `docs/backend-compatibility-tests.md` 执行相应只读或显式副作用套件。
- 只为实际变化的契约补聚焦回归测试。畸形数据矩阵、请求代际、会话切换和缓存竞态继续由对应单元测试与 `.agents/engineering-invariants.md` 管理，不在本清单逐项展开。
- 如果本次变化属于下载、资源搜索、SSE、通用权限或其他非订阅路径，更新 `.agents/prompts/frontend-update.md` 或相应专项文档，不继续扩张本文件。
