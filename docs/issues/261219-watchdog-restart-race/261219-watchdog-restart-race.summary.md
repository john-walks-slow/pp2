# 261219-watchdog-restart-race 修复摘要

## 问题

`pp2 start dsh` 在 watchdog 重启时出现 `Move-Item` 找不到 `watchdog.pid.new`，
并打印 `restarted watchdog (old=29440 -> new=29440)` 这种新旧 PID 相同的输出。

## 根因

`Start-WatchdogProcess` 对 watchdog 的启停没有互斥，而新 watchdog 自己也会写
`run/watchdog.pid`。开机时两个按服务注册的计划任务和用户手动 `pp2 start` 并发
执行时：

- 两边共用固定临时文件 `run/watchdog.pid.new`，一边 `Move-Item` 后另一边报路径不存在；
- 父进程先启动新 watchdog、再读 `watchdog.pid` 找旧 PID，可能读到新 watchdog 刚写入的
  自己的 PID，从而杀掉刚启动的进程；
- 只凭 PID 存活判断旧 watchdog，PID 被复用时会误杀无关进程；
- 固定 500ms 等待不足以覆盖高负载下模块加载时间。

## 修改

- `src/pp2/Private/pp2-core.ps1`
  - 按 `run` 目录派生 `Local\pp2-watchdog-*` 命名 Mutex，串行化 `Start-WatchdogProcess`、
    `Stop-Watchdog`、`Stop-Watching` 及 `watchdog.services` 的读改写。
  - 新增 `Read-WatchdogPid`、`Test-WatchdogProcess`（校验命令行为 `pp2-watchdog.ps1`，
    命令行不可读时降级为 PowerShell 进程名）、`Stop-WatchdogProcessById`、
    `Wait-WatchdogReady`。
  - 启动流程：持锁先核实并停掉旧 watchdog，再启动新 watchdog 并释放锁；父进程等待新
    watchdog 在锁内认领 `watchdog.pid`（最长 30 秒）。移除 `watchdog.pid.new`。
  - 失败时终止子进程并告警，stderr 重定向到 `logs/watchdog.err.log`。
  - `watchdog.services` 改为写临时文件后原子移动，避免 watchdog 读到截断文件。
- `src/pp2/lib/pp2-watchdog.ps1`
  - 启动时在同一把锁内确认没有存活的 watchdog 后才认领 `watchdog.pid`；
    若已有存活 watchdog 则记录日志并退出，防止父进程被 Ctrl+C 中断后出现双 watchdog。
- `tests/Integration/Watchdog.Tests.ps1`
  - 新增并发 `pp2 start` 只保留一个 watchdog 的用例；
  - 新增父进程中断后晚加载 watchdog 不双开的用例；
  - 新增 `watchdog.pid` 指向复用的无关 pwsh 进程时不误杀的用例。
- `CHANGELOG.md` 增加 Unreleased 修复条目；新增诊断、检视、验证文档。

## 验证

- `tests/Integration/Watchdog.Tests.ps1`：8/8 通过。
- `tests/Unit`：94/94 通过。
- `build.ps1 -Lint`：仅剩改动前已有的 6 条 `PSUseUsingScopeModifierInNewRunspaces` 警告。
- 检视：reviewer 给出「条件准入」，已处理 S1（watchdog 侧单实例保护）、S3（兼容 .NET Core 3.1
  的哈希 API）、S4（CHANGELOG 与验证文档）以及 N1/N2/N3/N4/N5/N6/N7。
- 实机：已部署到 `D:\Data\PowerShell\Modules\pp2\1.2.0`，连续执行 `pp2 start dsh` 验证
  （见用户验证文档）。
