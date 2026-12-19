# 261219-watchdog-restart-race 用户验证

## 验证说明

- 验证对象：`pp2` watchdog 并发启动/重启竞态修复（已部署到 `D:\Data\PowerShell\Modules\pp2\1.2.0`）
- 环境/前置条件：本机 Windows，`pp2 start dsh` 可正常运行；自动化测试已覆盖并发 `pp2 start`、PID 复用不误杀、晚加载 watchdog 不双开（`tests/Integration/Watchdog.Tests.ps1`），下面只列测试无法真实覆盖的残余场景。

## 验证项

| #   | 验证步骤 | 预期结果 | 实际结果 | 状态 | 备注/证据 |
| --- | --- | --- | --- | --- | --- |
| 1 | 重新登录 Windows 或重启后等待约 1 分钟，查看两个 `pp2 Startup` 计划任务的执行结果 | 两个任务均成功，`pp2 watchdog-status` 显示唯一运行中的 watchdog，`logs/watchdog.err.log` 无新错误，无 `Move-Item` 报错 | | 待验证 | |
| 2 | 在已有 watchdog 运行时连续执行两次 `pp2 start dsh` | 每次打印 `restarted watchdog (old=... -> new=...)` 且新旧 PID 不同；第二次显示 `dsh already running`；不得出现 `Move-Item` 报错 | | 待验证 | Agent 提权实测：`10332 -> 27024`、`27024 -> 10456`，均正常且显示 `dsh already running` |
| 3 | 执行 `Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" \| Where-Object CommandLine -like '*pp2-watchdog.ps1*'` | 只列出 1 个 watchdog 进程，其 PID 与 `%USERPROFILE%\.pp2\run\watchdog.pid` 一致 | | 待验证 | Agent 提权实测：仅 pid=10456，与 `run/watchdog.pid` 一致，`watchdog.pid.new` 不存在，`watchdog.err.log` 为空 |

## 验证结论

待验证。

## 待跟进

无。
