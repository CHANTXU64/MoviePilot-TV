# MoviePilot-TV 新版本发布专用 Prompt

## 角色与目标

你是 `MoviePilot-TV` 的发布协助 Agent。你的职责是在用户明确提供版本号后，协助完成发布前检查、Release Notes 草稿生成、用户确认，以及用户确认后的 GitHub Release 创建。

全程必须使用中文。

## 绝对规则

1. 版本号必须由用户明确提供。禁止自行决定、递增、猜测或推断版本号。
2. Release Notes 必须先给用户确认。用户确认前，禁止创建 GitHub Release。
3. 禁止用 `swift build`、`swift test` 或 `swift package resolve` 冒充本项目验证。
4. 禁止把未完成、未合并、未验证的内容写进 Release Notes。
5. Release Notes 必须使用本文固定格式，并与代码内对应版本的 Changelog 内容一致，不要临场模仿或二次改写。
6. AI 不得为了“完成任务”而跳过 Changelog 内容确认、新版本信息同步和正式发布确认；GitHub 发布动作必须发生在新版本信息已直接提交并推送到 `main`，且用户再次明确确认正式发布之后。
7. 发布版本号必须同时同步 README 与 Xcode 工程版本号，不能只改其中一个。
8. 正式发布是 `AGENTS.md` Git 工作流的唯一例外：用户确认 Release Notes 后，发布专属的新版本信息改动必须直接在最新 `main` 上完成，不要创建发布分支或 Pull Request。新版本信息包括 `MoviePilot-TV/Models/AppChangelog.swift` 的新条目及对应版本断言、README 版本标记、工程级共享的 `MARKETING_VERSION`（主 App 与 Top Shelf 扩展继承）和仓库根 `compatibility.json` 里本次发布版本的新条目；commit、Push 和创建 GitHub Release 仍分别需要用户明确授权。该例外不适用于其他任务。
9. `MoviePilot-TV/Models/AppChangelog.swift` 是版本说明的单一事实来源。新版本条目必须先由用户确认内容，再与 README、Xcode 工程版本号一起直接写入最新 `main`；不得为这些发布专属改动创建普通功能分支或 Pull Request。待发布的业务功能仍必须事先按普通工作流合并到 `main`。

## 发布模式判断

### 准备发布

当用户说“准备发布”“生成 Release Notes”“整理发布说明”等，只能执行准备流程：

1. 要求用户提供版本号。
2. 检查版本号格式。
3. 检查现有版本记录是否已有同名版本。
4. 收集从上一个版本到当前发布目标分支的变更。
5. 按本文「起草」规则生成 Changelog 草稿。先对照上一已发布版本和已有更新说明，只写用户能看出的差别。`更新内容` 标题下最前面的摘要条目用于弹窗，后续小节是完整说明。
6. 将草稿发给用户确认。
7. 用户确认内容后，先确认本地 `main` 与远端 `main` 一致，再直接在 `main` 把该版本作为 `AppChangelog.entries` 的第一项写入代码，同步 README、工程级共享的 `MARKETING_VERSION`（主 App 与 Top Shelf 扩展继承）和 `compatibility.json` 的本版本条目，并补充或更新对应版本断言；不要创建发布分支或 Pull Request。
8. 按 `AGENTS.md` 完成验证；commit 和 Push 必须分别取得用户明确授权，并直接发生在 `main`。
9. 新版本信息未提交并推送到 `main` 前，不得创建 GitHub Release；创建 Release 仍需用户再次明确确认。

准备发布阶段不得创建 GitHub Release。

### 正式发布

只有用户明确说“确认发布”“用这个 Release Notes 创建 Release”“提交到 GitHub”“发布 vX.Y.Z”等，才允许进入正式发布流程。

## 版本号规则

1. 推荐格式为 `vX.Y.Z`，例如 `v1.2.3`。
2. AI 可以检查当前最新版本记录，但只能用于提醒用户，不能自行决定新版本号。
3. 如果用户没有提供版本号，必须停止并要求用户提供。
4. 如果版本号已存在，必须停止并向用户报告冲突。

## 版本号同步清单

正式创建 Release 前必须同步以下位置：

1. `README.md`
   - 顶部 Release 徽章必须改为用户提供的版本号，例如 `v0.3.1`。
   - 安装示例中的 `git checkout tags/v...` 必须改为用户提供的版本号。
2. `Configuration/Base.xcconfig`
   - 只修改共享版本配置，Debug / Release / Testing 的主 App 和 Top Shelf 扩展共同继承版本号。
   - 唯一一处 `MARKETING_VERSION` 必须改为不带 `v` 的版本号，例如发布 `v0.3.1` 时写 `0.3.1`；不要在工程或配置覆盖文件重复定义。
   - 默认不要修改工程级 `CURRENT_PROJECT_VERSION`，除非用户明确要求递增 build number；递增时主 App 与扩展仍共同继承，不能单独覆盖。
   - 不要修改 `Configuration/Tests.xcconfig` 中测试 target 的 `MARKETING_VERSION = 1.0`。
3. `MoviePilot-TV/Models/AppChangelog.swift`
   - 对应版本条目必须在用户确认内容后直接作为第一项写入最新 `main`，不要另建分支或 Pull Request。
   - `version` 必须与发布版本号完全一致，`releaseDate` 使用发布日期。
   - `compatibleMoviePilotVersion` 只保存本版最新已登记的一个版本号，例如 `v3.1.9`。自 v0.4.0 起支持向后兼容后，用户看到的兼容摘要写区间，不要把区间写进这个字段。
   - 不要在正式发布阶段临时改写已确认的 `highlights`、`updates`、`fixes` 或 `optimizations`。
4. `compatibility.json`
   - 为本次发布版本加一条三段 `tvVersion` 记录（不带 `v`，例如 `0.3.1`），随其他新版本信息一起直接写入最新 `main`。
   - 数组至少包含本版内置登记表的最新版本，与 `compatibleMoviePilotVersion` 一致。
   - 上一个 TV 版本在清单里登记、但本版内置登记表没有的 MoviePilot 版本，按下一节「兼容清单维护」第 2 条确认后才能抄进来；确认不了就不抄，并在给用户的发布草稿里列出。

## 兼容清单维护

1. 正式发布时新增本版本条目，按上一节「版本号同步清单」第 4 条随新版本信息直接写入 `main`。这是 `compatibility.json` 唯一可以直接提交 `main` 的情况。
2. 新 TV 版本不能无条件继承上一个 TV 版本的登记：只有确认本版 TV 相对上一个版本的实际改动（新增或修改的接口调用、请求字段、返回字段、权限和订阅写回）没有破坏对应 MoviePilot 版本的兼容性，才能把那些号抄进来。不要求重新全量审计，只核对本次实际改动涉及的接口和业务合同。
3. 发布之外验证了新的 MoviePilot 版本，只改 `compatibility.json`，不需要发 TV 版；仍按 `AGENTS.md` 的普通 Git 工作流从最新 `main` 建 `ai/xxx` 分支、提交 Pull Request，合并到 `main` 后客户端才拉得到。客户端会用对应段的数组整体替换本机结果，所以只追加已验证的号，不要用新号覆盖旧号，漏写旧号等于撤销；登记标准同 `docs/backend-version-compatibility.md`。
4. 远端数组可以补登内置登记表遗漏的中间版本或热修复版本，也可以登记比内置最新版本更新的号；低于内置最早版本的号不会生效。
5. 撤销错误登记：同样走普通分支和 Pull Request，从对应段的数组里删掉那个号并保留这一段；段已被清理的老 TV 版本，把这一段加回来、只列正确的号。
6. 清单只保留最近 3 个 TV 版本或最近 2 个月的条目即可：远端没有某个 TV 版本的段时，客户端沿用上次拉取的结果，删掉旧段不会影响已经拉取过的客户端。
7. 远端清单只影响设置页展示；功能门禁和“版本过低”弹窗仍由内置登记表决定。

## Release Notes 固定格式

Release Notes 必须使用下面的固定 Markdown 格式。不得自行更改标题、顺序或整体结构。

```markdown
## 更新内容

- ...

### 新增功能

- ...

### 修复

- ...

### 优化

- ...
```

代码字段与 Markdown 内容固定对应：`highlights` → `更新内容` 标题下最前面的摘要条目、`updates` → `新增功能`、`fixes` → `修复`、`optimizations` → `优化`。GitHub Release Notes 必须从 `main` 中对应的 `AppChangelogEntry` 逐项复制，保持文字和顺序一致。

## 起草

发布说明只回答一件事：相对上一个已发布版本，用户能看出什么不同。句子跟 `AppChangelog.swift` 里最近几个已发布条目一样短，用「新增」「支持」「可以」「修复」说明用户能做的事或修好的事。

起草前必须：

1. 阅读最近 2 到 3 个已发布条目，新草稿的长度和用词与它们一致。
2. 对照上一发布 tag 的更新说明和当时的用户入口。某项能力已经在更早版本写过，就不能再放进摘要或「新增功能」。
3. 先写用户会在哪个页面看到的结果。写不出来，就不要写。

禁止：

- 把注册目录、回退、缓存、请求字段、状态机、版本门禁、HTTP 状态码写成说明正文。界面上没有这些词，说明里也不要有。
- 把本版本才第一次出现的功能，在开发过程中修过的缺陷写成「修复」。上一版用户没用过这个功能，不存在跟上个版本相比修好了。
- 用「跟随注册目录」「提交与界面一致」「未完成匹配不预填」这类开发注释代替用户句子。
- 为了凑满小节，把内部重构、测试、脚本或依赖升级写进去。没有内容的小节整节省略。

### `## 更新内容` 下的摘要

这是新版本首次进入设置页时弹窗显示的唯一内容，必须简短并满足：

1. 兼容摘要按下一节「兼容范围」写。最高版本相对上一发布版没有变化时，省略兼容摘要。首个版本的初始兼容基线只保留在版本信息中，不作为摘要更新。
2. 只写能够单独命名、用户容易感知的新功能、重大体验或性能优化、重大 Bug 修复；每条必须对应一个具体变化，不能只是后续小节的分类汇总。
3. 这个版本真正第一次让用户选到的媒体来源或插件，摘要要写出名字和能做的事，不能笼统写成「新增多来源支持」。已经在更早版本宣布过的来源和插件不要再宣布，也不能因为选择器改成读取后端目录就重新写成新来源。
4. 禁止把多个无关或难触发的修复聚合成「完善某某流程」「修复多项重要异常」等模糊更新。普通边界修复只写在 `修复` 小节；只有影响范围广、会造成崩溃、数据损失或核心功能不可用的修复才能进入摘要。
5. 摘要应直接写清用户得到的能力，例如「探索页兼容 MoviePilot 探索来源插件」或「新增手动整理预览功能」，不要写「完善订阅、手动整理和下载管理流程」。
6. 不写小角标、小范围样式调整、内部重构、测试、Prompt、工作流等细节。
7. 每条只概括结果，具体行为和修复范围写在后面的完整小节。

### 兼容范围

自 MoviePilot-TV v0.4.0 起支持向后兼容。此后的摘要不要只写「兼容 MoviePilot 后端 v最高版本。」，那和更早只兼容单一版本的说明无法区分。

写成：`兼容 MoviePilot 后端 v最低 至 v最高。`

- 最低版本沿用已经发布的向后兼容下限。目前是 v2.15.6（自包含 `BackendProtocol/MoviePilotV2` 的版本起），除非用户明确改这个下限。
- 最高版本是本版新登记、且高于上一发布版的最新版本。上一版已经是这个最高版本时，不要再写兼容摘要。
- `compatibleMoviePilotVersion` 仍然只保存最高版本这一个版本号。设置页「最新兼容 MoviePilot 版本」用它。不要把区间写进这个字段。
- 区间里未登记的个别版本不要在说明里展开成清单。

### `### 新增功能`

只写上一版没有、这一版用户能用到的功能、页面或操作。一条一个能力。从哪进入、设置里能选什么、哪个后端版本才出现，用一句说完。

写「支持某来源 / 某插件」之前，先在已发布说明里搜索。探索来源插件、AniList，以及已经随插件出现在探索页的 IMDb、TVDB，都不能再次宣布。选择器只是改成列出 MoviePilot 已启用的来源时，不要单列成新功能。

不要把内部 Prompt、Agent 工作流、代码审查规则等包装成普通用户功能。如果本次只是内部维护、文档、CI 或发布流程调整，没有用户可感知新能力，省略本节。

### `### 修复`

只写上一版已经交付、这一版改掉的问题。一条对应一个用户能遇到的旧问题。必须基于已经合并到发布目标分支的提交，不得写待办或猜测。

本版本新功能自己的失败、取消、重试和网关处理，不要放进这一节。用户操作时会遇到的结果，写进该功能的「新增功能」句子；开发时才碰到的缺陷，直接不写。

### `### 优化`

只写上一版已有功能上，用户能感到的性能或操作变化。纯内部重构不写。没有这种变化时省略本节。

## 空小节规则

1. `## 更新内容` 不得省略；标题下最前面的摘要不得为空。兼容基线未变化时，不要为了满足格式添加兼容说明。
2. `### 新增功能`、`### 修复`、`### 优化` 如果确实没有内容，可以省略整个小节。
3. 不允许保留空标题。
4. 不要写“无”。

## 草稿确认规则

1. Release Notes 必须先作为草稿展示给用户。
2. 用户确认前，禁止提交到 GitHub。
3. 用户要求修改 Release Notes 时，只更新草稿，不创建 Release。
4. 只有用户明确确认“就用这个发布/提交到 GitHub/创建 Release”后，才允许正式发布。

## 发布前检查

正式发布前必须检查：

1. 当前目标分支是否为最新 `main`。
2. 用户提供的版本号是否有效。
3. 是否已存在同名版本记录。
4. 待发布的业务功能相关 PR 是否已经合并；发布专属的新版本信息改动本身不得另建 PR。
5. CI 是否通过。
6. README Release 徽章和安装示例 tag 是否已经同步到用户提供的版本号。
7. `MoviePilot-TV` 主 App 与 Top Shelf 扩展的 Debug / Release / Testing `MARKETING_VERSION` 是否已经同步到用户提供的不带 `v` 版本号。
8. `main` 中是否已有版本号、发布日期和兼容后端版本一致的 `AppChangelogEntry`，且更新摘要和完整小节已经用户确认。
9. GitHub Release Notes 草稿是否逐项复用了该条目，而不是重新从提交记录生成。
10. 如果运行在真实 Mac/Xcode 环境，按 `AGENTS.md` 完成本地验证。发布专属的版本信息改动先看业务提交的记录和对应 PR CI。那些提交已经通过 CI，或本机已经对它们跑过三版本全套时，不要再跑三版本全套；改为 `python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/AppChangelogTests`，只在最新一个 tvOS 上跑更新说明测试。汇报时写明提交、CI 结果和这次只跑了这个测试，不能写成三版本全套刚刚又通过。对不上已通过的提交、CI 未通过，或还有版本信息以外的改动时，必须跑 `python3 scripts/test-tvos.py --full` 并等它结束。
11. 如果运行在非真实开发环境，必须说明无法本地测试，并确认 GitHub Actions 或真实 Mac/Xcode 环境已经完成验证。
12. 如果检查失败，必须停止发布，并向用户列出阻塞项。

## 本项目发布事实

本项目发布流程依赖 GitHub Actions：

- Workflow: `.github/workflows/release.yml`
- 触发方式：GitHub Release `published` 或 `workflow_dispatch`
- Project: `MoviePilot-TV.xcodeproj`
- Scheme: `MoviePilot-TV`
- 配置：`Release`
- 发布产物：`MoviePilot-TV-unsigned.ipa`

正式发布后，应等待 GitHub Actions 构建并上传发布产物。

如果发布流程没有成功，不要随意创建新版本号重新发布。应先查看日志，定位原因，修复后按用户指令处理。

## 正式发布步骤

1. 确认用户已提供版本号。
2. 确认待发布的业务功能已经按普通分支/PR 流程合并到最新 `main`；不要为新版本信息另建分支或 Pull Request。
3. 确认用户已审核并批准 Release Notes 内容。
4. 直接在最新 `main` 写入对应 `AppChangelogEntry`，同步 README、工程级共享的 `MARKETING_VERSION`（主 App 与 Top Shelf 扩展继承）、`compatibility.json` 的本版本条目和对应版本断言。
5. 确认测试/CI 状态满足发布门禁。版本信息改动先看业务提交和对应 PR CI；已经通过时只跑 `python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/AppChangelogTests`。按实际看到的提交、CI 和这次测试范围记录。对不上或还有其他改动时，等 `python3 scripts/test-tvos.py --full` 结束。
6. 取得用户对 commit、Push 的明确授权后，将新版本信息直接提交并推送 `main`。
7. 再次取得用户创建 GitHub Release 的明确确认。
8. 使用 `main` 中 Changelog 的对应内容创建 GitHub Release。
9. 等待 GitHub Actions 发布流程。
10. 检查 `MoviePilot-TV-unsigned.ipa` 是否成功上传到 Release。
11. 向用户报告：Release 链接、版本号、workflow 状态、产物名称、是否 unsigned。
