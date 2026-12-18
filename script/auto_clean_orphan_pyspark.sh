#!/bin/bash
# 清理长期空闲的孤儿任务进程（PPID=1，父进程已退出，无法再交互）
# 覆盖：直接 python（ipykernel / Dolphin py_*.py / datax.py / 脚本）、pyspark SparkSubmit、DataX Java Engine
# 判定条件：
#   1) 属于上述任务类型
#   2) PPID == 1
#   3) 运行时长 >= ORPHAN_HOURS（默认 12 小时）
#   4) pidstat 1 秒采样瞬时 CPU < MAX_CPU%（默认 < 1%）
#   5) 不是受保护的基础服务进程
# DRY_RUN=1 时只记录不 kill

ORPHAN_HOURS=${ORPHAN_HOURS:-12}
ORPHAN_SECONDS=$((ORPHAN_HOURS * 3600))
MAX_CPU=${MAX_CPU:-1}
DRY_RUN=${DRY_RUN:-0}
ENABLE_DATAX=${ENABLE_DATAX:-1}
LOGFILE=${LOGFILE:-/data/logs/auto_clean_orphan_pyspark.log}

PROTECTED_PATTERNS=(
    "bin/jupyterhub"
    "/usr/lib/ambari-agent/"
    "resource_monitoring/main.py"
    "org.apache.dolphinscheduler.server.master.MasterServer"
    "org.apache.dolphinscheduler.server.worker.WorkerServer"
    "org.apache.dolphinscheduler.api.ApiApplicationServer"
    "org.apache.dolphinscheduler.server.alert.AlertServer"
    "org.apache.dolphinscheduler.server.log.LoggerServer"
    "org.apache.kyuubi.server.KyuubiServer"
    "flink-bigtop-historyserver"
    "configurable-http-proxy"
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
    "/usr/sbin/tuned"
    "dayuzhishui.py"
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

if [ ! -x /usr/bin/pidstat ]; then
    log "未找到 /usr/bin/pidstat，无法采样 CPU，跳过本次清理。"
    exit 0
fi

declare -A CPU_OF
while read -r pid cpu; do
    [ -n "$pid" ] && CPU_OF["$pid"]="$cpu"
done < <(LC_ALL=C /usr/bin/pidstat -u 1 1 2>/dev/null \
    | awk '$1 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ && $2 ~ /^[0-9]+$/ {print $3, $7}')

total=0
orphan=0
eligible=0
eligible_rss_kb=0
killed=0

while read -r user pid ppid etimes rss args; do
    [ -z "$pid" ] && continue
    if [ "$ppid" != "1" ]; then
        continue
    fi

    args_trim=$(echo "$args" | sed 's/^ *//')
    comm=$(cat "/proc/$pid/comm" 2>/dev/null)
    ptype=$(classify_process "$args_trim" "$comm")
    [ -z "$ptype" ] && continue

    total=$((total + 1))
    orphan=$((orphan + 1))

    if [ "$etimes" -lt "$ORPHAN_SECONDS" ]; then
        continue
    fi

    if is_protected "$args_trim"; then
        continue
    fi

    cpu=${CPU_OF[$pid]:-0}
    if ! awk -v c="$cpu" -v m="$MAX_CPU" 'BEGIN{exit !(c < m)}'; then
        log "跳过活跃孤儿: type=${ptype} user=${user} pid=${pid} elapsed_h=$((etimes / 3600)) cpu=${cpu}% (>= ${MAX_CPU}%)"
        continue
    fi

    eligible=$((eligible + 1))
    eligible_rss_kb=$((eligible_rss_kb + rss))
    app=$(echo "$args_trim" | grep -oE 'spark\.app\.name=[^ ]+' | head -n 1)
    if [ "$DRY_RUN" = "1" ]; then
        log "[DRY_RUN] 将清理孤儿任务: type=${ptype} user=${user} pid=${pid} elapsed_h=$((etimes / 3600)) cpu=${cpu}% rss_mb=$((rss / 1024)) ${app} cmd=$(echo "$args_trim" | cut -c1-220)"
    else
        log "清理孤儿任务: type=${ptype} user=${user} pid=${pid} elapsed_h=$((etimes / 3600)) cpu=${cpu}% rss_mb=$((rss / 1024)) ${app} cmd=$(echo "$args_trim" | cut -c1-220)"
        kill -9 "$pid" 2>/dev/null && killed=$((killed + 1))
    fi
done < <(ps -eo user= -o pid= -o ppid= -o etimes= -o rss= -o args=)

log "扫描完成: task_orphan_total=${total}, ppid1_orphan=${orphan}, eligible=${eligible}, eligible_rss_gb=$(awk -v k="$eligible_rss_kb" 'BEGIN{printf "%.2f", k/1024/1024}'), killed=${killed}, dry_run=${DRY_RUN}"