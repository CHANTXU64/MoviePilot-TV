# 上游兼容自动登记

定时检查上游 MoviePilot 有没有新的稳定版本。对照源码确认 TV 不受影响后，自动登记这个版本并开 PR。用户只会扫一眼就合并。

你负责固定版本、收集原始证据、清点功能候选、改登记文件和跑测试。**你没有放行权。** 行为审查和 OpenAPI 审批按第 5 步分派。第 6 步按需单独审已发布版本，第 8 步由新子代理总审。

每一轮都按新会话处理：从读本文件开始，不依赖上一轮的记忆。做到哪一步以 GitHub 上的 PR 和分支为准。

## 红线

- 不合并 PR，不推 `main`，不对远端强制推送（不 `push --force`）。
- 只改第 6 步列出的登记文件。需要改 TV 业务代码、模型、请求或新增版本门禁时，不属于本流程，写报告交给用户。
- 只在专用 worktree `../MoviePilot-TV-auto-compat` 里改。主工作区只允许往被 Git 忽略的 `.upstream-contracts/` 写快照。
- 交互式对话里跑本流程时，commit、push、开 PR 前先停下来问用户（`AGENTS.md` Git 工作流第 1 条）。

## 1. 先看有没有在途的 PR

```bash
gh pr list --state open --json headRefName,url \
  --jq '.[] | select(.headRefName | startswith("compat-"))'
```

有未合并的 `compat-*` PR 就报告链接后结束，等用户合并后下一轮再继续。

## 2. 确定这一轮登记哪个版本

1. 主仓库执行 `git fetch origin main --tags`。从 `origin/main:MoviePilot-TV/Models/BackendCompatibility.swift` 读出最新登记版本 `<prev>`，再从 `origin/main:docs/upstream-openapi-manifest.json` 读出 `<prev>` 登记时的 40 位提交 `<prev_recorded_commit>`。清单里没有 `<prev>` 就停下报告。
2. 在 `../MoviePilot` 和 `../MoviePilot-Frontend` 用 `git remote -v` 找到指向 `github.com/jxxghp/MoviePilot`、`github.com/jxxghp/MoviePilot-Frontend` 的官方远端（不一定叫 `origin`），用 `git ls-remote --tags <官方远端>` 查标签，有 `^{}` 行时取剥离后的提交。**不要整库 `git fetch --tags`**：上游发布时会强推覆盖已有标签，整库拉取会报 `would clobber existing tag`。
   - 记下 `<prev>` 在远端的当前提交 `<prev_remote_commit>`。远端没有 `<prev>` 了就停下报告。
   - 找出比 `<prev>` 新的**最早一个**稳定版本 `<tag>` 及其提交。稳定版本是三段数字加可选的 `-N` 热修复后缀，跳过 beta、rc。一轮只登记一个，不跳号。
3. 没有更新的稳定版本时：`<prev_remote_commit>` 等于 `<prev_recorded_commit>` 就报告“已是最新”并结束；不相等说明 `<prev>` 被上游前移，拉取这个提交（不动本地 `<prev>` 标签），把 `<prev_recorded_commit>..<prev_remote_commit>` 的变更摘要写成报告（含 `version.py` 的 `FRONTEND_VERSION` 是否变化），本轮不登记。
4. 已有 `compat-<tag>`（或旧命名 `ai/compat-<tag>`）的已关闭 PR，说明用户拒绝过，报告后结束。远端已有 `compat-<tag>` 分支却没有 PR，报告给用户处理，不要自己续跑。
5. 拉取后端：
   - `git fetch <官方远端> +refs/tags/<tag>:refs/tags/<tag>`；本地没有 `<prev_recorded_commit>` 时按提交单独拉，拉不到就停下报告。
   - `<prev>` 被前移时，再按提交拉 `<prev_remote_commit>`（不动本地 `<prev>` 标签），然后看三个反向区间：`<prev_remote_commit>..<prev_recorded_commit>`、`<tag>..<prev_recorded_commit>`、`<tag>..<prev_remote_commit>`。每个区间必须为空，或者只有一个 `build(plugin-market):` 快照提交（上游发布时自动生成，只改默认插件市场配置）。否则说明发布历史被改写，停下报告。
   - **后端核对起点永远是 `<prev_recorded_commit>`**，不是前移后的 `<prev>` 标签。
6. 确定配套 Web：
   - 从 `<prev_recorded_commit>:version.py` 和 `<tag>:version.py` 读出 `FRONTEND_VERSION`，得到 `<prev_web>`、`<target_web>`。任一侧读不到就停下报告。
   - 用 `ls-remote` 确认 `<target_web>` 存在，然后 `git fetch <官方远端> +refs/tags/<target_web>:refs/tags/<target_web>`。
   - Web 核对起点 `<prev_web_base>` 取 `origin/main:docs/backend-version-records.json` 中 `<prev>` 的 `webCommit`。本地没有时按提交拉取，拉不到就停下报告。仅历史记录缺少该字段时按 `frontend-update.md` 第 2 节查起点并注明依据。确认它在 `<target_web>` 的历史上，否则停下报告。

## 3. 准备 worktree

```bash
WT=../MoviePilot-TV-auto-compat
[ -d "$WT" ] || git worktree add --detach "$WT" origin/main
git -C "$WT" checkout --detach --force origin/main
git -C "$WT" clean -fd
```

这个目录专给本流程用，每轮开始都重置到 `origin/main`。`clean` 不带 `-x`，保留被忽略的构建缓存，后续构建是增量的。

## 4. 查资料

1. 按 `.agents/prompts/frontend-update.md` 第 3–5 节读全部提交：后端 `<prev_recorded_commit>..<tag>`，Web `<prev_web_base>..<target_web>`。主代理清点用户可见能力，保留可能影响 TV 的原始线索（拿不准也记）。第 5 步统一派审，不要在读到每个提交时单独派审。第 6 步才写 TODO。
2. OpenAPI 快照与差异，在主仓库运行，快照写进主仓库的 `.upstream-contracts/`（只生成 `<tag>`，不要覆盖旧快照）：

   ```bash
   python3 scripts/dump-upstream-openapi.py --tag <tag>
   python3 scripts/dump-upstream-openapi.py --diff-baseline <tag> \
     --baseline ../MoviePilot-TV-auto-compat/MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json
   ```

   已有 `<tag>` 快照时，`provenance-<tag>.json` 里的 `commit` 等于 `git rev-parse <tag>^{commit}` 才能复用，否则重新生成。`--diff-baseline` 首行打印的基线版本应等于 `<prev>`。

3. 契约检查，在 worktree 里、改 `openapi-baseline.json` 之前运行，完整输出落盘：

   ```bash
   CONTRACT_LOG=/tmp/mp-tv-auto-compat-<tag>-contract.log
   MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=<主仓库>/.upstream-contracts/openapi-<tag>.json \
   python3 scripts/test-tvos.py --runtime 27.2 \
     --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests 2>&1 | tee "$CONTRACT_LOG"
   ```

   有 failure 或 review 时这个用例会失败，这是正常的：检查器很保守，查不清的也算 failure。这些条目是要送审的线索，不是结论。只有编译失败、快照加载失败、报告不完整才算检查没跑成，停下报告。同一份报告会打印两遍，不要重复计数。

## 5. 分开审查行为和 OpenAPI

主代理把 `<tag>` 换成实际标签，运行 `mktemp -d "/tmp/mp-tv-auto-compat-<tag>.XXXXXX"`。记下命令打印的绝对路径，后文 `$REVIEW_DIR` 均替换成该路径。跨命令和派给子代理时也用实际路径，不依赖上一条命令设置的变量。

本轮清单和审批原文保存在该目录。给每个子代理 TV worktree 和两个上游仓库的绝对路径、两组起止提交哈希，不附你的判断。

### 5.1 列 OpenAPI 清单

写入 `items.md`，从 A01 编号。保留接口、字段路径、原始日志或 diff。相同上游改动引起的重复报错可以合为一项，保留所有受影响路径。

- 契约日志中的每条 failure 和 review。
- `--diff-baseline` 中移除的路径、操作和 schema。删 schema 要抄全旧基线引用路径和“未解析 $ref”警告。
- 顶层 `security` 与其它组件（含 `securitySchemes`）变化，以及其余可能影响 TV 的结构变化。无法排除影响的也列上。

### 5.2 按职责分派

| 任务 | 何时派 | 提示词及额外输入 | 原始输出 |
| --- | --- | --- | --- |
| 行为变化 | 每轮一次，A 项为零也要派 | `compat-behavior-review.md`，附第 4 步原始线索。要求独立查完整提交区间，自行列 B01 起的行为项 | `behavior.md` |
| OpenAPI | 有 A 项才派。按编号顺序每批最多 15 项，每批一个新子代理 | `auto-compat-item-approval.md` 的 OpenAPI 审批，附 `items.md` 的 A 项、`$CONTRACT_LOG`、`--diff-baseline` 完整输出 | `openapi.md`；分批时为 `openapi-1.md`、`openapi-2.md`… |

把行为审查的 B 项及依据追加到 `items.md`；OpenAPI 审批如顺延补列了漏项，也一并补入 `items.md`。A、B 可涉及同一接口，分别保留结论。核对第 4 步线索的去向。即使 B 项为零，也要将原有风险及 Web 同样遇到的上游问题/权限变化写入备注，功能候选按 `frontend-update.md` 第 5 节清点。

### 5.3 判断能否继续

项数多少不是停下的理由，项多就按 5.2 分批审完。原有风险和功能候选另列，不编号。

- 有明确的 BLOCK、UNSURE 时，停下报告，只列这些项及审批原文。不能换人重审求通过。
- **没通过本节之前，不得改第 6 步的任何文件。**
- 进入第 6 步前，确认所需报告首行均为 `APPROVAL: PASS`，每个编号各有一条 PASS 和依据。零 A 项记录跳过理由，零 B 项仍要有行为审查及排除依据。
- 仅限正文结论已明确通过、只缺首行/编号行/依据或格式不全时，可让原审查人一次补齐该类完整报告（不支持续聊则停下），补齐前将旧报告另存为 `*.previous.md`。主代理原样保存完整回复，不拼接、不代判，不得借补齐覆盖已有 BLOCK/UNSURE 结论。未取得完整通过结论就停下报告。
- 停下时不登记、不写 TODO，按 `frontend-update.md` 写明原因、候选及已有审批原文。若问题落在 `<prev>` 前移区间，提醒用户评估是否从 `compatibility.json` 撤销 `<prev>`。

## 6. 登记要改的文件

写法照最近一次“登记 MoviePilot”提交（`git log -i --grep='登记 MoviePilot'`）：

- `MoviePilot-TV/Models/BackendCompatibility.swift`：登记表末尾加 `<tag>`。
- `MoviePilot-TV-Tests/SystemVersionInfoTests.swift`：更新 `latestCompatibleMoviePilotVersion` 断言和边界用例。原来标 `.newerThanRegistry` 的 `<prev>` 下一个热修复，如果就是 `<tag>` 改为 `.registered`，否则改为 `.unregistered`；`<tag>` 和不带 v 的写法为 `.registered`；`<tag>` 的下一个热修复为 `.newerThanRegistry`（例如 v3.3.2 → v3.3.2-1，v3.3.1-1 → v3.3.1-2）。
- `README.md`：MoviePilot 版本徽章，以及「使用要求」中的适配版本。
- `docs/backend-version-records.json`：旧条目不动（下面 `<prev>` 前移的 `notes` 除外），末尾追加 `<tag>` 一条，字段照上一条写（格式见 `docs/backend-version-compatibility.md`「登记记录」）：`tag`、40 位 `commit`、`web`、`webCommit`（本轮核对到的 Web 目标提交）、一句话 `summary`，`review.range` 写 `<prev> → <tag>`，`review.body` 逐条写提交范围（Web 起止写完整 40 位哈希）、各审批项一句话结论和 TV 证据、功能候选、`compatibility.json` 的决定、验证边界。
  - `<prev>` 被前移时，在 `<prev>` 那一条的 `notes` 里追加：从哪个提交前移到哪个提交、多少个提交、`FRONTEND_VERSION` 是否变化，并注明前移区间里的新能力日后加版本门禁时从 `<tag>` 起算。
  - 改完用 `jq empty docs/backend-version-records.json` 确认 JSON 有效。
  - **不要写第 7 步的用例数，也不要留占位文字。** 用例数只写在 commit message 和 PR 正文里，免得跑完测试再改文件又要重跑。
- `docs/backend-version-compatibility.md`：同步「上游 OpenAPI 快照对比」段里“仓库里的契约基线已刷新到”的版本号。
- `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`：换成 `<tag>` 快照的紧凑单行格式：
  `python3 -c 'import json,sys; s=json.load(open(sys.argv[1],encoding="utf-8")); open(sys.argv[2],"w",encoding="utf-8").write(json.dumps(s,ensure_ascii=False,separators=(",",":")))' <主仓库>/.upstream-contracts/openapi-<tag>.json MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`
- `MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift`：`baseline.version` 断言改为 `<tag>`。
- `docs/upstream-openapi-manifest.json`：旧条目不动，按 `provenance-<tag>.json` 追加 `<tag>`（tag、commit、appVersion、sha256、pathCount、schemaCount），更新 `generatedAt`。不要用 `--write-manifest` 重建。
- `docs/upstream-openapi-matrix.md`：矩阵表加 `<tag>` 一行（数字取自 `--diff-baseline`），同步顶部执行日期与版本计数、“路径只增不删”的版本区间（本轮有路径删除时如实改写）、底部基线版本号。`<prev>` 被前移时在顶部补一句：`<tag>` 行统计的是从 `<prev_recorded_commit>` 起的完整增量。
- `compatibility.json` 直接下发给已安装用户。仅当当前 `MARKETING_VERSION`（读 `Configuration/Base.xcconfig`）对应段已有 `<prev>`、`origin` 存在标签 `v<MARKETING_VERSION>` 时，另派一个新子代理按 `auto-compat-item-approval.md` 的“已发布版本审批”执行。交付最终 A、B 清单、两类审查原文（无 A 项时注明）、核对范围和发布标签。原样保存到 `$REVIEW_DIR/released.md`。只有首行 `APPROVAL: PASS`、全部编号逐项通过且已反查发布以来删改的 TV 调用时，才追加 `<tag>`。即使零项也要反查。其余情况不改该文件，在 PR 说明原因，登记照常继续。
- `docs/frontend-update-todo.md` 按第 5 步清点结果新增或更新功能候选。原有风险只记在兼容文档与报告备注，不写入 TODO，避免把后端内部修复写成 TV 新增接口。

## 7. 验证

第 6 步的文件都改完、确认没有占位文字后，在 worktree 里运行一次：

```bash
LOG=/tmp/mp-tv-auto-compat-<tag>-full.log
python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf 2>&1 | tee "$LOG"
```

失败就只在登记文件范围内修，修完重跑，修不好就写报告结束。之后任何改动（包括总审返工）都要重跑，日志以最后一次为准，要能看到完整的收尾。不要把没跑的写成通过。

## 8. 提交前总审

开一个**新的**子代理，让它读 `.agents/prompts/auto-compat-pr-reviewer.md` 并照做。交给它：

- worktree 路径、`<prev>` → `<tag>`、后端与 Web 的核对范围（含 `<prev_recorded_commit>`，`<prev>` 前移时附 `<prev_remote_commit>`）；
- `--diff-baseline` 的输出、`$CONTRACT_LOG`、第 4 步原始线索、`$REVIEW_DIR` 中的最终清单和各份原始输出（注明跳过的审批及原因）；
- 第 7 步的命令和 `$LOG`；
- 拟用的 commit message 和 PR 正文。

按它输出的第一行处理：

- `VERDICT: APPROVE`：进入第 9 步。
- `VERDICT: FIX_BEFORE_PR` 只返工一次，按总审指出的问题修正。

  1. 需要补查时，只重派涉及的类别。提供完整范围、原编号和待补线索，要求返回该类（分批时为该批）**全部编号的完整新报告**。原编号保留，新增项顺延。把旧报告另存为 `*.previous.md`，新回复原样写入原路径。不得由主代理拼接或改写裁决。
  2. 更新最终清单，按第 5.3 节核对最新完整报告。若补交了审批且本轮改了 `compatibility.json`，重做第 6 步的发布版审批（旧 `released.md` 另存为 `released.previous.md`，新回复原样写入 `released.md`）。未通过就撤回该文件本轮改动并在 PR 说明。
  3. 同步文档和 PR，重跑第 7 步，另派新子代理总审。第二次仍未通过就停止。
- `VERDICT: BLOCK`，或者第一行不合法：不提交，把审查意见附在报告里结束。

## 9. 提交、推送、开 PR

```bash
git -C "$WT" add -A && git -C "$WT" commit   # message 格式见下
git -C "$WT" push origin HEAD:refs/heads/compat-<tag>
gh pr create --base main --head compat-<tag> --title "chore/compat: 登记 MoviePilot <tag>" --body "..."
```

Commit message 遵守 `AGENTS.md`：标题 `chore/compat: 登记 MoviePilot <tag>`，正文 2–4 条，写上游范围和结论、审批项、`compatibility.json` 的决定、功能候选、验证结果和总审结论。

PR 正文开头放一屏摘要：

```markdown
## 结论
- `<prev>` → `<tag>`：后端 N 个提交（起点 `<prev_recorded_commit 短哈希>`），Web `<prev_web>` → `<target_web>` M 个提交；未改 TV 业务代码。
- （仅当 `<prev>` 被前移时）**注意：`<prev>` 曾被上游前移**（`短哈希` → `短哈希`，多 K 个提交，配套 Web 是否变化），本轮已从登记时的提交开始核对；前移区间内的新能力日后加版本门禁须从 `<tag>` 起算。
- 行为审查 <B 项数及结论>，OpenAPI 审批 <A 项数及结论或跳过理由>
- 权限结论：<后端权限与拒绝、配套 Web 入口、数据范围和 TV 调用链的结论>
- （仅当审批备注里有上游自身问题、权限或可见范围变化时）**需要你知道**：<是什么，Web 是否一样>
- `compatibility.json`：<已追加到 X.Y.Z 段 / 未改，原因>
- 功能候选：<无 / 条目>
- 验证：`test-tvos.py --full --runtime 27.2 --skip-top-shelf` Y 个用例 0 失败；总审 APPROVE<（返工过一次：…）>
- 未做：真实后端测试、三版本矩阵；Top Shelf 由 PR CI 跑

## 核对细节
<审批项逐条结论与 TV 证据；登录权限、订阅写回、整理存储、搜索下载与 SSE、媒体服务器与图片各一句；功能候选清点表>
```

推完不用清理 worktree，下一轮开始时会重置。
