#!/bin/bash
# CPU 持续高负载时，清理高 CPU 的 Python / pyspark / DataX 任务进程
# 监控独立于启动来源：直接 python（jupyter、Dolphin、datax.py、脚本等）或 pyspark SparkSubmit 均识别
# 白名单为软保护：优先杀非白名单用户；没有非白名单候选时降级杀白名单用户的任务进程
# DRY_RUN=1 时只记录不 kill

LOAD_THRESHOLD=${LOAD_THRESHOLD:-150}       # 1 分钟 load average 阈值
CPU_IDLE_MAX=${CPU_IDLE_MAX:-10}            # CPU 空闲率上限(%)，排除 IO 等待
MIN_PROC_CPU=${MIN_PROC_CPU:-100}           # 单进程瞬时 CPU 阈值(%)，100 = 1 核
DRY_RUN=${DRY_RUN:-0}
ENABLE_DATAX=${ENABLE_DATAX:-1}
LOGFILE=${LOGFILE:-/data/logs/auto_kill_on_highcpu.log}
STATE_FILE=${STATE_FILE:-/tmp/auto_kill_on_highcpu.state}   # 记录上次 kill 时间，用于判断高负载是否持续
STATE_TTL_SEC=${STATE_TTL_SEC:-1800}

# 软白名单：优先保护，但不是绝对禁止；没有非白名单候选时允许降级杀其任务进程
SOFT_WHITELIST=("root" "hadoop" "spark" "bigtop" "shujugl")

# 基础服务进程保护：不杀（即使属主在白名单，也不属于可杀的用户任务）
PROTECTED_PATTERNS=(
    "bin/jupyterhub"
    "/usr/lib/ambari-agent/"
    "resource_monitoring/main.py"
)

log() {
    echo "$(date '+%F %T') $*" | tee -a "$LOGFILE"
}

is_protected() {
    local args="$1" pat
    for pat in "${PROTECTED_PATTERNS[@]}"; do
        [[ "$args" == *"$pat"* ]] && return 0
    done
    return 1
}

is_soft_whitelisted() {
    local user="$1" w
    for w in "${SOFT_WHITELIST[@]}"; do
        [[ "$user" == "$w" ]] && return 0
    done
    return 1
}

classify_process() {
    # 输出 PYTHON / PYSPARK / DATAX / 空
    local args="$1" comm="$2" argv0 base
    argv0=${args%% *}
    base=${argv0##*/}

    if [[ "$base" == python* || "$comm" == python* ]]; then
        echo "PYTHON"
        return
    fi

    if [[ "$args" == *"org.apache.spark.deploy.SparkSubmit"* ]]; then
        if [[ "$args" == *"pyspark-shell"* || "$args" == *"pyspark"* || "$args" == *"--py-files"* || "$args" =~ [[:space:]][^[:space:]]*\.py([[:space:]]|$) ]]; then
            echo "PYSPARK"
            return
        fi
    fi

    if [ "$ENABLE_DATAX" = "1" ] && [[ "$args" == *"com.alibaba.datax.core.Engine"* ]]; then
        echo "DATAX"
        return
    fi
}

load1=$(awk '{print $1}' /proc/loadavg)
if awk -v l="$load1" -v t="$LOAD_THRESHOLD" 'BEGIN{exit !(l < t)}'; then
    rm -f "$STATE_FILE"
    log "load1=${load1} < 阈值 ${LOAD_THRESHOLD}，负载正常，无需处理。"
    exit 0
fi

idle=$(LC_ALL=C vmstat 1 2 | tail -n 1 | awk '{print $15}')
if [ -z "$idle" ]; then
    log "load1=${load1} 超阈值，但无法获取 CPU 空闲率，跳过。"
    exit 0
fi
if [ "$idle" -gt "$CPU_IDLE_MAX" ]; then
    rm -f "$STATE_FILE"
    log "load1=${load1} 超阈值，但 CPU 空闲率 ${idle}% > ${CPU_IDLE_MAX}%，疑似 IO 等待，不处理。"
    exit 0
fi

if [ ! -x /usr/bin/pidstat ]; then
    log "load1=${load1} 超阈值，但未找到 /usr/bin/pidstat，跳过。"
    exit 0
fi

declare -A CPU_OF
while read -r pid cpu; do
    [ -n "$pid" ] && CPU_OF["$pid"]="$cpu"
done < <(LC_ALL=C /usr/bin/pidstat -u 1 1 2>/dev/null \
    | awk '$1 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ && $2 ~ /^[0-9]+$/ {print $3, $7}')

best_normal_pid=""
best_normal_cpu=0
best_normal_user=""
best_normal_type=""
best_normal_args=""

best_wl_pid=""
best_wl_cpu=0
best_wl_user=""
best_wl_type=""
best_wl_args=""

normal_count=0
wl_count=0
candidate_total=0

for pid in "${!CPU_OF[@]}"; do
    cpu="${CPU_OF[$pid]}"
    if awk -v c="$cpu" -v m="$MIN_PROC_CPU" 'BEGIN{exit !(c < m)}'; then
        continue
    fi
    [ -r "/proc/$pid/cmdline" ] || continue
    args=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    [ -z "$args" ] && continue
    comm=$(cat "/proc/$pid/comm" 2>/dev/null)
    user=$(stat -c %U "/proc/$pid" 2>/dev/null)
    [ -z "$user" ] && continue

    if is_protected "$args"; then
        continue
    fi
    ptype=$(classify_process "$args" "$comm")
    [ -z "$ptype" ] && continue

    candidate_total=$((candidate_total + 1))
    if is_soft_whitelisted "$user"; then
        wl_count=$((wl_count + 1))
        if awk -v c="$cpu" -v b="$best_wl_cpu" 'BEGIN{exit !(c > b)}'; then
            best_wl_cpu="$cpu"; best_wl_pid="$pid"; best_wl_user="$user"; best_wl_type="$ptype"; best_wl_args="$args"
        fi
    else
        normal_count=$((normal_count + 1))
        if awk -v c="$cpu" -v b="$best_normal_cpu" 'BEGIN{exit !(c > b)}'; then
            best_normal_cpu="$cpu"; best_normal_pid="$pid"; best_normal_user="$user"; best_normal_type="$ptype"; best_normal_args="$args"
        fi
    fi
done

if [ "$candidate_total" -eq 0 ]; then
    log "load1=${load1}, idle=${idle}%，无符合条件的 Python/PySpark/DataX 高 CPU 进程，无需处理。"
    exit 0
fi

persisted=0
if [ -f "$STATE_FILE" ]; then
    prev_kill_epoch=$(tr -dc '0-9' < "$STATE_FILE" 2>/dev/null)
    now_epoch=$(date +%s)
    if [ -n "$prev_kill_epoch" ] && [ $((now_epoch - prev_kill_epoch)) -le "$STATE_TTL_SEC" ]; then
        persisted=1
    fi
fi

log "load1=${load1}, idle=${idle}%, 候选=${candidate_total}（非白名单=${normal_count}, 白名单=${wl_count}）, persisted=${persisted}"

allow_whitelist=0
escalate_reason=""
if [ "$wl_count" -gt 0 ]; then
    if [ "$normal_count" -eq 0 ]; then
        allow_whitelist=1
        escalate_reason="无非白名单候选"
    elif [ "$persisted" -eq 1 ]; then
        allow_whitelist=1
        escalate_reason="上一轮清理后 load 仍超阈值"
    fi
fi

tier="NORMAL"
target_pid="$best_normal_pid"
target_cpu="$best_normal_cpu"
target_user="$best_normal_user"
target_type="$best_normal_type"
target_args="$best_normal_args"

if [ "$allow_whitelist" -eq 1 ] && [ "$wl_count" -gt 0 ]; then
    if [ "$normal_count" -eq 0 ] || awk -v w="$best_wl_cpu" -v n="$best_normal_cpu" 'BEGIN{exit !(w > n)}'; then
        tier="WHITELIST_ESCALATION"
        target_pid="$best_wl_pid"
        target_cpu="$best_wl_cpu"
        target_user="$best_wl_user"
        target_type="$best_wl_type"
        target_args="$best_wl_args"
    fi
fi

target_args_short=$(echo "$target_args" | cut -c1-260)
if [ "$tier" = "WHITELIST_ESCALATION" ]; then
    log "降级选中 tier=${tier} (${escalate_reason}) user=${target_user} pid=${target_pid} type=${target_type} cpu=${target_cpu}% cmd=${target_args_short}"
else
    log "选中 tier=${tier} user=${target_user} pid=${target_pid} type=${target_type} cpu=${target_cpu}% cmd=${target_args_short}"
fi

if [ "$DRY_RUN" = "1" ]; then
    log "[DRY_RUN] 将清理 pid=${target_pid} user=${target_user} type=${target_type} cpu=${target_cpu}%"
    exit 0
fi

log "清理高 CPU 进程: pid=${target_pid} user=${target_user} type=${target_type} cpu=${target_cpu}% tier=${tier}"
date +%s > "$STATE_FILE"
kill -TERM "$target_pid" 2>/dev/null
sleep 3
if kill -0 "$target_pid" 2>/dev/null; then
    kill -KILL "$target_pid" 2>/dev/null
    log "已发送 SIGTERM 后仍存活，已对 pid=${target_pid} 发送 SIGKILL"
else
    log "pid=${target_pid} 已退出 (SIGTERM)"
fi