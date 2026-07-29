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
#
# 设计为每台 master 本地各跑一份（watch 自己），用 cron 或 systemd timer 周期触发。
#
set -u
umask 022

# ============================================================================
# 配置区（按生产部署修改）
# ============================================================================
DS_HOME="${DS_HOME:-/opt/soft/dolphinscheduler}"            # master 部署根目录
PID_FILE="${PID_FILE:-$DS_HOME/pid/dolphinscheduler-master-server.pid}"
MASTER_LOG="${MASTER_LOG:-$DS_HOME/logs/dolphinscheduler-master.log}"
OUT_GLOB="${OUT_GLOB:-$DS_HOME/logs/dolphinscheduler-master-server-*.out}"  # nohup stdout/stderr，JVM OOM 在这（注意 -server 与主机名后缀）
GC_LOG="${GC_LOG:-$DS_HOME/logs/gc.log}"                                    # -Xloggc 输出
JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-8-openjdk}"       # jstack 所在 JDK
MYSQL_CLIENT="${MYSQL_CLIENT:-mysql}"

ALERT_GROUP_ID="${ALERT_GROUP_ID:-1}"        # 已确认 = 收重启邮件的那个组
COOLDOWN_SEC="${COOLDOWN_SEC:-600}"          # 同类异常去重间隔，避免刷屏
HEARTBEAT_STALE_SEC="${HEARTBEAT_STALE_SEC:-900}"  # handle process instance 心跳多久没动算异常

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
    local title="Master thread alert: $event"
    # content 模仿 ServerAlertContent 的结构（JSON 数组），保证和"重启邮件"同一种渲染方式
    local content
    content=$(printf '[{"type":"MASTER","host":"%s","event":"%s","warningLevel":"%s","message":"%s","pid":"%s","time":"%s"}]' \
        "$HOSTNAME" "$event" "$level" "$message" "${MASTER_PID:-?}" "$(date '+%F %T')")
    local now
    now=$(date '+%Y-%m-%d %H:%M:%S')
    # 普通插入（不做 sendServerStopedAlert 那种 content 去重，靠本脚本冷却文件去重）
    local sql="INSERT INTO t_ds_alert(title, content, alert_status, log, alertgroup_id, create_time, update_time) \
VALUES ('$title', '$content', 0, '$HOSTNAME master=$HOSTNAME pid=${MASTER_PID:-?}', $ALERT_GROUP_ID, '$now', '$now');"
    if run_sql "$sql" >/dev/null; then
        log "ALERT SENT: $event / $message"
    else
        log "ALERT INSERT FAILED: $event / $message (检查 mysql 客户端/库连接)"
    fi
}

# 冷却：同类异常在 COOLDOWN_SEC 内只告警一次
should_alert() {
    local event="$1"
    local f="$STATE_DIR/$event.cooldown"
    if [ -f "$f" ]; then
        local last
        last=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
        local now
        now=$(date +%s)
        if [ $((now - last)) -lt "$COOLDOWN_SEC" ]; then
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
    if [ ! -f "$PID_FILE" ]; then
        log "WARN: pid 文件不存在 $PID_FILE，master 可能未部署在本机，退出"
        exit 0
    fi
    MASTER_PID=$(cat "$PID_FILE" 2>/dev/null | tr -dc '0-9')
    if [ -z "$MASTER_PID" ] || ! kill -0 "$MASTER_PID" 2>/dev/null; then
        log "WARN: master 进程不存在 (pid=$MASTER_PID)，本机可能不是 master 或已停，退出"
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
    for f in $OUT_GLOB "$GC_LOG" "$MASTER_LOG"; do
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
                send_alert "OOM_DETECTED" "SERIOUS" "master 出现 OutOfMemoryError/GC 异常，疑似内存溢出杀线程: $hit"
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

# ============================================================================
# main
# ============================================================================
main() {
    check_pid
    load_db_config || { log "DB 配置加载失败，无法发告警，退出"; exit 1; }
    log "watching master pid=$MASTER_PID host=$HOSTNAME db=$(db_display) group=$ALERT_GROUP_ID"
    check_threads
    check_oom
    check_heartbeat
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
