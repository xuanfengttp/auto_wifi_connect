#!/usr/bin/env bash
# =============================================================================
# net_recovery.sh — USB 无线网卡断网自动恢复脚本（Linux 版）
#
# 功能：自动检测网络断开，按 Step1(WiFi重连) → Step2(网卡reset) → Step3(USB reset)
#       严格升级恢复，指数退避，事件驱动检测（零 CPU 空闲时）
#
# 依赖：nmcli (NetworkManager), ip, bash 4+
# 权限：需要 root 或 sudo 运行
# =============================================================================

set -euo pipefail

# ========================== 配置 ==========================

LOG_DIR="/var/log/net_recovery"
LOG_FILE="${LOG_DIR}/net_recovery.log"
MAX_LOG_SIZE=$((1024 * 1024))       # 1MB
MAX_LOG_BACKUPS=3

WAIT_WIFI_CONNECT_TIMEOUT=30        # Step1 等待 WiFi 连接超时（秒）
WAIT_ADAPTER_RESET_TIMEOUT=45        # Step2 等待网卡 reset 超时（秒）
WAIT_USB_RESET_TIMEOUT=60           # Step3 等待 USB reset 超时（秒）
CHECK_INTERVAL=2                    # 恢复后轮询检查间隔（秒）

BACKOFF_SCHEDULE=(10 30 60 120)     # 指数退避时间表（秒）

# ========================== 运行时状态 ==========================

CONSECUTIVE_FAILURES=0
IS_RECOVERING=false
NM_MONITOR_PID=""

# ========================== 日志系统 ==========================

init_logger() {
    mkdir -p "$LOG_DIR"
    if [[ ! -f "$LOG_FILE" ]]; then
        touch "$LOG_FILE"
    fi
}

rotate_log() {
    if [[ ! -f "$LOG_FILE" ]]; then
        return
    fi
    local size
    size=$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
    if (( size < MAX_LOG_SIZE )); then
        return
    fi

    # 删除最老的备份
    if (( MAX_LOG_BACKUPS > 0 )); then
        local oldest=$(( MAX_LOG_BACKUPS - 1 ))
        if [[ -f "${LOG_FILE}.${oldest}" ]]; then
            rm -f "${LOG_FILE}.${oldest}"
        fi
    fi

    # 轮转：.2 → .3, .1 → .2, .log → .1
    local i
    for (( i = MAX_LOG_BACKUPS - 1; i >= 1; i-- )); do
        local prev=$(( i - 1 ))
        if [[ -f "${LOG_FILE}.${prev}" ]]; then
            mv -f "${LOG_FILE}.${prev}" "${LOG_FILE}.${i}"
        fi
    done
    mv -f "$LOG_FILE" "${LOG_FILE}.0"
    touch "$LOG_FILE"
}

write_log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local line="[${timestamp}] [${level}] ${message}"
    echo "$line" | tee -a "$LOG_FILE"
}

log_info()  { write_log "INFO"  "$@"; }
log_warn()  { write_log "WARN"  "$@"; }
log_error() { write_log "ERROR" "$@"; }

log_debug() {
    local message="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local line="[${timestamp}] [DEBUG] ${message}"
    echo "$line" >> "$LOG_FILE"
}

# ========================== 权限检查 ==========================

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "此脚本需要 root 权限运行，请使用 sudo"
        exit 1
    fi
}

# ========================== 网络检测 ==========================

# 获取无线网卡接口名（如 wlan0）
get_wireless_interface() {
    local iface=""

    # 方法1：通过 /sys/class/net 查找无线类型
    if [[ -d /sys/class/net ]]; then
        for dev in /sys/class/net/*; do
            local name
            name=$(basename "$dev")
            # 检查是否为无线设备（有 wireless 目录或 phy80211 目录）
            if [[ -d "${dev}/wireless" ]] || [[ -d "${dev}/phy80211" ]]; then
                iface="$name"
                break
            fi
        done
    fi

    # 方法2：通过 nmcli 查找 wifi 设备
    if [[ -z "$iface" ]]; then
        iface=$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null \
            | grep ':wifi$' | head -1 | cut -d: -f1) || true
    fi

    # 方法3：通过 iw 命令
    if [[ -z "$iface" ]] && command -v iw &>/dev/null; then
        iface=$(iw dev 2>/dev/null | grep Interface | head -1 | awk '{print $2}') || true
    fi

    echo "$iface"
}

# 获取无线网卡的 USB 设备路径（用于 USB reset）
get_usb_device_path() {
    local iface="$1"
    local sys_path="/sys/class/net/${iface}"

    if [[ ! -d "$sys_path" ]]; then
        return
    fi

    # 沿 sysfs 向上查找 USB 设备
    local current="$sys_path"
    while [[ "$current" != "/" ]]; do
        if [[ -f "${current}/idVendor" ]] && [[ -f "${current}/idProduct" ]]; then
            echo "$current"
            return
        fi
        current=$(dirname "$current")
    done
}

# 获取 USB 设备的 authorized 路径
get_usb_authorized_path() {
    local usb_path
    usb_path=$(get_usb_device_path "$1")
    if [[ -n "$usb_path" ]] && [[ -f "${usb_path}/authorized" ]]; then
        echo "${usb_path}/authorized"
    fi
}

# 使用系统判断网络连通性（对标 Windows Get-NetConnectionProfile）
# nmcli general status 返回：connected (full) / connected (site) / connected (portal) / disconnected
test_internet_connectivity() {
    # 方法1：nmcli 判断（与 Windows Get-NetConnectionProfile 等价）
    local status
    status=$(nmcli -t general status 2>/dev/null | head -1) || true
    if [[ -n "$status" ]]; then
        # nmcli -t 输出格式：连接状态:连通性
        # 例：connected:full / disconnected:none
        local connectivity
        connectivity=$(echo "$status" | cut -d: -f2) || true
        case "$connectivity" in
            full)   return 0 ;;   # 有互联网
            site)   return 0 ;;   # 有本地网络（保守认为可用）
            portal) return 1 ;;   # 需要认证
            none)   return 1 ;;   # 无连通
            *)      ;;
        esac
    fi

    # 方法2：ping 兜底（仅在 nmcli 不可用时）
    if command -v ping &>/dev/null; then
        if ping -c 1 -W 3 114.114.114.114 &>/dev/null; then
            return 0
        fi
    fi

    return 1
}

# ========================== WiFi 操作 ==========================

# 获取当前连接的 SSID
get_current_ssid() {
    local iface="$1"
    nmcli -t -f active,ssid dev wifi 2>/dev/null \
        | grep '^yes:' | head -1 | cut -d: -f2 || true
}

# 获取历史 WiFi 配置列表（按最近使用排序）
get_wifi_profiles() {
    nmcli -t -f NAME,TIMESTAMP connection show 2>/dev/null \
        | grep -v ':$' \
        | sort -t: -k2 -rn \
        | cut -d: -f1 || true
}

# 连接指定 SSID
connect_wifi() {
    local ssid="$1"
    log_info "尝试连接 WiFi：${ssid}"
    if nmcli connection up "$ssid" &>/dev/null; then
        log_info "nmcli 已发出连接指令：${ssid}"
        return 0
    else
        log_warn "nmcli 连接失败：${ssid}"
        return 1
    fi
}

# ========================== 恢复等待 ==========================

# 等待网络恢复，每 CHECK_INTERVAL 秒检查一次，成功即返回
# 返回值：0=已恢复  1=超时
wait_internet_restored() {
    local timeout="$1"
    local operation="$2"
    local elapsed=0

    while (( elapsed < timeout )); do
        if test_internet_connectivity; then
            log_info "${operation} 后网络已恢复（等待 ${elapsed}s）"
            return 0
        fi
        sleep "$CHECK_INTERVAL"
        elapsed=$(( elapsed + CHECK_INTERVAL ))
    done

    log_warn "${operation} 后等待超时（${timeout}s）"
    return 1
}

# ========================== 三步恢复 ==========================

# Step 1：WiFi 重连（尝试历史配置列表，排除当前 SSID）
try_reconnect_all_profiles() {
    local iface="$1"
    local profiles

    profiles=$(get_wifi_profiles)
    if [[ -z "$profiles" ]]; then
        log_warn "没有历史 WiFi 配置，跳过重连"
        return 1
    fi

    # 排除当前已连接的 SSID
    local current_ssid
    current_ssid=$(get_current_ssid "$iface") || true
    local filtered_profiles=()
    while IFS= read -r profile; do
        [[ -z "$profile" ]] && continue
        if [[ -n "$current_ssid" ]] && [[ "$profile" == "$current_ssid" ]]; then
            log_debug "已排除当前 SSID：${profile}"
            continue
        fi
        filtered_profiles+=("$profile")
    done <<< "$profiles"

    if (( ${#filtered_profiles[@]} == 0 )); then
        log_warn "排除当前 SSID 后无其他可用配置"
        return 1
    fi

    log_info "历史 WiFi 列表：${filtered_profiles[*]}"

    for ssid in "${filtered_profiles[@]}"; do
        if connect_wifi "$ssid"; then
            if wait_internet_restored "$WAIT_WIFI_CONNECT_TIMEOUT" "连接 ${ssid}"; then
                return 0
            fi
        fi
    done

    log_warn "所有历史 WiFi 配置尝试完毕，均未恢复"
    return 1
}

invoke_recovery_step1() {
    log_info "--- Step 1：WiFi 重连 ---"
    local iface
    iface=$(get_wireless_interface)
    if [[ -z "$iface" ]]; then
        log_error "未找到无线网卡，跳过 Step 1"
        return 1
    fi

    if try_reconnect_all_profiles "$iface"; then
        log_info "Step 1 恢复成功"
        return 0
    fi
    return 1
}

# Step 2：网卡 reset（ip link down/up）
invoke_recovery_step2() {
    log_info "--- Step 2：网卡 reset ---"
    local iface
    iface=$(get_wireless_interface)
    if [[ -z "$iface" ]]; then
        log_error "未找到无线网卡，跳过 Step 2"
        return 1
    fi

    log_info "禁用网卡：${iface}"
    if ! ip link set "$iface" down 2>/dev/null; then
        log_error "ip link set down 失败"
        return 1
    fi

    sleep 3

    log_info "启用网卡：${iface}"
    if ! ip link set "$iface" up 2>/dev/null; then
        log_error "ip link set up 失败"
        return 1
    fi

    # 等 NetworkManager 自动重连
    if wait_internet_restored "$WAIT_ADAPTER_RESET_TIMEOUT" "网卡 reset"; then
        log_info "Step 2 恢复成功"
        return 0
    fi

    # NM 可能没自动重连，主动尝试最近配置
    log_info "网卡已启用但未自动恢复，尝试主动重连最近 WiFi"
    local profiles
    profiles=$(get_wifi_profiles | head -1) || true
    if [[ -n "$profiles" ]]; then
        if connect_wifi "$profiles"; then
            if wait_internet_restored "$WAIT_ADAPTER_RESET_TIMEOUT" "网卡 reset 后重连 ${profiles}"; then
                log_info "Step 2 恢复成功（手动重连）"
                return 0
            fi
        fi
    fi

    return 1
}

# Step 3：USB 设备 reset（写 authorized 文件）
invoke_recovery_step3() {
    log_info "--- Step 3：USB 设备 reset ---"
    local iface
    iface=$(get_wireless_interface)
    if [[ -z "$iface" ]]; then
        log_error "未找到无线网卡，跳过 Step 3"
        return 1
    fi

    local auth_path
    auth_path=$(get_usb_authorized_path "$iface")
    if [[ -z "$auth_path" ]]; then
        log_warn "未找到 USB authorized 路径，尝试 usbreset 命令"

        # 备选：usbreset 工具
        if command -v usbreset &>/dev/null; then
            local usb_name
            usb_name=$(lsusb 2>/dev/null | grep -i -E 'wireless|wifi|wlan|802.11|network adapter' | head -1) || true
            if [[ -n "$usb_name" ]]; then
                log_info "使用 usbreset 重置：${usb_name}"
                usbreset "$usb_name" 2>/dev/null || true
                if wait_internet_restored "$WAIT_USB_RESET_TIMEOUT" "USB reset"; then
                    log_info "Step 3 恢复成功（usbreset）"
                    return 0
                fi
            fi
        fi

        log_error "无法执行 USB reset（无 authorized 路径，也无 usbreset）"
        return 1
    fi

    log_info "USB authorized 路径：${auth_path}"

    # 先禁用 USB 设备
    echo 0 > "$auth_path" 2>/dev/null || {
        log_error "写入 authorized=0 失败"
        return 1
    }
    log_info "USB 设备已禁用"

    sleep 3

    # 重新启用 USB 设备
    echo 1 > "$auth_path" 2>/dev/null || {
        log_error "写入 authorized=1 失败"
        return 1
    fi
    log_info "USB 设备已重新启用"

    # 等待设备重新枚举 + NetworkManager 重连
    sleep 5

    if wait_internet_restored "$WAIT_USB_RESET_TIMEOUT" "USB reset"; then
        log_info "Step 3 恢复成功"
        return 0
    fi

    return 1
}

# ========================== 退避机制 ==========================

get_backoff_seconds() {
    local idx=$(( CONSECUTIVE_FAILURES - 1 ))
    if (( idx < 0 )); then idx=0; fi
    if (( idx >= ${#BACKOFF_SCHEDULE[@]} )); then
        idx=$(( ${#BACKOFF_SCHEDULE[@]} - 1 ))
    fi
    echo "${BACKOFF_SCHEDULE[$idx]}"
}

# 退避等待，返回 0=等完  1=被中断（收到网络事件）
wait_backoff() {
    local seconds="$1"
    log_info "退避等待 ${seconds}s..."

    local elapsed=0
    while (( elapsed < seconds )); do
        # 检查是否有网络事件待处理（非阻塞读取）
        if [[ -n "${NETWORK_EVENT_FIFO:-}" ]] && [[ -p "${NETWORK_EVENT_FIFO}" ]]; then
            if read -t 1 event < "$NETWORK_EVENT_FIFO" 2>/dev/null; then
                log_info "退避被网络事件中断：${event}"
                return 1
            fi
        else
            sleep 1
        fi
        elapsed=$(( elapsed + 1 ))
    done

    return 0
}

# ========================== 恢复主流程 ==========================

start_recovery() {
    if [[ "$IS_RECOVERING" == true ]]; then
        log_debug "已有恢复流程在进行中，忽略重复触发"
        return
    fi
    IS_RECOVERING=true

    log_warn '###### 开始恢复流程 ######'

    # 再次确认网络确实断了
    if test_internet_connectivity; then
        log_info "网络已恢复（可能事件触发时已自愈），跳过恢复"
        CONSECUTIVE_FAILURES=0
        IS_RECOVERING=false
        return
    fi

    local recovered=false

    # Step 1: WiFi 重连
    if invoke_recovery_step1; then
        recovered=true
    fi

    # Step 2: 网卡 reset
    if [[ "$recovered" == false ]] && invoke_recovery_step2; then
        recovered=true
    fi

    # Step 3: USB reset
    if [[ "$recovered" == false ]] && invoke_recovery_step3; then
        recovered=true
    fi

    if [[ "$recovered" == true ]]; then
        CONSECUTIVE_FAILURES=0
        log_info '###### 恢复成功 ######'
    else
        CONSECUTIVE_FAILURES=$(( CONSECUTIVE_FAILURES + 1 ))
        local backoff
        backoff=$(get_backoff_seconds)
        log_error "###### 恢复失败（连续 ${CONSECUTIVE_FAILURES} 次）######"

        if ! wait_backoff "$backoff"; then
            log_info "退避被网络事件中断，立即检查网络状态"
            if ! test_internet_connectivity; then
                IS_RECOVERING=false
                start_recovery
                return
            else
                log_info "网络已恢复，无需重新恢复"
                CONSECUTIVE_FAILURES=0
            fi
        fi
    fi

    IS_RECOVERING=false
}

# ========================== 事件监控 ==========================

# 创建命名管道用于 nmcli monitor 事件传递
NETWORK_EVENT_FIFO=""

setup_event_fifo() {
    NETWORK_EVENT_FIFO=$(mktemp -u /tmp/net_recovery_fifo.XXXXXX)
    mkfifo "$NETWORK_EVENT_FIFO"
    # 非阻塞：后台打开管道保持可写，防止 read 阻塞
    exec 3>"$NETWORK_EVENT_FIFO"
}

cleanup_event_fifo() {
    if [[ -n "${NETWORK_EVENT_FIFO:-}" ]] && [[ -p "${NETWORK_EVENT_FIFO:-}" ]]; then
        exec 3>&- 2>/dev/null || true
        rm -f "$NETWORK_EVENT_FIFO"
        NETWORK_EVENT_FIFO=""
    fi
}

# 启动 nmcli monitor 后台进程，将事件写入 FIFO
start_nm_monitor() {
    if [[ -n "$NM_MONITOR_PID" ]] && kill -0 "$NM_MONITOR_PID" 2>/dev/null; then
        return  # 已在运行
    fi

    if [[ -z "${NETWORK_EVENT_FIFO:-}" ]] || [[ ! -p "${NETWORK_EVENT_FIFO:-}" ]]; then
        log_error "事件 FIFO 未就绪，无法启动 nmcli monitor"
        return 1
    fi

    nmcli monitor 2>/dev/null | while IFS= read -r line; do
        # 只关注连接变化和设备变化事件
        if echo "$line" | grep -qiE 'connectivity|disconnect|device|wifi'; then
            echo "$line" > "$NETWORK_EVENT_FIFO" 2>/dev/null || true
        fi
    done &

    NM_MONITOR_PID=$!
    log_info "nmcli monitor 已启动 (PID: ${NM_MONITOR_PID})"
}

stop_nm_monitor() {
    if [[ -n "$NM_MONITOR_PID" ]] && kill -0 "$NM_MONITOR_PID" 2>/dev/null; then
        kill "$NM_MONITOR_PID" 2>/dev/null || true
        wait "$NM_MONITOR_PID" 2>/dev/null || true
        NM_MONITOR_PID=""
        log_info "nmcli monitor 已停止"
    fi
}

# ========================== 主循环 ==========================

main_loop() {
    log_info '========== 网络自动恢复脚本启动 =========='

    local iface
    iface=$(get_wireless_interface)
    if [[ -z "$iface" ]]; then
        log_error "未找到无线网卡，脚本无法运行"
        return 1
    fi
    log_info "监控无线网卡：${iface}"

    setup_event_fifo
    start_nm_monitor

    # 主循环：阻塞等待事件 → 检查网络 → 恢复
    while true; do
        rotate_log

        # 阻塞等待网络事件（类似 Windows Wait-Event）
        local event=""
        if [[ -n "$NETWORK_EVENT_FIFO" ]] && [[ -p "$NETWORK_EVENT_FIFO" ]]; then
            if read -r event < "$NETWORK_EVENT_FIFO" 2>/dev/null; then
                log_info "收到网络事件：${event}"
            fi
        fi

        # 检查 nmcli monitor 是否还在运行
        if [[ -n "$NM_MONITOR_PID" ]] && ! kill -0 "$NM_MONITOR_PID" 2>/dev/null; then
            log_warn "nmcli monitor 进程已退出，尝试重启"
            start_nm_monitor || {
                log_error "nmcli monitor 重启失败，回退到轮询模式"
                sleep 10
            }
        fi

        # 事件驱动：只在收到事件后检查网络
        if test_internet_connectivity; then
            log_debug "网络正常"
            continue
        fi

        log_warn "检测到网络断开，触发恢复"
        start_recovery
    done
}

# ========================== 清理 ==========================

cleanup() {
    log_info '========== 脚本退出，执行清理 =========='
    stop_nm_monitor
    cleanup_event_fifo
}

# ========================== 入口 ==========================

check_root
init_logger

trap cleanup EXIT

main_loop
