# 上游兼容自动登记

定时检查上游 MoviePilot 有没有新的稳定版本。对照源码确认 TV 不受影响后，自动登记这个版本并开 PR。用户只会扫一眼就合并。

**分工**：你负责查资料、列清单、改登记文件、跑测试。**你没有放行权。** 可能影响 TV 的上游变化，要一项一项交给新的子代理审批（第 5 步），你觉得明显没事的也要交。提交前再交一个子代理做总审（第 8 步）。不要把“这条有没有影响”这种技术判断推给用户。只有审批没通过时才写报告交给用户。

每一轮都按新会话处理：从读本文件开始，不依赖上一轮的记忆。做到哪一步以 GitHub 上的 PR 和分支为准。

## 红线

- 不合并 PR，不推 `main`，不对远端强制推送（不 `push --force`）。
- 只改第 6 步列出的登记文件。需要改 TV 业务代码、模型、请求或新增版本门禁时，不属于本流程，写报告交给用户。
- 只在专用 worktree `../MoviePilot-TV-auto-compat` 里改。主工作区只允许往被 Git 忽略的 `.upstream-contracts/` 写快照。
- 交互式对话里跑本流程时，commit、push、开 PR 前先停下来问用户（`AGENTS.md` Git 工作流第 1 条）。

## 1. 先看有没有在途的 PR

```bash
gh pr list --state open --json headRefName,url \
  --jq '.[] | select(.headRefName | startswith("ai/compat-"))'
```

有未合并的 `ai/compat-*` PR 就报告链接后结束，等用户合并后下一轮再继续。

## 2. 确定这一轮登记哪个版本

1. 主仓库执行 `git fetch origin main --tags`。从 `origin/main:MoviePilot-TV/Models/BackendCompatibility.swift` 读出最新登记版本 `<prev>`，再从 `origin/main:docs/upstream-openapi-manifest.json` 读出 `<prev>` 登记时的 40 位提交 `<prev_recorded_commit>`。清单里没有 `<prev>` 就停下报告。
2. 在 `../MoviePilot` 和 `../MoviePilot-Frontend` 用 `git remote -v` 找到指向 `github.com/jxxghp/MoviePilot`、`github.com/jxxghp/MoviePilot-Frontend` 的官方远端（不一定叫 `origin`），用 `git ls-remote --tags <官方远端>` 查标签，有 `^{}` 行时取剥离后的提交。**不要整库 `git fetch --tags`**：上游发布时会强推覆盖已有标签，整库拉取会报 `would clobber existing tag`。
   - 记下 `<prev>` 在远端的当前提交 `<prev_remote_commit>`。远端没有 `<prev>` 了就停下报告。
   - 找出比 `<prev>` 新的**最早一个**稳定版本 `<tag>` 及其提交。稳定版本是三段数字加可选的 `-N` 热修复后缀，跳过 beta、rc。一轮只登记一个，不跳号。
3. 没有更新的稳定版本时：`<prev_remote_commit>` 等于 `<prev_recorded_commit>` 就报告“已是最新”并结束；不相等说明 `<prev>` 被上游前移，拉取这个提交（不动本地 `<prev>` 标签），把 `<prev_recorded_commit>..<prev_remote_commit>` 的变更摘要写成报告（含 `version.py` 的 `FRONTEND_VERSION` 是否变化），本轮不登记。
4. 已有 `ai/compat-<tag>` 的已关闭 PR，说明用户拒绝过，报告后结束。远端已有 `ai/compat-<tag>` 分支却没有 PR，报告给用户处理，不要自己续跑。
5. 拉取后端：
   - `git fetch <官方远端> +refs/tags/<tag>:refs/tags/<tag>`；本地没有 `<prev_recorded_commit>` 时按提交单独拉，拉不到就停下报告。
   - `<prev>` 被前移时，再按提交拉 `<prev_remote_commit>`（不动本地 `<prev>` 标签），然后看三个反向区间：`<prev_remote_commit>..<prev_recorded_commit>`、`<tag>..<prev_recorded_commit>`、`<tag>..<prev_remote_commit>`。每个区间必须为空，或者只有一个 `build(plugin-market):` 快照提交（上游发布时自动生成，只改默认插件市场配置）。否则说明发布历史被改写，停下报告。
   - **后端核对起点永远是 `<prev_recorded_commit>`**，不是前移后的 `<prev>` 标签。
6. 确定配套 Web：
   - 从 `<prev_recorded_commit>:version.py` 和 `<tag>:version.py` 读出 `FRONTEND_VERSION`，得到 `<prev_web>`、`<target_web>`。任一侧读不到就停下报告。
   - 用 `ls-remote` 确认 `<target_web>` 存在，然后 `git fetch <官方远端> +refs/tags/<target_web>:refs/tags/<target_web>`。
   - Web 核对起点 `<prev_web_base>`：优先用 `origin/main:docs/backend-version-compatibility.md` 上一节记录的 Web 目标提交。没记录或本地解析不到时，用 `<prev_web>` 标签（缺了按标签拉），并在文档里写明。确认它在 `<target_web>` 的历史上，否则停下报告。

## 3. 准备 worktree

```bash
WT=../MoviePilot-TV-auto-compat
[ -d "$WT" ] || git worktree add --detach "$WT" origin/main
git -C "$WT" checkout --detach --force origin/main
git -C "$WT" clean -fd
```

这个目录专给本流程用，每轮开始都重置到 `origin/main`。`clean` 不带 `-x`，保留被忽略的构建缓存，后续构建是增量的。

## 4. 查资料

1. 按 `.agents/prompts/frontend-update.md` 第 3–5 节读全部提交：后端 `<prev_recorded_commit>..<tag>`，Web `<prev_web_base>..<target_web>`。不要只看 OpenAPI 差异。功能候选清点照做。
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

## 5. 逐项审批

先清掉上一轮留下的 `/tmp/mp-tv-auto-compat-<tag>-item*.md` 和 `/tmp/mp-tv-auto-compat-<tag>-released.md`，再列出待审批项，写进 `/tmp/mp-tv-auto-compat-<tag>-items.md`：

- 契约日志里的每条 failure 和 review。同一处上游 schema 改动引起的合并成一项，写全涉及的接口和字段路径。
- `--diff-baseline` 里删掉的每个路径和 schema。删掉的 schema 连同它列出的旧基线引用路径一起抄上；打印了“旧基线存在未解析 $ref”那行注意时，原样抄进每个删 schema 的项。
- OpenAPI 顶层 `security` 的变化。
- 读提交时看到的、可能碰到 TV 已用接口或行为的变化：登录与 401/403、权限、订阅身份与写回、整理与存储、下载、SSE 与分页、媒体服务器、图片代理。拿不准算不算的，也列上。

每项写编号、原始证据（日志原文、diff 片段、上游提交哈希）和涉及的接口。**不写你的判断。** 一项都没有就直接进第 6 步。合并后超过 15 项，说明这是大版本，不逐项审批，写报告交给用户。

每项开一个**新的**子代理，让它读 `.agents/prompts/auto-compat-item-approval.md` 并照做。交给它：worktree 路径、`../MoviePilot` 和 `../MoviePilot-Frontend`、后端与 Web 的核对范围、这一项的原文。不要附你的看法。每份输出原样存成 `/tmp/mp-tv-auto-compat-<tag>-item-<编号>.md`。

- 每项第一行都是 `APPROVAL: PASS`：进入第 6 步。
- 任何一项是 `BLOCK` 或 `UNSURE`，或者第一行不合法：不登记，写报告结束，附上这些项的审批原文。不要自己反驳审批结论，也不要换子代理重审到通过为止。

停下写报告时，格式沿用 `frontend-update.md`，开头写为什么停。如果 `<prev>` 被前移且问题出在前移区间，开头提醒用户评估是否从 `compatibility.json` 撤销 `<prev>`。停下时不写 `docs/frontend-update-todo.md`，功能候选只列在报告里。

## 6. 登记要改的文件

写法照最近一次“登记 MoviePilot”提交（`git log -i --grep='登记 MoviePilot'`）：

- `MoviePilot-TV/Models/BackendCompatibility.swift`：登记表末尾加 `<tag>`。
- `MoviePilot-TV-Tests/SystemVersionInfoTests.swift`：`latestCompatibleMoviePilotVersion` 断言和登记表数组。边界用例：原来标 `.newerThanRegistry` 的 `<prev>` 下一个热修复，如果就是 `<tag>` 改为 `.registered`，否则改为 `.unregistered`；`<tag>` 和不带 v 的写法为 `.registered`；`<tag>` 的下一个热修复为 `.newerThanRegistry`（例如 v3.3.2 → v3.3.2-1，v3.3.1-1 → v3.3.1-2）。
- `README.md`：MoviePilot 版本徽章。
- `docs/backend-version-compatibility.md`：
  - “已登记版本”表保留旧行，末尾加 `<tag>` 一行（40 位提交、配套 Web、一句话说明）。
  - `<prev>` 被前移时，在表下方的前移说明段写明从哪个提交前移到哪个提交、多少个提交、`FRONTEND_VERSION` 是否变化，并注明前移区间里的新能力日后加版本门禁时从 `<tag>` 起算。
  - 加一节 `### <prev> → <tag> 核对范围与边界`，照上一节的格式写：提交范围（Web 起止写完整 40 位哈希）、各审批项一句话结论和 TV 证据、功能候选、`compatibility.json` 的决定、验证边界。
  - 同步「上游 OpenAPI 快照对比」段里“仓库里的契约基线已刷新到”的版本号。
  - **不要写第 7 步的用例数，也不要留占位文字。** 用例数只写在 commit message 和 PR 正文里，免得跑完测试再改文件又要重跑。
- `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`：换成 `<tag>` 快照的紧凑单行格式：
  `python3 -c 'import json,sys; s=json.load(open(sys.argv[1],encoding="utf-8")); open(sys.argv[2],"w",encoding="utf-8").write(json.dumps(s,ensure_ascii=False,separators=(",",":")))' <主仓库>/.upstream-contracts/openapi-<tag>.json MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`
- `MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift`：`baseline.version` 断言改为 `<tag>`。
- `docs/upstream-openapi-manifest.json`：旧条目不动，按 `provenance-<tag>.json` 追加 `<tag>`（tag、commit、appVersion、sha256、pathCount、schemaCount），更新 `generatedAt`。不要用 `--write-manifest` 重建。
- `docs/upstream-openapi-matrix.md`：矩阵表加 `<tag>` 一行（数字取自 `--diff-baseline`），同步顶部执行日期与版本计数、“路径只增不删”的版本区间（本轮有路径删除时如实改写）、底部基线版本号。`<prev>` 被前移时在顶部补一句：`<tag>` 行统计的是从 `<prev_recorded_commit>` 起的完整增量。
- `compatibility.json`：这个文件合并后会直接下发给已安装的用户，所以看的是**已发布的那版 App**，不是 `main`。第 5 步的审批审的是 `main`，不能直接套用。当前 `MARKETING_VERSION`（读 `Configuration/Base.xcconfig`）对应的段已经有 `<prev>`、`origin` 上有标签 `v<MARKETING_VERSION>` 时，开一个**新的**子代理，按 `auto-compat-item-approval.md` 的「已发布版本审批」一节做，交给它第 5 步的清单和全部审批输出、核对范围、已发布标签，输出存成 `/tmp/mp-tv-auto-compat-<tag>-released.md`。第一行是 `APPROVAL: PASS` 才把 `<tag>` 追加到这一段。不是 `PASS`，或者前两条不满足，就不改这个文件，在 PR 里写明原因，登记照常继续。
- `docs/frontend-update-todo.md`：只有清点出新的功能候选才写。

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
- `--diff-baseline` 的输出、`$CONTRACT_LOG`、待审批项清单、每项审批输出和已发布版本审批输出（做了的话）的路径；
- 第 7 步的命令和 `$LOG`；
- 拟用的 commit message 和 PR 正文。

按它输出的第一行处理：

- `VERDICT: APPROVE`：进入第 9 步。
- `VERDICT: FIX_BEFORE_PR`：只按它列的问题改。要求补交审批的项，按第 5 步开新的子代理审批，有一项不是 `PASS` 就停下报告。清单因此变了、而本轮改了 `compatibility.json` 时，按第 6 步重做已发布版本审批（覆盖旧的输出文件）；不是 `PASS` 就把 `compatibility.json` 改回去，在 PR 里写明原因，其余登记继续。改完重跑第 7 步，再开一个新的子代理复审。只返工一次，第二次还不是 APPROVE 就当 BLOCK。
- `VERDICT: BLOCK`，或者第一行不合法：不提交，把审查意见附在报告里结束。

## 9. 提交、推送、开 PR

```bash
git -C "$WT" add -A && git -C "$WT" commit   # message 格式见下
git -C "$WT" push origin HEAD:refs/heads/ai/compat-<tag>
gh pr create --base main --head ai/compat-<tag> --title "[AI] chore/compat: 登记 MoviePilot <tag>" --body "..."
```

Commit message 遵守 `AGENTS.md`：标题 `[AI] chore/compat: 登记 MoviePilot <tag>`，正文 2–4 条，写上游范围和结论、审批项、`compatibility.json` 的决定、功能候选、验证结果和总审结论。

PR 正文开头放一屏摘要：

```markdown
## 结论
- `<prev>` → `<tag>`：后端 N 个提交（起点 `<prev_recorded_commit 短哈希>`），Web `<prev_web>` → `<target_web>` M 个提交；未改 TV 业务代码。
- （仅当 `<prev>` 被前移时）**注意：`<prev>` 曾被上游前移**（`短哈希` → `短哈希`，多 K 个提交，配套 Web 是否变化），本轮已从登记时的提交开始核对；前移区间内的新能力日后加版本门禁须从 `<tag>` 起算。
- 逐项审批：<无 / N 项全部 PASS，每项一句话>
- （仅当审批备注里有上游自身问题、权限或可见范围变化时）**需要你知道**：<是什么，Web 是否一样>
- `compatibility.json`：<已追加到 X.Y.Z 段 / 未改，原因>
- 功能候选：<无 / 条目>
- 验证：`test-tvos.py --full --runtime 27.2 --skip-top-shelf` Y 个用例 0 失败；总审 APPROVE<（返工过一次：…）>
- 未做：真实后端测试、三版本矩阵；Top Shelf 由 PR CI 跑

## 核对细节
<审批项逐条结论与 TV 证据；登录权限、订阅写回、整理存储、搜索下载与 SSE、媒体服务器与图片各一句；功能候选清点表>
```

推完不用清理 worktree，下一轮开始时会重置。
