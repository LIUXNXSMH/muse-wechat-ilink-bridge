# 更改记录

本仓库所有代码改动在此登记，本地与 GitHub 保持一致（用户 2026-12-17 定）。

## 2026-12-17
- 导入上游 gfydfhcf/wechat-ilink-muse-bridge @1c3d848（MIT），排除演示图片与 CI 工作流，上游 README 存为 docs/UPSTREAM_README.md。
- 硬化补丁（详见 HARDENING.md）：自更新/订阅默认关闭；媒体与登录 URL 限 https://*.weixin.qq.com；扫码自动绑定主人；数据目录 0700、凭证 0600；引用缓存与媒体保留期缩短至 7 天；cryptography 锁定 >=41,<47；AGENTS.md 换为硬化 worker 契约。295 个测试通过。
- 部署上线：扫码登录成功，主人白名单绑定，微信收发实测通过。
- fix: getupdates 轮询超时 40s → 60s（服务端长轮询持有时间偶超 40s 导致 POLL_ERROR）。
- 运行配置（非代码）：常驻守候空闲 4 小时、单次上限 2 小时轮换；ilink 命令必须带 ILINK_DATA_DIR / ILINK_HOOK_STATE_DIR 环境变量。
