# 故障诊断：pp2 重启 watchdog 时并发写 PID 文件

日期：2026-12-19

## 现象

1. `pp2 start dsh` 输出：

   ```
   restarted watchdog (old=29440 -> new=29440)
   Move-Item: 找不到路径“C:\Users\John\.pp2\run\watchdog.pid.new”，因为该路径不存在。
   ```

2. 9 秒后再次 `pp2 start dsh`：

   ```
   restarted watchdog (old=29612 -> new=10332)
   dsh already running
   ```

`watchdog.log` 里 18:08:59 与 18:09:14 各有一条 `watchdog started`，中间没有服务崩溃记录。

## 根因

`Start-WatchdogProcess` 对「读旧 PID → 杀旧 watchdog → 写新 PID」这一整套流程没有任何互斥，而新的 watchdog 进程在脚本加载完成后自己也会直接写 `run/watchdog.pid`。

- 同一时刻可能有多个 `pp2 start` 在跑：本机开机时两个按服务注册的计划任务
  `pp2 Startup (dsh)`、`pp2 Startup (frpc-tencent)` 各执行一次 `pp2 start <name>`，
  用户手动执行也会并发触发。两次调用都往固定路径 `run/watchdog.pid.new` 写入，
  先完成的一边 `Move-Item` 成功后，另一边 `Move-Item` 就报「路径不存在」。
- 父进程先启动新 watchdog，再读取 `watchdog.pid` 当作旧 PID。新 watchdog 可能已经把
  自己的 PID 写进这个文件，于是父进程读到的是新 PID，并用 `taskkill` 杀掉了刚启动的
  新 watchdog —— 这就是 `old=29440 -> new=29440` 这种旧 PID 等于新 PID 的来源。
- 另外，旧逻辑只检查 PID 是否存活，不核对该进程是不是 watchdog；重启后残留的
  PID 文件若撞上被系统复用的 PID，会误杀无关进程。
- 启动后只固定 `Start-Sleep 500ms` 就检查存活。开机负载高时 pwsh 加载模块实测
  需要 5–10 秒以上，500ms 不足以确认 watchdog 已就绪。

## 修复路径

1. 按 `PP2_HOME/run` 路径派生命名 Mutex，把 watchdog 的启动/停止/替换与
   `watchdog.services` 的读改写串行化。
2. 在锁内先读取并核实旧 watchdog（PID 存在且确实是 `pp2-watchdog.ps1` 进程），
   再停止旧进程并等待其退出；然后才启动新 watchdog。
3. 去掉共享的 `watchdog.pid.new` 临时文件；父进程等待新 watchdog 自己写出匹配的
   `watchdog.pid`（最长 30 秒），超时或提前退出则报 `WARNING: watchdog failed to start`。
4. `watchdog-status` / `watchdog-stop` 复用同一套 PID 解析与身份校验。

## 验收标准

- 并发执行多个 `pp2 start <自动重启服务>` 后，只剩一个 watchdog，`run/watchdog.pid`
  指向它，没有 `Move-Item` 报错。
- `run/watchdog.pid` 指向一个无关的存活进程时，启动服务不会杀掉该进程，并会重新
  启动 watchdog。
- 两次连续的 `pp2 start dsh` 清掉残留 watchdog 后都能正常输出，不再出现早退或
  同 PID 的“重启”。
