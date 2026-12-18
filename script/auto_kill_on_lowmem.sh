#!/bin/bash
# 内存不足时自动清理进程（软白名单版）
# 优先杀非白名单用户（与原脚本一致：杀掉该用户全部进程）
# 没有非白名单大户，或上一轮清理后内存仍低于阈值时，允许降级清理白名单用户的高内存任务进程
# 白名单用户只杀非核心任务进程，保护 DolphinScheduler/Kyuubi/JupyterHub 等基础服务
# DRY_RUN=1 时只记录不 kill

THRESHOLD_GB=${THRESHOLD_GB:-40}
THRESHOLD_MB=$((THRESHOLD_GB * 1024))
LOGFILE=${LOGFILE:-/data/logs/auto_kill_on_lowmem.log}
STATE_FILE=${STATE_FILE:-/tmp/auto_kill_on_lowmem.state}
STATE_TTL_SEC=${STATE_TTL_SEC:-1800}
DRY_RUN=${DRY_RUN:-0}

# 软白名单：优先保护，但不是绝对禁止；没有非白名单大户或上轮清理后仍内存不足时允许降级
SOFT_WHITELIST=("root" "hadoop" "spark" "bigtop" "shujugl")

# 基础服务保护：白名单降级时也不杀
PROTECTED_PATTERNS=(
    "org.apache.dolphinscheduler.server.master.MasterServer"
    "org.apache.dolphinscheduler.server.worker.WorkerServer"
    "org.apache.dolphinscheduler.api.ApiApplicationServer"
    "org.apache.dolphinscheduler.server.alert.AlertServer"
    "org.apache.dolphinscheduler.server.log.LoggerServer"
    "org.apache.kyuubi.server.KyuubiServer"
    "flink-bigtop-historyserver"
    "bin/jupyterhub"
    "configurable-http-proxy"
    "/usr/lib/ambari-agent/"
    "resource_monitoring/main.py"
    "titanagent"
    "node_exporter"
    "process-exporter"
    "categraf"
    "/usr/bin/atop"
    "systemd"
    "sshd"
    "crond"
    "rsyslogd"
    "dbus-daemon"
    "polkitd"
    "chronyd"
)

log() {
    echo "$(date '+%F %T') $*" | tee -a "$LOGFILE"
}

is_soft_whitelisted() {
    local user="$1" w
    for w in "${SOFT_WHITELIST[@]}"; do
        [[ "$user" == "$w" ]] && return 0
    done
    return 1
}

is_protected() {
    local args="$1" pat
    for pat in "${PROTECTED_PATTERNS[@]}"; do
        [[ "$args" == *"$pat"* ]] && return 0
    done
    return 1
}

# 获取可用内存 (MB)
available=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
log "可用内存: ${available} MB, 阈值: ${THRESHOLD_MB} MB (${THRESHOLD_GB} GB)"

if [ "$available" -ge "$THRESHOLD_MB" ]; then
    rm -f "$STATE_FILE"
    log "内存充足，无需处理。"
    exit 0
fi

if [ ! -f /usr/bin/smem ]; then
    log "未找到 /usr/bin/smem，无法统计用户 PSS，跳过。"
    exit 0
fi

best_normal_user=""
best_normal_pss=0
best_wl_user=""
best_wl_pss=0

while read -r u pss; do
    [ -z "$u" ] && continue
    if is_soft_whitelisted "$u"; then
        if [ "$pss" -gt "$best_wl_pss" ]; then
            best_wl_user="$u"
            best_wl_pss="$pss"
        fi
    else
        if [ "$pss" -gt "$best_normal_pss" ]; then
            best_normal_user="$u"
            best_normal_pss="$pss"
        fi
    fi
done < <(python2 /usr/bin/smem -u 2>/dev/null | awk 'NR>1 {print $1, $5}' | sort -k2 -nr)

persisted=0
if [ -f "$STATE_FILE" ]; then
    prev_kill_epoch=$(tr -dc '0-9' < "$STATE_FILE" 2>/dev/null)
    now_epoch=$(date +%s)
    if [ -n "$prev_kill_epoch" ] && [ $((now_epoch - prev_kill_epoch)) -le "$STATE_TTL_SEC" ]; then
        persisted=1
    fi
fi

log "PSS 最大非白名单用户=${best_normal_user:-无}(${best_normal_pss} KB), 白名单用户=${best_wl_user:-无}(${best_wl_pss} KB), persisted=${persisted}"

if [ -z "$best_normal_user" ] && [ -z "$best_wl_user" ]; then
    log "没有可处理的用户。"
    exit 0
fi

allow_whitelist=0
escalate_reason=""
if [ -n "$best_wl_user" ]; then
    if [ -z "$best_normal_user" ]; then
        allow_whitelist=1
        escalate_reason="无非白名单大户"
    elif [ "$persisted" -eq 1 ]; then
        allow_whitelist=1
        escalate_reason="上一轮清理后内存仍不足"
    fi
fi

tier="NORMAL"
target_user="$best_normal_user"
if [ "$allow_whitelist" -eq 1 ] && [ -n "$best_wl_user" ]; then
    if [ -z "$best_normal_user" ] || [ "$best_wl_pss" -gt "$best_normal_pss" ]; then
        tier="WHITELIST_ESCALATION"
        target_user="$best_wl_user"
    fi
fi

if [ -z "$target_user" ]; then
    log "没有可处理的用户。"
    exit 0
fi

if [ "$tier" = "NORMAL" ]; then
    log "内存不足，选中 tier=${tier} user=${target_user} (PSS ${best_normal_pss} KB)，准备杀掉该用户全部进程"
    pids=$(pgrep -u "$target_user")
    if [ -z "$pids" ]; then
        log "用户 $target_user 没有正在运行的进程。"
        exit 0
    fi
    if [ "$DRY_RUN" = "1" ]; then
        log "[DRY_RUN] 将杀掉用户 $target_user 的进程: $pids"
        exit 0
    fi
    date +%s > "$STATE_FILE"
    log "杀掉用户 $target_user 的进程: $pids"
    kill -9 $pids
    exit 0
fi

# 白名单降级：只杀该用户最高 RSS 的非受保护任务进程，避免误杀平台核心服务
log "内存不足，降级选中 tier=${tier} user=${target_user} (PSS ${best_wl_pss} KB, 原因: ${escalate_reason})"
candidate_pid=""
candidate_rss=0
candidate_args=""
while read -r pid rss args; do
    [ -z "$pid" ] && continue
    if is_protected "$args"; then
        continue
    fi
    if [ "$rss" -gt "$candidate_rss" ]; then
        candidate_pid="$pid"
        candidate_rss="$rss"
        candidate_args="$args"
    fi
done < <(ps -u "$target_user" -o pid= -o rss= -o args= --sort=-rss 2>/dev/null)

if [ -z "$candidate_pid" ]; then
    log "白名单用户 $target_user 只剩受保护的基础服务进程，未执行 kill。"
    exit 0
fi

candidate_args_short=$(echo "$candidate_args" | cut -c1-260)
log "选中白名单任务进程: user=${target_user} pid=${candidate_pid} rss_mb=$((candidate_rss / 1024)) cmd=${candidate_args_short}"

if [ "$DRY_RUN" = "1" ]; then
    log "[DRY_RUN] 将杀掉 pid=${candidate_pid} user=${target_user} rss_mb=$((candidate_rss / 1024))"
    exit 0
fi

date +%s > "$STATE_FILE"
log "杀掉白名单任务进程: pid=${candidate_pid} user=${target_user} rss_mb=$((candidate_rss / 1024))"
kill -9 "$candidate_pid"