# 更改记录

本仓库所有代码改动在此登记，本地与 GitHub 保持一致（用户 2026-12-17 定）。

## 2026-12-17
- 导入上游 gfydfhcf/wechat-ilink-muse-bridge @1c3d848（MIT），排除演示图片与 CI 工作流，上游 README 存为 docs/UPSTREAM_README.md。
- 硬化补丁（详见 HARDENING.md）：自更新/订阅默认关闭；媒体与登录 URL 限 https://*.weixin.qq.com；扫码自动绑定主人；数据目录 0700、凭证 0600；引用缓存与媒体保留期缩短至 7 天；cryptography 锁定 >=41,<47；AGENTS.md 换为硬化 worker 契约。295 个测试通过。
- 部署上线：扫码登录成功，主人白名单绑定，微信收发实测通过。
- fix: getupdates 轮询超时 40s → 60s（服务端长轮询持有时间偶超 40s 导致 POLL_ERROR）。
- 运行配置（非代码）：常驻守候空闲 4 小时、单次上限 2 小时轮换；ilink 命令必须带 ILINK_DATA_DIR / ILINK_HOOK_STATE_DIR 环境变量。
- fix: 部署启动垫片 ilink-client.py 的 argv[0] 改为 venv python 全路径（原 "python" 导致虚拟环境包 cryptography 找不到、微信图片下载失败）；cryptography 46.0.7 已装入 .venv，preflight 验证 PASS。注：垫片含本机绝对路径，仅部署机使用，不入库。
- 已知问题：微信 send-video/send-file 返回 HTTP 500（1.3MB 压缩版亦然），文本发送正常，待排查。
- fix: 媒体上传 CDN 间歇 HTTP 500——上传失败自动重试 5 次，每次重新申请上传地址；视频超过 350KB 自动用 ffmpeg 转码压缩（360x640）再发（实测 287KB 成功、1.3MB 必失败）。摩西红海视频已成功发到微信。
- fix: ilink-watch.sh typing 指示的 owner.json 路径修正为数据目录（原误读桥目录，导致“正在输入”可能不亮）。
- feat: 微信发来的图片/各类文档文件保留 15 天、超期自动删除（用户 2026-12-17 定）：ilink-watch.sh 每轮至多每天一次调 prune-media --max-age-days 15，只删数据目录 media/ 内的下载媒体，不动记忆与其它资料；失败不阻塞轮询，dry-run 不删。
- 运行规则更新（2026-12-17 晚）：微信视频原画质链接改走 Cloudinary（cloud kqn4ibwv，unsigned preset videos，POST api.cloudinary.com/v1_1/kqn4ibwv/video/upload 取 secure_url 文本发微信），绝对禁止 Muse 自带公开链接/remote-storage（弹审核）。规则已写入 AGENTS.md worker 契约与 hook 提示词。猫屁股纸巾盒视频已上传验证并发送；最近视频实测链接再发微信验证。唯一上传脚本 ~/workspace/scripts/upload_video_cloudinary.sh <视频文件>（输出 secure_url），以后只许跑该脚本、禁止自己拼链接。
- fix: 常驻守候轮询间隔改回 1 秒（用户 2026-12-17 定）：ilink-warm-wait.sh 的 ILINK_WARM_POLL 默认值 5 → 1，hook 提示词本已显式传 ILINK_WARM_POLL=1，现默认值与之统一、漏传环境变量也不再变慢。注：hook 外层触发间隔 5 秒是系统下限，每轮是 getupdates 长轮询（服务端 hold、有消息立刻返回），不构成 5 秒延迟。
- fix: typing 反复闪 + 等待太久（主人 2026-12-17 投诉“对方输入中…结束又输入中，一直不发消息，不知道是不是卡了”）。根因：pending 未认领时 ilink-watch.sh 每轮（5s）重亮 typing，指示在两轮间过期熄灭再亮起；且每轮重复 wake，唤醒在交付对话排队堆积（实测 459 个）堵住认领 worker。改法：pending 轮次不再点 typing（只落盘亮一次、worker 认领后亮一次）；同批只 wake 一次、90s 未认领才补唤醒（ILINK_REWAKE_SECS 可调，卡住告警照常）；ilink.py send 成功后自动 typing stop（仅当 typing 真亮过，静默 5s 上限，不拖发送）；hook 提示词/AGENTS.md 加进度铁律：长任务先秒发“收到，在处理，好了发你”再动手。发送本身不慢：审计实测 1.2-1.9s、attempt 1 成功、无重试风暴；轮询已是 1s（上一条）。
- 运行规则更新（主人 2026-12-17 补充）：回复分级——简单句/闲聊/一句话能答的直接秒回，认领后第一个动作就是 send，不读记忆、不搜索、不调工具、不额外亮 typing，不走长处理链路；复杂/长任务先 send 一句简短确认或进度再慢慢做。已写入 AGENTS.md 与 hook 提示词（worker 不再单独 typing start，省约 1.5s API 调用）。
- 运行规则更新（主人 2026-12-17 投诉问题2）：视频任务绝不静默——接到立刻回确认（做什么+粗略预计范围），开始生成/生成完成/上传中各发进度，完成主动发齐压缩版（send-video）+ Cloudinary 原画质链接（唯一脚本 upload_video_cloudinary.sh），失败主动报哪步失败/原因/下一步，不等主人追问。已写入 AGENTS.md 与 hook 提示词第4步，进度/结果幂等键分开防去重吞消息。
- feat: 长任务看门狗（主人 2026-12-17 补充：不问就等非常久、甚至直接不出来）。ilink.py 新增 task-start/task-stage/task-done/task-fail/task-watchdog：长任务登记截止时间、阶段心跳续期，hook 每轮检查，超时主动发微信报状态、每5分钟升级、超3倍超时报可能卡死并请主人决定重试，完成结果由 worker 主动推送后注销，失败 task-fail 主动报原因。排查：文字发送70/70成功、主动推送7/7成功，消失非文字发送失败；媒体曾6次HTTP500（后修好）；其余为 worker 未完成/未推送且无兜底。新增 tests/test_task_watchdog.py。
- fix: 收到即启动（主人 2026-12-17 强调每次都要问才开始）。根因：消息已落盘唤醒，但 worker turn 排在交付对话其他长 turn 后面未真正启动；warm 心跳45s抑制 wake、补唤醒90s放大沉默；pending 未认领时不拉新消息。修复：pending 超15s未认领桥自动发一次“收到，正在处理，好了发你”确认（快速认领不发、同批只发一次），warm 心跳过期阈值45→15s，补唤醒90→45s。新增延迟确认测试。
- 2026-12-17 晚微信体验修复汇总提交（主人要求一次性全部改好、只发一张 GitHub 批准卡，旧卡作废）：1秒轮询、简单句秒回、typing不反复、视频任务确认/进度/主动推送+Cloudinary原画链接、收到即启动（15秒延迟确认）、超时看门狗，全部已在本地验证（301测试全过、health OK、smoke PASS）。此前分次提交的修复已逐个批准落地，本次为汇总核对提交。
- 运行规则更新（主人 2026-12-17 追问并发）：长任务后台子任务并行跑不堵对话，worker 确认登记后回守候接新消息；期间简单句秒回，新长任务立刻确认并告知并行/排队顺序（最多3个并行），哪个先好先发哪个，绝不静默排队。已写入 AGENTS.md 与 hook 提示词。
- 运行规则定版（主人 2026-12-17）：微信最多3条并行线，第4个起排队并告知排第几；简单句不占并行线、永远秒回。
- 总原则（主人 2026-12-17 定）：事事有回应写为桥规则第一条——每条消息必有秒回/确认/排队告知/进度/结果/失败原因，绝不静默。
- fix: 确认句只给长任务（主人 2026-12-17 反馈问问题一直收到正在处理不给回答）。15秒延迟自动确认加任务型门控：简单句/闲聊/提问不发确认、直接等答案；任务型/带媒体才发且同批一次。排查：简单句“你好”被认领后 worker 回合排队未答，桥对每批都发了确认，用户只看到确认。已手动补答积压消息。
- 运行规则补充（主人 2026-12-17 晚定）：连续消息逐条答完、答完再查 pending 循环到空；审批卡等待时先微信提醒主人去 App 批准；浏览器任务先发文字进度、主人说不清楚再补截图。已写入 AGENTS.md。
