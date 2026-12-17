#!/usr/bin/env bash
# iLink 微信分身：长轮询收消息（hook 版）
# 每一轮脚本运行 = 一次 getupdates 长轮询（服务端 hold 最多 35s，有消息立刻返回）。
# 有新消息 -> 写入 pending 队列并 wake，由 worker agent 生成回复；
# 无消息/出错 -> silent。
# poll 是两段式的：ilink.py poll 只拉取、不推进游标不记去重 ID；本脚本把
# 批次原子落盘 pending 之后才调 ilink.py commit 提交。任何一步崩溃，
# 消息都会在下一轮被重新拉到——宁可重复，绝不丢失。
# 告警闭环（alert-state.json 状态机）：
#   - token 过期：首次立即 wake 报一次，之后每小时复报一次（payload 带 repeat/hours）
#   - 轮询连续失败：满 10 分钟才报（防抖动误报），之后每小时复报一次
#   - 恢复：曾告警过的异常恢复正常后 wake 一次 recovered（报好不只报坏）；
#     短暂抖动未告警的静默清除状态
#   - worker 卡住：processing 超 10 分钟被回收时记 stuck 起点，积压超 10 分钟
#     随 pending 的 wake 带 stuck_alert（每小时至多一次）
# 可靠性补强：
#   - 单实例锁（flock）：重叠触发时后到的实例安静退出，防两个实例在
#     查队列→poll→落盘→commit→唤醒全程互相覆盖
#   - pending 损坏隔离：队列文件不可解析时改名 .corrupt-<epoch> 保留
#     现场并在日志打 PENDING_CORRUPT 标记，绝不当成空队列覆盖或静默卡死
#   - commit 待提交账本：commit 前先把 payload 原子落盘到
#     ilink-commit-pending.json，成功才删；失败时下一轮开头先补交，
#     补交成功前不 poll——commit 失败只是延迟，不与重拉交叠出重复处理
# 存活心跳（2026-10-25）：
#   - 每轮拿锁成功后 touch ilink-heartbeat；安静轮次不写 poll.log，
#     唯独心跳能证明 hook 活着，供 ilink.py watchdog 看门
set -euo pipefail
umask 077
source "$HATCH_HOOK_RUNTIME"

# Paths are parameterized for this public example. In production these point
# at the bridge's data dir and the hook state dir.
BRIDGE=${ILINK_DATA_DIR:-$HOME/wechat-ilink-data}
# Canonical name/default match `ilink.py health` (ILINK_HOOK_STATE_DIR,
# ~/hooks/state) — the two MUST agree or health inspects an empty dir.
# ILINK_HOOK_STATE is the legacy name, still honored as an alias.
STATE_DIR=${ILINK_HOOK_STATE_DIR:-${ILINK_HOOK_STATE:-$HOME/hooks/state}}
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
# 单实例锁：用 fd 持有 flock 到脚本结束（不要用 flock 命令包裹子命令，
# 那样会漏掉段落）。拿不到锁 = 已有实例在跑，安静退出即可，不是错误。
exec 9>"$STATE_DIR/ilink-watch.lock"
if ! flock -n 9; then
  exit 0
fi
# 共享驱动锁（daemon/hook 二选一落到锁上，不只靠文档）：
# daemon 常驻时会一直持有 $STATE_DIR/ilink-driver.lock；本脚本每轮
# 尝试非阻塞拿同一把锁，拿不到 = daemon 在跑，本轮安静退出，不
# touch 心跳、不 poll、不 wake。反过来，daemon 启动时会先看
# ilink-heartbeat 是否新鲜（本脚本每轮都 touch），新鲜就拒绝启动，
# 所以先跑起来的驱动赢，后到的安静让路。两把锁分工不同：
# ilink-watch.lock 防 hook 自己重叠，ilink-driver.lock 防 hook 与
# daemon 互抢。注意顺序：驱动锁检查必须在 touch 心跳之前，否则
# 一个被 daemon 挡住的 hook 轮次也会刷新心跳，误导 daemon 以为
# hook 还活着。
exec 8>"$STATE_DIR/ilink-driver.lock"
if ! flock -n 8; then
  exit 0
fi
# 存活心跳：每轮都 touch，看门狗凭它判断 hook 是不是还在跑。
# 拿不到锁的实例安静退出，不 touch。
touch "$STATE_DIR/ilink-heartbeat"
# 媒体保留清理（主人 2026-12-17 定）：微信发来的图片/各类文档文件
# 保留 15 天，超期自动删除；只删数据目录 media/ 内的下载媒体，
# 不动记忆与其它资料。每天至多检查一次，失败不阻塞轮询；
# dry-run 不删。--max-total-mb 给足额，只按年龄删、不按容量删新文件。
PRUNE_STAMP=$STATE_DIR/ilink-media-prune.stamp
if [ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ] && { [ ! -f "$PRUNE_STAMP" ] || [ -n "$(find "$PRUNE_STAMP" -mmin +1440 2>/dev/null || true)" ]; }; then
  touch "$PRUNE_STAMP" 2>/dev/null || true
  python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" prune-media \
    --max-age-days 15 --max-total-mb 1000000 >/dev/null 2>&1 || true
fi
# 长任务看门狗（2026-12-17 主人投诉：不问就等非常久、甚至直接
# 没了）：每轮检查登记的长任务，超时未完成就主动发微信报状态/
# 升级报失败，绝不让任务无声消失。无任务时是快速空转，失败不
# 阻塞轮询，dry-run 不发。
if [ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ]; then
  python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" task-watchdog >/dev/null 2>&1 || true
fi
PENDING=$STATE_DIR/ilink-pending.json
PROC=$STATE_DIR/ilink-processing.json
WARM=$STATE_DIR/ilink-warm.json
COMMIT_PENDING=$STATE_DIR/ilink-commit-pending.json
WAKE_STATE=$STATE_DIR/ilink-wake-state.json
ACK_STATE=$STATE_DIR/ilink-ack-state.json
RESCAN=$BRIDGE/rescan_notified
POLLLOG=$BRIDGE/poll.log
ALERT=$BRIDGE/alert-state.json
DRY=${HATCH_HOOK_DRY_RUN:-0}
NOW=$(date +%s)

now() { date '+%Y-%m-%d %H:%M:%S'; }

# 带时间戳的一行日志进 poll.log（脚本平时落痕的地方；dry-run 不写）
log_line() {
  [ "$DRY" = "1" ] && return 0
  echo "[$(now)] $1" >> "$POLLLOG"
  trim_poll_log
}

# poll.log 上限：health 只读最后一行，但脚本只追加从不截断，文件会
# 无限增长。每次写日志后只保留最近 500 行（安静轮次不写日志，所以
# 截断本身很廉价；单实例锁保证截断时没有别的实例在写）。
trim_poll_log() {
  [ "$DRY" = "1" ] && return 0
  [ -f "$POLLLOG" ] || return 0
  local n
  n=$(wc -l < "$POLLLOG" 2>/dev/null || echo 0)
  if [ "$n" -gt 500 ] 2>/dev/null; then
    tail -n 500 "$POLLLOG" > "$POLLLOG.trim.$$" && mv "$POLLLOG.trim.$$" "$POLLLOG"
  fi
}

# 队列文件三态计数：空/不存在 -> 0；合法队列（对象 + .msgs 数组）-> 条数；
# 损坏或结构不对 -> 立即隔离改名保留现场、日志打 PENDING_CORRUPT
# 标记、本轮按 0 处理。绝不把损坏文件当成空队列：当 0 条会被上层
# 覆盖（丢消息）或误判成"队列已空"而静默卡死。
queue_count() {
  local path=$1 n iso
  [ -s "$path" ] || { echo 0; return; }
  # Strict shape check, not just "parses as JSON": a file like
  # {"msgs": "invalid"} parses fine but is not a queue. Counting it
  # as 0 used to send the script down the silent "pending file empty"
  # branch forever (the pending branch never reaches poll), a quiet
  # total stall. Anything misshapen quarantines like corrupt input.
  if ! jq -e 'type == "object" and (.msgs | type == "array")' "$path" >/dev/null 2>&1; then
    # $$ in the name: two quarantines in the same second must not
    # clobber each other (epoch seconds alone collide).
    iso="$path.corrupt-$(date +%s)-$$"
    if mv "$path" "$iso" 2>/dev/null; then
      log_line "PENDING_CORRUPT: $path unparseable, quarantined as $iso"
      log "PENDING_CORRUPT: quarantined $path as $iso"
    fi
    echo 0
    return
  fi
  n=$(jq '[.msgs[]?] | length' "$path" 2>/dev/null || echo 0)
  echo "${n:-0}"
}

# commit 待提交账本补交：上一轮 commit 失败时 payload 留在
# ilink-commit-pending.json。本轮 poll 之前先补交：成功删账本、继续；
# 失败打 COMMIT_RETRY_FAILED 并返回非 0，本轮跳过 poll（旧批次未提交
# 前拉新批次会交叠）。账本本身损坏则隔离丢弃并明确打标记——payload
# 丢了游标就停在原地，下轮 poll 会把这批消息原样重拉，不丢消息。
flush_commit_pending() {
  [ -f "$COMMIT_PENDING" ] || return 0
  [ "$DRY" = "1" ] && return 0
  local payload iso
  if ! jq -e 'type == "object"' "$COMMIT_PENDING" >/dev/null 2>&1; then
    iso="$COMMIT_PENDING.corrupt-$(date +%s)"
    mv "$COMMIT_PENDING" "$iso" 2>/dev/null || rm -f "$COMMIT_PENDING"
    log_line "COMMIT_PENDING_CORRUPT: $COMMIT_PENDING unparseable, quarantined as $iso; its batch will be re-fetched"
    log "COMMIT_PENDING_CORRUPT: quarantined $COMMIT_PENDING as $iso"
    return 0
  fi
  payload=$(jq -c '.' "$COMMIT_PENDING")
  if printf '%s' "$payload" | python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" commit >/dev/null 2>&1; then
    rm -f "$COMMIT_PENDING"
    log "retried pending commit OK"
    return 0
  fi
  log_line "COMMIT_RETRY_FAILED: $COMMIT_PENDING still uncommitted, poll skipped this round"
  log "commit retry failed, poll skipped this round"
  return 1
}

# 热态守候：worker 回复后不退出、由 ilink-warm-wait.sh 维护 ilink-warm.json
# 标记（心跳 + 总时长上限）。心跳新鲜（<=15s，warm-wait 每1s写一次）且未过总上限时，说明已有一个
# 上下文就绪的 worker 在盯着队列——本脚本只管落盘/点亮输入，不再重复 wake；
# 标记过期即视为 worker 已死，自动恢复正常 wake（自愈）。
warm_alive() {
  [ -f "$WARM" ] || return 1
  local hb until_n
  hb=$(jq -r '.heartbeat // 0' "$WARM" 2>/dev/null || echo 0)
  until_n=$(jq -r '.until // 0' "$WARM" 2>/dev/null || echo 0)
  case "$hb" in ''|*[!0-9]*) return 1 ;; esac
  case "$until_n" in ''|*[!0-9]*) return 1 ;; esac
  [ $((NOW - hb)) -le 15 ] && [ "$until_n" -gt "$NOW" ]
}

# 告警状态读写（jq，原子写；dry-run 不写状态，保持纯净）
astate() { jq -r ".$1 // 0" "$ALERT" 2>/dev/null || echo 0; }
aset() {
  [ "$DRY" = "1" ] && return 0
  local tmp="$ALERT.tmp.$$"
  if [ -f "$ALERT" ]; then
    jq --argjson v "$2" ".$1 = \$v" "$ALERT" > "$tmp" 2>/dev/null || echo '{}' > "$tmp"
  else
    jq -n --argjson v "$2" "{\"$1\": \$v}" > "$tmp" 2>/dev/null || echo '{}' > "$tmp"
  fi
  mv "$tmp" "$ALERT" 2>/dev/null || true
}

# Wake 去重（2026-12-17 主人投诉等待太久后加）：pending 未被认领时，
# 旧逻辑每轮（5s）都 wake 一次，重复唤醒在交付对话里排队堆积
# （实测积压 459 个），真正认领的 worker 反而被堵在队列后面，
# 越等越久。改法：同一批只 wake 一次，之后安静等待；满
# ILINK_REWAKE_SECS（默认 45s）仍未认领才补 wake 一次（worker
# 死了/唤醒丢了的自愈），卡住告警到期时照常 wake 带出。
batch_key() {
  jq -r '[.msgs[]? | (.message_id // "" | tostring)] | join(",")' "$1" 2>/dev/null || echo ""
}
record_wake() {
  [ "$DRY" = "1" ] && return 0
  local tmp="$WAKE_STATE.tmp.$$"
  jq -n --arg k "$1" --argjson t "$NOW" '{key: $k, last_wake_at: $t}' \
    > "$tmp" 2>/dev/null && mv "$tmp" "$WAKE_STATE" 2>/dev/null || true
}
# 返回 0 = 应该 wake（新批次/补唤醒到期），1 = 已唤醒过、安静等
should_wake() {
  [ "$DRY" = "1" ] && return 0
  local key=$1 prev_key prev_at rewake=${ILINK_REWAKE_SECS:-45}
  case "$rewake" in ''|*[!0-9]*) rewake=45 ;; esac
  prev_key=$(jq -r '.key // empty' "$WAKE_STATE" 2>/dev/null || true)
  prev_at=$(jq -r '.last_wake_at // 0' "$WAKE_STATE" 2>/dev/null || echo 0)
  case "$prev_at" in ''|*[!0-9]*) prev_at=0 ;; esac
  if [ -n "$key" ] && [ "$key" = "$prev_key" ] \
     && [ $((NOW - prev_at)) -lt "$rewake" ]; then
    return 1
  fi
  return 0
}


# 延迟确认（2026-12-17 主人强调：每次都要问才开始）：消息落盘后
# 若 worker 15 秒内没认领（wake turn 在交付对话排队、warm 标记
# 抑制 wake 等），桥自己先发一句“收到，正在处理”确认，绝不让
# 主人对着沉默追问。worker 正常认领（<15s）时不发，不刷屏；
# 同批只发一次（ack-state 记批次 key，幂等键 ack-<首条id>）。
maybe_delayed_ack() {
  [ "$DRY" = "1" ] && return 0
  local ack_after=${ILINK_ACK_AFTER_SECS:-15} mtime age key prev_key to first_id
  case "$ack_after" in ''|*[!0-9]*) ack_after=15 ;; esac
  mtime=$(stat -c %Y "$PENDING" 2>/dev/null || echo "$NOW")
  age=$((NOW - mtime))
  [ "$age" -lt "$ack_after" ] && return 0
  key=$(batch_key "$PENDING")
  [ -z "$key" ] && return 0
  prev_key=$(jq -r '.key // empty' "$ACK_STATE" 2>/dev/null || true)
  [ "$key" = "$prev_key" ] && return 0
  # 确认句只给长任务（2026-12-17 主人反馈：问问题一直说收到
  # 正在处理、不给实际回答）：简单句/闲聊/提问不发确认，等
  # worker 直接给答案；只有任务型消息（生成/制作/处理/查/
  # 上品/投放/下载/上传/写/翻译/整理/分析等）或带媒体才发。
  local text kinds
  text=$(jq -r '[.msgs[]? | .text // ""] | join(" ")' "$PENDING" 2>/dev/null || true)
  kinds=$(jq -r '[.msgs[]? | .kind // "text"] | join(",")' "$PENDING" 2>/dev/null || true)
  case "$kinds" in *image*|*video*|*file*|*voice*) ;;
    *)
      case "$text" in
        *视频*|*生成*|*制作*|*做一个*|*做条*|*做个*|*帮我*|*处理*|*查一下*|*查询*|*上品*|*投放*|*下载*|*上传*|*写一*|*翻译*|*整理*|*分析*|*图片*|*文案*) ;;
        *) return 0 ;;
      esac ;;
  esac
  to=$(jq -r '.msgs[0].from_user_id // empty' "$PENDING" 2>/dev/null || true)
  first_id=$(jq -r '.msgs[0].message_id // empty' "$PENDING" 2>/dev/null || true)
  [ -z "$to" ] && return 0
  if python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" proactive "$to" \
       "收到，正在处理，好了发你" --key "ack-$first_id" >/dev/null 2>&1; then
    local tmp="$ACK_STATE.tmp.$$"
    jq -n --arg k "$key" --argjson t "$NOW" '{key: $k, acked_at: $t}' \
      > "$tmp" 2>/dev/null && mv "$tmp" "$ACK_STATE" 2>/dev/null || true
    log "delayed ack sent for pending batch aged ${age}s"
  fi
}

# Hardened fork: no background version check / update offers.

# 自愈回收（2026-12-17 主人投诉简单问题一直卡住/容易死机）：
# 长任务已改后台子任务，processing 正常只存在几秒（认领→确认/
# 派后台→删除）。超过 120 秒还没删 = worker 回合卡住/死了，
# 把消息合并回 pending（按 message_id 去重，不覆盖新批次）
# 并重新 wake，不再等旧的 10 分钟。用 ctime 算认领时间
# （mv 刷新 ctime，mtime 是落盘时间会误判）。
if [ -f "$PROC" ] && [ "$DRY" != "1" ]; then
  proc_ctime=$(stat -c %Z "$PROC" 2>/dev/null || echo "$NOW")
  if [ $((NOW - proc_ctime)) -ge 120 ]; then
    tmp="$PENDING.tmp.$$"
    if [ -s "$PENDING" ]; then
      jq -s '{msgs: ((.[0].msgs // []) + (.[1].msgs // [])) | unique_by(.message_id)}' \
        "$PROC" "$PENDING" > "$tmp" 2>/dev/null && mv "$tmp" "$PENDING" && rm -f "$PROC"
    else
      mv "$PROC" "$PENDING"
    fi
    log "self-heal: stale processing (>120s) merged back to pending"
    if [ "$(astate stuck_since)" -eq 0 ]; then
      aset stuck_since $((NOW - 120))
    fi
  fi
fi

# 寒暄秒回（主人 2026-12-17 批准：简单对话 9-12 秒太久）：
# 单条纯寒暄/确认，桥直接预设回复（约2秒），不唤醒 worker。
# 只限明确清单，真问题/任务一律走 worker 本人答。
fast_reply() {
  [ "$DRY" = "1" ] && return 1
  local text to ctx mid reply
  text=$(jq -r 'if (.msgs|length)==1 and .msgs[0].kind=="text" then (.msgs[0].text // "") else "" end' "$PENDING" 2>/dev/null)
  case "$text" in
    "你好"|"您好"|"你好呀"|"hi"|"Hi"|"HI"|"hello"|"Hello") reply="你好呀 😊 我在呢，有事直接说 👀" ;;
    "在吗"|"在么"|"在不在"|"人呢") reply="在的在的 😊 你说 👀" ;;
    "好的"|"好"|"嗯"|"嗯嗯"|"ok"|"OK"|"Ok"|"收到"|"知道了") reply="好嘞 😊" ;;
    "谢谢"|"谢谢你"|"多谢") reply="不客气呀 😊" ;;
    "哈哈"|"哈哈哈"|"呵呵") reply="哈哈 😄" ;;
    "晚安") reply="晚安 🌙 好好休息 😊" ;;
    "早安"|"早上好") reply="早上好 ☀️😊" ;;
    *) return 1 ;;
  esac
  to=$(jq -r '.msgs[0].from_user_id // ""' "$PENDING")
  ctx=$(jq -r '.msgs[0].context_token // ""' "$PENDING")
  mid=$(jq -r '.msgs[0].message_id // ""' "$PENDING")
  [ -n "$to" ] && [ -n "$ctx" ] && [ -n "$mid" ] || return 1
  if printf '%s' "$reply" | python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" send "$to" "$ctx" - --key "$mid" >/dev/null 2>&1; then
    rm -f "$PENDING"
    log "fast reply sent for greeting"
    return 0
  fi
  return 1
}

# 先触发损坏队列隔离（queue_count 副作用），隔离后本轮能继续 poll
queue_count "$PENDING" >/dev/null
# 有未处理的消息（上一轮拉到、agent 还没吃完）：直接 wake，不再拉新的
if [ -s "$PENDING" ]; then
  cnt=$(queue_count "$PENDING")
  if [ "$cnt" -gt 0 ] 2>/dev/null; then
    if fast_reply; then
      silent "fast greeting reply sent"
    fi
    log "pending $cnt messages waiting"
    # 不在这里点 typing（2026-12-17 主人投诉“对方输入中…结束又
    # 输入中、一直不发消息”）：pending 未被认领 = 还没真正处理，
    # 旧逻辑每轮重亮 typing，指示在两轮之间过期熄灭再亮起，
    # 就是主人看到的反复闪。typing 只在批次落盘时亮一次（表示
    # 已收到）和 worker 认领后由 worker 亮（真处理中），发送
    # 成功后 ilink.py 自动 typing stop。
    # 卡住告警：积压起点距今 >=10 分钟且距上次告警 >=1 小时，随 wake 带出
    extra=""
    stuck_since=$(astate stuck_since)
    stuck_last=$(astate stuck_last)
    if [ "$stuck_since" -gt 0 ] && [ $((NOW - stuck_since)) -ge 600 ] \
       && [ $((NOW - stuck_last)) -ge 3600 ]; then
      aset stuck_last "$NOW"
      extra=",\"stuck_alert\":true,\"stuck_minutes\":$(( (NOW - stuck_since) / 60 ))"
    fi
    maybe_delayed_ack
    if warm_alive; then
      log "warm worker on duty, $cnt pending left to it"
      silent "warm worker on duty"
    elif [ -n "$extra" ] || should_wake "$(batch_key "$PENDING")"; then
      record_wake "$(batch_key "$PENDING")"
      wake "pending_wechat_messages" "{\"count\":$cnt,\"pending_file\":\"$PENDING\"$extra}"
    else
      log "pending $cnt already woken, waiting for worker (no duplicate wake)"
      silent "pending already woken"
    fi
  else
    silent "pending file empty"
  fi
  # 分支已结束（wake/silent 为最后调用）
elif ! flush_commit_pending; then
  # 上一轮的 commit 还没补交成功：本轮不 poll，避免新批次与未提交的
  # 旧批次交叠（补交成功后旧批次的游标才推进，届时正常拉新消息）
  silent "commit retry pending, poll skipped"
else
  # 长轮询一轮（服务端 hold 住最多 35s）。timeout 120 封顶：poll 本身
  # 是纯拉取（不推进游标、不记去重），超时只是本轮无结果、下轮重拉，
  # 但能防止病态媒体批次把队列拖住数十分钟（单实例锁会让后续轮次
  # 安静退出，队列实际停滞）。
  out=$(timeout 120 python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" poll 2>/dev/null || true)

  if [[ "$out" == TOKEN_STALE* ]]; then
    # -14 退避窗口内：token 可能自愈，不告警、不记 poll 故障，下轮再看
    silent "token stale, backoff in progress"
  elif [[ "$out" == NO_TOKEN* ]] || [[ "$out" == TOKEN_EXPIRED* ]]; then
    exp_since=$(astate exp_since)
    exp_last=$(astate exp_last)
    if [ "$exp_since" -eq 0 ]; then
      # 首次过期：立即报一次（rescan_notified 标记保留作兼容，成功轮询时清除）
      aset exp_since "$NOW"
      aset exp_last "$NOW"
      if [ "$DRY" != "1" ]; then
        touch "$RESCAN"
        wake "token_expired" "{}"
      else
        silent "dry-run: would set expiry state and wake token_expired"
      fi
    elif [ $((NOW - exp_last)) -ge 3600 ]; then
      # 长时间未恢复：每小时复报一次
      aset exp_last "$NOW"
      if [ "$DRY" != "1" ]; then
        wake "token_expired" "{\"repeat\":true,\"hours\":$(( (NOW - exp_since) / 3600 ))}"
      else
        silent "dry-run: would repeat token_expired alert"
      fi
    else
      silent "token expired, repeat alert throttled"
    fi
  elif [[ "$out" == POLL_ERROR* ]] || ! printf '%s' "$out" | jq -e 'type == "object" and has("msgs")' >/dev/null 2>&1; then
    # POLL_ERROR，或 poll 进程硬崩溃（空输出/非法 JSON/缺 msgs 字段）。
    # 崩溃若不进本分支，会被误判成"没有新消息"、故障永远不告警。
    if [ "$DRY" != "1" ]; then
      echo "[$(now)] $(printf '%s' "${out:-POLL_CRASH:empty-or-invalid-output}" | head -c 200)" >> "$POLLLOG"
      trim_poll_log
    fi
    err_since=$(astate err_since)
    if [ "$err_since" -eq 0 ]; then
      aset err_since "$NOW"
      err_since=$NOW
    fi
    err_last=$(astate err_last)
    err_dur=$((NOW - err_since))
    if [ "$err_dur" -ge 600 ] && { [ "$err_last" -eq 0 ] || [ $((NOW - err_last)) -ge 3600 ]; }; then
      # 连续失败满 10 分钟才报（抖动通常几分钟内自愈），之后每小时复报
      aset err_last "$NOW"
      if [ "$DRY" != "1" ]; then
        wake "poll_failing" "{\"minutes\":$((err_dur / 60))}"
      else
        silent "dry-run: would wake poll_failing"
      fi
    else
      silent "poll error"
    fi
  else
    # 轮询成功：先做恢复记账（曾告警过的异常恢复了要报平安）
    recovered=""
    exp_since=$(astate exp_since)
    err_since=$(astate err_since)
    # 卡住事件收尾：队列已排空（无 pending 才进本分支）且无人处理中，清状态
    if [ ! -f "$PROC" ] && [ "$(astate stuck_since)" -gt 0 ]; then
      aset stuck_since 0
      aset stuck_last 0
    fi
    if [ "$exp_since" -gt 0 ]; then
      recovered="{\"kind\":\"token\",\"minutes\":$(( (NOW - exp_since) / 60 ))}"
      aset exp_since 0
      aset exp_last 0
      if [ "$DRY" != "1" ]; then rm -f "$RESCAN"; fi
    elif [ "$err_since" -gt 0 ]; then
      if [ "$(astate err_last)" -gt 0 ]; then
        recovered="{\"kind\":\"poll_error\",\"minutes\":$(( (NOW - err_since) / 60 ))}"
      fi
      aset err_since 0
      aset err_last 0
    fi
    cnt=$(printf '%s' "$out" | jq '[.msgs[]?] | length' 2>/dev/null || echo 0)
    commit_json=$(printf '%s' "$out" | jq -c '.commit // empty' 2>/dev/null || true)
    # 提交本轮 poll（推进游标 + 记 seen）：只能在批次可靠落盘之后调用。
    # payload 先原子落盘成待提交账本再调 commit、成功才删账本：进程在
    # 前后任一步崩溃，账本都还在，下轮开头先补交（见 flush_commit_pending）。
    # 失败不中断本轮（批次已在队列里、worker 照常处理），COMMIT_FAILED
    # 记入 poll.log 并注明账本位置——失败只是延迟，不与重拉交叠。
    do_commit() {
      if [ "$DRY" != "1" ] && [ -n "$commit_json" ]; then
        local ctmp="$COMMIT_PENDING.tmp.$$"
        printf '%s' "$commit_json" > "$ctmp" && mv "$ctmp" "$COMMIT_PENDING"
        if printf '%s' "$commit_json" | python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" commit >/dev/null 2>&1; then
          rm -f "$COMMIT_PENDING"
        else
          echo "[$(now)] COMMIT_FAILED: payload kept in $COMMIT_PENDING, retried next round" >> "$POLLLOG"
          trim_poll_log
        fi
      fi
    }
    if [ "${cnt:-0}" -gt 0 ] 2>/dev/null; then
      if [ "$DRY" = "1" ]; then
        # dry 不落盘、不提交：消息留给正式轮询去拉，避免重复入队
        silent "dry-run: $cnt messages fetched, left uncommitted for live poll"
      else
        # 原子写入 pending（只写 msgs，保持队列文件既有格式）
        tmp="$PENDING.tmp.$$"
        printf '%s' "$out" | jq -c '{msgs}' > "$tmp"
        mv "$tmp" "$PENDING"
        log "received $cnt messages"
        # 秒回先于 commit（commit API 慢）；commit 失败消息会重拉，
        # 发送幂等键去重，不会重复回复。
        if fast_reply; then
          do_commit
          silent "fast greeting reply sent"
        fi
        do_commit
        # Light the "typing..." indicator the moment the batch lands (owner
        # only) instead of waiting for the worker agent to boot — the worker's
        # own typing start then just acts as a keep-alive refresh.
        owner=$(jq -r '.owner_id // empty' "${ILINK_DATA_DIR:-$HOME/wechat-ilink-data}/owner.json" 2>/dev/null || true)
        sender=$(printf '%s' "$out" | jq -r '.msgs[0].from_user_id // empty' 2>/dev/null || true)
        if [ -n "$owner" ] && [ "$sender" = "$owner" ]; then
          python3 "${ILINK_CLIENT:-$BRIDGE/ilink.py}" typing "$sender" start >/dev/null 2>&1 || true
        fi
        rec_extra=""
        if [ -n "$recovered" ]; then rec_extra=",\"recovered\":$recovered"; fi
        if [ -z "$recovered" ] && warm_alive; then
          # 守候中的 worker 会在数秒内自己认领；带 recovered 时照常 wake，
          # 免得恢复通知被吞掉（双 worker 靠 mv 原子认领仲裁，不重复处理）
          log "warm worker on duty, batch left to it"
          silent "warm worker on duty"
        else
          record_wake "$(batch_key "$PENDING")"
          wake "new_wechat_messages" "{\"count\":$cnt,\"pending_file\":\"$PENDING\"$rec_extra}"
        fi
      fi
    elif [ -n "$recovered" ]; then
      do_commit
      if [ "$DRY" != "1" ]; then
        wake "recovered" "$recovered"
      else
        silent "dry-run: would wake recovered"
      fi
    else
      do_commit
      silent "no new messages"
    fi
  fi
fi
