# MoviePilot-TV 发布流程

用户提供版本号后，完成发布前检查、起草 Release Notes、写入新版本信息，并在用户确认后创建 GitHub Release。全程使用中文。

## 绝对规则

1. 版本号由用户提供，不要自己决定、递增或推断。没给就停下来要；格式不是 `vX.Y.Z` 或已存在同名版本，停下报告。
2. Release Notes 先给用户确认。确认前不写入代码，也不创建 Release；用户提修改时只改草稿。
3. 未完成、未合并、未验证的内容不写进 Release Notes。
4. `MoviePilot-TV/Models/AppChangelog.swift` 是版本说明的唯一来源。GitHub Release Notes 从 `main` 中对应的 `AppChangelogEntry` 逐项复制，不要重新从提交记录生成或二次改写。
5. 发布是 `AGENTS.md` Git 工作流的唯一例外：新版本信息（下方「新版本信息」列的文件）直接在最新 `main` 上修改，不建分支，不开 PR。待发布的业务功能仍须事先按普通流程合并到 `main`。commit、Push、创建 Release 分别需要用户明确授权。

## 分发渠道

本流程发布 GitHub 侧载 IPA，保留 AetherEngine 的 `BitstreamMediaClock`。如果另行准备 TestFlight 或 App Store 构建，按[苹果渠道构建检查](../../docs/signing-and-packaging.md#苹果渠道构建检查)在对应工作区取消该包特性，运行 `python3 scripts/check-apple-distribution.py`，通过后重新归档。仅关闭应用内 TrueHD 开关或忽略归档警告都无法移除非公开接口。

## 流程

1. 拿到版本号，确认本地 `main` 与 `origin/main` 一致、待发布的业务 PR 都已合并、CI 通过。
2. 收集上一个版本 tag 到 `main` 的变更，加载 `release-notes` Skill（`.agents/skills/release-notes/SKILL.md`）起草，交给用户确认。没有 Skill 加载机制时直接读这个文件。
3. 用户确认后，在 `main` 写入下方「新版本信息」，按「验证」一节跑测试。
4. 用户授权后 commit、Push 到 `main`。
5. 新版本信息推送到 `main` 之后，再经用户确认，用 `main` 中的 Changelog 创建 GitHub Release，末尾补上 `### 兼容版本`。
6. 等 `.github/workflows/release.yml`（Release `published` 触发，Release 配置构建）跑完，确认 `MoviePilot-TV-unsigned.ipa` 已上传。向用户报告 Release 链接、版本号、workflow 状态和产物名称。流程失败时先看日志定位原因，不要换个版本号重发。

任何一步检查失败，停下来向用户列出阻塞项。

## 新版本信息

1. `README.md`：顶部 Release 徽章和安装示例里的 `git checkout tags/v...` 改为新版本号。
2. `Configuration/Base.xcconfig`：唯一一处 `MARKETING_VERSION` 改为不带 `v` 的版本号（发布 `v0.3.1` 写 `0.3.1`），主 App 与 Top Shelf 扩展的三种配置都继承它，不要在别处重复定义。不改 `CURRENT_PROJECT_VERSION`（用户要求递增 build number 时除外），不改 `Configuration/Tests.xcconfig` 的 `MARKETING_VERSION = 1.0`。
3. `MoviePilot-TV/Models/AppChangelog.swift`：新条目放在 `entries` 第一项。`version` 与发布版本号一致，`releaseDate` 用发布日期，`compatibleMoviePilotVersion` 只写内置登记表的最新版本（例如 `v3.3.7`）。已确认的 `highlights`、`updates`、`fixes`、`optimizations` 不再改写。同步 `AppChangelogTests` 里的版本断言。
4. `compatibility.json`：加一段三段 `tvVersion`（不带 `v`），数组只写本版内置登记表的最新版本，与 `compatibleMoviePilotVersion` 一致。内置登记表里已有的版本不用写，旧 TV 版本的段可以删掉（撤销过登记的段除外），原因见 `docs/backend-version-compatibility.md`「远端兼容清单」。

发布之外验证了新的 MoviePilot 版本、或要撤销一个远端登记时，只改 `compatibility.json`，走普通分支和 Pull Request，合并到 `main` 后客户端才拉得到。

## 验证

先看业务提交的记录和对应 PR 的 CI。那些提交已经通过 CI，或本机已对它们跑过三版本全套，就只在最新 tvOS 上跑更新说明和发布清单检查：

```bash
TEST_RUNNER_MOVIEPILOT_VALIDATE_RELEASE_MANIFEST=1 python3 scripts/test-tvos.py --only-testing MoviePilot-TV-Tests/AppChangelogTests
```

它检查清单格式、版本段唯一、本版本有三段精确段、精确段包含 `compatibleMoviePilotVersion`。汇报时写明看过的提交、CI 结果和这次只跑了这个测试，不要写成三版本全套又通过了。对不上已通过的提交、CI 未通过，或改动里还有版本信息以外的内容时，保留环境变量，改用 `--full`（三版本）。不在真实 Mac/Xcode 环境时，说明无法本地测试，并确认 GitHub Actions 已完成验证。

## Release Notes 固定格式

不要改标题、顺序或结构：

```markdown
## 更新内容

- ...

### 新增功能

- ...

### 修复

- ...

### 优化

- ...

### 兼容版本

- 兼容 MoviePilot 后端 v最低 至 v最高。
```

字段对应：`highlights` → `## 更新内容` 下最前面的摘要（新版本首次进入设置页时弹窗显示的唯一内容），`updates` → 新增功能，`fixes` → 修复，`optimizations` → 优化。`### 兼容版本` 没有单独字段。

- 摘要不写兼容 MoviePilot 版本：发布后新验证的版本会通过 `compatibility.json` 更新到设置页，写进弹窗的区间很快就过时。摘要怎么挑、怎么写按 Skill「摘要」一节。
- `## 更新内容` 和摘要不能为空。没有新功能时写最重要的修复或优化，不要拿兼容版本凑数。
- 新增功能、修复、优化没有内容时整节省略，不留空标题，不写“无”。

### 兼容版本

每次发布都写，只有一句：`兼容 MoviePilot 后端 v最低 至 v最高。`

- 最低版本沿用已发布的兼容下限，目前是 v2.15.6（自包含 `BackendProtocol/MoviePilotV2` 的版本起），用户明确要改时才改。
- 最高版本是发布时内置登记表的最新版本，与 `compatibleMoviePilotVersion` 一致；跟上一版相同也照写。
- 不要只写最高版本，那和 v0.4.0 以前只兼容单一版本的说明无法区分。区间里未登记的个别版本不展开成清单。
