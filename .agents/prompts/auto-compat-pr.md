# 上游兼容自动登记

定时检查上游 MoviePilot 有没有新的稳定版本。对照源码确认 TV 不受影响后，自动登记这个版本并开 PR；用户只会扫一眼就合并，所以拿不准就不开 PR，只写报告。

每一轮都按新会话处理：从读本文件开始，不依赖上一轮的记忆。做到哪一步以 GitHub 上的 PR 和分支为准。

## 红线

- 不合并 PR，不推 `main`，不对远端强制推送（不 `push --force`）。
- 只改下方“登记要改的文件”。需要改 TV 业务代码、模型、请求或新增版本门禁时，不属于本流程，写报告交给用户。
- 只在专用 worktree `../MoviePilot-TV-auto-compat` 里改。主工作区只允许往被 Git 忽略的 `.upstream-contracts/` 写快照。
- 交互式对话里跑本流程时，commit、push、开 PR 前先停下来问用户（`AGENTS.md` Git 工作流第 1 条）。

## 1. 先看有没有在途的 PR

```bash
gh pr list --state open --json headRefName,url \
  --jq '.[] | select(.headRefName | startswith("ai/compat-"))'
```

有未合并的 `ai/compat-*` PR 就报告链接后结束，等用户合并后下一轮再继续。

## 2. 确定这一轮登记哪个版本

1. 主仓库执行 `git fetch origin main --tags`，从 `origin/main:MoviePilot-TV/Models/BackendCompatibility.swift` 读出最新登记版本 `<prev>`，再从 `origin/main:docs/upstream-openapi-manifest.json` 读出 `<prev>` 登记时的 40 位提交 `<prev_recorded_commit>`（清单里缺少 `<prev>` 时停下报告）。
2. 查询官方远端标签，**不要整库执行 `git fetch --tags`**（上游 CI 会在发布时强推覆盖已有标签，整库拉取会被 `v3.0.0` 等无关老标签或未登记版本重指的 `would clobber existing tag` 误拦）：
   - 在 `../MoviePilot` 和 `../MoviePilot-Frontend` 各用 `git remote -v` 找到指向 `github.com/jxxghp/MoviePilot`、`github.com/jxxghp/MoviePilot-Frontend` 的官方远端（不一定叫 `origin`）。
   - 在 `../MoviePilot` 执行 `git ls-remote --tags <官方远端>`（有 `^{}` 行时取剥离后的 commit 哈希）：
     - 确认 `<prev>` 仍在官方远端（若已消失，写报告停下），记下其当前远端提交 `<prev_remote_commit>`；
     - 只看官方稳定版本（三段数字加可选的 `-N` 热修复后缀，跳过 beta、rc 等），找出**比 `<prev>` 新的最早一个**稳定版本 `<tag>` 及其远端提交 `<tag_remote_commit>`。上游连发多个版本时，一轮只登记最早一个，下一个等这次的 PR 合并后再处理，不要跳号。
3. 如果没有比 `<prev>` 新的稳定版本：
   - `<prev_remote_commit> == <prev_recorded_commit>` 时，报告“已是最新”并结束；
   - `<prev_remote_commit> != <prev_recorded_commit>` 时，**不要报告“已是最新”**：拉取 `<prev_remote_commit>`（及本地缺失时的 `<prev_recorded_commit>`，均不动本地 `<prev>` 标签）查看 `<prev_recorded_commit>..<prev_remote_commit>`，写报告告知用户 `<prev>` 被上游前移及变更摘要（含 `version.py` 的 `FRONTEND_VERSION` 是否变化、是否影响 TV 接口），本轮不登记。
4. 已有 `ai/compat-<tag>` 的已关闭 PR，说明用户拒绝过，报告后结束。远端已有 `ai/compat-<tag>` 分支却没有 PR，报告给用户处理，不要自己续跑。
5. 按需拉取后端提交与标签，并核验 `<prev>` 是否合法前移：
   - 同步尚未登记的候选标签：`git fetch <官方远端> +refs/tags/<tag>:refs/tags/<tag>`；
   - 确认本地存在 `<prev_recorded_commit>`（`git cat-file -e <prev_recorded_commit>^{commit}`；缺失时执行 `git fetch <官方远端> <prev_recorded_commit>`，仍拉不到就写报告停下）；
   - 若 `<prev_remote_commit> != <prev_recorded_commit>`（`<prev>` 被上游前移），额外拉取提交对象 `git fetch <官方远端> <prev_remote_commit>`（**不要覆盖本地 `<prev>` 标签**），并检查三个反向区间：
     - `git log --oneline <prev_remote_commit>..<prev_recorded_commit>`
     - `git log --oneline <tag>..<prev_recorded_commit>`
     - `git log --oneline <tag>..<prev_remote_commit>`

     上游发布标签通常是挂在 `v3` 主线上的单个 `build(plugin-market):` 快照提交（只改默认插件市场配置）。这三个反向区间必须各自为空，或仅含那个自动插件市场快照提交（无任何业务代码提交）；否则说明发布历史被回退、重写或 `<prev>` 越过了 `<tag>`，写报告停下，本轮不登记。校验通过时继续，并将本轮后端核对基线固定为 **`<prev_recorded_commit>`**（绝不用前移后的 `<prev>` 标签当起点）。
6. 确定并按需拉取配套 Web 版本：
   - 从 **`<prev_recorded_commit>:version.py`**（不是前移后的 `<prev>` 标签）读出 `<prev_web>`，从 `<tag>:version.py` 读出 `<target_web>`；任一侧缺少有效 `FRONTEND_VERSION` 时写报告停下。
   - 在 `../MoviePilot-Frontend` 用 `git ls-remote --tags <官方远端>` 确认 `<target_web>` 存在，执行 `git fetch <官方远端> +refs/tags/<target_web>:refs/tags/<target_web>`。
   - 确定 Web 核对起点 `<prev_web_base>`：优先取 `origin/main:docs/backend-version-compatibility.md` 上一节记录的 Web 目标提交（如能在本地解析，可顺带覆盖 `<prev_web>` 标签自身被上游前移引入的改动）；上一节未记录或本地解析不到时，若本地缺少 `<prev_web>` 再按需拉取 `refs/tags/<prev_web>:refs/tags/<prev_web>`，以 `<prev_web>` 为起点并在报告/文档写明。确认 `<prev_web_base>` 在 `<target_web>` 历史上（若出现业务分叉或回退，写报告停下）。

## 3. 准备 worktree

```bash
WT=../MoviePilot-TV-auto-compat
[ -d "$WT" ] || git worktree add --detach "$WT" origin/main
git -C "$WT" checkout --detach --force origin/main
git -C "$WT" clean -fd
```

这个目录专给本流程用，每轮开始都重置到 `origin/main`。`clean` 不带 `-x`，保留被忽略的构建缓存，后续构建是增量的。

## 4. 核对上游改动

1. 按 `.agents/prompts/frontend-update.md` 第 3–5 节完整核对：后端看 `<prev_recorded_commit>..<tag>` 的全部提交（`<prev>` 前移时自然包含 `<prev_recorded_commit>..<prev_remote_commit>` 的全部前移提交）；Web 看 `<prev_web_base>..<target_web>` 的全部提交。不要只看 OpenAPI 差异就下结论。
2. OpenAPI 结构差异，在主仓库运行，快照写进主仓库共享的 `.upstream-contracts/`（只生成 `<tag>`，不要用 `--tag <prev>` 覆盖已有旧快照）：

   ```bash
   python3 scripts/dump-upstream-openapi.py --tag <tag>
   python3 scripts/dump-upstream-openapi.py --diff-baseline <tag> \
     --baseline ../MoviePilot-TV-auto-compat/MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json
   ```

   已有 `<tag>` 快照时，`provenance-<tag>.json` 里的 `commit` 等于 `git rev-parse <tag>^{commit}` 才能复用，否则重新生成。确认 `--diff-baseline` 首行打印的基线版本等于 `<prev>`（worktree 刚重置到 `origin/main`，该基线钉死在 `<prev_recorded_commit>`，不受 `<prev>` 标签前移影响）。

3. TV 契约检查，在 worktree 里运行（在修改 `openapi-baseline.json` 之前；不设 `MOVIEPILOT_COMPAT_UPSTREAM_BASELINE` 时默认加载 worktree 里的 `openapi-baseline.json` 作为 `<prev_recorded_commit>` 基线），完整原始输出落盘供审查子代理直读：

   ```bash
   CONTRACT_LOG=/tmp/mp-tv-auto-compat-<tag>-contract.log
   MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=<主仓库>/.upstream-contracts/openapi-<tag>.json \
   python3 scripts/test-tvos.py --runtime 27.2 \
     --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests 2>&1 | tee "$CONTRACT_LOG"
   ```

   有 review 或下方可放行的响应未使用字段 failure 时这个用例会断言失败，逐条看报告归类。同一份报告会打印两遍（一次直接输出，一次在断言信息里），不要重复计数。编译失败、快照加载失败、报告不完整，一律按失败停下。

**以下任一情况只写报告、不开 PR**：有必须修的问题；需要改 TV 代码或新增门禁；OpenAPI 改了顶层 `security`；契约检查有不满足下方放行门槛的 failure；OpenAPI 删了路径或 schema 且无法证明与 TV 调用链完全隔离（见下）；有 `defaultChanged`、`deprecated` 类 review 而说不清影响；语义变化拿不准（认证、权限、订阅写回、整理目标、SSE 等）。

**零引用 / 未使用字段放行门槛**（仅以下两类可放行，不满足即停；证据均须写入 `docs/backend-version-compatibility.md` 与 PR 正文「结论」，交独立审查子代理复核）：
- **OpenAPI 删路径 / 删 schema**：无未解析 `$ref`，且被删路径本身与 `--diff-baseline` 列出的被删 schema 全部旧基线引用路径，在 `TVAPIContractCatalog`（含 `dynamicFamilies` 对应的动态探索/推荐路径）、`MoviePilot-TV/`、`TopShelfShared/` 与 `MoviePilot-TV-TopShelf/` 均不可达（静态零引用且不属于服务端动态下发或 Top Shelf 持久化的路径族；旧基线无路径引用但属共享基础类型且拿不准时仍停）。
- **契约检查响应未使用字段 failure**：所有 failure 均仅来自相对旧基线的**响应字段**变化（绝不含路径/方法缺失、请求参数、请求体或响应整包结构消失），去重后的每个字段路径经核实均不在 `MoviePilot-TV/`、`TopShelfShared/` 与 `MoviePilot-TV-TopShelf/` 任何解码或读取路径中（且不破坏原始 JSON 透传），且第 6 步刷新基线后自比测试 `0 failure`；只要有一个字段被 TV 读取或拿不准即停。

报告格式沿用 `frontend-update.md`，开头写明为什么停下；如果 `<prev>` 被上游前移且问题已出现在前移区间内，在开头醒目提醒用户评估是否从 `compatibility.json` 撤销 `<prev>`；如果因权限、可见范围或业务语义变化停下，必须同时对照配套 Web 源码写明 Web 端是否同样受限、是否多了管理员侧处理入口，方便用户直接判断。停下时不往任何地方写 `docs/frontend-update-todo.md`，清点出的功能候选只列在报告里；只有进入第 5 节登记时，才写进 worktree 里的这个文件。

## 5. 登记要改的文件

写法照最近一次“登记 MoviePilot”提交（`git log -i --grep='登记 MoviePilot'`）和最近一次基线刷新提交：

- `MoviePilot-TV/Models/BackendCompatibility.swift`：登记表末尾加 `<tag>`。
- `MoviePilot-TV-Tests/SystemVersionInfoTests.swift`：`latestCompatibleMoviePilotVersion` 断言、登记表数组、边界用例（原来标 `.newerThanRegistry` 的 `<prev>` 下一个热修复：如果它就是 `<tag>`，改为 `.registered`，否则改为 `.unregistered`；加上 `<tag>` 和不带 v 的写法为 `.registered`；`<tag>` 的下一个热修复为 `.newerThanRegistry`，例如 v3.3.2 → v3.3.2-1，v3.3.1-1 → v3.3.1-2）。
- `README.md`：MoviePilot 版本徽章。
- `docs/backend-version-compatibility.md`：“已登记版本”表**保留 `<prev>` 首次登记时的行不动**，末尾加 `<tag>` 一行（40 位提交、配套 Web、一句话说明）；若本轮 `<prev>` 被上游前移，在表下方的前移说明段记明 `<prev>` 从 `<prev_recorded_commit>` 前移到 `<prev_remote_commit>`（含前移提交数和 `FRONTEND_VERSION` 是否变化），并注明前移区间里引入的新能力若日后按版本门禁接入，起始版本必须定为 `<tag>`；加一节 `### <prev> → <tag> 核对范围与边界`，照上一节的格式，写明实际提交范围（前端起止提交写完整 40 位哈希；`<prev>` 前移时注明以 `<prev_recorded_commit>` 为起点覆盖了前移区间）、各域结论（按零引用门槛放行的路径/schema 删除或响应未使用字段 failure 须写明证据）、必须修与功能候选、`compatibility.json` 的决定和验证边界；同步「上游 OpenAPI 快照对比」段里“仓库里的契约基线已刷新到”那句的版本号。**不要在本文件回填第 6 节 `--full` 的总用例数，也不要留占位文字**（测试命令与用例数只写在 commit message 和 PR 正文，避免跑完测试再改文件导致日志过期被迫重跑）。
- `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`：换成 `<tag>` 快照的紧凑单行格式：
  `python3 -c 'import json,sys; s=json.load(open(sys.argv[1],encoding="utf-8")); open(sys.argv[2],"w",encoding="utf-8").write(json.dumps(s,ensure_ascii=False,separators=(",",":")))' <主仓库>/.upstream-contracts/openapi-<tag>.json MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`
- `MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift`：`baseline.version` 断言改为 `<tag>`。
- `docs/upstream-openapi-manifest.json`：保留 `<prev>` 旧条目不动，按 `provenance-<tag>.json` 追加 `<tag>` 一条（tag、commit、appVersion、sha256、pathCount、schemaCount），更新 `generatedAt`。不要用 `--write-manifest` 重建。
- `docs/upstream-openapi-matrix.md`：矩阵表给 `<tag>` 加一行（数字取自 `--diff-baseline`，即从 `<prev_recorded_commit>` 到 `<tag>` 的完整增量），同步顶部的执行日期与版本计数、“路径只增不删”的版本区间（若本轮有路径移除则同步改写）以及底部“仓库里提交的基线已刷新到”段落里的版本号；若 `<prev>` 被上游前移，在顶部说明段补充一句，写明 `<prev>` 行保留首次登记快照，`<tag>` 行统计从 `<prev_recorded_commit>` 到 `<tag>` 的完整增量。
- `compatibility.json`：自己判断。合并后这个文件会直接下发给已安装的用户，所以看的是**已发布的那版 App**，不是 `main`。同时满足以下三条才把 `<tag>` 追加到当前 `MARKETING_VERSION`（`Configuration/Base.xcconfig`）对应的段：
  - 这一段已经包含 `<prev>`；
  - `origin` 上有标签 `v<MARKETING_VERSION>`；
  - 对照这个标签的源码，那版 App 本身就兼容从 `<prev_recorded_commit>` 到 `<tag>` 的完整区间，不依赖之后还没发布的 TV 改动（满足此条件时，`<prev>` 的快进前移本身不阻碍追加 `<tag>`）。

  标签不存在或判断不了就不改，不改也要在 PR 里写明原因。
- `docs/frontend-update-todo.md`：只有清点出新的功能候选才写。

## 6. 验证

全部第 5 节文件改完且确认没有占位文字后，再在 worktree 里一次性运行（跑完后不要再改 worktree 里的文档去回填用例数）：

```bash
LOG=/tmp/mp-tv-auto-compat-<tag>-full.log
python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf 2>&1 | tee "$LOG"
```

日志写在 worktree 外面，交给审查子代理核对。失败就修登记文件（只限上面的清单）后重跑。修不好就写报告结束。之后无论因为什么改了文件（包括审查返工），都要重跑这条命令，日志以最后一次为准。不要把没跑的写成通过。

## 7. 独立审查（必须做）

commit 之前，启动一个**新的子代理**，要求它读 `.agents/prompts/auto-compat-pr-reviewer.md` 并照做。它必须能读到 worktree 和 `../MoviePilot`、`../MoviePilot-Frontend`。交给它的只是事实：

- worktree 路径、`<prev>` → `<tag>`、前后端实际提交范围（含 `<prev_recorded_commit>`、若 `<prev>` 前移则附 `<prev_remote_commit>`，以及 `<prev_web_base>` → `<target_web>`）；
- 第 4 步的 `--diff-baseline` 输出和契约检查原始日志路径 `$CONTRACT_LOG`；
- 第 6 步的命令和日志路径 `$LOG`；
- 拟用的 commit message 和 PR 正文。

不要告诉它你的结论，也不要暗示它放行。按它输出的第一行处理：

- `VERDICT: APPROVE`：进入第 8 步。
- `VERDICT: FIX_BEFORE_PR`：只按它列的问题改清单内的文件，重跑第 6 步的 `--full`，再开**一个新的**子代理复审。只允许返工一次，第二次还不是 APPROVE 就当 BLOCK。
- `VERDICT: BLOCK`，或第一行不是合法的 VERDICT：不提交，把审查意见附在报告里结束。

## 8. 提交、推送、开 PR

```bash
git -C "$WT" add -A && git -C "$WT" commit   # message 格式见下
git -C "$WT" push origin HEAD:refs/heads/ai/compat-<tag>
gh pr create --base main --head ai/compat-<tag> --title "[AI] chore/compat: 登记 MoviePilot <tag>" --body "..."
```

Commit message 遵守 `AGENTS.md`：标题 `[AI] chore/compat: 登记 MoviePilot <tag>`，正文 2–4 条，写上游范围和结论、改了哪些文件（含 `compatibility.json` 的决定）、功能候选、验证结果和审查结论。

PR 正文开头先放一屏摘要，让用户扫一眼就能判断：

```markdown
## 结论
- `<prev>` → `<tag>`：后端 N 个提交（基线 `<prev_recorded_commit 短哈希>`），Web `<prev_web>` → `<target_web>` M 个提交；无破坏性变化，未改 TV 业务代码。
- （仅当 `<prev>` 被上游前移时保留本行）**注意：`<prev>` 曾被上游前移**（`<prev_recorded_commit 短哈希>` → `<prev_remote_commit 短哈希>`，多 K 个提交，配套 Web 是否变化），本轮已从旧基线全量核对；前移区间内的新能力若日后加版本门禁须自 `<tag>` 起算。
- （仅当本轮按零引用门槛放行了 OpenAPI 删除或响应未使用字段 failure 时保留本行）**零引用放行**：<被删路径/schema 及旧基线引用路径；或契约 failure 去重字段路径及 TV 源码零读取结论>。
- （仅当交互式会话中用户明确拍板放行了其他临时例外时保留本行）**用户确认例外**：<例外内容与理由>。
- `compatibility.json`：<已追加到 X.Y.Z 段 / 未改，原因>
- 功能候选：<无 / 条目>
- 验证：`test-tvos.py --full --runtime 27.2 --skip-top-shelf` Y 个用例 0 失败；独立审查 APPROVE<（返工过一次：…）>
- 未做：真实后端测试、三版本矩阵；Top Shelf 由 PR CI 跑

## 核对细节
<OpenAPI 差异与契约 review 逐条结论；认证权限、订阅写回、整理存储、搜索下载与 SSE、媒体服务器与图片各一句；功能候选清点表>
```

推完不用清理 worktree，下一轮开始时会重置。
