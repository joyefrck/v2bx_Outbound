# GitHub Release 下载回退实施计划

**Goal:** 修复常规 Release 下载返回 504 时安装中止的问题，发布管理工具 3.8.2。

**Architecture:** 在 `src/manager/core-release.sh` 增加共用资产下载函数，使用已选发布元数据构造官方 API 回退地址。`m_fetch` 支持附加固定请求头，签名和摘要检查继续由现有流程执行。

**Tech Stack:** Bash、curl、jq、OpenSSL、Python unittest。

- [x] 在 `tests/test_core_release.py` 添加模拟 504、成功不回退、非法/重复资产、双路径失败、空响应及回退后信任校验测试；运行 `python3 -m unittest discover -s tests -p test_core_release.py -v` 确认新增场景失败。
- [x] 修改 `src/manager/common.sh` 与 `src/manager/core-release.sh`，更新版本和 README，运行 `bash build.sh` 重建分发文件及摘要。
- [x] 运行上述定向测试、`python3 -m unittest discover -s tests -v`、Bash 语法检查及分发摘要核对；实际下载官方清单、签名和包，验证签名与摘要。
- [ ] 检查 diff，仅提交本次文件，推送 `origin/main`；核对远端提交并跟进 GitHub CI。

本地验证结果：23 项内核发布测试通过；全量 257 项测试通过（13 项依环境跳过）。Bash 语法和全部分发 SHA256 检查通过。真实 `core-v1.1.0` 的三个文件均从常规下载 504 自动回退至官方 API；清单签名、ZIP SHA256、压缩包完整性和五个载荷文件 SHA256 全部通过。
