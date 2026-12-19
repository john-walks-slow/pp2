# 检视报告

## 概要

检视范围为 `pp2` 未提交改动：`src/pp2/Private/pp2-core.ps1` 中 watchdog 启停流程的重写（按 `run` 目录派生的命名 Mutex、PID 解析与身份校验、就绪轮询）以及 `tests/Integration/Watchdog.Tests.ps1` 新增的两个集成用例，对照 [诊断文档](261219-watchdog-restart-race.troubleshoot.md) 的修复路径与验收标准。主路径逻辑正确、与诊断结论逐条对应，未发现阻塞问题；遗留风险集中在「启动方在等待期间被中断」留下的孤儿窗口、每次 `pp2 start` 都替换 watchdog 带来的锁持有时长，以及 CHANGELOG 与版本声明未同步。

检视方式：逐行阅读 diff 及上下文（含 `lib/pp2-watchdog.ps1`、`Public/pp2.ps1`、`tests/TestHelpers.ps1`、`pp2.psd1`）。按检视角色约定未运行测试与 lint，以提交方自述的 7/7 通过、lint 仅有既有警告为准。

## 需求对齐

诊断文档的四条修复路径均已落实：

| 修复路径 | 落实位置 | 结论 |
| --- | --- | --- |
| 1. 按 `PP2_HOME/run` 派生 Mutex，串行化启停与 `watchdog.services` 读改写 | `pp2-core.ps1:1005-1039`；`Start-WatchdogProcess`、`Stop-Watchdog`、`Stop-Watching` 均在 `try/finally` 中持锁 | 满足。锁内无嵌套加锁路径，`AbandonedMutexException` 按已获得处理，持有方异常退出不会留下死锁 |
| 2. 先核实旧 watchdog 并等待退出，再启动新进程 | `pp2-core.ps1:1158-1177` | 满足。先清陈旧 PID 文件、再停旧进程、最后起新进程，原「读到新 PID 当旧 PID 杀掉」的时序不再存在 |
| 3. 去掉 `watchdog.pid.new`，等待新 watchdog 自己写出匹配的 PID | `pp2-core.ps1:1179-1202` | 满足。以 PID 相等判定就绪，超时或提前退出均终止子进程并告警 |
| 4. `watchdog-status` / `watchdog-stop` 复用解析与身份校验 | `pp2-core.ps1:1081-1099`、`1690-1697` | 满足 |

验收标准方面：标准 1（并发 start 后只剩一个 watchdog）与标准 2（PID 指向复用的无关进程时不误杀）各有对应集成用例，标准 2 选用的是最严格的情形——无关进程本身也是 `pwsh`。标准 3（连续两次 `pp2 start dsh`）由上述逻辑保证，但没有自动化用例，依赖实机验证。

与诊断文档的差异：

- 路径 1 的「`watchdog.services` 读改写串行化」只覆盖了 pp2 侧的写入方；watchdog 进程自身每轮读取该文件（`lib/pp2-watchdog.ps1:86`）不持锁。影响仅是单轮可能读到空集合，见 N5。
- 新 watchdog 启动失败时，旧 watchdog 已经停止，结果是「没有 watchdog + WARNING」。旧代码先起新再杀旧，失败时旧进程仍在。新行为符合项目「不降级、只报错」的约定，但属于失败模式的变化，应记入 CHANGELOG（S4）。
- `Test-WatchdogProcess` 在命令行不可读时降级为「视为 watchdog」（`pp2-core.ps1:1059-1067`）。这是有意的取舍，代码注释已说明；代价是非提权 shell 无法识别「PID 被一个提权的无关 pwsh 复用」的情况，该场景无法在自动化测试中覆盖。

## 阻塞问题

无。

## 建议修改

| ID | 位置 | 问题 | 建议 |
| --- | --- | --- | --- |
| S1 | `src/pp2/lib/pp2-watchdog.ps1:77`；`src/pp2/Private/pp2-core.ps1:1179-1202` | 单实例保证完全依赖父进程持锁。父进程（`pp2 start`）在 `Start-Process` 之后、新 watchdog 写出 `watchdog.pid` 之前被中断（Ctrl+C、任务被结束）时，锁随之释放，而新 watchdog 仍在加载。此时另一个 `pp2 start` 进锁后读不到 PID 文件，会再启动一个 watchdog，最终两个 watchdog 并存，`watchdog-stop` 只能停掉 PID 文件指向的那一个。这段窗口由旧代码的约 500ms 拉长到「pwsh 加载完成」为止（开机高负载下 5–10 秒），而用户看到 `pp2 start` 迟迟不返回、按 Ctrl+C 后重试，正好会落入其中。 | 让 watchdog 自己守单实例：`pp2-watchdog.ps1` 启动时先取同一把锁，在锁内确认 `watchdog.pid` 没有指向存活的 watchdog 后再写出自己的 PID（可复用 `Read-WatchdogPid`、`Test-WatchdogProcess`），否则写一行日志后退出。`Start-WatchdogProcess` 的失败分支相应补一步：子进程已退出、但 PID 文件指向存活 watchdog 时，输出 `watchdog already running pid=…` 而非 `WARNING`。 |
| S2 | `src/pp2/Private/pp2-core.ps1:1216-1220`、`1174-1191`；`src/pp2/Public/pp2.ps1:159-162` | `Start-WatchdogIfNeeded` 对每次 `pp2 start` 都传 `-ReplaceExisting`，而一次替换现在包含「停旧进程 → 起新进程 → 等新 watchdog 加载完成并写出 PID」，并且全程持锁。并发 N 个 `pp2 start` 会串行替换 N 次，最后一个要等前 N−1 次加载完成才轮到自己，之后才开始启动业务服务；等待期间终端没有任何输出，看起来像卡死。同一时段的 `pp2 stop` 也会在 `Stop-Watching` 上被这把锁挡住。另外，watchdog 每轮都会重新读取 `watchdog.services`（`pp2-watchdog.ps1:86`），替换 watchdog 并不是更新监视集合所必需的。 | 两种做法由负责人取舍：(a) `Start-WatchdogIfNeeded` 在已有存活 watchdog 时只合并 `watchdog.services`、不替换，显式替换保留给 `pp2 watchdog-start`；代价是修改 `watchdogInterval` 或升级 pp2 后需要手动执行一次 `watchdog-start` 才生效。(b) 维持现状，但在进入等待前输出 `starting watchdog...`，让用户知道命令没有卡死。 |
| S3 | `src/pp2/Private/pp2-core.ps1:1019-1020`；`src/pp2/pp2.psd1:9` | `[Convert]::ToHexString` 与 `[Security.Cryptography.SHA256]::HashData` 均为 .NET 5 新增 API，而模块声明 `PowerShellVersion = '7.0'`，README 也写「PowerShell 7+」。pwsh 7.0 与 7.1 运行在 .NET Core 3.1 上，这是代码库首次引入 .NET 5+ API：在这两个版本上 `Enter-WatchdogLock` 会抛出方法不存在，`pp2 start`（含 autoRestart 服务）与 `pp2 stop`（经 `Stop-Watching`）全部失败。 | 改用 `[BitConverter]::ToString($bytes).Replace('-', '')` 与 `[Security.Cryptography.SHA256]::Create().ComputeHash(...)`；或明确不再支持 7.0/7.1，并同步抬高 `pp2.psd1` 与 README 中的版本声明。 |
| S4 | `CHANGELOG.md`；`docs/issues/261219-watchdog-restart-race/` | 本次修复改变了用户可见行为（`pp2 start` 会等待 watchdog 就绪；`watchdog-stop` 不再终止占用该 PID 的无关进程；启动失败会明确告警），CHANGELOG 尚无对应条目。问题目录下也没有按项目约定创建 `.validation.md`，而本问题依赖开机负载下的真实并发，集成测试覆盖不到计划任务场景。 | 补充 `## [Unreleased]` 下的 `### Fixed` 条目；创建 `.validation.md`，至少列出：开机时两个计划任务并发、计划任务执行期间手动 `pp2 start`、`pp2 start` 等待期间 Ctrl+C 后再次 start、`watchdog.pid` 指向无关的 pwsh 进程，以及用 `Get-CimInstance Win32_Process` 确认不存在命令行含 `pp2-watchdog.ps1` 的孤儿进程。 |

## 非阻塞问题

| ID | 位置 | 问题 | 建议 |
| --- | --- | --- | --- |
| N1 | `src/pp2/Private/pp2-core.ps1:1086-1089`、`1200` | `Stop-Watchdog` 删除指向存活非 watchdog 进程的 PID 文件时只输出 `watchdog not running`，用户看不出文件已被清理。`WARNING: watchdog failed to start` 不说明原因，而 watchdog 以 `-WindowStyle Hidden` 启动且未重定向 stderr，加载失败的信息无处可查。 | 前者补充 `removed stale PID file (pid=N is not a watchdog)`；后者在启动 watchdog 时把 stderr 重定向到 `logs/watchdog.err.log`，并在告警中提示查看。 |
| N2 | `src/pp2/Private/pp2-core.ps1:1071-1079` | 非提权 shell 遇到提权启动的存活 watchdog 时，`taskkill` 被拒绝，`Stop-WatchdogProcessById` 等待 5 秒后抛出 `Failed to stop watchdog pid=N`。经 `Start-WatchdogProcess -ReplaceExisting` 触发时，整个 `pp2 start` 会因此失败（旧代码静默失败后两个 watchdog 并存）。失败可见是改进，但报错没有给出处理方向。 | 在报错信息中补充原因与处理方式，例如提示 watchdog 以提权方式运行、需要在提权终端中执行。 |
| N3 | `src/pp2/Private/pp2-core.ps1:1021` | `Local\` 前缀的 Mutex 只在同一登录会话内互斥。经 SSH 登录或以服务身份运行的 `pp2` 处于另一个会话，与桌面会话中的 `pp2 start` 之间没有互斥（`Global\` 需要普通用户不具备的权限）。 | 在 `Get-WatchdogMutexName` 的注释中写明该边界，避免后续误以为跨会话同样安全。 |
| N4 | `src/pp2/Private/pp2-core.ps1:1063-1067` | 进程刚退出时 CIM 查询返回空结果而非异常，此处与「命令行不可读」同样返回 `$true`，`watchdog-status` 会把刚退出的 PID 短暂报告为 running。 | 先判断 CIM 结果是否为空：为空返回 `$false`，仅在结果存在而 `CommandLine` 为空时返回 `$true`。 |
| N5 | `src/pp2/Private/pp2-core.ps1:1118-1121`；`src/pp2/lib/pp2-watchdog.ps1:86` | `Set-WatchedServices` 用 `Set-Content` 原地覆盖，watchdog 不持锁读取时可能读到截断后的空文件，该轮不检查任何服务，下一轮恢复。属既有问题，本次把写方纳入锁内时未一并处理。 | 写法对齐 `Save-Pp2Config`：先写临时文件，再用 `Move-Item` 覆盖。 |
| N6 | `src/pp2/Private/pp2-core.ps1:1140-1214`、`1042`、`1084`、`1691` | `Start-WatchdogProcess` 同时承担合并监视集合、核查旧进程、替换、等待就绪四件事，约 75 行；`Join-Path $RunDir 'watchdog.pid'` 在四处重复；失败分支使用 `Stop-Process`，其余停止路径使用 `Stop-WatchdogProcessById`。 | 将等待循环提取为 `Wait-WatchdogReady`，新增 `Get-WatchdogPidPath`（与 `Get-PidPath` 一致），失败分支复用 `Stop-WatchdogProcessById`。 |
| N7 | `tests/Integration/Watchdog.Tests.ps1:172` | `Wait-Process -Timeout 90` 超时后用例失败，但三个 runner 进程及它们启动的 watchdog 不会被清理，可能影响后续用例。 | 在 `try/finally` 中清理 `$Runners.Process`，或记录 runner PID 供 `AfterEach` 终止。 |

## 准入结论

**结论**：`条件准入`

**说明**：诊断文档的四条修复路径与两条可自动化的验收标准均已落实，锁的粒度、加锁范围与 PID 身份校验的设计合理，未发现阻塞缺陷。建议合并前处理 S1（watchdog 侧的单实例保护）与 S4（CHANGELOG 与验证文档）；S2、S3 由负责人取舍后跟进。
