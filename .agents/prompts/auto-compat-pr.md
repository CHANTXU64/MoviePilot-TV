# 上游兼容自动登记

定时检查上游 MoviePilot 有没有新的稳定版本。对照源码确认 TV 不受影响后，自动登记这个版本并开 PR；用户只会扫一眼就合并，所以拿不准就不开 PR，只写报告。

每一轮都按新会话处理：从读本文件开始，不依赖上一轮的记忆。做到哪一步以 GitHub 上的 PR 和分支为准。

## 红线

- 不合并 PR，不推 `main`，不 `--force`。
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

1. 主仓库执行 `git fetch origin main --tags`，从 `origin/main:MoviePilot-TV/Models/BackendCompatibility.swift` 读出最新登记版本 `<prev>`。
2. 拉取上游官方标签。`../MoviePilot` 和 `../MoviePilot-Frontend` 各用 `git remote -v` 找到指向 `github.com/jxxghp/MoviePilot`、`github.com/jxxghp/MoviePilot-Frontend` 的远端（不一定叫 `origin`），然后 `git fetch <官方远端> --tags`。**不要加 `--force`**：报 `would clobber existing tag` 说明上游前移了已有标签（v3.2.9 出过这种事），写进报告，这一轮不登记。
3. 只看官方稳定版本：三段数字加可选的 `-N` 热修复后缀，beta、rc 等跳过。目标版本 `<tag>` 取**比 `<prev>` 新的最早一个**。上游连发多个版本时，一轮只登记一个，下一个等这次的 PR 合并后再处理，不要跳号。没有更新的版本就报告“已是最新”并结束。
4. 已有 `ai/compat-<tag>` 的已关闭 PR，说明用户拒绝过，报告后结束。远端已有 `ai/compat-<tag>` 分支却没有 PR，报告给用户处理，不要自己续跑。
5. 用 `git rev-parse <prev>^{commit}` 核对 `<prev>` 的提交和 `docs/upstream-openapi-manifest.json` 里记录的是否一致。不一致同样说明标签被前移过，写进报告，这一轮不登记。

## 3. 准备 worktree

```bash
WT=../MoviePilot-TV-auto-compat
[ -d "$WT" ] || git worktree add --detach "$WT" origin/main
git -C "$WT" checkout --detach --force origin/main
git -C "$WT" clean -fd
```

这个目录专给本流程用，每轮开始都重置到 `origin/main`。`clean` 不带 `-x`，保留被忽略的构建缓存，后续构建是增量的。

## 4. 核对上游改动

1. 按 `.agents/prompts/frontend-update.md` 第 3–5 节完整核对：后端看 `<prev>..<tag>` 的全部提交；Web 看两个标签各自 `version.py` 里 `FRONTEND_VERSION` 之间的提交。不要只看 OpenAPI 差异就下结论。
2. OpenAPI 结构差异，在主仓库运行，快照写进主仓库共享的 `.upstream-contracts/`：

   ```bash
   python3 scripts/dump-upstream-openapi.py --tag <prev> --tag <tag>
   python3 scripts/dump-upstream-openapi.py --diff <prev> <tag>
   ```

   已有快照时，`provenance-<版本>.json` 里的 `commit` 等于 `git rev-parse <版本>^{commit}` 才能复用，否则重新生成。

3. TV 契约检查，在 worktree 里运行，用 `<prev>` 快照作基线（路径写主仓库的绝对路径）：

   ```bash
   MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=<主仓库>/.upstream-contracts/openapi-<tag>.json \
   MOVIEPILOT_COMPAT_UPSTREAM_BASELINE=<主仓库>/.upstream-contracts/openapi-<prev>.json \
   python3 scripts/test-tvos.py --runtime 27.2 \
     --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests
   ```

   有 review 时这个用例会断言失败，这是正常的：逐条看报告，判断属于哪一类。同一份报告会打印两遍（一次直接输出，一次在断言信息里），不要重复计数。编译失败、快照加载失败、报告不完整，都不算“只有 review”，按失败处理。

**以下任一情况只写报告、不开 PR**：有必须修的问题；需要改 TV 代码或新增门禁；契约检查有 failure；OpenAPI 删了路径或 schema、改了顶层 `security`；有 `defaultChanged`、`deprecated` 类 review 而说不清影响；语义变化拿不准（认证、权限、订阅写回、整理目标、SSE 等）。报告格式沿用 `frontend-update.md`，开头写明为什么停下。停下时不往任何地方写 `docs/frontend-update-todo.md`，清点出的功能候选只列在报告里；只有进入第 5 节登记时，才写进 worktree 里的这个文件。

## 5. 登记要改的文件

写法照最近一次“登记 MoviePilot”提交（`git log -i --grep='登记 MoviePilot'`）和最近一次基线刷新提交：

- `MoviePilot-TV/Models/BackendCompatibility.swift`：登记表末尾加 `<tag>`。
- `MoviePilot-TV-Tests/SystemVersionInfoTests.swift`：`latestCompatibleMoviePilotVersion` 断言、登记表数组、边界用例（原来标 `.newerThanRegistry` 的 `<prev>` 下一个热修复：如果它就是 `<tag>`，改为 `.registered`，否则改为 `.unregistered`；加上 `<tag>` 和不带 v 的写法为 `.registered`；`<tag>` 的下一个热修复为 `.newerThanRegistry`，例如 v3.3.2 → v3.3.2-1，v3.3.1-1 → v3.3.1-2）。
- `README.md`：MoviePilot 版本徽章。
- `docs/backend-version-compatibility.md`：“已登记版本”表加一行（40 位提交、配套 Web、一句话说明）；加一节 `### <prev> → <tag> 核对范围与边界`，照上一节的格式，写明提交范围、各域结论、必须修与功能候选、`compatibility.json` 的决定和验证边界；同步“契约基线已刷新到”那句的版本号。
- `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`：换成 `<tag>` 快照的紧凑单行格式：
  `python3 -c 'import json,sys; s=json.load(open(sys.argv[1],encoding="utf-8")); open(sys.argv[2],"w",encoding="utf-8").write(json.dumps(s,ensure_ascii=False,separators=(",",":")))' <主仓库>/.upstream-contracts/openapi-<tag>.json MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`
- `MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift`：`baseline.version` 断言改为 `<tag>`。
- `docs/upstream-openapi-manifest.json`：按 `provenance-<tag>.json` 追加一条（tag、commit、appVersion、sha256、pathCount、schemaCount），更新 `generatedAt`。不要用 `--write-manifest` 重建。
- `docs/upstream-openapi-matrix.md`：矩阵表加一行（数字取自 `--diff`），同步顶部的执行日期与版本计数、“路径只增不删”的版本区间和基线段落里的版本号。
- `compatibility.json`：自己判断。合并后这个文件会直接下发给已安装的用户，所以看的是**已发布的那版 App**，不是 `main`。同时满足以下三条才把 `<tag>` 追加到当前 `MARKETING_VERSION`（`Configuration/Base.xcconfig`）对应的段：
  - 这一段已经包含 `<prev>`；
  - `origin` 上有标签 `v<MARKETING_VERSION>`；
  - 对照这个标签的源码，那版 App 本身就兼容 `<tag>`，不依赖之后还没发布的 TV 改动。

  标签不存在或判断不了就不改，不改也要在 PR 里写明原因。
- `docs/frontend-update-todo.md`：只有清点出新的功能候选才写。

## 6. 验证

在 worktree 里运行：

```bash
LOG=/tmp/mp-tv-auto-compat-<tag>-full.log
python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf 2>&1 | tee "$LOG"
```

日志写在 worktree 外面，交给审查子代理核对。失败就修登记文件（只限上面的清单）后重跑。修不好就写报告结束。之后无论因为什么改了文件（包括审查返工），都要重跑这条命令，日志以最后一次为准。不要把没跑的写成通过。

## 7. 独立审查（必须做）

commit 之前，启动一个**新的子代理**，要求它读 `.agents/prompts/auto-compat-pr-reviewer.md` 并照做。它必须能读到 worktree 和 `../MoviePilot`、`../MoviePilot-Frontend`。交给它的只是事实：

- worktree 路径、`<prev>` → `<tag>`、前后端的提交范围；
- 第 4 步的 `--diff` 输出和契约检查报告；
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
- `<prev>` → `<tag>`：后端 N 个提交，Web `<prev_web>` → `<target_web>` M 个提交；无破坏性变化，未改 TV 业务代码。
- `compatibility.json`：<已追加到 X.Y.Z 段 / 未改，原因>
- 功能候选：<无 / 条目>
- 验证：`test-tvos.py --full --runtime 27.2 --skip-top-shelf` Y 个用例 0 失败；独立审查 APPROVE<（返工过一次：…）>
- 未做：真实后端测试、三版本矩阵；Top Shelf 由 PR CI 跑

## 核对细节
<OpenAPI 差异与契约 review 逐条结论；认证权限、订阅写回、整理存储、搜索下载与 SSE、媒体服务器与图片各一句；功能候选清点表>
```

推完不用清理 worktree，下一轮开始时会重置。
