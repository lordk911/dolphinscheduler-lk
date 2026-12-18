#!/usr/bin/env bash
#
# ds-master-thread-watch.sh
#
# 守护脚本：周期性探活 master 三个关键单线程，异常时往 t_ds_alert 插一条
# 待发告警（alertgroup_id=1），由 alert-server 用已配好的邮件插件发出。
#
# 检测项：
#   1) jstack 中是否存在三个线程的 run 栈帧（线程死亡则栈帧消失）：
#        MasterSchedulerService.run / EventExecuteService.run / StateWheelExecuteThread.run
#   2) master 日志/stdout 近 N 分钟是否出现 OutOfMemoryError / GC overhead
#   3) EventExecuteService 心跳日志 "handle process instance" 是否长时间不再打印
#   4) 本机存活的 master/worker 日志近期是否出现 checkResource 负载/内存门禁 WARN（master 停调度 / worker 心跳标异常）
#
# 设计为每台节点本地各跑一份（watch 自己），按本机存活进程自动识别 master / worker，用 cron 或 systemd timer 周期触发。
#
set -u
umask 022

# ============================================================================
# 配置区（按生产部署修改）
# ============================================================================
DS_HOME="${DS_HOME:-/opt/soft/dolphinscheduler}"            # master 部署根目录
PID_FILE="${PID_FILE:-$DS_HOME/pid/dolphinscheduler-master-server.pid}"
WORKER_PID_FILE="${WORKER_PID_FILE:-$DS_HOME/pid/dolphinscheduler-worker-server.pid}"
MASTER_LOG="${MASTER_LOG:-$DS_HOME/logs/dolphinscheduler-master.log}"
WORKER_LOG="${WORKER_LOG:-$DS_HOME/logs/dolphinscheduler-worker.log}"
OUT_GLOB_MASTER="${OUT_GLOB_MASTER:-$DS_HOME/logs/dolphinscheduler-master-server-*.out}"
OUT_GLOB_WORKER="${OUT_GLOB_WORKER:-$DS_HOME/logs/dolphinscheduler-worker-server-*.out}"
OUT_GLOB="${OUT_GLOB:-}"   # 留空则按角色自动选；测试可显式覆盖
GC_LOG="${GC_LOG:-$DS_HOME/logs/gc.log}"                                    # -Xloggc 输出
JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-8-openjdk}"       # jstack 所在 JDK
MYSQL_CLIENT="${MYSQL_CLIENT:-mysql}"

ALERT_GROUP_ID="${ALERT_GROUP_ID:-1}"        # 已确认 = 收重启邮件的那个组
COOLDOWN_SEC="${COOLDOWN_SEC:-600}"          # 同类异常去重间隔，避免刷屏
HEARTBEAT_STALE_SEC="${HEARTBEAT_STALE_SEC:-900}"  # handle process instance 心跳多久没动算异常
LOAD_WARN_FRESH_SEC="${LOAD_WARN_FRESH_SEC:-180}"        # 高负载/低内存 WARN 多久内出现过算当前异常
LOAD_WARN_COOLDOWN_SEC="${LOAD_WARN_COOLDOWN_SEC:-1800}" # 高负载告警去重间隔（秒）
MASTER_LOG_TAIL_BYTES="${MASTER_LOG_TAIL_BYTES:-20971520}" # 只 tail master 日志尾部字节，避免大日志/快速轮转全量扫描
STARTUP_GRACE_SEC="${STARTUP_GRACE_SEC:-180}"          # 进程刚启动的宽限期（秒），期间不判线程死亡/心跳停滞，避免重启瞬间误报

STATE_DIR="${STATE_DIR:-/tmp/ds-watch}"
mkdir -p "$STATE_DIR"

HOSTNAME=$(hostname -f 2>/dev/null || hostname)

# ============================================================================
# 工具函数
# ============================================================================
log() { echo "[$(date '+%F %T')] $*"; }

# 库连接：从 DS 部署的 install_config.conf 读（KEY="value" 形式，安全提取引号内值）
DB_CONF="${DB_CONF:-$DS_HOME/conf/config/install_config.conf}"

# 从 install_config.conf 读 SPRING_DATASOURCE_URL/USERNAME/PASSWORD
load_db_config() {
    if [ ! -f "$DB_CONF" ]; then
        log "ERROR: 找不到 $DB_CONF，跳过 DB 操作"
        return 1
    fi
    # 不 source 整个文件（避免副作用），按行提取引号内值
    DB_URL=$(sed -nE 's/^[[:space:]]*SPRING_DATASOURCE_URL="([^"]*)".*/\1/p' "$DB_CONF" | head -n1)
    DB_USER=$(sed -nE 's/^[[:space:]]*SPRING_DATASOURCE_USERNAME="([^"]*)".*/\1/p' "$DB_CONF" | head -n1)
    DB_PASS=$(sed -nE 's/^[[:space:]]*SPRING_DATASOURCE_PASSWORD="([^"]*)".*/\1/p' "$DB_CONF" | head -n1)
    DB_TYPE=$(sed -nE 's/^[[:space:]]*DATABASE_TYPE="([^"]*)".*/\1/p' "$DB_CONF" | head -n1)
    if [ -z "$DB_URL" ] || [ -z "$DB_USER" ]; then
        log "ERROR: 从 $DB_CONF 解析 datasource 失败 url=$DB_URL user=$DB_USER"
        return 1
    fi
    return 0
}

# 从 jdbc url 取 host:port/db，仅用于日志展示与 mysql 客户端连接
db_display() {
    echo "$DB_URL" | sed -E 's#jdbc:[a-z]+://([^/?]+).*#\1#'
}
DB_NAME_VAR() {
    # jdbc:mysql://host:port/DBNAME?... → DBNAME
    echo "$DB_URL" | sed -E 's#jdbc:[a-z]+://[^/]+/([^/?]+).*#\1#'
}

# 执行一条 SQL（密码走 MYSQL_PWD 环境变量，避免 ps 泄露）
run_sql() {
    local sql="$1"
    MYSQL_PWD="$DB_PASS" "$MYSQL_CLIENT" -h"$(db_display | cut -d: -f1)" \
        -P"$(db_display | cut -d: -f2)" -D"$(DB_NAME_VAR)" -u"$DB_USER" -N -e "$sql" 2>/dev/null
}

# 往 t_ds_alert 插一条待发告警
send_alert() {
    local event="$1" level="$2" message="$3"
    local alert_role="${4:-${ROLE:-master}}"
    local alert_pid="?"
    local alert_type="MASTER"
    if [ "$alert_role" = "worker" ]; then
        alert_type="WORKER"
        [ -n "${WORKER_PID:-}" ] && alert_pid="$WORKER_PID"
    else
        [ -n "${MASTER_PID:-}" ] && alert_pid="$MASTER_PID"
    fi
    local title="Master thread alert: $event"
    [ "$alert_role" = "worker" ] && title="Worker alert: $event"
    # content 模仿 ServerAlertContent 的结构（JSON 数组），保证和"重启邮件"同一种渲染方式
    local content
    content=$(printf '[{"type":"%s","host":"%s","event":"%s","warningLevel":"%s","message":"%s","pid":"%s","time":"%s"}]' \
        "$alert_type" "$HOSTNAME" "$event" "$level" "$message" "$alert_pid" "$(date '+%F %T')")
    local now
    now=$(date '+%Y-%m-%d %H:%M:%S')
    # 普通插入（不做 sendServerStopedAlert 那种 content 去重，靠本脚本冷却文件去重）
    local sql="INSERT INTO t_ds_alert(title, content, alert_status, log, alertgroup_id, create_time, update_time) \
VALUES ('$title', '$content', 0, '$HOSTNAME role=$alert_role pid=$alert_pid', $ALERT_GROUP_ID, '$now', '$now');"
    if run_sql "$sql" >/dev/null; then
        log "ALERT SENT: $event / $message"
    else
        log "ALERT INSERT FAILED: $event / $message (检查 mysql 客户端/库连接)"
    fi
}

# 冷却：同类异常在 COOLDOWN_SEC 内只告警一次
should_alert() {
    local event="$1"
    local cooldown="${2:-$COOLDOWN_SEC}"
    local f="$STATE_DIR/$event.cooldown"
    if [ -f "$f" ]; then
        local last
        last=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
        local now
        now=$(date +%s)
        if [ $((now - last)) -lt "$cooldown" ]; then
            return 1   # 冷却中，不告警
        fi
    fi
    touch "$f"
    return 0
}

# ============================================================================
# 检测项
# ============================================================================
check_pid() {
    ROLE=""
    SERVER_PID=""
    MASTER_PID=""
    WORKER_PID=""
    local p
    if [ -f "$PID_FILE" ]; then
        p=$(cat "$PID_FILE" 2>/dev/null | tr -dc '0-9')
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            MASTER_PID="$p"
        fi
    fi
    if [ -f "$WORKER_PID_FILE" ]; then
        p=$(cat "$WORKER_PID_FILE" 2>/dev/null | tr -dc '0-9')
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            WORKER_PID="$p"
        fi
    fi
    if [ -n "$MASTER_PID" ]; then
        ROLE="master"; SERVER_PID="$MASTER_PID"; WATCH_LOG="$MASTER_LOG"; SERVER_TYPE="MASTER"
        [ -z "$OUT_GLOB" ] && OUT_GLOB="$OUT_GLOB_MASTER"
    elif [ -n "$WORKER_PID" ]; then
        ROLE="worker"; SERVER_PID="$WORKER_PID"; WATCH_LOG="$WORKER_LOG"; SERVER_TYPE="WORKER"
        [ -z "$OUT_GLOB" ] && OUT_GLOB="$OUT_GLOB_WORKER"
    else
        log "WARN: 本机没有存活的 master/worker 进程 (master pid 文件 $PID_FILE, worker pid 文件 $WORKER_PID_FILE)，退出"
        exit 0
    fi
}

check_threads() {
    local jstack_out
    jstack_out=$("$JAVA_HOME/bin/jstack" "$MASTER_PID" 2>/dev/null)
    if [ -z "$jstack_out" ]; then
        log "ERROR: jstack 失败 (pid=$MASTER_PID, JAVA_HOME=$JAVA_HOME)，无法检测线程，告警"
        if should_alert "JSTACK_FAILED"; then
            send_alert "JSTACK_FAILED" "SERIOUS" "jstack 无法获取线程栈，无法判断关键线程是否存活"
        fi
        return
    fi
    # 三个关键单线程：靠 run 方法栈帧判断是否存活（线程死后栈帧消失）
    declare -A THREADS=(
        ["StateWheelExecuteThread"]="org.apache.dolphinscheduler.server.master.runner.StateWheelExecuteThread.run"
        ["EventExecuteService"]="org.apache.dolphinscheduler.server.master.runner.EventExecuteService.run"
        ["MasterSchedulerService"]="org.apache.dolphinscheduler.server.master.runner.MasterSchedulerService.run"
    )
    local name frame
    for name in "${!THREADS[@]}"; do
        frame="${THREADS[$name]}"
        if ! echo "$jstack_out" | grep -q "$frame"; then
            log "CRITICAL: 线程 $name 死亡（jstack 中找不到 $frame）"
            if should_alert "THREAD_DEAD_$name"; then
                send_alert "THREAD_DEAD_$name" "SERIOUS" "线程 $name 不再存活，该线程负责的功能已停摆（$name 依赖任务周期再判定/事件分发/命令拉取）"
            fi
        fi
    done
}

check_oom() {
    local hit=""
    # 1) nohup stdout/stderr (.out) —— JVM 抛 OutOfMemoryError 在这里（stderr 被 2>&1 收进来）
    local f line
    for f in $OUT_GLOB "$GC_LOG" "$WATCH_LOG"; do
        [ -n "$f" ] || continue
        [ -f "$f" ] || continue
        line=$(grep -aiE "java\.lang\.OutOfMemoryError|GC overhead limit exceeded" "$f" 2>/dev/null | tail -n 1)
        [ -n "$line" ] && hit="$hit [$(basename "$f")] $line"
    done
    if [ -n "$hit" ]; then
        # 去重：只在新 OOM 行出现时告警，避免老 OOM 反复误报（.out 会持续累积）
        local sig_file="$STATE_DIR/oom.last"
        local old=""
        [ -f "$sig_file" ] && old=$(cat "$sig_file" 2>/dev/null)
        if [ "$hit" != "$old" ]; then
            printf '%s' "$hit" > "$sig_file"
            log "CRITICAL: 检测到 OOM/GC 异常: $hit"
            if should_alert "OOM"; then
                send_alert "OOM_DETECTED" "SERIOUS" "${ROLE} 出现 OutOfMemoryError/GC 异常，疑似内存溢出杀线程: $hit"
            fi
        fi
    fi
}

check_heartbeat() {
    [ -f "$MASTER_LOG" ] || return
    # EventExecuteService 每次派发事件都打 "handle process instance : N , events count:M"
    local last_line
    last_line=$(grep "handle process instance" "$MASTER_LOG" 2>/dev/null | tail -n 1)
    [ -z "$last_line" ] && return   # 日志里从来没出现过，不判定（可能日志被轮转走了）
    # 从日志行解析时间戳：[INFO] 2026-07-01 00:45:04.295 ...
    local ts
    ts=$(echo "$last_line" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | head -n1)
    [ -z "$ts" ] && return
    local last_epoch now diff
    last_epoch=$(date -d "$ts" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$ts" +%s 2>/dev/null || echo 0)
    now=$(date +%s)
    diff=$((now - last_epoch))
    if [ "$diff" -gt "$HEARTBEAT_STALE_SEC" ]; then
        log "WARN: EventExecuteService 心跳停滞 ${diff}s（> ${HEARTBEAT_STALE_SEC}s）"
        if should_alert "HEARTBEAT_STALE"; then
            send_alert "HEARTBEAT_STALE" "WARNING" "master 事件派发心跳 handle process instance 已 ${diff}s 未刷新，EventExecuteService 可能卡死或无活跃工作流"
        fi
    fi
}

check_load_for_role() {
    local role="$1" logfile="$2"
    [ -f "$logfile" ] || return
    # OSUtils.checkResource/HeartBeat 拦截时会每秒打一条：
    # "current cpu load average ... is too high or available memory ...G is too low, under max.cpuload.avg=... and reserved.memory=...G"
    # 高负载时日志可能快速轮转，只 tail 文件尾部避免全量扫描
    local hit_line ts last_epoch now diff detail event
    hit_line=$(tail -c "$MASTER_LOG_TAIL_BYTES" "$logfile" 2>/dev/null \
        | grep -a "current cpu load average" | grep -a "too high or available memory" | tail -n 1)
    [ -z "$hit_line" ] && return
    ts=$(echo "$hit_line" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | head -n1)
    [ -z "$ts" ] && return
    last_epoch=$(date -d "$ts" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$ts" +%s 2>/dev/null || echo 0)
    now=$(date +%s)
    diff=$((now - last_epoch))
    if [ "$diff" -le "$LOAD_WARN_FRESH_SEC" ]; then
        detail=$(echo "$hit_line" | sed -E 's/^.*\] - //' | cut -c1-260)
        event="HIGH_LOAD_$(echo "$role" | tr 'a-z' 'A-Z')"
        log "WARN: ${role} 负载/内存门禁拦截（最近 ${diff}s 内）: $detail"
        if should_alert "$event" "$LOAD_WARN_COOLDOWN_SEC"; then
            if [ "$role" = "worker" ]; then
                send_alert "$event" "WARNING" "worker 高负载或可用内存不足，心跳已标为异常（master 暂停向该 worker 派发任务）：${detail}" "worker"
            else
                send_alert "$event" "WARNING" "master 高负载或可用内存不足，调度门禁已拦截新命令：${detail}；本 master 槽位的新流程/子流程命令会积压在 t_ds_command，直到系统指标低于阈值" "master"
            fi
        fi
    fi
}

check_load() {
    # 同机可能同时跑 master 和 worker（.29/.28）：各自按存活进程检查自己的日志。
    # master 阈值已调到 200、worker 仍为 96，所以 96~200 之间的高负载主要靠 worker 日志告警。
    [ -n "${MASTER_PID:-}" ] && check_load_for_role master "$MASTER_LOG"
    [ -n "${WORKER_PID:-}" ] && check_load_for_role worker "$WORKER_LOG"
}

# ============================================================================
# main
# ============================================================================
main() {
    check_pid
    load_db_config || { log "DB 配置加载失败，无法发告警，退出"; exit 1; }
    log "watching $ROLE pid=$SERVER_PID host=$HOSTNAME db=$(db_display) group=$ALERT_GROUP_ID"
    if [ "$ROLE" = "master" ]; then
        local uptime_s=""
        uptime_s=$(ps -o etimes= -p "$MASTER_PID" 2>/dev/null | tr -dc '0-9')
        if [ -n "$uptime_s" ] && [ "$uptime_s" -lt "$STARTUP_GRACE_SEC" ]; then
            log "master 进程启动仅 ${uptime_s}s（< ${STARTUP_GRACE_SEC}s），跳过线程/心跳检查"
        else
            check_threads
            check_heartbeat
        fi
    fi
    check_oom
    check_load
    log "check done"
}

case "${1:-check}" in
    check) main ;;
    test-alert)
        # 手动触发一封测试邮件，验证 alert 链路（不改冷却文件，可重复发）
        check_pid
        load_db_config || exit 1
        send_alert "TEST_ALERT" "INFO" "这是 ds-master-thread-watch 的测试告警，用于验证邮件链路通畅"
        ;;
    *) echo "usage: $0 [check|test-alert]"; exit 1 ;;
esac
