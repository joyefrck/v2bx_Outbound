# SOCKS 后台任务 systemd 219 兼容修复

**证据：** Termius 当前 CentOS 7 主机的 `systemd-run --version` 为 219，最近任务 launch.log 报 `Unknown assignment Type=exec`。任务启动代码与删除功能加入前完全相同；Xray/sing 新增候选配置前后逐字节一致。主机支持回移植的 --collect，但没有 systemctl --value、RuntimeMaxUSec，存在 /usr/bin/timeout。

**修复：** SOCKS 助手按 systemd 版本选择 Type=exec 或 Type=simple；旧版用 timeout 保留执行时限。按 --help 探测 collect，读取 ActiveState 属性时不使用 --value。启动失败在终端显示原始 launch.log 和日志路径，仍保留锁、备份、断线后台执行和回滚。

**状态（2026-11-28）：** 已实施。版本号随当前主线改为 SOCKS 助手 2.8.2 / 管理工具 3.8.3（原计划的 2.7.1 已被后续版本超过）。内核继续使用 `core-v1.1.0`，无需重新发布内核。

- [x] 用 219 严格模拟器复现添加失败，覆盖添加、删除、恢复任务（`tests/test_systemd219.py`，修复前 8 项全部失败）。
- [x] 修复兼容启动和状态读取：共用 `launch_unit`，systemd ≥ 240 使用 `Type=exec` + `RuntimeMaxSec`，更早版本使用 `Type=simple` + `timeout --signal=TERM --kill-after`；内核后台任务（`m_core_job_submit`）同样改用该函数。
- [x] 验证现代与旧版启动参数、失败日志显示与不触碰服务；本地运行全部测试。需要 Linux flock / 真实 systemd 的测试由 CI 运行。
- [x] 重生成脚本及 SHA256 清单，提交 main 并推送 GitHub，检查 CI。

生产主机只读检查，不修改配置或重启服务。
