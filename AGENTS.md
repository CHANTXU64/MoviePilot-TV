# AGENTS.md

本文件是 `MoviePilot-TV` 仓库的统一 AI 工作入口。它只负责说明通用约束、任务路由、运行验证和 Git 工作流；具体任务规则放在 `.agents/prompts/` 下的专项 Prompt 中。

## 项目背景

`MoviePilot-TV` 是基于 MoviePilot 前端（Web/Vue）架构向 Apple TV / tvOS 平台迁移的原生客户端项目，主要技术栈为 Swift、SwiftUI、tvOS Focus Engine 与 Apple 平台网络/状态管理体系。

与本项目相关的上游仓库默认位于同级目录：

```text
../MoviePilot-Frontend
../MoviePilot
```
播放界面（`MoviePilot-TV/Views/Player/`）最初改自 [Swiftfin](https://github.com/jellyfin/Swiftfin)，现由本项目独立维护，不再跟进或同步 Swiftfin 上游。修改播放界面以 Apple HIG 和 tvOS 系统播放器的行为为准，不要以“还原 Swiftfin 原版”为理由撤销本项目已做的改动。改自 Swiftfin 的文件必须保留头部的 MPL-2.0 许可声明。

## 通用执行约束

1. 全程使用中文与用户沟通。
2. 不要无脑同时读取所有专项 Prompt；只读取当前任务需要的文件。
3. 任务同时命中多个场景时，先读最核心的专项 Prompt，再按需补充。
4. 如果用户明确要求“只分析”“先检查”“不要修改”，只能审查、解释、提出建议，不要改代码、不要提交、不要开 PR。
5. 修改代码、配置、文档或工作流时，遵守本文件的 Git 工作流。
6. 兼容任务的目标是与 MoviePilot 后端和 MoviePilot Web 前端当前行为对齐。只有当前任务明确涉及新增或修改兼容测试，或用户明确要求诊断兼容失败时，才在测试失败后判断 MP Web / 官方后端是否同样异常；若上游同样异常或 Web 本来也不发起对应请求，不要在 TV 端替 MoviePilot 官方兜底、修 Bug 或新增差异化容错。Web 没有对应入口的 TV 独有流程，仍要对照新旧源码核实上游行为变化是否破坏了 TV 已有操作。确认回归时处理 TV 自身的适配问题。普通代码、UI、文档或工作流修改遇到兼容测试失败时，只记录结果并停止，不要诊断、重跑或扩大任务范围。
7. 编码、修 Bug 和普通 Review 都要做下方「编码与 Review 的防复发检查」。
8. 新增只在某个 MoviePilot 后端版本起才成立的功能、入口或提示前，必须先对照官方源码确认起始版本，并在 TV 端做版本限制。已解析的更低版本不得走这条新行为，避免用户还在用旧版 MoviePilot 时碰到新功能带来的错误提示或失败。版本读不出时按失败后果选择极性，细则见 `.agents/engineering-invariants.md` §7。不要把已知缺陷门禁的“未知放行”，或取值可用性门禁的“未知隐藏”，套到另一类判断上。登记表里的旧版本仍在支持范围内，不能把“最新已登记版本才有的行为”说成所有已登记版本都会发生。

## 任务路由

本节只决定“当前任务需要读取哪些文件”。不要为了保险一次性读取所有 Prompt。

| 用户意图 | 读取文件 |
| --- | --- |
| 普通 PR Review、检查最近提交、检查分支、临时检查某个文件 | 查看对应 diff / 提交 / 源码；按下方防复发检查表读取工程不变量相关章节 |
| 检查 `MoviePilot-Frontend` / `MoviePilot` 上游更新对 TV 端影响 | `.agents/prompts/frontend-update.md`（行为审查用 `compat-behavior-review.md`） |
| 定时自动检测上游新版本，无破坏时自动登记并开 PR | `.agents/prompts/auto-compat-pr.md`（引用 `frontend-update.md`、行为审查 `compat-behavior-review.md`、OpenAPI 与已发布版本审批 `auto-compat-item-approval.md`、总审 `auto-compat-pr-reviewer.md`） |
| 新增功能、修 Bug、重构、修改生产代码或回归测试 | 先按下方防复发检查表确定相关主题，再读取 `.agents/engineering-invariants.md` 对应章节 |
| 准备发布、生成 Release Notes、创建 GitHub Release | `.agents/prompts/release.md`；起草或修改发布说明时再加载 `release-notes` Skill（`.agents/skills/release-notes/SKILL.md`） |
| 整理 Prompt、文档、工作流 | 读取被修改的相关文件；如新增专项 Prompt，同步更新本路由表 |

## 路由边界

1. 如果用户意图不明确，先按普通只读调查处理；确认任务类型后再读取对应专项 Prompt 或工程不变量章节。
2. 发布类任务必须读取 `.agents/prompts/release.md`；版本号必须由用户提供，Release Notes 必须先给用户确认。

## 编码与 Review 的防复发检查

开始编码或 Review 时，按下表选出本次改动涉及的主题，只读 `.agents/engineering-invariants.md` 对应章节，不要加载全文。

1. **先找完整路径**：从实际用户入口追到请求/模型、状态/缓存和最终 UI 或远端动作；修改共享 helper、模型字段或身份选择时，检索其调用者与并列入口，不能只证明某个 helper 自身正确。
2. **先明确语义再实现**：确认数据归谁、什么输入合法、何时算成功、何时过期，以及取消/失败后如何恢复。优先复用现有 owner、身份、编码、分页和通知机制，不为满足清单新建通用框架。
3. **先问能否从结构上消除**：准备新增守卫、代际计数器、会话快照比对、busy 标志或补救注释前，先按 `.agents/engineering-invariants.md` §0 检查已有结构化机制能否直接覆盖，能覆盖就复用。同一类手写守卫已在两处以上出现、本次要写第三处时，优先抽取或扩展共享机制；语义确实不同的，说明保留独立实现的理由；适合抽取但改动面超出本次任务的，说明范围限制并列为结构性遗留，不要默默复制。
4. **用相关反例验证**：从下表和详细章节选择本次可能破坏的边界，优先通过生产入口验证用户结果；按风险选择测试，不要求每个小改动跑遍所有矩阵。共享代码修改还须检查其他消费者，不能靠源码字符串或默认初始值断言宣称回归已覆盖。
5. **保留裁决与证据边界**：规则约束新增行为和本次实际修改；已接受例外只检查是否被扩大。修 Bug 先说明触发与影响，完成后说明实际验证和未验收部分。

| 本次改动涉及 | 必须防止的同类错误 | 工程不变量章节 |
| --- | --- | --- |
| 新增守卫、计数器、快照比对、补救注释或源码守卫测试 | 已有机制能覆盖却在调用点重复手写；把修复经过写进生产代码 | §0 |
| 登录、重登、权限、凭据恢复、跨 `await` 发布 | 旧请求写新会话；重试换账号执行；持久化失败让旧凭据复活 | §1 |
| 模型、媒体/人物/订阅身份、解码与重编码 | UI ID 当业务 ID；来源/季号丢失；合法稀疏字段拖垮整批；原值保存后改变 | §2、§10 |
| 缓存、图片、预载、页面重入/回前台 | 跨账号复用；旧结果覆盖强刷；缓存清了但 UI 没刷新；任务无人使用仍驻留 | §3 |
| 保存、删除、Fork、整理、下载等 mutation | 确认后换目标或反转动作；重复提交；畸形 2xx 当成功；部分受理后整批重试 | §4 |
| 分页、轮询、SSE、多阶段加载 | 排序不稳定；过滤空批当终页；EOF 当成功；辅助失败/慢请求阻断主流程 | §5 |
| tvOS 控件、Sheet、焦点、图片与长文本 | 模态与底层同时处理 Menu；不可达/无语义控件；静态测试冒充真机验收 | §6 |
| 上游接口、权限、来源、站点、筛选能力 | 用错版本或权威域；把默认当全部；把未知当启用；以客户端隐藏代替授权 | §7 |
| 按后端版本阻止某功能（已知缺陷版本门禁） | 范围写宽成 `< 某版本`；版本读不出或未登记时误禁用；把“未知放行”套到权限判断上 | §7“已知缺陷版本门禁” |
| 新功能、新入口或副作用提示依赖特定后端版本 | 旧版 MoviePilot 误走新行为；门禁极性用反；把最新登记版本的行为说成全部已登记版本都有 | §7“新行为版本限制” |
| 日志、用户反馈、回归测试 | 失败静默或反馈不可见；测试绕过真实入口；把未运行写成通过 | §8 |
| 新增或修改 API、网络请求、重试或重定向（含媒体服务器、Top Shelf 和图片下载） | 按 HTTP 方法猜读写；跳转丢正文或泄露凭据；写入结果未确认就重发或提示重试 | §9“请求语义与重定向”，涉及写入加读 §4，图片加读 §3 |
| baseURL、动态 path、query、表单编码、图片 URL | 特殊字符变参数；重复转义；丢反代前缀；整串替换破坏第三方 URL | §9 |
| 表单、Picker、筛选/排序、派生显示与子观察对象 | 隐藏值偷偷提交；无法恢复默认/清空；归一化破坏原值；状态改变但画面不更新 | §10 |

具体规则、反例与已接受例外以 `.agents/engineering-invariants.md` 为准。

## 运行环境与测试策略

### 0. 本项目标准验证命令

本项目是 Xcode tvOS App 工程（`MoviePilot-TV.xcodeproj`，Scheme `MoviePilot-TV`），不是 Swift Package。**`swift build`、`swift test`、`swift package resolve` 都不算验证**，`generic/platform=tvOS` 的归档式编译也不能代替本机 Simulator 构建和测试。

**多个 AI 可以同时构建和测试。** 同一仓库共用主工作树下最多 10 个固定缓存目录，按需创建。每次调用只占一个，优先复用已有的 `DerivedData`，忙就立即试下一份。脚本退出时释放锁，保留缓存给下次使用。按调用分配，不给某个 AI 或分支长期占用。

在当前工作树根目录执行。把下表中的 `python3 scripts/test-tvos.py` 换成 `run_moviepilot_tvos`，参数原样保留。在同一条 shell 命令中定义并调用以下函数。

```sh
run_moviepilot_tvos() {
  local main_worktree suffix cache errors code
  main_worktree=$(git -c core.quotePath=false worktree list --porcelain | sed -n '1s/^worktree //p')
  test -n "$main_worktree" || return 1
  for suffix in '' -2 -3 -4 -5 -6 -7 -8 -9 -10; do
    cache="$main_worktree/.test-tvos-cache/DerivedData$suffix"
    code=0
    errors=$(python3 scripts/test-tvos.py --derived-data-path "$cache" "$@" 2>&1 >&3) || code=$?
    case "$code:$errors" in
      "1:测试构建目录正在使用，"*) continue ;;
    esac
    test -z "$errors" || printf '%s\n' "$errors" >&2
    return "$code"
  done
  echo '10 个构建目录都在使用，尚未执行验证' >&2
  return 75
} 3>&1
```

- 直接验证当前工作树的源码和未提交改动。不要为构建、测试或排除无关改动而复制仓库、用 `git archive` 解包、另建工作树或切换主工作树的分支。无关改动影响验证时说明范围，不得擅自还原或暂存。
- 由脚本实际加锁决定目录是否空闲，不能看 `.lock` 文件是否存在。只有锁被占用才换目录，构建或测试失败按原规则处理。10 个全忙时先做其他工作，稍后重新尝试全部目录。不要另开第 11 份、删锁、清缓存或中断别人的任务。
- 小修复只选直接相关的回归用例，多个 `--only-testing` 合到同一次调用。除非需要复现才能定位问题，不先在旧版本跑一轮。只改文档或 Prompt 时做轻量检查，不启动 Xcode。
- **只共享构建缓存。** 模拟器仍由脚本每次新建并在结束后删除本次设备。不要用日常模拟器，不要 `erase`、`shutdown all`、`delete all`，不要清理用户日常的 DerivedData。手动调用 `xcodebuild` 时同样要用自己新建的设备、独立构建目录、`-configuration Testing`，并带 `-parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1`。

| 场景 | 命令 |
| --- | --- |
| 日常修改、提交（commit） | `python3 scripts/test-tvos.py`（单版本 Debug 构建，不跑测试）；需要定向回归时加 `--only-testing <用例或套件>` |
| `develop` 线：在 `develop` 上、从 `develop` 拉出的分支、目标是 `develop` 的 PR，以及它们的后续修复 | 接手、Commit、Push 或开 PR 时，已有提交说明或会话记录写明该改动跑过测试，就不再重复构建或测试。未验证的改动只跑上一行的单版本构建，按需加 `--only-testing`。不跑 `--full` 或三版本矩阵，覆盖下面几行 |
| 用户明确说 Push（`develop` 线之外） | `python3 scripts/test-tvos.py --full --runtime 27.2`（单版本全套，与 CI 相同） |
| 同一分支后续 Push，没改 Top Shelf（`TopShelfShared/`、`MoviePilot-TV-TopShelf/`、`TopShelf*`） | 上一条加 `--skip-top-shelf`；只登记兼容版本的分支第一次 Push 也可以用 |
| 改动涉及渲染、布局、调度、播放或系统版本门禁 | `python3 scripts/test-tvos.py --full`（tvOS 18.5、26.5、最新 27.x 三版本矩阵，不接受 `--skip-top-shelf`） |
| 发版只改版本信息 | 见 `.agents/prompts/release.md`「验证」 |
| 续签脚本、打包脚本、Bundle ID 配置 | 另跑 `bash -n scripts/apple-tv-renew.sh` 和 `python3 -m unittest discover -s scripts/tests` |

- 普通修改、修 Bug、Review、看效果都不构成全量测试授权，不要为提前验收反复跑全套。构建失败先修构建，不继续后续版本或测试。
- 三版本矩阵开始前确认三个 runtime 都已安装，缺一个就报错，不要悄悄只跑最新版本。
- 模拟器构建和测试保留本地 ad-hoc 签名（`CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`），不要用 `CODE_SIGNING_ALLOWED=NO`：关闭签名会丢失 App Group 权限，Top Shelf 退回静态图片。修改签名、打包或共享组时，除了测试通过，还要核对实际的共享容器访问和首页展示。
- Test action 使用独立的 `Testing` 配置和 Bundle ID（`org.chantxu.MoviePilot-TV.Testing`），有自己的 App Group、钥匙串和偏好容器，不会覆盖日常 Debug App。
- 发布 IPA 必须经 `python3 scripts/package-ipa.py --app <.app> --output <.ipa>` 打包，不要直接压缩 `.app`；本地 ad-hoc 签名不能当作真机可安装的开发者签名。PR CI 只跑 Simulator 构建、测试和脚本回归，IPA 构建与打包只在 `Release` 工作流执行，细节见 `docs/signing-and-packaging.md`。
- 真实后端兼容测试默认跳过。只有明确要求时才加 `--include-backend-tests` 并用 `--only-testing` 限定套件，命令、开关和副作用约束见 `docs/backend-compatibility-tests.md`。它在 `Testing started` 后可能几分钟没有输出，不要当成卡死，看 `.xcresult` 再下结论。
- 新增或修改会访问真实后端的测试前，先确认它会不会改数据或触发后台动作（订阅搜索、reset、暂停/恢复、保存订阅、重新整理、添加/删除下载或订阅等）。优先写只读测试；确实需要副作用的放进 `BackendCompatibilitySideEffectTests` 这类显式副作用套件，带独立开关、限制目标、记录并恢复原状态。
- 普通修改后兼容测试跑不通时，记录失败命令、用例和错误摘要后停下，如实报告；只有当前任务就是新增或修改兼容测试，或用户要求排查兼容失败时，才继续诊断。
- 脚本或 CI 改了标准命令时，同步本节。

### 1. 真实开发环境（Mac + Xcode）

能在 macOS 上执行 `xcodebuild`、有 tvOS SDK 时：

1. 按上表选择验证范围。用户查看效果期间优先保证日常 Xcode 可用，不占用它的构建目录。
2. 文档或 Prompt 修改，有可用的轻量检查就跑；没有就说明“文档-only 变更，无可运行测试”。
3. 单版本构建或定向测试失败时不提交，`develop` 线上也不 Push；完整验收失败时不 Push。用户明确要求保留失败状态时，在提交说明里写清失败命令和原因。
4. Commit 与 Push 前，在最终回复或提交说明里列出实际运行过的命令和结果。

### 2. 非真实开发环境（无 Xcode、只读代码平台、GitHub API、网页编辑器、Linux 容器等）

不能执行 `xcodebuild` 时，可以改代码、文档、Prompt 和工作流，但要说明当前环境无法本地构建和测试，在 PR 描述或最终回复里写清原因和合并前要补跑的测试。不要把“无法运行测试”写成“测试通过”，也不要用 `swift build` 冒充验证。

### 3. 合并前要求

合并前，相关构建和测试必须已经通过（非真实开发环境的改动要在 GitHub Actions 或真实 Mac/Xcode 环境补跑），或者用户明确接受未通过、未运行的风险。

## Git 工作流

1. 没有用户明确允许，不执行 `git commit`、`git push`，不创建 Pull Request；私自开 PR 属于严重违规。“写好”“整理好”“提交到 GitHub”都不算允许，要单独确认。唯一例外是用户配置的定时任务按 `.agents/prompts/auto-compat-pr.md` 自动登记上游版本：各项审批和总审都通过后可以自动 commit、push 到 `compat-<tag>` 并开 PR，但不得合并或推 `main`；交互式对话里跑这个流程仍要先问用户。
2. 不直接向 `main` 提交。唯一例外是 `.agents/prompts/release.md` 的发布流程：新版本信息直接在最新 `main` 上改，不建分支、不开 PR。发布之外单独改 `compatibility.json` 不属于例外。
3. 其他修改都先基于最新 `main` 建独立分支，分支名用 `<type>/<简短描述>`，例如 `fix/paginator-loading-state`、`docs/update-readme`。
4. Commit Message 格式：

```text
<type>/<scope>: <summary>
```

- `<type>` 用 `feat`、`fix`、`chore`、`refactor`、`test`、`docs` 等常见类型；`<scope>` 简短描述修改范围，例如 `ci`、`paginator`、`readme`；`<summary>` 用中文简洁说明改了什么。
- 除纯格式调整、拼写修正等极小变更外，必须有中文正文：2-4 条简短项目符号，说明改了什么、为什么改、影响哪些用户可见行为或兼容边界、跑过哪些验证。

示例：

```text
fix/paginator: 防止过期加载结果覆盖列表

- 取消或切换页面后，旧分页请求返回时不再写回当前列表。
- 保留现有分页 API，只在结果发布前增加请求代际校验。
- 已补充分页生命周期回归测试，并通过 tvOS Simulator 测试。
```

5. 用户允许开 PR 时，改完再开 PR 让用户审查。除非用户明确要求合并且相关构建和测试已通过，否则不合并。

### 长期保留分支

保留 `ai/ui-preview-mode` 及远程 `origin/ai/ui-preview-mode`。这是 UI 预览测试分支，不计划合并到 `main`；清理分支时不要删除它。

## 文档维护规则

1. `.agents/prompts/` 下的专项 Prompt 是具体任务规则的唯一来源；新增专项 Prompt 或工程指南时，同步更新本文件的任务路由表。
2. `.agents/engineering-invariants.md` 只维护经多个模块验证的长期工程底线，不写一次性修复过程、历史统计或尚未裁决的假设。
3. `AGENTS.md` 只维护入口、路由、通用项目约束和 Git 工作流。
4. 实现细节（为什么这样构建、缓存放哪、某个参数的原因）写在对应脚本或代码的注释里，不写进文档。
5. `README.md` 面向用户，只写用户需要看的信息，不写测试数量、测试类名、内部实现或验证流水。
