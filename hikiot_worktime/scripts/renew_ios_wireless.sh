#!/usr/bin/env bash
# ==============================================================================
# 华云工时 iOS 真机批量无线续签与后台自动巡检脚本（支持单机 / 多台 iPhone 批量）
#
# 背景说明：
#   免费个人 Apple ID 签发的真机开发描述文件有效期仅 7 天：
#   1. 若等到 7 天过期后再重签，iOS 会重置免费开发者证书信任状态，需在手机设置中手动点「信任」；
#   2. 若在 7 天到期前（默认剩余 <= 96 小时，即第 3~7 天窗口内）无线覆盖续签，
#      iOS 会直接沿用既有信任状态，全程无需插线、无需手机端手动点信任，且完整保留本地数据与记住的密码。
#
# 多手机批量机制：
#   - 默认自动扫描本机所有已配对的物理 iPhone（也可通过 --device UDID1,UDID2 或 devices.txt 白名单指定）；
#   - 每台手机在 state.json 中独立记录已安装的描述文件到期时间：某台手机临时不在同一 Wi-Fi 时不会漏签，
#     待其回到同一局域网后，下一个巡检周期会自动为其单独补装；
#   - 多台手机同批续签时仅编译 1 次安装包，若发现新接入手机尚未写入描述文件设备列表，会自动触发增量注册。
#
# 常用命令：
#   ./scripts/renew_ios_wireless.sh                   # 立即对所有在线已配对 iPhone 执行一键批量无线续签
#   ./scripts/renew_ios_wireless.sh --auto            # 后台巡检模式（按每台手机独立到期阈值自动静默续签）
#   ./scripts/renew_ios_wireless.sh --status          # 查看所有已配对 iPhone 连接状态、各自到期时间与自动任务状态
#   ./scripts/renew_ios_wireless.sh --install-agent   # 同步后台工作区并启用 macOS 后台自动批量续签（每 3 小时巡检）
#   ./scripts/renew_ios_wireless.sh --uninstall-agent # 卸载 macOS 后台自动续签任务
# ==============================================================================

set -euo pipefail

# 确保 launchd 非交互环境下也能找到 Homebrew Flutter / CocoaPods 与 UTF-8 语言环境
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LANG="${LANG:-zh_CN.UTF-8}"
export LC_ALL="${LC_ALL:-zh_CN.UTF-8}"

# [AI-ANCHOR: IOS_WIRELESS_RENEW_CONFIG]
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT="$(cd "${PROJECT_DIR}/.." && pwd)"

# 使用无空格且不受 macOS ~/Desktop TCC 沙箱拦截的标准用户目录承载 launchd 后台副本与每台设备状态
readonly SUPPORT_DIR="${HOME}/Library/HuayunWorktime/ios-wireless-renew"
readonly AGENT_REPO_DIR="${SUPPORT_DIR}/workspace"
readonly AGENT_PROJECT_DIR="${AGENT_REPO_DIR}/hikiot_worktime"
readonly AGENT_SCRIPT_PATH="${AGENT_PROJECT_DIR}/scripts/renew_ios_wireless.sh"
readonly STATE_FILE="${SUPPORT_DIR}/state.json"
readonly DEVICES_WHITELIST_FILE="${SUPPORT_DIR}/devices.txt"
readonly LOG_FILE="${SUPPORT_DIR}/renew.log"
readonly LAUNCHD_LOG_FILE="${SUPPORT_DIR}/launchd.log"
readonly LOCK_DIR="${SUPPORT_DIR}/renew.lock"

readonly LAUNCH_AGENT_LABEL="com.hikiot.worktime.ios-wireless-renew"
readonly LAUNCH_AGENT_PLIST="${HOME}/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"
readonly LAUNCH_INTERVAL_SEC=10800 # 每 3 小时后台自动巡检一次

readonly TEAM_ID="${HUAYUN_IOS_TEAM_ID:-M8CJHU44FL}"
readonly BUNDLE_ID="${HUAYUN_IOS_BUNDLE_ID:-com.hikiot.worktime.todaypreview}"
readonly APP_ID="${TEAM_ID}.${BUNDLE_ID}"
readonly DEFAULT_THRESHOLD_HOURS="${HUAYUN_IOS_RENEW_THRESHOLD_HOURS:-96}"
readonly DEPLOYMENT_TARGET="15.0"

readonly WORK_DIR="${PROJECT_DIR}/build/ios/wireless-auto-renew"
readonly DERIVED_DIR="${WORK_DIR}/derived"
readonly ENTITLEMENTS_FILE="${WORK_DIR}/Runner.entitlements"
readonly APP_PATH="${DERIVED_DIR}/Build/Products/Release-iphoneos/Runner.app"

readonly XCODE_PROFILE_DIR="${HOME}/Library/Developer/Xcode/UserData/Provisioning Profiles"
readonly LEGACY_PROFILE_DIR="${HOME}/Library/MobileDevice/Provisioning Profiles"

MODE="manual"
FILTER_DEVICES_CSV="${HUAYUN_IOS_DEVICE_UDIDS:-}"
THRESHOLD_HOURS="${DEFAULT_THRESHOLD_HOURS}"
LAUNCH_AFTER_INSTALL=0
CLEANUP_BACKUP_DIR=""
CLEANUP_PROFILE_MINTED=0

mkdir -p "${SUPPORT_DIR}"

log() {
    local ts
    ts="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    local msg="[${ts}] $*"
    echo "${msg}"
    echo "${msg}" >> "${LOG_FILE}"
}

trim_log_file() {
    if [[ -f "${LOG_FILE}" ]] && [[ "$(wc -l < "${LOG_FILE}")" -gt 2000 ]]; then
        tail -n 1200 "${LOG_FILE}" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "${LOG_FILE}"
    fi
}

notify_macos() {
    local title="$1"
    local body="$2"
    /usr/bin/osascript - "${title}" "${body}" <<'APPLESCRIPT' >/dev/null 2>&1 || true
on run argv
    display notification (item 2 of argv) with title (item 1 of argv)
end run
APPLESCRIPT
}

# 带整组进程超时的执行器，防止钥匙串弹窗或无线连接异常导致后台永久挂起（见 docs/踩坑记录.md 1.10）
run_with_timeout() {
    local timeout_sec="$1"
    shift
    /usr/bin/python3 - "${timeout_sec}" "$@" <<'PY'
import os
import signal
import subprocess
import sys

timeout_sec = int(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, start_new_session=True)
try:
    rc = proc.wait(timeout=timeout_sec)
    sys.exit(rc)
except subprocess.TimeoutExpired:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    sys.stderr.write(f"命令执行超时（>{timeout_sec}s）：{' '.join(cmd)}\n")
    sys.exit(124)
PY
}

usage() {
    cat <<EOF
用法：$(basename "$0") [选项]

选项：
  （无参数）                   立即对所有在线的已配对 iPhone 执行一键批量无线续签与无损覆盖安装
  --auto                       后台自动巡检模式（按每台手机各自剩余有效期 <= 阈值且在线时静默续签）
  --status                     查看所有已配对 iPhone 的连接状态、各自证书到期时间与后台自动任务状态
  --install-agent              同步后台工作副本并启用 macOS LaunchAgent 自动批量续签任务（每 3 小时巡检）
  --uninstall-agent            停止并卸载 macOS LaunchAgent 自动续签任务
  --device <UDID[,UDID2,...]>  仅针对指定的 1 台或多台 iPhone UDID 执行（逗号分隔；默认覆盖所有已配对物理 iPhone）
  --threshold-hours <小时>     自动模式下触发续签的剩余小时阈值（默认：${DEFAULT_THRESHOLD_HOURS} 小时 = 4 天）
  --launch                     安装完成后尝试远程拉起手机端华云工时
  -h, --help                   显示本帮助信息

可选白名单文件：
  ${DEVICES_WHITELIST_FILE}
  （若创建该文件并每行填写一个 UDID，脚本将仅管理白名单内的手机；未创建时默认自动管理所有已配对物理 iPhone）
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto)
                MODE="auto"
                shift
                ;;
            --status)
                MODE="status"
                shift
                ;;
            --install-agent)
                MODE="install-agent"
                shift
                ;;
            --uninstall-agent)
                MODE="uninstall-agent"
                shift
                ;;
            --device|--devices)
                FILTER_DEVICES_CSV="${2:?--device 需要传入 UDID（多台用英文逗号分隔）}"
                shift 2
                ;;
            --threshold-hours)
                THRESHOLD_HOURS="${2:?--threshold-hours 需要传入整数小时}"
                shift 2
                ;;
            --launch)
                LAUNCH_AFTER_INSTALL=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "未知参数：$1" >&2
                usage >&2
                exit 1
                ;;
        esac
    done
}

# 解析指定 .mobileprovision 或当前最新匹配描述文件的信息，输出 JSON
inspect_latest_local_profile_json() {
    local target_file="${1:-}"
    /usr/bin/python3 - "${APP_ID}" "${target_file}" "${XCODE_PROFILE_DIR}" "${LEGACY_PROFILE_DIR}" <<'PY'
import datetime
import glob
import json
import os
import plistlib
import subprocess
import sys

app_id = sys.argv[1]
target_file = sys.argv[2]
dirs = [sys.argv[3], sys.argv[4]]
tz_cn = datetime.timezone(datetime.timedelta(hours=8))

candidates = []
if target_file:
    if os.path.isfile(target_file):
        candidates.append(target_file)
else:
    for d in dirs:
        if os.path.isdir(d):
            candidates.extend(glob.glob(os.path.join(d, "*.mobileprovision")))

best = None
for path in candidates:
    try:
        raw = subprocess.check_output(["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
        plist = plistlib.loads(raw)
    except Exception:
        continue
    ent = plist.get("Entitlements", {})
    if ent.get("application-identifier") != app_id:
        continue
    exp = plist.get("ExpirationDate")
    cre = plist.get("CreationDate")
    if not isinstance(exp, datetime.datetime):
        continue
    if exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    if isinstance(cre, datetime.datetime) and cre.tzinfo is None:
        cre = cre.replace(tzinfo=datetime.timezone.utc)
    exp_epoch = int(exp.timestamp())
    item = {
        "found": True,
        "path": path,
        "uuid": plist.get("UUID", ""),
        "app_id": app_id,
        "devices": plist.get("ProvisionedDevices", []),
        "creation_beijing": cre.astimezone(tz_cn).strftime("%Y-%m-%d %H:%M:%S") if isinstance(cre, datetime.datetime) else "",
        "expires_epoch": exp_epoch,
        "expires_beijing": exp.astimezone(tz_cn).strftime("%Y-%m-%d %H:%M:%S"),
    }
    if best is None or item["expires_epoch"] > best["expires_epoch"]:
        best = item

if best is None:
    print(json.dumps({"found": False}))
else:
    print(json.dumps(best, ensure_ascii=False))
PY
}

# 通过 devicectl --json-output 结构化扫描所有已配对物理 iOS 设备，并合并 state.json 每台设备的到期记录
list_target_devices_json() {
    local tmp_dev_json
    tmp_dev_json="$(mktemp "${TMPDIR:-/tmp}/huayun_devlist.XXXXXX")"
    run_with_timeout 25 xcrun devicectl list devices --json-output "${tmp_dev_json}" >/dev/null 2>&1 || true
    local local_profile_json
    local_profile_json="$(inspect_latest_local_profile_json)"

    /usr/bin/python3 - "${tmp_dev_json}" "${STATE_FILE}" "${DEVICES_WHITELIST_FILE}" "${FILTER_DEVICES_CSV}" "${local_profile_json}" "${THRESHOLD_HOURS}" <<'PY'
import json
import os
import sys
import time

dev_json_path, state_file, whitelist_file, filter_csv, local_prof_raw, threshold_str = sys.argv[1:7]
threshold_hours = int(threshold_str)
now_epoch = int(time.time())
local_prof = json.loads(local_prof_raw)

# 读取过滤范围：命令行 --device > devices.txt 白名单 > 全部已配对物理 iOS 设备
allowed_udids = set()
if filter_csv.strip():
    for part in filter_csv.split(","):
        if part.strip():
            allowed_udids.add(part.strip())
elif os.path.isfile(whitelist_file):
    with open(whitelist_file, "r", encoding="utf-8") as f:
        for line in f:
            clean = line.split("#", 1)[0].strip()
            if clean:
                allowed_udids.add(clean)

# 读取并兼容迁移 state.json（支持旧版单机结构与新版 devices 字典结构）
state_devices = {}
if os.path.isfile(state_file):
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            raw_state = json.load(f)
        if isinstance(raw_state.get("devices"), dict):
            state_devices = dict(raw_state["devices"])
        elif raw_state.get("device_udid") and int(raw_state.get("installed_expires_epoch", 0)) > 0:
            state_devices[raw_state["device_udid"]] = {
                "name": raw_state.get("device_name", ""),
                "installed_profile_uuid": raw_state.get("installed_profile_uuid", ""),
                "installed_expires_epoch": int(raw_state["installed_expires_epoch"]),
                "installed_expires_beijing": raw_state.get("installed_expires_beijing", ""),
                "installed_at_beijing": raw_state.get("installed_at_beijing", ""),
                "installed_version": raw_state.get("installed_version", ""),
            }
    except Exception:
        pass

discovered = {}
if os.path.isfile(dev_json_path):
    try:
        with open(dev_json_path, "r", encoding="utf-8") as f:
            payload = json.load(f)
        for dev in payload.get("result", {}).get("devices", []):
            hw = dev.get("hardwareProperties", {})
            conn = dev.get("connectionProperties", {})
            dp = dev.get("deviceProperties", {})
            if hw.get("reality") != "physical":
                continue
            if hw.get("platform") not in ("iOS", None):
                continue
            udid = hw.get("udid") or ""
            if not udid:
                continue
            if conn.get("pairingState") != "paired":
                continue
            if allowed_udids and udid not in allowed_udids:
                continue
            tunnel = conn.get("tunnelState", "unavailable")
            transport = conn.get("transportType", "")
            online = tunnel != "unavailable" and transport in ("localNetwork", "wired")
            discovered[udid] = {
                "udid": udid,
                "name": dp.get("name") or hw.get("marketingName") or "iPhone",
                "model": hw.get("marketingName") or hw.get("productType") or "iOS Device",
                "transport": transport,
                "tunnelState": tunnel,
                "online": online,
            }
    except Exception:
        pass

# 把 state.json 或白名单中已知但当前未出现在本次列表中的设备也一并纳入展示
all_udids = list(discovered.keys())
for extra_udid in list(allowed_udids) + list(state_devices.keys()):
    if allowed_udids and extra_udid not in allowed_udids:
        continue
    if extra_udid not in discovered:
        all_udids.append(extra_udid)

results = []
for udid in all_udids:
    base = discovered.get(udid, {
        "udid": udid,
        "name": state_devices.get(udid, {}).get("name") or "已登记iPhone",
        "model": "iOS Device",
        "transport": "",
        "tunnelState": "unavailable",
        "online": False,
    })
    st = state_devices.get(udid, {})
    exp_epoch = int(st.get("installed_expires_epoch", 0))
    exp_bj = st.get("installed_expires_beijing", "")
    prof_uuid = st.get("installed_profile_uuid", "")
    source = "device_state" if exp_epoch > 0 else "none"

    # 若尚无 state.json 记录，但本机最新描述文件的 ProvisionedDevices 含此 UDID，则回退展示本机描述文件时间
    if source == "none" and local_prof.get("found") and udid in local_prof.get("devices", []):
        source = "local_profile"
        exp_epoch = int(local_prof["expires_epoch"])
        exp_bj = local_prof.get("expires_beijing", "")
        prof_uuid = local_prof.get("uuid", "")

    rem_sec = exp_epoch - now_epoch if exp_epoch > 0 else -999999
    rem_hours = rem_sec // 3600 if exp_epoch > 0 else -999
    due = (exp_epoch == 0) or (rem_hours <= threshold_hours)

    results.append({
        **base,
        "source": source,
        "profile_uuid": prof_uuid,
        "expires_epoch": exp_epoch,
        "expires_beijing": exp_bj,
        "installed_at_beijing": st.get("installed_at_beijing", ""),
        "installed_version": st.get("installed_version", ""),
        "remaining_sec": rem_sec,
        "remaining_hours": rem_hours,
        "due": due,
    })

print(json.dumps(results, ensure_ascii=False))
PY
    rm -f "${tmp_dev_json}"
}

# 使用 devicectl --json-output 精确核验目标手机上已存在指定 Bundle ID（不受非终端列宽截断影响）
verify_app_installed_on_device() {
    local udid="$1"
    local tmp_apps_json
    tmp_apps_json="$(mktemp "${TMPDIR:-/tmp}/huayun_apps.XXXXXX")"
    local ok=1
    if run_with_timeout 40 xcrun devicectl device info apps --device "${udid}" --json-output "${tmp_apps_json}" >/dev/null 2>&1; then
        if /usr/bin/python3 - "${tmp_apps_json}" "${BUNDLE_ID}" <<'PY'
import json
import sys

path, bid = sys.argv[1:3]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
apps = data.get("result", {}).get("apps", [])
sys.exit(0 if any(a.get("bundleIdentifier") == bid for a in apps) else 1)
PY
        then
            ok=0
        fi
    fi
    rm -f "${tmp_apps_json}"
    return "${ok}"
}

# 更新单台手机在 state.json 中的成功续签记录（保留其余手机记录不变）
record_device_install_state() {
    local udid="$1"
    local dev_name="$2"
    local new_uuid="$3"
    local new_expires_epoch="$4"
    local new_expires_beijing="$5"
    local raw_version="$6"
    local installed_at
    installed_at="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"

    /usr/bin/python3 - "${STATE_FILE}" "${udid}" "${dev_name}" "${new_uuid}" "${new_expires_epoch}" "${new_expires_beijing}" "${installed_at}" "${raw_version}" <<'PY'
import json
import os
import sys

state_file, udid, dev_name, uuid, exp_epoch, exp_bj, inst_bj, ver = sys.argv[1:9]
data = {"devices": {}}
if os.path.isfile(state_file):
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            raw = json.load(f)
        if isinstance(raw.get("devices"), dict):
            data["devices"] = dict(raw["devices"])
        elif raw.get("device_udid") and int(raw.get("installed_expires_epoch", 0)) > 0:
            data["devices"][raw["device_udid"]] = {
                "name": raw.get("device_name", ""),
                "installed_profile_uuid": raw.get("installed_profile_uuid", ""),
                "installed_expires_epoch": int(raw["installed_expires_epoch"]),
                "installed_expires_beijing": raw.get("installed_expires_beijing", ""),
                "installed_at_beijing": raw.get("installed_at_beijing", ""),
                "installed_version": raw.get("installed_version", ""),
            }
    except Exception:
        pass

data["devices"][udid] = {
    "name": dev_name,
    "installed_profile_uuid": uuid,
    "installed_expires_epoch": int(exp_epoch),
    "installed_expires_beijing": exp_bj,
    "installed_at_beijing": inst_bj,
    "installed_version": ver,
}

with open(state_file, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
PY
}

# 将当前仓库同步到不受 ~/Desktop TCC 限制的后台工作区，并重生成指向新路径的 Flutter iOS 配置
sync_agent_workspace() {
    if [[ "${REPO_ROOT}" == "${AGENT_REPO_DIR}" ]]; then
        return 0
    fi
    log "正在同步最新工程代码至后台续签工作区：${AGENT_REPO_DIR}"
    mkdir -p "${AGENT_REPO_DIR}"
    rsync -a --delete \
        --exclude '/deprecated/' \
        --exclude '/hikiot_worktime/build/' \
        --exclude '/hikiot_worktime/ios/Flutter/ephemeral/' \
        --exclude '/hikiot_worktime/ios/.symlinks/' \
        "${REPO_ROOT}/" "${AGENT_REPO_DIR}/"
    chmod +x "${AGENT_SCRIPT_PATH}"
    (
        cd "${AGENT_PROJECT_DIR}"
        run_with_timeout 180 flutter pub get --offline >/dev/null 2>&1 || run_with_timeout 180 flutter pub get >/dev/null
        run_with_timeout 300 flutter build ios --config-only --release --no-codesign >/dev/null
    )
}

show_status() {
    local devices_json
    devices_json="$(list_target_devices_json)"

    local agent_state="未安装"
    if [[ -f "${LAUNCH_AGENT_PLIST}" ]]; then
        if launchctl print "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1; then
            agent_state="已启用（每 $((LAUNCH_INTERVAL_SEC / 3600)) 小时自动批量巡检，阈值 <= ${THRESHOLD_HOURS} 小时）"
        else
            agent_state="配置文件已存在，但当前未加载到 launchd"
        fi
    fi

    local scope_desc="自动管理本机所有已配对物理 iPhone"
    if [[ -n "${FILTER_DEVICES_CSV}" ]]; then
        scope_desc="命令行指定 UDID (${FILTER_DEVICES_CSV})"
    elif [[ -f "${DEVICES_WHITELIST_FILE}" ]]; then
        scope_desc="白名单文件 (${DEVICES_WHITELIST_FILE})"
    fi

    /usr/bin/python3 - "${devices_json}" "${agent_state}" "${scope_desc}" "${LOG_FILE}" <<'PY'
import json
import sys

devices = json.loads(sys.argv[1])
agent_state, scope_desc, log_file = sys.argv[2:5]

print("=== 华云工时 iOS 批量无线续签状态 ===")
print(f"设备管理范围  ：{scope_desc}")
print(f"自动巡检任务  ：{agent_state}")
print(f"续签日志文件  ：{log_file}")
print(f"已纳入设备数  ：{len(devices)} 台")

if not devices:
    print("\n暂无已配对物理 iPhone。新手机首次请用数据线连接 Mac 完成配对并开启无线连接。")
else:
    for idx, d in enumerate(devices, 1):
        conn = f"在线 ({d['transport']})" if d["online"] else "离线（未在同一 Wi-Fi 或未唤醒）"
        print(f"\n[{idx}] {d['name']} ({d['model']})")
        print(f"    UDID          ：{d['udid']}")
        print(f"    当前连接      ：{conn}")
        if d["source"] == "none":
            print("    证书到期状态  ：尚未建立本机续签记录（下次在线时将自动签发安装）")
        else:
            rem_sec = d["remaining_sec"]
            if rem_sec > 0:
                days = rem_sec // 86400
                hours = (rem_sec % 86400) // 3600
                mins = (rem_sec % 3600) // 60
                tag = "【待续签】" if d["due"] else "【正常】"
                rem_text = f"{tag} 剩余 {days} 天 {hours} 小时 {mins} 分钟（约 {d['remaining_hours']}h）"
            else:
                rem_text = f"【已过期】已过期 {abs(rem_sec) // 3600}h（重签后需在手机设置点一次信任）"
            if d["installed_version"]:
                print(f"    已安装版本    ：{d['installed_version']}")
            if d["installed_at_beijing"]:
                print(f"    上次续签时间  ：{d['installed_at_beijing']}（北京时间）")
            print(f"    描述文件 UUID ：{d['profile_uuid']}")
            print(f"    到期时间      ：{d['expires_beijing']}（北京时间）")
            print(f"    有效剩余时长  ：{rem_text}")
PY
}

# [AI-ANCHOR: IOS_WIRELESS_RENEW_LAUNCHD]
install_launch_agent() {
    mkdir -p "${HOME}/Library/LaunchAgents"
    sync_agent_workspace

    # 为当前已在最新描述文件 ProvisionedDevices 中但尚未写入 state.json 的配对手机初始化基线
    local devices_json local_json app_ver
    devices_json="$(list_target_devices_json)"
    local_json="$(inspect_latest_local_profile_json)"
    app_ver="$(awk '/^version: / { print $2; exit }' "${PROJECT_DIR}/pubspec.yaml" | tr -d '\r')"

    /usr/bin/python3 - "${STATE_FILE}" "${devices_json}" "${local_json}" "${app_ver}" <<'PY'
import datetime
import json
import os
import sys

state_file, devs_raw, prof_raw, app_ver = sys.argv[1:5]
devs = json.loads(devs_raw)
prof = json.loads(prof_raw)

data = {"devices": {}}
if os.path.isfile(state_file):
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            raw = json.load(f)
        if isinstance(raw.get("devices"), dict):
            data["devices"] = dict(raw["devices"])
        elif raw.get("device_udid") and int(raw.get("installed_expires_epoch", 0)) > 0:
            data["devices"][raw["device_udid"]] = {
                "name": raw.get("device_name", ""),
                "installed_profile_uuid": raw.get("installed_profile_uuid", ""),
                "installed_expires_epoch": int(raw["installed_expires_epoch"]),
                "installed_expires_beijing": raw.get("installed_expires_beijing", ""),
                "installed_at_beijing": raw.get("installed_at_beijing", ""),
                "installed_version": raw.get("installed_version", ""),
            }
    except Exception:
        pass

if prof.get("found"):
    tz_cn = datetime.timezone(datetime.timedelta(hours=8))
    now_str = datetime.datetime.now(tz_cn).strftime("%Y-%m-%d %H:%M:%S")
    provisioned = set(prof.get("devices", []))
    for d in devs:
        u = d["udid"]
        if u in data["devices"]:
            if not data["devices"][u].get("name") and d.get("name"):
                data["devices"][u]["name"] = d["name"]
            continue
        if u in provisioned:
            data["devices"][u] = {
                "name": d.get("name", "iPhone"),
                "installed_profile_uuid": prof["uuid"],
                "installed_expires_epoch": int(prof["expires_epoch"]),
                "installed_expires_beijing": prof["expires_beijing"],
                "installed_at_beijing": now_str,
                "installed_version": app_ver,
            }

with open(state_file, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
PY

    local extra_device_args=""
    if [[ -n "${FILTER_DEVICES_CSV}" ]]; then
        extra_device_args="        <string>--device</string>
        <string>${FILTER_DEVICES_CSV}</string>
"
    fi

    cat > "${LAUNCH_AGENT_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LAUNCH_AGENT_LABEL}</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${AGENT_SCRIPT_PATH}</string>
        <string>--auto</string>
${extra_device_args}        <string>--threshold-hours</string>
        <string>${THRESHOLD_HOURS}</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>LANG</key>
        <string>zh_CN.UTF-8</string>
        <key>LC_ALL</key>
        <string>zh_CN.UTF-8</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>${LAUNCH_INTERVAL_SEC}</integer>
    <key>StandardOutPath</key>
    <string>${LAUNCHD_LOG_FILE}</string>
    <key>StandardErrorPath</key>
    <string>${LAUNCHD_LOG_FILE}</string>
</dict>
</plist>
EOF

    plutil -lint "${LAUNCH_AGENT_PLIST}" >/dev/null
    launchctl bootout "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "${LAUNCH_AGENT_PLIST}"
    log "已安装并启用 macOS 自动批量无线续签任务：${LAUNCH_AGENT_PLIST}"
    show_status
}

uninstall_launch_agent() {
    launchctl bootout "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
    rm -f "${LAUNCH_AGENT_PLIST}"
    log "已卸载 macOS 自动无线续签任务：${LAUNCH_AGENT_LABEL}"
}

acquire_lock() {
    if mkdir "${LOCK_DIR}" 2>/dev/null; then
        echo "$$" > "${LOCK_DIR}/pid"
        return 0
    fi
    if [[ -f "${LOCK_DIR}/pid" ]]; then
        local old_pid
        old_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
        if [[ -n "${old_pid}" ]] && kill -0 "${old_pid}" 2>/dev/null; then
            log "已有续签任务正在运行（PID: ${old_pid}），本次跳过。"
            exit 0
        fi
    fi
    rm -rf "${LOCK_DIR}"
    mkdir "${LOCK_DIR}"
    echo "$$" > "${LOCK_DIR}/pid"
}

# 校验构建出的 Runner.app 签名、Keychain 权限与嵌入框架完整性
verify_built_app_bundle() {
    if [[ ! -d "${APP_PATH}" ]] || [[ ! -f "${APP_PATH}/embedded.mobileprovision" ]]; then
        log "构建校验失败：未找到产物 ${APP_PATH} 或缺少 embedded.mobileprovision"
        return 1
    fi
    codesign --verify --deep --strict "${APP_PATH}"
    if ! codesign -d --entitlements - --xml "${APP_PATH}" 2>/dev/null | grep -Fq "${APP_ID}"; then
        log "签名校验失败：Runner.app 缺少预期的 keychain-access-groups (${APP_ID})"
        return 1
    fi
    for fw in "${APP_PATH}"/Frameworks/*.framework; do
        [[ -d "${fw}" ]] || continue
        codesign --verify --strict "${fw}"
        local fw_bid
        fw_bid="$(plutil -extract CFBundleIdentifier raw "${fw}/Info.plist")"
        if [[ "${fw_bid}" == "${BUNDLE_ID}" ]]; then
            log "框架校验失败：$(basename "${fw}") 的 Bundle ID 与主应用冲突 (${fw_bid})"
            return 1
        fi
    done
    return 0
}

# [AI-ANCHOR: IOS_WIRELESS_RENEW_BUILD]
perform_renewal() {
    trim_log_file
    local devices_json
    devices_json="$(list_target_devices_json)"

    # 筛选本轮需要处理的在线设备列表（每行：UDID<TAB>设备名<TAB>剩余小时）
    local action_plan
    action_plan="$(/usr/bin/python3 - "${devices_json}" "${MODE}" <<'PY'
import json
import sys

devices = json.loads(sys.argv[1])
mode = sys.argv[2]

total = len(devices)
due_online = []
due_offline = []
ok_list = []

for d in devices:
    if mode == "manual":
        if d["online"]:
            due_online.append(d)
        else:
            due_offline.append(d)
    else:
        if d["due"]:
            if d["online"]:
                due_online.append(d)
            else:
                due_offline.append(d)
        else:
            ok_list.append(d)

print(json.dumps({
    "total": total,
    "due_online": due_online,
    "due_offline": due_offline,
    "ok_list": ok_list,
}, ensure_ascii=False))
PY
)"

    local total_count due_online_count due_offline_count
    total_count="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["total"])' "${action_plan}")"
    due_online_count="$(/usr/bin/python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["due_online"]))' "${action_plan}")"
    due_offline_count="$(/usr/bin/python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["due_offline"]))' "${action_plan}")"

    if [[ "${total_count}" -eq 0 ]]; then
        log "未发现任何已配对的物理 iPhone。新手机首次请用数据线连接 Mac 完成配对。"
        [[ "${MODE}" == "auto" ]] && return 0 || exit 1
    fi

    if [[ "${due_online_count}" -eq 0 ]]; then
        if [[ "${MODE}" == "auto" ]]; then
            if [[ "${due_offline_count}" -gt 0 ]]; then
                local offline_names
                offline_names="$(/usr/bin/python3 -c 'import json,sys; print("、".join("%s(%sh)" % (d["name"], d["remaining_hours"]) for d in json.loads(sys.argv[1])["due_offline"]))' "${action_plan}")"
                log "[自动巡检] 有 ${due_offline_count} 台待续签设备当前不在同一局域网（${offline_names}），将在设备连入 Wi-Fi 后自动补签。"
            else
                local summary
                summary="$(/usr/bin/python3 -c 'import json,sys; print("、".join("%s(剩余%sh)" % (d["name"], d["remaining_hours"]) for d in json.loads(sys.argv[1])["ok_list"]))' "${action_plan}")"
                log "[自动巡检] 全部 ${total_count} 台设备证书均在有效期内（${summary} > 阈值 ${THRESHOLD_HOURS}h），无需续签。"
            fi
            return 0
        else
            log "[手动续签] 当前没有在线的已配对 iPhone（共 ${total_count} 台已配对均离线），请确认手机与 Mac 处于同一 Wi-Fi 或已插线。"
            exit 1
        fi
    fi

    local target_lines
    target_lines="$(/usr/bin/python3 -c 'import json,sys; [print("%s\t%s" % (d["udid"], d["name"])) for d in json.loads(sys.argv[1])["due_online"]]' "${action_plan}")"
    local primary_udid
    primary_udid="$(echo "${target_lines}" | head -n 1 | cut -f1)"
    local online_names
    online_names="$(/usr/bin/python3 -c 'import json,sys; print("、".join(d["name"] for d in json.loads(sys.argv[1])["due_online"]))' "${action_plan}")"

    log "[$([[ "${MODE}" == "auto" ]] && echo "自动巡检" || echo "手动批量续签")] 本轮目标在线 iPhone 共 ${due_online_count} 台：${online_names}"

    acquire_lock

    CLEANUP_BACKUP_DIR="$(mktemp -d "${SUPPORT_DIR}/profile-backup.XXXXXX")"
    CLEANUP_PROFILE_MINTED=0

    cleanup() {
        if [[ "${CLEANUP_PROFILE_MINTED:-0}" -eq 0 ]] && [[ -n "${CLEANUP_BACKUP_DIR:-}" ]] && [[ -d "${CLEANUP_BACKUP_DIR}" ]]; then
            if [[ -f "${CLEANUP_BACKUP_DIR}/manifest.tsv" ]]; then
                while IFS=$'\t' read -r bname orig_dir; do
                    if [[ -f "${CLEANUP_BACKUP_DIR}/${bname}" ]] && [[ -d "${orig_dir}" ]]; then
                        mv -f "${CLEANUP_BACKUP_DIR}/${bname}" "${orig_dir}/${bname}" || true
                    fi
                done < "${CLEANUP_BACKUP_DIR}/manifest.tsv"
            fi
        fi
        if [[ -n "${CLEANUP_BACKUP_DIR:-}" ]]; then
            rm -rf "${CLEANUP_BACKUP_DIR}"
        fi
        rm -rf "${LOCK_DIR}"
    }
    trap cleanup EXIT

    # 手动在主仓库运行时，顺带同步后台自动续签工作区；后台运行时尝试拉取 GitHub 最新 main（弱网不可达则优雅跳过）
    if [[ "${MODE}" == "manual" ]] && [[ -d "${AGENT_REPO_DIR}" ]] && [[ "${REPO_ROOT}" != "${AGENT_REPO_DIR}" ]]; then
        sync_agent_workspace || true
    elif [[ "${MODE}" == "auto" ]] && [[ -d "${AGENT_REPO_DIR}/.git" ]]; then
        local before_head after_head
        before_head="$(git -C "${AGENT_REPO_DIR}" rev-parse HEAD 2>/dev/null || true)"
        if run_with_timeout 20 git -C "${AGENT_REPO_DIR}" pull --ff-only origin main >/dev/null 2>&1; then
            after_head="$(git -C "${AGENT_REPO_DIR}" rev-parse HEAD 2>/dev/null || true)"
            if [[ -n "${before_head}" ]] && [[ "${before_head}" != "${after_head}" ]]; then
                log "[自动巡检] 已同步远端最新提交 ${after_head:0:7}，正在刷新 Flutter 配置..."
                (
                    cd "${PROJECT_DIR}"
                    run_with_timeout 180 flutter pub get --offline >/dev/null 2>&1 || run_with_timeout 180 flutter pub get >/dev/null
                    run_with_timeout 300 flutter build ios --config-only --release --no-codesign >/dev/null
                )
            fi
        fi
    fi

    # 读取 pubspec.yaml 当前版本号
    local raw_version
    raw_version="$(awk '/^version: / { print $2; exit }' "${PROJECT_DIR}/pubspec.yaml" | tr -d '\r')"
    local build_name="${raw_version%%+*}"
    local build_number="${raw_version#*+}"
    if [[ -z "${build_name}" ]] || [[ -z "${build_number}" ]] || [[ "${build_name}" == "${build_number}" ]]; then
        log "无法从 pubspec.yaml 解析版本号：${raw_version}"
        exit 1
    fi

    mkdir -p "${WORK_DIR}"
    cat > "${ENTITLEMENTS_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>keychain-access-groups</key>
	<array>
		<string>${APP_ID}</string>
	</array>
</dict>
</plist>
EOF

    if [[ ! -f "${PROJECT_DIR}/ios/Flutter/Generated.xcconfig" ]] || [[ ! -d "${PROJECT_DIR}/ios/Pods" ]]; then
        log "检测到 iOS 生成配置缺失，先执行 flutter build ios --config-only..."
        (cd "${PROJECT_DIR}" && run_with_timeout 300 flutter build ios --config-only --release --no-codesign >/dev/null)
    fi

    # 判断是否可以直接复用刚在 24 小时内构建好且已覆盖全部目标 UDID 的新鲜 7 天包（用于离线同事手机稍后连入 Wi-Fi 秒补签）
    local reuse_existing_bundle=0
    if [[ "${MODE}" == "auto" ]] && [[ -f "${APP_PATH}/embedded.mobileprovision" ]]; then
        local existing_prof
        existing_prof="$(inspect_latest_local_profile_json "${APP_PATH}/embedded.mobileprovision")"
        local can_reuse
        can_reuse="$(/usr/bin/python3 - "${existing_prof}" "${action_plan}" "${APP_PATH}/Info.plist" "${build_name}" "${build_number}" <<'PY'
import json, plistlib, sys, time
prof = json.loads(sys.argv[1])
plan = json.loads(sys.argv[2])
info_plist_path, bname, bnum = sys.argv[3:6]
if not prof.get("found"):
    print("0"); sys.exit(0)
# 至少还有 6 天（144 小时）以上才直接复用，否则重新向 Apple 刷满 7 天
if int(prof["expires_epoch"]) - int(time.time()) < 144 * 3600:
    print("0"); sys.exit(0)
prov_set = set(prof.get("devices", []))
if not all(d["udid"] in prov_set for d in plan["due_online"]):
    print("0"); sys.exit(0)
try:
    with open(info_plist_path, "rb") as f:
        info = plistlib.load(f)
    if info.get("CFBundleShortVersionString") != bname or info.get("CFBundleVersion") != bnum:
        print("0"); sys.exit(0)
except Exception:
    print("0"); sys.exit(0)
print("1")
PY
)"
        if [[ "${can_reuse}" == "1" ]] && verify_built_app_bundle; then
            reuse_existing_bundle=1
            CLEANUP_PROFILE_MINTED=1
            log "检测到近期已签发且包含目标设备的新鲜安装包（>6 天有效期），直接复用并无线补装..."
        fi
    fi

    cd "${PROJECT_DIR}"

    if [[ "${reuse_existing_bundle}" -eq 0 ]]; then
        # 移开本机已缓存的同 App ID 描述文件，强制 Xcode 向 Apple 重新签发满 7 天的新描述文件
        : > "${CLEANUP_BACKUP_DIR}/manifest.tsv"
        for pdir in "${XCODE_PROFILE_DIR}" "${LEGACY_PROFILE_DIR}"; do
            [[ -d "${pdir}" ]] || continue
            for pf in "${pdir}"/*.mobileprovision; do
                [[ -e "${pf}" ]] || continue
                if security cms -D -i "${pf}" 2>/dev/null | grep -Fq "${APP_ID}"; then
                    local bname
                    bname="$(basename "${pf}")"
                    mv "${pf}" "${CLEANUP_BACKUP_DIR}/${bname}"
                    printf '%s\t%s\n' "${bname}" "${pdir}" >> "${CLEANUP_BACKUP_DIR}/manifest.tsv"
                fi
            done
        done

        log "[1/3] 编译 Pods-Runner (Release)..."
        run_with_timeout 600 xcodebuild \
            -workspace ios/Runner.xcworkspace \
            -scheme Pods-Runner \
            -configuration Release \
            -destination "id=${primary_udid}" \
            -derivedDataPath "${DERIVED_DIR}" \
            IPHONEOS_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
            build >/dev/null

        log "[2/3] 编译并向 Apple 续签 Runner (${build_name}+${build_number})..."
        rm -rf "${APP_PATH}"
        run_with_timeout 600 xcodebuild \
            -project ios/Runner.xcodeproj \
            -scheme Runner \
            -configuration Release \
            -destination "id=${primary_udid}" \
            -derivedDataPath "${DERIVED_DIR}" \
            -allowProvisioningUpdates \
            IPHONEOS_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
            DEVELOPMENT_TEAM="${TEAM_ID}" \
            PRODUCT_BUNDLE_IDENTIFIER="${BUNDLE_ID}" \
            FLUTTER_BUILD_NAME="${build_name}" \
            FLUTTER_BUILD_NUMBER="${build_number}" \
            CODE_SIGN_ENTITLEMENTS="${ENTITLEMENTS_FILE}" \
            build >/dev/null

        # 若本轮还有首次接入的新 iPhone 尚未出现在描述文件 ProvisionedDevices 中，自动触发增量注册并重嵌描述文件
        while IFS=$'\t' read -r dev_udid dev_name; do
            [[ -n "${dev_udid}" ]] || continue
            local cur_prof
            cur_prof="$(inspect_latest_local_profile_json "${APP_PATH}/embedded.mobileprovision")"
            local has_udid
            has_udid="$(/usr/bin/python3 -c 'import json,sys; print("1" if sys.argv[2] in json.loads(sys.argv[1]).get("devices", []) else "0")' "${cur_prof}" "${dev_udid}")"
            if [[ "${has_udid}" == "0" ]]; then
                log "检测到新设备 ${dev_name} (${dev_udid}) 尚未写入描述文件，正在向 Apple 自动注册设备并更新签名..."
                run_with_timeout 300 xcodebuild \
                    -project ios/Runner.xcodeproj \
                    -scheme Runner \
                    -configuration Release \
                    -destination "id=${dev_udid}" \
                    -derivedDataPath "${DERIVED_DIR}" \
                    -allowProvisioningUpdates \
                    IPHONEOS_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
                    DEVELOPMENT_TEAM="${TEAM_ID}" \
                    PRODUCT_BUNDLE_IDENTIFIER="${BUNDLE_ID}" \
                    FLUTTER_BUILD_NAME="${build_name}" \
                    FLUTTER_BUILD_NUMBER="${build_number}" \
                    CODE_SIGN_ENTITLEMENTS="${ENTITLEMENTS_FILE}" \
                    build >/dev/null
            fi
        done <<< "${target_lines}"

        verify_built_app_bundle
    fi

    local embedded_json new_uuid new_expires_epoch new_expires_beijing
    embedded_json="$(inspect_latest_local_profile_json "${APP_PATH}/embedded.mobileprovision")"
    new_uuid="$(/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d.get("found"); print(d["uuid"])' "${embedded_json}")"
    new_expires_epoch="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_epoch"])' "${embedded_json}")"
    new_expires_beijing="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_beijing"])' "${embedded_json}")"

    local now_epoch
    now_epoch="$(date +%s)"
    if [[ "$((new_expires_epoch - now_epoch))" -lt 432000 ]]; then
        log "续签异常：描述文件有效期不足 5 天（到期：${new_expires_beijing}），放弃覆盖。"
        exit 1
    fi

    CLEANUP_PROFILE_MINTED=1

    # [3/3] 批量逐台无损无线安装并独立回读记录
    log "[3/3] 开始向 ${due_online_count} 台在线 iPhone 无损推送安装..."
    local success_count=0
    local fail_count=0
    local success_names=()

    while IFS=$'\t' read -r dev_udid dev_name; do
        [[ -n "${dev_udid}" ]] || continue
        log "  -> 正在覆盖安装至 ${dev_name} (${dev_udid})..."
        if run_with_timeout 180 xcrun devicectl device install app --device "${dev_udid}" "${APP_PATH}" >/dev/null 2>&1 \
            && verify_app_installed_on_device "${dev_udid}"; then
            record_device_install_state "${dev_udid}" "${dev_name}" "${new_uuid}" "${new_expires_epoch}" "${new_expires_beijing}" "${raw_version}"
            success_count=$((success_count + 1))
            success_names+=("${dev_name}")
            log "  -> [成功] ${dev_name} 已无损续签至 ${new_expires_beijing}"
            if [[ "${LAUNCH_AFTER_INSTALL}" -eq 1 ]]; then
                run_with_timeout 30 xcrun devicectl device process launch --device "${dev_udid}" "${BUNDLE_ID}" >/dev/null 2>&1 || true
            fi
        else
            fail_count=$((fail_count + 1))
            log "  -> [失败] ${dev_name} (${dev_udid}) 无线安装或回读未通过，下次巡检将自动重试。"
        fi
    done <<< "${target_lines}"

    if [[ "${success_count}" -gt 0 ]]; then
        local joined_names
        joined_names="$(IFS='、'; echo "${success_names[*]}")"
        log "批量无线续签完成：成功 ${success_count} 台（${joined_names}），失败 ${fail_count} 台，新有效期至北京时间 ${new_expires_beijing}"
        notify_macos "华云工时 iOS 批量无线续签成功 (${success_count}台)" "${joined_names} 已续签至 ${new_expires_beijing}"
    fi

    if [[ "${fail_count}" -gt 0 ]] && [[ "${MODE}" == "manual" ]]; then
        exit 1
    fi
}

parse_args "$@"

case "${MODE}" in
    status)
        show_status
        ;;
    install-agent)
        install_launch_agent
        ;;
    uninstall-agent)
        uninstall_launch_agent
        ;;
    auto|manual)
        perform_renewal
        ;;
esac
