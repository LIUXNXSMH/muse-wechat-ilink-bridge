# 硬化补丁记录

基线：上游 `gfydfhcf/wechat-ilink-muse-bridge`
`1c3d84872685a18c15b3688a93b1316d3eb59faa`（MIT，保留 LICENSE 与署名）。
演示图片（docs/*.jpg）与上游 CI workflow（.github/workflows/ci.yml，集成无 workflows 权限）未导入本私有仓库。

## 已应用

- 自更新/订阅/版本检查默认关闭，仅 `ILINK_ALLOW_UPDATES=1` 时可用；
  hook 删除每小时后台版本检查；欢迎消息删除订阅询问。
- 服务端下发的媒体下载 URL、上传 URL、登录重定向只允许
  `https://*.weixin.qq.com`；登录返回的任意 `baseurl` 不采信，
  固定官方 iLink 地址，token 不发往其他主机。
- 扫码登录返回 `ilink_user_id` 时直接绑定扫码人，不覆盖已有主人；
  消除首条消息绑定抢占（无此字段时仍可用短窗口绑定）。
- 数据/媒体目录 0700；二维码图片 0600 且登录成功后删除；
  hook 状态目录 0700 并以 `umask 077` 运行。
- 引用缓存保留期 30 天 → 7 天；媒体清理 30 天/500MB → 7 天/200MB。
- `cryptography` 版本范围锁定 `>=41,<47`。
- `.gitignore` 补齐 owner/unknown/ledger/audit/cache/QR 等运行时文件。
- `AGENTS.md` 换成本仓库的硬化 worker 契约，不执行上游扩展契约。

## 未改动

- 主人白名单、消息落盘后提交游标、发送幂等账本、媒体加解密、
  连发合并与告警状态机保持上游实现。
