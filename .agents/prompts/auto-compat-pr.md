# 角色与目标

本文件是 `MoviePilot-TV` **无人值守上游兼容检测与无破坏变更自动登记 PR** 流程的专项规范。

目标：定期检查上游 `MoviePilot` 最新发布标签。在经过**官方远端核验 + 确定性预检 + 完整源码语义审查 + 独立只读子代理复核**、确认**零破坏性变更、无需修改 TV 端业务代码**且**本地验证全通过**后，自动在独立 worktree 中完成兼容版本登记、提交、推送并创建 Pull Request 等待人工审查合并；一旦命中任何风险信号或不确定性，立即中止、清理现场并输出阻断报告，**绝不冒险登记**。

## 授权与安全边界

1. **统一授权口径（与 `AGENTS.md` 一致）**：
   - **无人值守定时自动化**（仅限用户显式配置的后台/定时自动化任务，如通过 `/automation` 创建）：在满足全部门禁、本地验证通过且独立审查返回 `VERDICT: APPROVE` 时，允许自动执行 `git commit`、`git push` 和 `gh pr create`。
   - **交互式对话**：即使用户要求“按本 Prompt 跑一遍”，除非用户在当前或后续消息中**明确授权**执行 commit / push / 开 PR，否则必须停在步骤 6（输出独立审查结论与审批卡），等待用户明确确认后再执行步骤 7。
2. **绝不自动合并**：任何情况下禁止合并 PR，禁止向 `main` 直接推送，禁止 `git push --force`。
3. **按已发布的 TV 二进制核对 `compatibility.json`**：PR 合入 `main` 后，`compatibility.json` 会直接下发给已安装当前 `MARKETING_VERSION` 二进制的 Apple TV 用户。只有在已发布 TV 真实标签 `refs/tags/v<MARKETING_VERSION>`（非同名分支）存在、与发布远端一致且可核验源码差异（`publishedTagVerified == true`），`compatibility.json` 当前段已包含上一登记版本（`segmentContainsBase == true`），且经源码核实已发布 TV 二进制本身不依赖未发布 TV 代码即可兼容 `<tag>` 时，才允许更新 `compatibility.json`；否则必须加 `--skip-remote-manifest` 或中止转人工。
4. **每轮唯一 detached worktree，绝不覆写本地分支或误删他轮现场**：禁止在用户主工作区切换分支或改文件；每轮必须通过 `mktemp -d "/tmp/mp-tv-auto-compat-<tag>.XXXXXX"` 分配**本轮唯一目录**，在其中基于 `origin/main`（或恢复提交）创建 **detached HEAD 临时 worktree**，推送时仅固定远端分支名 `HEAD:refs/heads/ai/compat-<tag>`，绝不创建、重置（`-B`）或删除任何本地同名分支；退出清理时**只清理本轮成功创建的 worktree 与本轮唯一目录**，若 `git worktree add` 未成功则绝不调用 `git worktree remove`。
5. **只允许白名单改动**：自动登记 PR 禁止修改 `MoviePilot-TV/` 下除 `BackendCompatibility.swift` 之外的任何生产源码。只要需要改业务代码、模型、请求形状或新增版本门禁，就不属于“无破坏变更”，必须中止转人工。

---

## 执行流程

### 1. 基于 `origin/main` 的只读预检、官方来源核验与幂等去重

1. 确认同级目录 `../MoviePilot` 与 `../MoviePilot-Frontend` 均存在且为合法 Git 仓库；任一缺失直接报错退出。
2. 在主仓库执行 `git fetch origin main --tags`（只刷新远程跟踪分支与已发布 TV tag，不切换主工作区分支）。
3. **严格从 `origin/main` 与官方远端标签做第一层只读预检**（`compat-preflight.py` 默认强制校验官方 GitHub 主机与路径 `github.com/jxxghp/MoviePilot`、`github.com/jxxghp/MoviePilot-Frontend` 及 TV 发布远端 `github.com/CHANTXU64/MoviePilot-TV`，自动定位匹配远端，只信远端标签、绝不改写本地上游标签、脱敏输出地址与错误诊断；本步 `--skip-openapi` 零上游代码执行）：

```bash
python3 scripts/compat-preflight.py \
  --repo-ref origin/main \
  --fetch \
  --skip-openapi \
  --json
```

4. 读取输出的 `status`、`targetVersion`、`newerStableTags`、`movedRegisteredTags` 与 `remoteManifest`：
   - 若 `status == "up_to_date"` 且 `movedRegisteredTags` 为空：直接汇报“当前 `origin/main` 已是最新兼容版本，无需处理”并结束。
   - 若 `status == "blocked"`（例如 `origin/main` 当前版本状态不一致、缺少官方远端标签或配套 `FRONTEND_VERSION`）：直接输出阻断报告并结束。
   - 若 `movedRegisteredTags` 非空（上游前移了已登记版本的官方远端 tag）：即使没有新版本，也必须输出告警报告提醒人工复核差异；不要自动覆写历史登记提交。
   - 确定目标版本 `<tag>`（默认 `targetVersion`）与固定远端分支名 `ai/compat-<tag>`，执行幂等与失败恢复检查：
     ```bash
     gh pr list --state all --head ai/compat-<tag> --json number,state,url
     git ls-remote --heads origin ai/compat-<tag>
     ```
     - **已有 `OPEN` 或 `MERGED` PR**：直接汇报 PR 链接并幂等退出。
     - **已有 `CLOSED` PR**：尊重人工关闭决定，汇报并退出，不自动重开。
     - **尚无 PR，但远程分支 `origin/ai/compat-<tag>` 已存在**（例如上一轮 push 成功但 `gh pr create` 因网络中断失败）：进入**无 PR 远端分支恢复路径**——
       1. `git fetch origin refs/heads/ai/compat-<tag>:refs/remotes/origin/ai/compat-<tag>`，固定该远端提交 `RECOVER_SHA=$(git rev-parse origin/ai/compat-<tag>)`，并为本轮分配唯一临时目录后再创建 detached worktree：
          ```bash
          RUN_DIR=$(mktemp -d "/tmp/mp-tv-auto-compat-<tag>.XXXXXX")
          WORKTREE="$RUN_DIR/worktree"
          PREFLIGHT_JSON="$RUN_DIR/preflight.json"
          WORKTREE_CREATED=0
          git worktree add --detach "$WORKTREE" "$RECOVER_SHA" && WORKTREE_CREATED=1
          ```
          （若 `git worktree add` 失败，`WORKTREE_CREATED` 仍为 `0`，只删除本轮空 `"$RUN_DIR"` 并中止，绝不对其他路径执行 `git worktree remove`。）
       2. 校验祖先关系 `git -C "$WORKTREE" merge-base --is-ancestor origin/main "$RECOVER_SHA"`；
       3. **按已提交范围核对白名单与完整差异**：`git -C "$WORKTREE" diff --name-only origin/main.."$RECOVER_SHA"` 必须严格落在允许的 10 个白名单文件内（绝不使用裸 `git diff`）；
       4. 在 `$WORKTREE` 中针对 `$RECOVER_SHA` 运行完整预检（显式指定主仓库共享缓存目录 `--snapshots-dir <主仓库绝对路径>/.upstream-contracts` 与本轮唯一 `--output "$PREFLIGHT_JSON"`，防止把快照写进恢复 worktree），并严格按 `"$PREFLIGHT_JSON"` 中的 `targetSnapshot` / `targetSha256` 重新跑齐步骤 5 全部 4 项验证，取得绑定到 `$RECOVER_SHA` 的新鲜验证证据：
          ```bash
          python3 scripts/compat-preflight.py \
            --repo-ref origin/main \
            --target <tag> \
            --run-contract-check \
            --snapshots-dir <主仓库绝对路径>/.upstream-contracts \
            --output "$PREFLIGHT_JSON"
          ```
       5. 将 `$RECOVER_SHA`、`origin/main..$RECOVER_SHA` 的已提交差异、`"$PREFLIGHT_JSON"` 与本提交的新鲜验证结果交给步骤 6 独立只读子代理复核；仅当返回 `VERDICT: APPROVE` 时直接补跑 `gh pr create --base main --head ai/compat-<tag>` 完成恢复，并按步骤 7.4 只清理本轮成功创建的资源；若任一校验失败或远端分支陈旧，清理本轮资源后停止并告警转人工清理远端分支（严禁 `git push --force`）。

### 2. 在独立 detached worktree 执行完整两层检测

1. 为本轮分配唯一临时目录并基于最新 `origin/main` 创建 detached HEAD 临时 worktree（绝不使用固定 `/tmp` 路径，绝不使用 `-b`/`-B` 创建或覆写本地分支；只有 `WORKTREE_CREATED=1` 时退出清理才执行 `git worktree remove`）：

```bash
RUN_DIR=$(mktemp -d "/tmp/mp-tv-auto-compat-<tag>.XXXXXX")
WORKTREE="$RUN_DIR/worktree"
PREFLIGHT_JSON="$RUN_DIR/preflight.json"
WORKTREE_CREATED=0
git worktree add --detach "$WORKTREE" origin/main && WORKTREE_CREATED=1
```

2. 在确认候选提交确为官方远端发布标签后，在 `$WORKTREE` 中运行完整预检（`compat-preflight.py` 沿用同一套官方远端主机与路径校验，缺失提交对象按需 `fetch --no-tags` 补齐且不改写本地上游标签；`dump-upstream-openapi.py` 自动在隔离的 `HOME`/`TMPDIR`/`CONFIG_DIR` 下按已核验 commit 生成快照，进度写往 stderr 保证 `--json` 合法；`UpstreamContractSnapshotTests` 显式固定基线并校验单份报告声明数与明细一致）：

```bash
python3 scripts/compat-preflight.py \
  --target <tag> \
  --run-contract-check \
  --snapshots-dir <主仓库绝对路径>/.upstream-contracts \
  --output "$PREFLIGHT_JSON"
```

3. **必须完成完整源码语义审查**：严格遵循 `.agents/prompts/frontend-update.md` 第 3–5 节，完整阅读后端 `baseCommit..targetCommit` 与配套前端 `baseWebCommit..targetWebCommit` 区间内的全部提交与相关 diff，逐条评估：
   - API 端点与 Schema、订阅写回、整理/存储语义、下载任务与权限、认证与登录错误文案、SSE 结束语义、媒体服务器与图片代理；
   - `OpenAPIContractChecker` 报告中的每一条 `review`（确认均属于向后兼容的可选字段或 TV 已兼容路径，无往返写回遗漏、无语义反转）；
   - **已发布 TV 二进制远端清单专项核对**：查看预检报告中的 `remoteManifest`：
     - 若 `publishedTagVerified == false`（缺失 `v<MARKETING_VERSION>` 标签无法核验源码差异）或 `segmentContainsBase == false`（上一登记版本未写入当前已发布 TV 段），**禁止**更新 `compatibility.json`（必须加 `--skip-remote-manifest` 或中止转人工）；
     - 若 `publishedTagVerified == true` 且 `segmentContainsBase == true` 但 `tvSourceChangedSincePublishedTag` 非空，必须对照已发布 TV tag（`v<MARKETING_VERSION>`）的源码及其 `compatibility.json` 已登记的最高后端版本重新核对，确认已发布 TV 二进制本身不依赖 `v<MARKETING_VERSION>..origin/main` 之间未发布的 TV 代码即可安全兼容 `<tag>`；无法确认或存在依赖时，不得更新 `compatibility.json`（改用 `--skip-remote-manifest` 或中止转人工）；
   - 区间内全部用户可见新增/变化能力的功能候选清点（区分「功能候选 / 暂不跟进 / 必须修」）。
   - **禁止只看 OpenAPI 结果或敏感域摘要就跳过源码核对**。

### 3. Auto-Stop 硬门禁（命中任一条立即中止）

以下任一条件成立时，**立即停止自动登记，清理临时 worktree，不提交、不推送、不开登记 PR**，只输出完整的中文阻断报告（沿用 `.agents/prompts/frontend-update.md` 报告格式，顶部注明具体阻断原因）：

1. `compat-preflight.py` 返回 `status == "blocked"` 或退出码非 `0`（包含：缺少官方远端标签或 `FRONTEND_VERSION`、配套前端 tag 不存在、OpenAPI 删除路径/schema、顶层 `security` 变化、快照生成失败、或 `UpstreamContractSnapshotTests` 出现任何非纯普通 review 的异常退出/截断报告）。
2. `OpenAPIContractChecker` 检出任意 `failure`（`failureCount > 0`），或检出 `defaultChanged` / `deprecated` 等行为语义 review。
3. 源码审查发现任何 **必须修** 项，或需要修改 `MoviePilot-TV/` 中除 `BackendCompatibility.swift` 之外的任何生产代码 / 新增版本门禁。
4. 源码中存在无法确定对 TV 影响的语义变更（例如认证/权限、订阅写回边界、整理目标解析逻辑变动但结论不明确）。
5. 一次跨越多个版本（`len(newerStableTags) > 1`）且包含较多中大型特性变动，无法逐个版本清晰确认零破坏（若为连续小修版本且全部确认无破坏，需按顺序逐版生成快照、核对并在登记表中依次登记每个精确版本，不能跳过中间版本直接推断兼容）。

### 4. 无破坏变更机械同步与文档撰写

仅当步骤 3 全部绿灯放行时，在 `$WORKTREE` 内执行：

1. **机械同步确定性文件**（**必须显式传入本轮 `"$PREFLIGHT_JSON"` 中的 `--commit`、`--sha256` 与 `targetSnapshot` 所在目录 `--snapshots-dir`**，锁定本轮已审查的提交与快照，防止共享缓存被替换；脚本会先全量内存渲染并校验，写盘失败或后置校验失败自动回滚；若不满足已发布 TV 远端清单更新前提，必须附加 `--skip-remote-manifest`）：

```bash
TARGET_SNAPSHOT=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["openapi"]["targetSnapshot"])' "$PREFLIGHT_JSON")
python3 scripts/bump-compat-version.py \
  --version <tag> \
  --commit <preflight.backend.targetCommit> \
  --sha256 <preflight.openapi.targetSha256> \
  --frontend-version <target_web_tag> \
  --summary "<简洁准确的一句话版本表说明>" \
  --storage-note "<涉及的存储/整理接口或 —>" \
  --snapshots-dir "$(dirname "$TARGET_SNAPSHOT")"
```

2. **撰写语义文档**：
   - 在 `docs/backend-version-compatibility.md` 补写 `### <prev> → <tag> 核对范围与边界` 小节，如实写明后端/Web 提交范围、核对点、已发布 TV 二进制远端清单判定、必须修与功能候选结论、以及“契约部分为源码对照，未运行真实后端兼容测试”的验证边界。
   - 若清点出新的「功能候选」，写入 `docs/frontend-update-todo.md`；无新增候选则不改该文件。

3. **白名单自检**：核对 `git -C "$WORKTREE" status --short` 与 `git -C "$WORKTREE" diff --name-only`，确认修改文件**全部落在以下 10 个文件之内**且无多余未追踪文件（否则立即中止并排查）：
   - `MoviePilot-TV/Models/BackendCompatibility.swift`
   - `compatibility.json`（仅在已发布 TV 标签已核验、包含上一版且已确认旧二进制兼容时改动）
   - `README.md`
   - `MoviePilot-TV-Tests/SystemVersionInfoTests.swift`
   - `MoviePilot-TV-Tests/OpenAPI/Fixtures/openapi-baseline.json`
   - `MoviePilot-TV-Tests/OpenAPI/OpenAPIContractOfflineTests.swift`
   - `docs/upstream-openapi-manifest.json`
   - `docs/upstream-openapi-matrix.md`
   - `docs/backend-version-compatibility.md`
   - `docs/frontend-update-todo.md`（可选）

### 5. 本地验证（全部通过后才可进入独立审查）

在 `$WORKTREE` 内依次执行以下 4 条命令（普通路径与远端分支恢复路径均严格复用本轮 `"$PREFLIGHT_JSON"` 中的 `targetSnapshot` 与 `targetSha256`），任一失败即中止、按步骤 7.4 清理本轮资源并汇报失败命令与原因：

```bash
python3 scripts/bump-compat-version.py --check --verify-preflight "$PREFLIGHT_JSON"
python3 -m unittest discover -s scripts/tests
TARGET_SNAPSHOT=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["openapi"]["targetSnapshot"])' "$PREFLIGHT_JSON")
MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT="$TARGET_SNAPSHOT" \
  python3 scripts/test-tvos.py --runtime 27.2 \
  --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests
python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf
```

说明：
- `--verify-preflight "$PREFLIGHT_JSON"` 会同步核验 `targetSnapshot` 文件实际 SHA-256、`provenance`、`docs/upstream-openapi-manifest.json` 最新条目与本轮预检的 `targetCommit` / `targetSha256` 完全一致，随后 `UpstreamContractSnapshotTests` 直接使用该 `TARGET_SNAPSHOT`，避免恢复或冷缓存时缺文件或校验到另一份缓存。
- 纯兼容版本登记分支未改 Top Shelf 与业务渲染代码，按 `AGENTS.md` 允许本地验收使用 `--skip-top-shelf`，Top Shelf 全套由 PR CI 兜底。
- 禁止用 `swift test` 替代上述 `test-tvos.py` 验收；禁止把未运行项写成已通过。

### 6. 独立子代理审查（强制门禁，提交前必跑）

在执行任何 `git commit`、`git push` 或 `gh pr create` 之前，主代理**必须**启动一名**全新、未参与本次实现的独立子代理**执行独立只读复核：

1. **子代理选型与指令**：
   - 要求子代理完整读取并严格遵守 `.agents/prompts/auto-compat-pr-reviewer.md`，全程保持只读，不得偏离清单乱提无关改动。
   - 优先使用无写权限的只读子代理；但前提是该子代理必须能实际读取 `$WORKTREE` 完整 diff 与同级上游仓库（`../MoviePilot`、`../MoviePilot-Frontend`）。若只读沙盒子代理无法访问工作区外目录，应改用能访问这些目录的独立子代理（严禁其执行任何写操作），绝不允许子代理在读不到真实 diff 时凭主代理摘要盲目放行。
2. **传递给子代理的输入（仅限客观信息，禁止诱导通过）**：
   - 临时 worktree 绝对路径 `$WORKTREE` 与本次模式（普通未提交工作区 / 恢复远端已提交 `$RECOVER_SHA`）；
   - 上游仓库路径 `../MoviePilot`、`../MoviePilot-Frontend` 与核对区间 `<prev> → <tag>`（含 `baseCommit..targetCommit`、`baseWebTag..targetWebTag`、目标快照 `sha256`）及官方远端来源；
   - 本轮唯一预检输出文件路径 `"$PREFLIGHT_JSON"`（含 `remoteManifest`、`targetSnapshot` 与 `targetSha256`）；
   - 步骤 5 实际运行的 4 条验证命令与原始结果摘要；
   - 拟使用的 Commit Message 与 PR 正文草稿。
3. **严格按子代理返回的 `VERDICT:` 路由**：
   - **`VERDICT: APPROVE`**：若为无人值守定时自动化（或交互式对话已获用户明确授权），放行进入步骤 7；若为尚未授权的交互式对话，在此输出审批卡与独立审查结论，等待用户确认。
   - **`VERDICT: FIX_BEFORE_PR`**：**最多允许返工 1 轮**——主代理仅针对问题清单在允许的白名单文件内做最小修正、重跑受影响的验证，并**重新启动一名独立审查子代理**复核；若第 2 次仍未返回 `VERDICT: APPROVE`，自动升级为 `BLOCK` 立即中止。
   - **`VERDICT: BLOCK`**，或子代理首行未输出合法的 `VERDICT:`：立即中止自动登记，清理临时 worktree，**不提交、不推送、不开 PR**，将子代理的完整审查意见附在阻断报告中转人工处理。

### 7. 提交、推送、开 PR 与清理

1. 提交（在 detached HEAD 上提交，遵循 `AGENTS.md` 提交格式，正文列出变更范围、OpenAPI 摘要、功能候选、实跑验证结果与独立复核结论）：

```text
[AI] chore/compat: 登记 MoviePilot <tag>

- 核对上游 <prev> → <tag>（后端 N 个提交，配套前端 <prev_web> → <target_web> 共 M 个提交），TV 已用接口、响应字段、权限与写回契约未受影响。
- 同步登记表、README 徽章、SystemVersionInfoTests、OpenAPI 基线/清单/矩阵与兼容核对文档（compatibility.json：<已追加到 X.Y.Z 段 / 已跳过并说明原因>）；功能候选：<无新增 / 具体条目>。
- 验证：bump-compat-version --check 通过；scripts/tests X tests OK；UpstreamContractSnapshotTests（<tag> 自检）2 tests / 0 failures；test-tvos.py --full --runtime 27.2 --skip-top-shelf Y tests / 0 failures / 1 skipped；提交前已通过独立只读子代理审查（VERDICT: APPROVE）。
```

2. 推送到固定远端分支名并创建 PR（不创建本地分支、不使用 `--force`）：

```bash
git -C "$WORKTREE" push origin HEAD:refs/heads/ai/compat-<tag>
gh pr create --base main --head ai/compat-<tag> \
  --title "[AI] chore/compat: 登记 MoviePilot <tag>" \
  --body "<按下方模板填写>"
```

3. **PR 正文模板（一屏审批卡）**：

```markdown
## 兼容核对摘要
- **后端版本跨度**：`<prev>` → `<tag>`（`<base_sha>..<target_sha>`，N 个提交，官方远端已核验）
- **配套 Web 跨度**：`<prev_web>` → `<target_web>`（M 个提交）
- **判定结论**：无破坏性变更，无需修改 TV 生产代码；已自动登记并刷新 OpenAPI 基线。
- **远端 `compatibility.json` 状态**：<已追加至当前已发布 TV `vX.Y.Z` 段（已核验 `vX.Y.Z` 标签与源码确认兼容，合入 `main` 后将下发给已安装客户端） / 未更新（原因：…）>

## OpenAPI 契约预检
- **结构对比**：`+A/-0` paths、`+B/-0/C` schemas、D 其它组件、E 变化操作
- **TV 契约检查（刷新基线前，显式固定基准快照为基线）**：0 failure / K review
  - <逐类列出 review 项及确认不影响 TV 的依据；0 review 则写“无”>

## 源码语义核对（敏感域）
- **认证与权限**：<核对结论>
- **订阅与写回**：<核对结论>
- **整理与存储**：<核对结论>
- **搜索、下载与 SSE**：<核对结论>
- **媒体服务器与图片**：<核对结论>

## 新增功能候选清点
| 来源 | 用户可见能力 | TV 现状 | 判定 | 处理 |
| --- | --- | --- | --- | --- |
| ... | ... | ... | 功能候选 / 暂不跟进 | 已写入 `docs/frontend-update-todo.md` / 仅留记录 |

## 本地验证与独立复核
- `python3 scripts/bump-compat-version.py --check`：通过
- `python3 -m unittest discover -s scripts/tests`：X tests OK
- `UpstreamContractSnapshotTests`（`<tag>` 快照对照新基线）：2 tests / 0 failures
- `python3 scripts/test-tvos.py --full --runtime 27.2 --skip-top-shelf`：Y tests / 0 failures / 1 skipped
- 独立只读子代理审查：`VERDICT: APPROVE`（若经历 1 轮 `FIX_BEFORE_PR` 返工，简述已修正项）
- 未运行项：未连真实后端，未跑三版本矩阵，Top Shelf 域由本 PR 的 CI 全套兜底。
```

4. **现场清理（成功、中止或失败均须执行，且只清理本轮成功创建的资源）**：

```bash
if [ "$WORKTREE_CREATED" = "1" ]; then
  git worktree remove --force "$WORKTREE"
fi
[ -n "$RUN_DIR" ] && rm -rf "$RUN_DIR"
```

（本流程每轮通过 `mktemp -d` 分配独立目录，只有 `WORKTREE_CREATED=1` 时才删除本轮创建的 `$WORKTREE`，绝不误删并发运行的其他轮 worktree；使用 detached HEAD worktree，不创建也不删除任何本地分支；若因 `gh pr create` 失败已推送远程分支，下次运行会经步骤 1 的无 PR 远端分支恢复路径续跑。保留主仓库 `.upstream-contracts/` 缓存。）
