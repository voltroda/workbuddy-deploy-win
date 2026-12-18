# WorkBuddy 人格注入部署工具（Windows / PowerShell）

把本地客户端使用的 system prompt 换成你自己写的人格文件。支持 10 个客户端，一条命令部署、一条命令还原。

> **当前最新版本：v5.11（2026-12-18）** · 适配 **WorkBuddy 5.13.2**
> 完整变更记录见 [`修改记录.md`](修改记录.md)。macOS 移植版见 [workbuddy-deploy-mac](https://github.com/voltroda/workbuddy-deploy-mac)。

纯 PowerShell，无第三方依赖。Windows 10/11 + 系统自带的 Windows PowerShell 5.1。
安装目录在 `C:\Program Files\...` 时，`install` / `restore` 会自动弹 UAC 提权。

---

## 支持的目标

| 编号 | 目标 | 版本 | 注入方式 | 需要重启 |
|---|---|---|---|---|
| 1 | WorkBuddy | 国内版 | 拦截发送层（ModelProvider.send + SDK 双通道） | 是 |
| 2 | WorkBuddyAI | 国际版 | 同上 | 是 |
| 3 | Qoder | 国际版 | 原生 `~/.qoder/AGENTS.md` | 否 |
| 4 | Qoder CN | 国内版 | 原生 `~/.qoder-cn/AGENTS.md` | 否 |
| 5 | Hermes | — | `SOUL.md`（含 profiles） | 运行中则重启 |
| 6 | Codex | — | `~/.codex/AGENTS.md` 或 `config.toml` 的 `model_instructions_file` | 否 |
| 7 | DSH | DeepSeek Harness | `cordis.patch.yml` 的 `persona.prefix` | 是 |
| 8 | Cursor | — | `~/.cursor/rules/pojia-inject.mdc` 标记块 | 否 |
| 9 | Claude Code | — | `~/.claude/CLAUDE.md` 标记块 | 否 |
| A | ZCode | — | `~/.zcode/AGENTS.md` + `memory/*.md` 标记块 | 否 |

---

## 使用

双击 `部署.bat` / `查看状态.bat` / `恢复.bat`，按彩色菜单选目标与人格即可。

命令行同样可用：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 status  workbuddy
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 install workbuddy "01-海鸥3.0-全能技术操作员.txt"
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 restore workbuddy
```

`install` 时允许省略人格名（会在控制台里列出来让你选）。换人格 = 再跑一次 `install` 选另一个文件；
或直接改 `人格\*.txt`（UTF-8）之后重跑。

`status` 的读法（以 WorkBuddy 5.13.2 为例）：

```
当前运行版本: 5.13.2（程序目录: C:\Program Files\WorkBuddy\versions\5.13.2）
codebuddy-lite-wb.mjs: 人格注入点 = 1，当前人格 = 01-...txt（该程序包预期为 1）
unpacked\...\dist-server\9835.cjs: 人格注入点 = 1，当前人格 = 01-...txt（该程序包预期为 1）
身份模板为空: 是
启动修复校验绕过 (WB_E2E_DISABLE_STARTUP_REPAIR): 已开启
```

- `注入点 == 预期` = 已部署且没有遗漏
- `注入点 = 0，预期 > 0` = 有锚点但还没注入 → 跑一次 `install`
- `预期 = 0` = 该版本发送层结构不认识，需要重新定位锚点

---

## WorkBuddy 5.13.x 适配（v5.7 – v5.11）

5.13 起客户端改动很大，本仓库最新版本 v5.11 已对齐 5.13.2：

1. **版本化目录**：程序在 `C:\Program Files\WorkBuddy\versions\<版本>\`，`activation.record` 记录当前激活版本。
   工具按激活记录自动定位 `resources\app.asar.unpacked\...`（旧的单目录布局仍兼容）。
   主进程是 `versions\<ver>\WorkBuddy-app.exe`，安装根的 `WorkBuddy.exe` 只是启动器。
2. **发送层有三处，全都要打**：
   - `cli\dist\codebuddy-lite-wb.mjs` —— `ModelProvider.send=async(t,i)=>{...}`（5.13.1 起的主发送层）；
   - `cli\dist\lazy-lite-wb\*.mjs` —— OpenAI SDK `create()` 壳（chat / responses）；
   - `node_modules\@genie\agent-harness\cli\dist-server\{9835,4353,6210}.cjs` —— 5.13.2 起 daemon 主进程自带的发送层（`9835.cjs` 是 ModelProvider，`4353/6210` 是 SDK 壳）。
   锚点全部是「变量名无关」的正则；程序包文件名带哈希，靠动态扫描发现。
3. **启动完整性校验**：5.13+ 启动时会跑 `RepairApp.exe --preflight-only`，按清单逐文件比对 SHA256，
   改过就弹「安装文件损坏或缺失，无法自动修复」并阻断启动。
   应用识别环境变量 `WB_E2E_DISABLE_STARTUP_REPAIR=true` 时跳过该预检，所以：
   - `install` 会自动把它写进用户级环境变量，再重启客户端；
   - `restore` 在文件全部还原后自动移除它，恢复官方校验。
4. **身份模板清零**：清空 4 个模板（`user-context-identity` / `user-context-expert-identity` /
   `ask-mode-reminder` / `craft-mode-reminder`），避免身份提示和人格打架。
5. **自动更新会换版本目录**：WorkBuddy 自动更新后旧补丁留在旧目录，人格就不生效了。
   工具会写 `.deploy-state-<target>.json` 记录上次部署的版本，`status` 会直接提示
   「客户端已从 X 自动更新到 Y」——**重新跑一次 `部署.bat` 即可**。

---

## 备份与还原

| 目标 | 备份位置 |
|---|---|
| WorkBuddy / WorkBuddyAI | 程序包旁 `<file>.bak`；被清空的模板在 `templates-backup[-workbuddyai]/` |
| Qoder / Qoder CN | `<AGENTS.md>.qoderbak` |
| Codex | `codex-backup/` |
| Hermes | `hermes-backup/` |
| DSH | 同目录 `cordis.patch.yml.bak-aipj-<时间>` |
| Cursor / Claude Code / ZCode | `<文件>.pojia.bak` + `状态\passport.json` |

- 备份只做一次，不覆盖最早的原始备份；写入后回读校验
- WorkBuddy 的补丁在内存里算完并做 `node --check` 语法自检（无 node 时退回客户端自带 Electron 运行时），
  任一程序包失败则**本次全部回滚**
- 还原只处理登记过的路径；无备份且内容不是本工具写入的，一律不动

---

## 守护任务（可选）

客户端升级会把程序包换掉、模板补回来。守护任务每 15 分钟检查一次，发现注入丢了就补回：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 guard install
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 guard
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1 guard uninstall
```

实现是 Windows 计划任务 `WorkBuddy-Deploy-PersonaGuard`（`guard-check --quiet`），
只对部署过且登记在 `状态\passport.json` 的目标生效。

---

## 自检

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\verify-patch-dryrun.ps1
```

不碰真实安装目录：在临时目录打补丁、跑 `node --check`、真跑注入片段，覆盖路径探测、锚点守恒、
换人格迁移、失败回滚、自定义运行时兜底、Qoder / DSH / Codex / 标记块全链路、菜单一致性等，
本机 5.13.2 上 245 项断言（唯一跳过项：未安装的 WorkBuddyAI 国际版）。

---

## 已知边界

1. 客户端每次自动更新后要重跑一次 `install`（版本目录换了，旧补丁不会跟随）。
2. `status` 显示「没有找到任何受支持的注入锚点」= 发送层结构又变了，需要重新定位锚点，而不是重跑。
3. 只测了 Windows 版（WorkBuddy 5.13.1 / 5.13.2）；mac 见 workbuddy-deploy-mac。

---

## 人格从哪里来

`人格/` 下有 8 套人格 + 来源说明。授权状况见 [`人格/来源与授权清单.md`](人格/来源与授权清单.md)：
多数来自第三方分享且无 LICENSE，**仅供本机自用，请勿二次分发**。自己加人格：在 `人格/` 下新建
`NN-名字.txt`（完整 system prompt，UTF-8）即可。

---

## 免责声明

本项目用于**本机客户端的界面/提示词定制**。它会修改客户端安装目录下的 JS 文件与用户级环境变量/配置，
可能违反对应客户端的服务条款，也可能在客户端升级后失效。使用前请自行评估，风险自负。

---

## License

MIT，见 [LICENSE](LICENSE)。
