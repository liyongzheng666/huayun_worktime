#!/usr/bin/env bash
# ==============================================================================
# 华云工时 iOS 单位 Mac 局域网无感分发与自动续签站（零 Flutter / 零 CocoaPods 依赖）
#
# 核心能力：
#   1. 产物同步：优先扫描本地收件箱 inbox/（离线 AirDrop/SCP 兜底），其次按节流 + ETag
#      从 GitHub Releases 拉取无签名包（支持国内镜像加速与 HTTP 代理；断网绝不阻塞续签）；
#   2. 极速重签：内置 10 行空白占位 Xcode 工程（SignStub），仅 1~4 秒向 Apple 刷新 7 天
#      描述文件并自动注册新设备，再对无签名 Runner.app 原地注入 keychain-access-groups
#      与深度 codesign，全程免安装 Flutter / CocoaPods；
#   3. 双触发无感分发：每 10 分钟轻量巡检在线已配对 iPhone：
#      - 触发 A（版本更新）：GitHub/收件箱出现更高 build_number → 连上公司 Wi-Fi 立即静默升级；
#      - 触发 B（续签保活）：证书剩余 <= 96 小时 → 到期前静默刷满 7 天（免点信任、零丢数据）；
#   4. 拓展预留：默认单免费 Apple ID（1~3 台），config.json 原生支持多免费账号池分组映射。
#
# 常用命令：
#   ./scripts/ios_lan_distributor.sh --check-env        # 单位 Mac 30 秒部署前体检（含公司 Wi-Fi 无线连通探测）
#   ./scripts/ios_lan_distributor.sh --install-agent    # 一键部署到 ~/Library 并启用每 10 分钟后台自动巡检
#   ./scripts/ios_lan_distributor.sh --onboard          # 新同事 iPhone 首次插线一键接入并首装
#   ./scripts/ios_lan_distributor.sh --status           # 查看缓存版本、后台任务与每台同事手机状态
#   ./scripts/ios_lan_distributor.sh --sync-now         # 立即拉取最新包并对在线待更新/待续签手机推送
#   ./scripts/ios_lan_distributor.sh --resign-only      # 仅在本地执行占位签发 + 深度重签自检（不推送真机）
#   ./scripts/ios_lan_distributor.sh --uninstall-agent  # 卸载后台自动巡检任务
# ==============================================================================

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LANG="${LANG:-zh_CN.UTF-8}"
export LC_ALL="${LC_ALL:-zh_CN.UTF-8}"

# [AI-ANCHOR: IOS_LAN_DISTRIBUTOR_PATHS]
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly COMMON_PY="${SCRIPT_DIR}/ios_dist_common.py"

readonly SUPPORT_DIR="${HUAYUN_IOS_DIST_DIR:-${HOME}/Library/HuayunWorktime/ios-distributor}"
readonly BIN_DIR="${SUPPORT_DIR}/bin"
readonly INSTALLED_SCRIPT="${BIN_DIR}/ios_lan_distributor.sh"
readonly INSTALLED_COMMON_PY="${BIN_DIR}/ios_dist_common.py"
readonly CONFIG_FILE="${SUPPORT_DIR}/config.json"
readonly STATE_FILE="${SUPPORT_DIR}/state.json"
readonly LEGACY_STATE_FILE="${HOME}/Library/HuayunWorktime/ios-wireless-renew/state.json"
readonly DEVICES_WHITELIST_FILE="${SUPPORT_DIR}/devices.txt"
readonly GITHUB_CACHE_FILE="${SUPPORT_DIR}/github_cache.json"
readonly INBOX_DIR="${SUPPORT_DIR}/inbox"
readonly INBOX_PROCESSED_DIR="${INBOX_DIR}/processed"
readonly ARTIFACTS_DIR="${SUPPORT_DIR}/artifacts"
readonly SIGNED_DIR="${SUPPORT_DIR}/signed"
readonly STUB_DIR="${SUPPORT_DIR}/stub"
readonly STUB_DERIVED_DIR="${STUB_DIR}/derived"
readonly LOG_FILE="${SUPPORT_DIR}/distributor.log"
readonly LAUNCHD_LOG_FILE="${SUPPORT_DIR}/launchd.log"
readonly LOCK_DIR="${SUPPORT_DIR}/dist.lock"

readonly LAUNCH_AGENT_LABEL="com.hikiot.worktime.ios-lan-distributor"
readonly LAUNCH_AGENT_PLIST="${HOME}/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"

readonly XCODE_PROFILE_DIR="${HOME}/Library/Developer/Xcode/UserData/Provisioning Profiles"
readonly LEGACY_PROFILE_DIR="${HOME}/Library/MobileDevice/Provisioning Profiles"

MODE="sync"
FORCE_PUSH=0
FORCE_GITHUB_SYNC=0
FILTER_DEVICES_CSV="${HUAYUN_IOS_DEVICE_UDIDS:-}"
CHANNEL_OVERRIDE=""
LAUNCH_AFTER_INSTALL=0
CLEANUP_BACKUP_DIR=""
CLEANUP_PROFILE_MINTED=0

mkdir -p "${SUPPORT_DIR}" "${INBOX_DIR}" "${INBOX_PROCESSED_DIR}" "${ARTIFACTS_DIR}" "${SIGNED_DIR}" "${STUB_DIR}"

if [[ ! -f "${COMMON_PY}" ]]; then
    echo "缺少核心共享模块：${COMMON_PY}" >&2
    exit 1
fi

log() {
    local ts
    ts="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    local msg="[${ts}] $*"
    echo "${msg}"
    echo "${msg}" >> "${LOG_FILE}"
}

trim_log_file() {
    if [[ -f "${LOG_FILE}" ]] && [[ "$(wc -l < "${LOG_FILE}")" -gt 3000 ]]; then
        tail -n 1800 "${LOG_FILE}" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "${LOG_FILE}"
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

# 带整组进程超时的执行器，防止钥匙串授权弹窗或无线连接异常导致后台永久挂起（docs/踩坑记录.md 1.10）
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

主要模式：
  --sync-now                  立即检查收件箱与 GitHub 最新包，并推送所有在线待升级/待续签 iPhone（默认模式）
  --auto                      后台静默巡检模式（由 LaunchAgent 每 10 分钟触发，GitHub 检查自动节流）
  --status                    查看分发站配置、本地缓存版本、收件箱及所有已配对 iPhone 状态
  --check-env                 单位 Mac 30 秒部署前体检（Xcode、证书、休眠、钥匙串、GitHub、公司 Wi-Fi 无线探测）
  --onboard                   新同事 iPhone 首次 USB 插线一键接入与首装
  --resign-only               仅拉取/复用本地最新包并完成占位签发与深度重签自检（不推手机，便于验收）
  --install-agent             部署脚本至 ~/Library 并启用 macOS LaunchAgent 自动巡检任务
  --uninstall-agent           停止并卸载 LaunchAgent 自动巡检任务

附加选项：
  --force                     强制重签并推送（忽略 96h 阈值与同版本跳过）
  --device <UDID[,UDID2,...]> 仅针对指定 UDID 执行
  --channel <stable|prerelease> 临时覆盖配置中的 GitHub 订阅渠道
  --launch                    安装完成后尝试远程拉起手机端华云工时
  -h, --help                  显示帮助信息

配置文件与本地收件箱：
  配置文件：${CONFIG_FILE}
  本地收件箱（GitHub 不可达时把 .zip + .sha256 放进来即可）：${INBOX_DIR}
  可选设备白名单：${DEVICES_WHITELIST_FILE}
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto)
                MODE="auto"
                shift
                ;;
            --sync-now)
                MODE="sync"
                FORCE_GITHUB_SYNC=1
                shift
                ;;
            --status)
                MODE="status"
                shift
                ;;
            --check-env)
                MODE="check-env"
                shift
                ;;
            --onboard)
                MODE="onboard"
                FORCE_GITHUB_SYNC=1
                shift
                ;;
            --resign-only)
                MODE="resign-only"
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
            --force)
                FORCE_PUSH=1
                shift
                ;;
            --device|--devices)
                FILTER_DEVICES_CSV="${2:?--device 需要传入 UDID（多台用逗号分隔）}"
                shift 2
                ;;
            --channel)
                CHANNEL_OVERRIDE="${2:?--channel 仅支持 stable 或 prerelease}"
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

# 读取配置 JSON 中的字段（保证 config.json 首次自动初始化）
ensure_config_and_migrate_state() {
    /usr/bin/python3 "${COMMON_PY}" load-config "${CONFIG_FILE}" --init >/dev/null
    # 若本机曾使用过旧版 renew_ios_wireless.sh 且尚无新版 state.json，平滑继承设备记录
    if [[ ! -f "${STATE_FILE}" ]] && [[ -f "${LEGACY_STATE_FILE}" ]]; then
        cp "${LEGACY_STATE_FILE}" "${STATE_FILE}"
        log "已自动继承旧版无线续签状态记录：${LEGACY_STATE_FILE}"
    fi
}

cfg_get() {
    local expr="$1"
    /usr/bin/python3 - "${CONFIG_FILE}" "${expr}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)
val = cfg
for part in sys.argv[2].split("."):
    if isinstance(val, dict):
        val = val.get(part)
    else:
        val = None
if val is None:
    print("")
elif isinstance(val, (dict, list)):
    print(json.dumps(val, ensure_ascii=False))
else:
    print(val)
PY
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
            log "已有分发巡检任务正在运行（PID: ${old_pid}），本次跳过。"
            exit 0
        fi
    fi
    rm -rf "${LOCK_DIR}"
    mkdir "${LOCK_DIR}"
    echo "$$" > "${LOCK_DIR}/pid"
}

restore_backed_up_profiles() {
    if [[ "${CLEANUP_PROFILE_MINTED:-0}" -eq 0 ]] && [[ -n "${CLEANUP_BACKUP_DIR:-}" ]] && [[ -d "${CLEANUP_BACKUP_DIR}" ]]; then
        if [[ -f "${CLEANUP_BACKUP_DIR}/manifest.tsv" ]]; then
            while IFS=$'\t' read -r bname orig_dir; do
                if [[ -f "${CLEANUP_BACKUP_DIR}/${bname}" ]] && [[ -d "${orig_dir}" ]]; then
                    mv -f "${CLEANUP_BACKUP_DIR}/${bname}" "${orig_dir}/${bname}" || true
                fi
            done < "${CLEANUP_BACKUP_DIR}/manifest.tsv"
        fi
    fi
    if [[ -n "${CLEANUP_BACKUP_DIR:-}" ]] && [[ -d "${CLEANUP_BACKUP_DIR}" ]]; then
        rm -rf "${CLEANUP_BACKUP_DIR}"
    fi
    CLEANUP_BACKUP_DIR=""
    CLEANUP_PROFILE_MINTED=0
}

# [AI-ANCHOR: IOS_LAN_ARTIFACT_SYNC]
# 校验并原子解包一个无签名 zip 到 artifacts/v<ver>/Runner.app
unpack_verified_artifact_zip() {
    local zip_path="$1"
    local expected_version="$2"
    local expected_build_name="$3"
    local expected_build_number="$4"
    local sha256_hex="$5"
    local source_tag="$6"

    local stage_dir
    stage_dir="$(mktemp -d "${ARTIFACTS_DIR}/.unpack.XXXXXX")"
    if ! ditto -x -k "${zip_path}" "${stage_dir}" >/dev/null 2>&1; then
        rm -rf "${stage_dir}"
        log "[产物校验失败] 解压失败：${zip_path}"
        return 1
    fi

    local app_path="${stage_dir}/Runner.app"
    if [[ ! -d "${app_path}" ]] || [[ ! -f "${app_path}/Runner" ]] || [[ ! -f "${app_path}/Info.plist" ]]; then
        rm -rf "${stage_dir}"
        log "[产物校验失败] 压缩包内缺少 Runner.app 或 Info.plist：${zip_path}"
        return 1
    fi

    local archs
    archs="$(lipo -archs "${app_path}/Runner" 2>/dev/null || true)"
    if [[ "${archs}" != *"arm64"* ]]; then
        rm -rf "${stage_dir}"
        log "[产物校验失败] Runner 非 arm64 真机产物（实测：${archs}）"
        return 1
    fi

    if [[ ! -d "${app_path}/Frameworks/App.framework" ]] || [[ ! -d "${app_path}/Frameworks/Flutter.framework" ]]; then
        rm -rf "${stage_dir}"
        log "[产物校验失败] 缺少核心 Flutter 框架"
        return 1
    fi

    local actual_name actual_num
    actual_name="$(plutil -extract CFBundleShortVersionString raw "${app_path}/Info.plist" 2>/dev/null || true)"
    actual_num="$(plutil -extract CFBundleVersion raw "${app_path}/Info.plist" 2>/dev/null || true)"
    if [[ "${actual_name}" != "${expected_build_name}" ]] || [[ "${actual_num}" != "${expected_build_number}" ]]; then
        rm -rf "${stage_dir}"
        log "[产物校验失败] Info.plist 版本 ${actual_name}+${actual_num} 与文件名 ${expected_version} 不一致"
        return 1
    fi

    chmod -R u+rwX "${app_path}" || true
    find "${app_path}" -name "_CodeSignature" -type d -prune -exec rm -rf {} +
    find "${app_path}" -name "embedded.mobileprovision" -type f -delete

    local synced_at
    synced_at="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    /usr/bin/python3 - "${stage_dir}/artifact.json" "${expected_version}" "${sha256_hex}" "${source_tag}" "${synced_at}" <<'PY'
import json, sys
out, ver, sha, src, ts = sys.argv[1:6]
with open(out, "w", encoding="utf-8") as f:
    json.dump({
        "version": ver,
        "sha256": sha,
        "source": src,
        "synced_at_beijing": ts,
    }, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

    local target_dir="${ARTIFACTS_DIR}/v${expected_version}"
    rm -rf "${target_dir}"
    mv "${stage_dir}" "${target_dir}"

    local keep_n
    keep_n="$(cfg_get keep_artifacts)"
    /usr/bin/python3 "${COMMON_PY}" prune-artifacts "${ARTIFACTS_DIR}" --keep "${keep_n:-3}" >/dev/null || true
    log "[产物入库] 已校验并就绪 v${expected_version}（来源：${source_tag}，SHA-256: ${sha256_hex:0:12}...）"
    return 0
}

# 优先吸收本地收件箱 inbox/ 中通过 SHA-256 校验的无签名包（AirDrop / SCP 离线兜底）
sync_from_inbox() {
    local inbox_json
    inbox_json="$(/usr/bin/python3 "${COMMON_PY}" scan-inbox "${INBOX_DIR}")"
    local count
    count="$(/usr/bin/python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "${inbox_json}")"
    if [[ "${count}" -eq 0 ]]; then
        return 0
    fi

    local latest_cached_json cached_build cached_sha
    latest_cached_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
    cached_build="$(/usr/bin/python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("build_number") or 0))' "${latest_cached_json}")"
    cached_sha="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("sha256") or "")' "${latest_cached_json}")"

    local top_ver top_bname top_bnum top_zip top_sha
    top_ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])[0]["version"])' "${inbox_json}")"
    top_bname="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])[0]["build_name"])' "${inbox_json}")"
    top_bnum="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])[0]["build_number"])' "${inbox_json}")"
    top_zip="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])[0]["zip_path"])' "${inbox_json}")"
    top_sha="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])[0]["sha256"])' "${inbox_json}")"

    if [[ "${top_bnum}" -gt "${cached_build}" ]] || [[ "${top_bnum}" -eq "${cached_build}" && "${top_sha}" != "${cached_sha}" ]]; then
        log "[本地收件箱] 检测到更高/更新版本 v${top_ver}，正在解压校验..."
        if unpack_verified_artifact_zip "${top_zip}" "${top_ver}" "${top_bname}" "${top_bnum}" "${top_sha}" "inbox"; then
            mv -f "${top_zip}" "${INBOX_PROCESSED_DIR}/" || true
            mv -f "${top_zip}.sha256" "${INBOX_PROCESSED_DIR}/" || true
        fi
    else
        log "[本地收件箱] 收件箱中 v${top_ver} 不高于当前缓存（build ${cached_build}），归档至 processed/"
        mv -f "${top_zip}" "${INBOX_PROCESSED_DIR}/" || true
        mv -f "${top_zip}.sha256" "${INBOX_PROCESSED_DIR}/" || true
    fi
}

update_github_cache() {
    local now_epoch="$1"
    local etag="$2"
    local remote_ver="$3"
    local last_err="$4"
    /usr/bin/python3 - "${GITHUB_CACHE_FILE}" "${now_epoch}" "${etag}" "${remote_ver}" "${last_err}" <<'PY'
import json, os, sys, datetime
path, ts, etag, rver, err = sys.argv[1:6]
prev = {}
if os.path.isfile(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            prev = json.load(f)
    except Exception:
        prev = {}
tz_cn = datetime.timezone(datetime.timedelta(hours=8))
data = {
    "last_checked_epoch": int(ts),
    "last_checked_beijing": datetime.datetime.fromtimestamp(int(ts), tz=tz_cn).strftime("%Y-%m-%d %H:%M:%S"),
    "etag": etag if etag != "__KEEP__" else prev.get("etag", ""),
    "latest_remote_version": rver if rver != "__KEEP__" else prev.get("latest_remote_version", ""),
    "last_error": err,
}
tmp = f"{path}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY
}

# 按多候选 URL（镜像优先 + 直连兜底）下载文件；配置代理失败时自动回退直连
download_with_fallback() {
    local original_url="$1"
    local out_path="$2"
    local max_time="$3"
    local http_proxy
    http_proxy="$(cfg_get http_proxy)"

    local -a proxy_modes=("")
    if [[ -n "${http_proxy}" ]]; then
        proxy_modes=("${http_proxy}" "")
    fi

    local pmode url
    for pmode in "${proxy_modes[@]}"; do
        local curl_proxy_args=()
        if [[ -n "${pmode}" ]]; then
            curl_proxy_args=(--proxy "${pmode}")
        fi
        while IFS= read -r url; do
            [[ -n "${url}" ]] || continue
            rm -f "${out_path}.part"
            if curl -fsSL \
                --connect-timeout 15 \
                --max-time "${max_time}" \
                --retry 1 \
                -H "User-Agent: huayun-worktime-ios-distributor" \
                ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
                -o "${out_path}.part" \
                "${url}" >/dev/null 2>&1; then
                mv -f "${out_path}.part" "${out_path}"
                return 0
            fi
            rm -f "${out_path}.part"
        done < <(/usr/bin/python3 "${COMMON_PY}" candidate-urls "${CONFIG_FILE}" "${original_url}")
    done
    return 1
}

# 零限流回退：通过 github.com/<repo>/releases/latest 的 302 Location 头解析最新正式版本（绕开共享 IP 的 api.github.com 60次/h 403 限流）
resolve_latest_stable_via_web_redirect() {
    local repo="$1"
    local http_proxy="$2"
    local web_url="https://github.com/${repo}/releases/latest"
    local -a proxy_modes=("")
    if [[ -n "${http_proxy}" ]]; then
        proxy_modes=("${http_proxy}" "")
    fi
    local pmode url loc
    for pmode in "${proxy_modes[@]}"; do
        local curl_proxy_args=()
        [[ -n "${pmode}" ]] && curl_proxy_args=(--proxy "${pmode}")
        while IFS= read -r url; do
            [[ -n "${url}" ]] || continue
            loc="$(curl -sSI \
                --connect-timeout 10 \
                --max-time 20 \
                -H "User-Agent: huayun-worktime-ios-distributor" \
                ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
                "${url}" 2>/dev/null | awk 'tolower($1)=="location:" { val=$2 } END { print val }' | tr -d '\r')"
            if [[ -n "${loc}" ]]; then
                local parsed_json found_ok
                parsed_json="$(/usr/bin/python3 "${COMMON_PY}" asset-from-redirect "${repo}" "${loc}")"
                found_ok="$(/usr/bin/python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1]).get("version") else "0")' "${parsed_json}")"
                if [[ "${found_ok}" == "1" ]]; then
                    printf '%s' "${parsed_json}"
                    return 0
                fi
            fi
        done < <(/usr/bin/python3 "${COMMON_PY}" candidate-urls "${CONFIG_FILE}" "${web_url}")
    done
    return 1
}

# 节流检查 GitHub Releases 并拉取新版无签名包（网络异常绝不中断本地续签）
sync_from_github() {
    local now_epoch
    now_epoch="$(date +%s)"
    local check_interval
    check_interval="$(cfg_get github_check_interval_sec)"
    check_interval="${check_interval:-1800}"

    local cached_json cached_build
    cached_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
    cached_build="$(/usr/bin/python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("build_number") or 0))' "${cached_json}")"

    local prev_checked=0 prev_etag=""
    if [[ -f "${GITHUB_CACHE_FILE}" ]]; then
        prev_checked="$(/usr/bin/python3 -c 'import json,sys; print(int(json.load(open(sys.argv[1])).get("last_checked_epoch") or 0))' "${GITHUB_CACHE_FILE}" 2>/dev/null || echo 0)"
        prev_etag="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("etag") or "")' "${GITHUB_CACHE_FILE}" 2>/dev/null || true)"
    fi

    if [[ "${FORCE_GITHUB_SYNC}" -eq 0 ]] && [[ "${cached_build}" -gt 0 ]] && [[ "$((now_epoch - prev_checked))" -lt "${check_interval}" ]]; then
        return 0
    fi

    local repo channel http_proxy
    repo="$(cfg_get github_repo)"
    channel="${CHANNEL_OVERRIDE:-$(cfg_get github_channel)}"
    channel="${channel:-stable}"
    http_proxy="$(cfg_get http_proxy)"

    local api_url
    if [[ "${channel}" == "prerelease" ]]; then
        api_url="https://api.github.com/repos/${repo}/releases?per_page=10"
    else
        api_url="https://api.github.com/repos/${repo}/releases/latest"
    fi

    local curl_proxy_args=()
    if [[ -n "${http_proxy}" ]]; then
        curl_proxy_args=(--proxy "${http_proxy}")
    fi

    local tmp_body tmp_hdr
    tmp_body="$(mktemp "${TMPDIR:-/tmp}/huayun_gh_body.XXXXXX")"
    tmp_hdr="$(mktemp "${TMPDIR:-/tmp}/huayun_gh_hdr.XXXXXX")"

    local http_code="000"
    local used_url=""
    local cand_url
    while IFS= read -r cand_url; do
        [[ -n "${cand_url}" ]] || continue
        local etag_args=()
        if [[ -n "${prev_etag}" ]] && [[ "${FORCE_GITHUB_SYNC}" -eq 0 ]]; then
            etag_args=(-H "If-None-Match: ${prev_etag}")
        fi
        http_code="$(curl -sS -L \
            --connect-timeout 12 \
            --max-time 25 \
            -H "Accept: application/vnd.github+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            -H "User-Agent: huayun-worktime-ios-distributor" \
            ${etag_args[@]+"${etag_args[@]}"} \
            ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} \
            -D "${tmp_hdr}" \
            -o "${tmp_body}" \
            -w "%{http_code}" \
            "${cand_url}" 2>/dev/null || echo "000")"
        if [[ "${http_code}" == "200" ]] || [[ "${http_code}" == "304" ]]; then
            used_url="${cand_url}"
            break
        fi
    done < <(/usr/bin/python3 "${COMMON_PY}" api-urls "${CONFIG_FILE}" "${api_url}")

    if [[ "${http_code}" == "304" ]]; then
        update_github_cache "${now_epoch}" "__KEEP__" "__KEEP__" ""
        rm -f "${tmp_body}" "${tmp_hdr}"
        return 0
    fi

    local new_etag="__KEEP__"
    local asset_json=""
    if [[ "${http_code}" == "200" ]]; then
        new_etag="$(awk 'tolower($1)=="etag:" { val=$2 } END { print val }' "${tmp_hdr}" | tr -d '\r')"
        asset_json="$(/usr/bin/python3 "${COMMON_PY}" select-release-asset "${tmp_body}" --channel "${channel}")"
        rm -f "${tmp_body}" "${tmp_hdr}"
    else
        rm -f "${tmp_body}" "${tmp_hdr}"
        # 共享公司出口 / 代理 IP 触发 api.github.com 403 限流时，stable 渠道自动回退零限流 releases/latest 302 探测
        if [[ "${channel}" == "stable" ]] && asset_json="$(resolve_latest_stable_via_web_redirect "${repo}" "${http_proxy}")"; then
            log "[GitHub 同步] API 返回 HTTP ${http_code}，已自动切换零限流 releases/latest 重定向探测成功。"
        else
            update_github_cache "${now_epoch}" "__KEEP__" "__KEEP__" "GitHub 访问失败 (HTTP ${http_code})，已降级使用本地缓存"
            log "[GitHub 同步] 暂时无法连接 GitHub（HTTP ${http_code}），不阻塞本地已缓存版本的续签与分发。"
            return 0
        fi
    fi

    local found_remote
    found_remote="$(/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("1" if d.get("version") else "0")' "${asset_json}")"
    if [[ "${found_remote}" != "1" ]]; then
        update_github_cache "${now_epoch}" "${new_etag}" "__KEEP__" "远端 Release 暂无配套 iOS 无签名包（渠道：${channel}）"
        log "[GitHub 同步] 远端 Release（渠道 ${channel}）暂未发现 iOS 无签名 zip+sha256，沿用本地缓存。"
        return 0
    fi

    local r_ver r_bname r_bnum r_zip_name r_zip_url r_sha_url
    r_ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["version"])' "${asset_json}")"
    r_bname="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_name"])' "${asset_json}")"
    r_bnum="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_number"])' "${asset_json}")"
    r_zip_name="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["zip_name"])' "${asset_json}")"
    r_zip_url="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["zip_url"])' "${asset_json}")"
    r_sha_url="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["checksum_url"])' "${asset_json}")"

    if [[ "${r_bnum}" -le "${cached_build}" ]]; then
        update_github_cache "${now_epoch}" "${new_etag}" "${r_ver}" ""
        return 0
    fi

    log "[GitHub 同步] 发现新版本 v${r_ver}（高于本地 build ${cached_build}），正在下载并校验 ${r_zip_name}..."
    local dl_dir
    dl_dir="$(mktemp -d "${TMPDIR:-/tmp}/huayun_ios_dl.XXXXXX")"
    local dl_zip="${dl_dir}/${r_zip_name}"
    local dl_sha="${dl_zip}.sha256"

    if ! download_with_fallback "${r_sha_url}" "${dl_sha}" 30; then
        update_github_cache "${now_epoch}" "__KEEP__" "${r_ver}" "下载校验文件失败"
        log "[GitHub 同步] 下载 ${r_zip_name}.sha256 失败，沿用本地缓存继续保活。"
        rm -rf "${dl_dir}"
        return 0
    fi

    if ! download_with_fallback "${r_zip_url}" "${dl_zip}" 240; then
        update_github_cache "${now_epoch}" "__KEEP__" "${r_ver}" "下载 iOS 无签名包失败"
        log "[GitHub 同步] 下载 ${r_zip_name} 失败，沿用本地缓存继续保活。"
        rm -rf "${dl_dir}"
        return 0
    fi

    local verified_sha
    if ! verified_sha="$(/usr/bin/python3 "${COMMON_PY}" verify-sha256 "${dl_zip}" "${dl_sha}")"; then
        update_github_cache "${now_epoch}" "__KEEP__" "${r_ver}" "SHA-256 校验未通过，已丢弃损坏文件"
        log "[GitHub 同步] ${r_zip_name} SHA-256 校验未通过，已丢弃并沿用本地缓存。"
        rm -rf "${dl_dir}"
        return 0
    fi

    if unpack_verified_artifact_zip "${dl_zip}" "${r_ver}" "${r_bname}" "${r_bnum}" "${verified_sha}" "github"; then
        update_github_cache "${now_epoch}" "${new_etag}" "${r_ver}" ""
    else
        update_github_cache "${now_epoch}" "__KEEP__" "${r_ver}" "解压或包体结构校验失败"
    fi
    rm -rf "${dl_dir}"
}

# [AI-ANCHOR: IOS_LAN_STUB_RESIGN]
# 严格校验重签后的 Runner.app（深度签名、keychain-access-groups、框架 Bundle ID、版本号）
verify_signed_app_bundle() {
    local app_path="$1"
    local expected_app_id="$2"
    local expected_bundle_id="$3"
    local expected_bname="$4"
    local expected_bnum="$5"

    if [[ ! -d "${app_path}" ]] || [[ ! -f "${app_path}/embedded.mobileprovision" ]]; then
        log "[验签失败] 缺少 ${app_path} 或 embedded.mobileprovision"
        return 1
    fi
    if ! codesign --verify --deep --strict "${app_path}" >/dev/null 2>&1; then
        log "[验签失败] codesign --verify --deep --strict 未通过：${app_path}"
        return 1
    fi
    if ! codesign -d --entitlements - --xml "${app_path}" 2>/dev/null | grep -Fq "<string>${expected_app_id}</string>"; then
        log "[验签失败] 缺少预期的 keychain-access-groups (${expected_app_id})"
        return 1
    fi

    local actual_bid actual_name actual_num
    actual_bid="$(plutil -extract CFBundleIdentifier raw "${app_path}/Info.plist" 2>/dev/null || true)"
    actual_name="$(plutil -extract CFBundleShortVersionString raw "${app_path}/Info.plist" 2>/dev/null || true)"
    actual_num="$(plutil -extract CFBundleVersion raw "${app_path}/Info.plist" 2>/dev/null || true)"
    if [[ "${actual_bid}" != "${expected_bundle_id}" ]] || [[ "${actual_name}" != "${expected_bname}" ]] || [[ "${actual_num}" != "${expected_bnum}" ]]; then
        log "[验签失败] Info.plist 不匹配：实测 ${actual_bid} ${actual_name}+${actual_num}，预期 ${expected_bundle_id} ${expected_bname}+${expected_bnum}"
        return 1
    fi

    local fw
    for fw in "${app_path}"/Frameworks/*.framework; do
        [[ -d "${fw}" ]] || continue
        codesign --verify --strict "${fw}" >/dev/null 2>&1 || {
            log "[验签失败] 框架签名校验未通过：$(basename "${fw}")"
            return 1
        }
        local fw_bid
        fw_bid="$(plutil -extract CFBundleIdentifier raw "${fw}/Info.plist" 2>/dev/null || true)"
        if [[ "${fw_bid}" == "${expected_bundle_id}" ]]; then
            log "[验签失败] 框架 $(basename "${fw}") 的 Bundle ID 与主应用冲突 (${fw_bid})"
            return 1
        fi
    done
    return 0
}

# 用 10 行空白占位 Xcode 工程刷出满 7 天描述文件，并对缓存的无签名 Runner.app 完成原地深度重签
mint_and_resign_for_profile() {
    local profile_key="$1"
    local team_id="$2"
    local bundle_id="$3"
    local app_id="$4"
    local preferred_sha1="$5"
    local target_udids_csv="$6"
    local unsigned_app="$7"
    local build_name="$8"
    local build_number="$9"
    local dest_mode="${10:-device}" # device | generic

    local out_dir="${SIGNED_DIR}/${profile_key}"
    local out_app="${out_dir}/Runner.app"
    mkdir -p "${out_dir}"

    # 若非强制且已有 >6 天新鲜包、版本号一致且覆盖本轮所有目标设备，直接复用（零 Xcode 调用）
    if [[ "${FORCE_PUSH}" -eq 0 ]] && [[ -d "${out_app}" ]]; then
        local can_reuse
        can_reuse="$(/usr/bin/python3 "${COMMON_PY}" can-reuse "${out_app}" "${target_udids_csv}" "${build_name}" "${build_number}" "${bundle_id}" "${app_id}")"
        if [[ "${can_reuse}" == "1" ]] && verify_signed_app_bundle "${out_app}" "${app_id}" "${bundle_id}" "${build_name}" "${build_number}"; then
            log "[账号 ${profile_key}] 命中近期新鲜已签包（v${build_name}+${build_number}，剩余 >6 天且已覆盖目标设备），秒级直接复用。"
            return 0
        fi
    fi

    # 生成极简空白占位工程（零 Flutter / 零 CocoaPods）
    local stub_proj
    stub_proj="$(/usr/bin/python3 "${COMMON_PY}" ensure-stub "${STUB_DIR}")"
    local stub_ent="${STUB_DIR}/entitlements_${profile_key}.plist"
    cat > "${stub_ent}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>keychain-access-groups</key>
	<array>
		<string>${app_id}</string>
	</array>
</dict>
</plist>
EOF

    # 移开本机已缓存的同 App ID 旧描述文件，强制 Apple 签发全新满 7 天描述文件（失败自动回滚）
    CLEANUP_BACKUP_DIR="$(mktemp -d "${SUPPORT_DIR}/profile-backup.XXXXXX")"
    CLEANUP_PROFILE_MINTED=0
    : > "${CLEANUP_BACKUP_DIR}/manifest.tsv"
    local pdir pf bname
    for pdir in "${XCODE_PROFILE_DIR}" "${LEGACY_PROFILE_DIR}"; do
        [[ -d "${pdir}" ]] || continue
        for pf in "${pdir}"/*.mobileprovision; do
            [[ -e "${pf}" ]] || continue
            if security cms -D -i "${pf}" 2>/dev/null | grep -Fq "${app_id}"; then
                bname="$(basename "${pf}")"
                mv "${pf}" "${CLEANUP_BACKUP_DIR}/${bname}"
                printf '%s\t%s\n' "${bname}" "${pdir}" >> "${CLEANUP_BACKUP_DIR}/manifest.tsv"
            fi
        done
    done

    local primary_udid="${target_udids_csv%%,*}"
    local first_dest="generic/platform=iOS"
    if [[ "${dest_mode}" == "device" ]] && [[ -n "${primary_udid}" ]]; then
        first_dest="id=${primary_udid}"
    fi

    local stub_derived="${STUB_DERIVED_DIR}/${profile_key}"
    local stub_app="${stub_derived}/Build/Products/Release-iphoneos/SignStub.app"
    local stub_log="${STUB_DIR}/xcodebuild_${profile_key}.log"

    log "[账号 ${profile_key}] [1/2] 调用极简占位工程向 Apple 刷满 7 天描述文件（${app_id}）..."
    if ! run_with_timeout 180 xcodebuild \
        -project "${stub_proj}" \
        -scheme SignStub \
        -configuration Release \
        -destination "${first_dest}" \
        -derivedDataPath "${stub_derived}" \
        -allowProvisioningUpdates \
        DEVELOPMENT_TEAM="${team_id}" \
        PRODUCT_BUNDLE_IDENTIFIER="${bundle_id}" \
        CODE_SIGN_ENTITLEMENTS="${stub_ent}" \
        build > "${stub_log}" 2>&1; then
        log "[账号 ${profile_key}] 占位工程签发失败！请检查 Xcode Apple ID 登录态或网络连接。日志末尾："
        tail -n 20 "${stub_log}" | while IFS= read -r l; do log "    ${l}"; done
        restore_backed_up_profiles
        return 1
    fi

    # 若本批还有首次接入的新同事手机尚未写入描述文件，自动触发增量设备注册（每台 ~1~2 秒）
    if [[ "${dest_mode}" == "device" ]] && [[ -n "${target_udids_csv}" ]]; then
        local -a target_udid_arr=()
        IFS=',' read -r -a target_udid_arr <<< "${target_udids_csv}"
        local extra_udid
        for extra_udid in ${target_udid_arr[@]+"${target_udid_arr[@]}"}; do
            [[ -n "${extra_udid}" ]] || continue
            local cur_prof has_udid
            cur_prof="$(/usr/bin/python3 "${COMMON_PY}" inspect-profile --file "${stub_app}/embedded.mobileprovision")"
            has_udid="$(/usr/bin/python3 -c 'import json,sys; print("1" if sys.argv[2] in json.loads(sys.argv[1]).get("devices", []) else "0")' "${cur_prof}" "${extra_udid}")"
            if [[ "${has_udid}" == "0" ]]; then
                log "[账号 ${profile_key}] 检测到新设备 ${extra_udid} 尚未写入描述文件，正在向 Apple 自动注册..."
                run_with_timeout 180 xcodebuild \
                    -project "${stub_proj}" \
                    -scheme SignStub \
                    -configuration Release \
                    -destination "id=${extra_udid}" \
                    -derivedDataPath "${stub_derived}" \
                    -allowProvisioningUpdates \
                    DEVELOPMENT_TEAM="${team_id}" \
                    PRODUCT_BUNDLE_IDENTIFIER="${bundle_id}" \
                    CODE_SIGN_ENTITLEMENTS="${stub_ent}" \
                    build > "${stub_log}" 2>&1 || {
                        log "[账号 ${profile_key}] 设备 ${extra_udid} 注册失败（若已达单免费账号约 3 台上限，请在 config.json 为其配置独立账号池）。"
                        tail -n 12 "${stub_log}" | while IFS= read -r l; do log "    ${l}"; done
                        restore_backed_up_profiles
                        return 1
                    }
            fi
        done
    fi

    local fresh_profile="${stub_app}/embedded.mobileprovision"
    if [[ ! -f "${fresh_profile}" ]]; then
        log "[账号 ${profile_key}] 未产出 embedded.mobileprovision"
        restore_backed_up_profiles
        return 1
    fi

    local prof_json exp_epoch exp_bj now_epoch
    prof_json="$(/usr/bin/python3 "${COMMON_PY}" inspect-profile --file "${fresh_profile}")"
    exp_epoch="$(/usr/bin/python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("expires_epoch") or 0))' "${prof_json}")"
    exp_bj="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("expires_beijing") or "")' "${prof_json}")"
    now_epoch="$(date +%s)"
    if [[ "$((exp_epoch - now_epoch))" -lt 432000 ]]; then
        log "[账号 ${profile_key}] 续签异常：新描述文件有效期不足 5 天（到期：${exp_bj}），已回滚。"
        restore_backed_up_profiles
        return 1
    fi

    local match_json cert_sha1 cert_name
    if ! match_json="$(/usr/bin/python3 "${COMMON_PY}" match-identity "${fresh_profile}" --preferred-sha1 "${preferred_sha1}")"; then
        log "[账号 ${profile_key}] 本机钥匙串未找到与新描述文件匹配的 Apple Development 证书，请检查钥匙串与 Xcode 登录态。"
        restore_backed_up_profiles
        return 1
    fi
    cert_sha1="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["sha1"])' "${match_json}")"
    cert_name="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["name"])' "${match_json}")"

    log "[账号 ${profile_key}] [2/2] 使用证书 ${cert_name} 对 v${build_name}+${build_number} 执行原地深度重签..."
    local stage_dir
    stage_dir="$(mktemp -d "${out_dir}/.resign.XXXXXX")"
    local staged_app="${stage_dir}/Runner.app"
    local resolved_ent="${stage_dir}/resolved.entitlements"

    ditto "${unsigned_app}" "${staged_app}"
    chmod -R u+rwX "${staged_app}"
    find "${staged_app}" -name "_CodeSignature" -type d -prune -exec rm -rf {} +
    find "${staged_app}" -name "embedded.mobileprovision" -type f -delete

    # 调整主应用 Bundle ID（绝不动嵌入 Framework 的 Bundle ID）
    plutil -replace CFBundleIdentifier -string "${bundle_id}" "${staged_app}/Info.plist"
    cp "${fresh_profile}" "${staged_app}/embedded.mobileprovision"
    /usr/bin/python3 "${COMMON_PY}" write-entitlements "${fresh_profile}" "${team_id}" "${bundle_id}" "${resolved_ent}" >/dev/null

    # 由内向外依次签名：dylib -> framework -> plugIns -> 主 app
    local item
    shopt -s nullglob
    for item in "${staged_app}"/Frameworks/*.dylib "${staged_app}"/Frameworks/*.framework "${staged_app}"/PlugIns/*.appex; do
        if ! run_with_timeout 60 codesign --force --sign "${cert_sha1}" --timestamp=none --generate-entitlement-der "${item}" >/dev/null 2>&1; then
            shopt -u nullglob
            log "[账号 ${profile_key}] 签名嵌入组件失败：$(basename "${item}")"
            rm -rf "${stage_dir}"
            restore_backed_up_profiles
            return 1
        fi
    done
    shopt -u nullglob

    if ! run_with_timeout 60 codesign --force --sign "${cert_sha1}" --entitlements "${resolved_ent}" --timestamp=none --generate-entitlement-der "${staged_app}" >/dev/null 2>&1; then
        log "[账号 ${profile_key}] 主应用 Runner.app 签名失败（若超时，请检查登录钥匙串是否锁屏自动锁定或未点「始终允许」）。"
        rm -rf "${stage_dir}"
        restore_backed_up_profiles
        return 1
    fi

    if ! verify_signed_app_bundle "${staged_app}" "${app_id}" "${bundle_id}" "${build_name}" "${build_number}"; then
        rm -rf "${stage_dir}"
        restore_backed_up_profiles
        return 1
    fi

    rm -rf "${out_app}"
    mv "${staged_app}" "${out_app}"
    rm -rf "${stage_dir}"

    CLEANUP_PROFILE_MINTED=1
    restore_backed_up_profiles
    log "[账号 ${profile_key}] 重签与深度校验全部通过（v${build_name}+${build_number}，新有效期至北京时间 ${exp_bj}）"
    return 0
}

verify_app_installed_on_device() {
    local udid="$1"
    local bundle_id="$2"
    local expected_build="$3"
    local tmp_apps
    tmp_apps="$(mktemp "${TMPDIR:-/tmp}/huayun_apps.XXXXXX")"
    local ok=1
    if run_with_timeout 45 xcrun devicectl device info apps --device "${udid}" --json-output "${tmp_apps}" >/dev/null 2>&1; then
        if /usr/bin/python3 "${COMMON_PY}" verify-installed "${tmp_apps}" "${bundle_id}" --build-number "${expected_build}" >/dev/null 2>&1; then
            ok=0
        fi
    fi
    rm -f "${tmp_apps}"
    return "${ok}"
}

# 生成当前设备调度计划 JSON
compute_plan_json() {
    local mode_arg="$1"
    local tmp_dev
    tmp_dev="$(mktemp "${TMPDIR:-/tmp}/huayun_devlist.XXXXXX")"
    run_with_timeout 25 xcrun devicectl list devices --json-output "${tmp_dev}" >/dev/null 2>&1 || true

    local force_args=()
    if [[ "${FORCE_PUSH}" -eq 1 ]]; then
        force_args=(--force)
    fi

    local out
    out="$(/usr/bin/python3 "${COMMON_PY}" plan \
        --devicectl-json "${tmp_dev}" \
        --state-file "${STATE_FILE}" \
        --config-file "${CONFIG_FILE}" \
        --artifacts-dir "${ARTIFACTS_DIR}" \
        --whitelist-file "${DEVICES_WHITELIST_FILE}" \
        --filter-csv "${FILTER_DEVICES_CSV}" \
        --mode "${mode_arg}" \
        ${force_args[@]+"${force_args[@]}"} \
        --profile-dirs "${XCODE_PROFILE_DIR}" "${LEGACY_PROFILE_DIR}")"
    rm -f "${tmp_dev}"
    printf '%s' "${out}"
}

# [AI-ANCHOR: IOS_LAN_DISTRIBUTOR_ACTIONS]
show_status() {
    ensure_config_and_migrate_state
    local plan_json latest_json inbox_json
    plan_json="$(compute_plan_json "auto")"
    latest_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
    inbox_json="$(/usr/bin/python3 "${COMMON_PY}" scan-inbox "${INBOX_DIR}")"

    local agent_state="未安装"
    local poll_sec
    poll_sec="$(cfg_get poll_interval_sec)"
    if [[ -f "${LAUNCH_AGENT_PLIST}" ]]; then
        if launchctl print "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1; then
            agent_state="已启用（每 $((poll_sec / 60)) 分钟轻量巡检在线设备）"
        else
            agent_state="plist 已存在，但未加载到 launchd"
        fi
    fi

    /usr/bin/python3 - "${CONFIG_FILE}" "${GITHUB_CACHE_FILE}" "${latest_json}" "${inbox_json}" "${plan_json}" "${agent_state}" "${LOG_FILE}" "${INBOX_DIR}" <<'PY'
import json, os, sys

cfg_path, gh_cache_path, latest_raw, inbox_raw, plan_raw, agent_state, log_file, inbox_dir = sys.argv[1:9]
cfg = json.load(open(cfg_path, encoding="utf-8"))
gh_cache = json.load(open(gh_cache_path, encoding="utf-8")) if os.path.isfile(gh_cache_path) else {}
latest = json.loads(latest_raw)
inbox = json.loads(inbox_raw)
plan = json.loads(plan_raw)

print("=== 华云工时 iOS 单位局域网分发站状态 ===")
print(f"后台自动巡检  ：{agent_state}")
print(f"配置文件      ：{cfg_path}")
print(f"GitHub 订阅   ：{cfg.get('github_repo')}（渠道：{cfg.get('github_channel')}，每 {int(cfg.get('github_check_interval_sec', 1800)) // 60} 分钟查新）")
if gh_cache:
    err = f" | 最近告警：{gh_cache['last_error']}" if gh_cache.get("last_error") else ""
    print(f"GitHub 上次查 ：{gh_cache.get('last_checked_beijing', '-')}（远端最新：{gh_cache.get('latest_remote_version') or '-'}{err}）")
if latest.get("version"):
    print(f"本地就绪版本  ：v{latest['version']}（来源：{latest['source']}，入库：{latest.get('synced_at_beijing') or '-'}，SHA-256：{latest.get('sha256', '')[:12]}...）")
else:
    print("本地就绪版本  ：尚未下载/导入无签名包（请运行 --sync-now 或把 .zip+.sha256 放入收件箱）")
print(f"本地收件箱    ：{inbox_dir}（待吸收有效包 {len(inbox)} 个）")
print(f"签名账号池    ：{len(cfg.get('profiles', {}))} 组（默认：{cfg.get('default_profile')}）")
print(f"运行日志      ：{log_file}")
print(f"纳入设备总数  ：{plan['total']} 台")

devices = plan.get("devices", [])
if not devices:
    print("\n暂无已配对物理 iPhone。请让同事首次用数据线连接本 Mac 后运行 --onboard。")
else:
    for idx, d in enumerate(devices, 1):
        conn = f"在线 ({d['transport']})" if d["online"] else "离线（未连公司 Wi-Fi 或锁屏休眠）"
        ver_str = d["installed_version"] or "未记录"
        if d["version_outdated"] and latest.get("version"):
            ver_str += f"  【有新版 v{latest['version']} 待推送】"
        elif latest.get("version") and d["installed_version"]:
            ver_str += "  【已是最新】"
        print(f"\n[{idx}] {d['name']} ({d['model']})")
        print(f"    UDID          ：{d['udid']}")
        print(f"    签名账号组    ：{d['profile_key']}（{d['team_id']} / {d['bundle_id']}）")
        print(f"    当前连接      ：{conn}")
        print(f"    已安装版本    ：{ver_str}")
        if d["source"] == "none":
            print("    证书到期状态  ：尚未建立记录（下次在线自动签发）")
        else:
            rem_sec = d["remaining_sec"]
            if rem_sec > 0:
                days = rem_sec // 86400
                hours = (rem_sec % 86400) // 3600
                mins = (rem_sec % 3600) // 60
                tag = "【待续签】" if d["profile_due"] else "【正常】"
                rem_text = f"{tag} 剩余 {days} 天 {hours} 小时 {mins} 分钟（约 {d['remaining_hours']}h）"
            else:
                rem_text = f"【已过期】已过期 {abs(rem_sec) // 3600}h（重装后需在手机设置点一次信任）"
            print(f"    到期时间      ：{d['expires_beijing']}（北京时间）")
            print(f"    有效剩余时长  ：{rem_text}")
        if d["reasons"]:
            print(f"    下轮动作      ：{'；'.join(d['reasons'])}")
PY
}

check_environment() {
    ensure_config_and_migrate_state
    echo "=== 华云工时 iOS 单位 Mac 分发站 30 秒体检 ==="

    echo -n "[1/7] Xcode 与命令行工具："
    if xcodebuild -version >/dev/null 2>&1 && xcrun devicectl --version >/dev/null 2>&1; then
        echo "正常（$(xcodebuild -version | tr '\n' ' ')）"
    else
        echo "异常！请安装 Xcode 并执行 sudo xcodebuild -license accept"
    fi

    echo -n "[2/7] iOS 真机平台支持："
    local stub_proj
    stub_proj="$(/usr/bin/python3 "${COMMON_PY}" ensure-stub "${STUB_DIR}")"
    if xcodebuild -project "${stub_proj}" -scheme SignStub -showdestinations 2>/dev/null | grep -Fq "platform:iOS,"; then
        echo "正常（已注册 iOS 真机构建目的地）"
    else
        echo "未就绪！请打开 Xcode → Settings → Components 安装 iOS 平台组件（docs/踩坑记录.md 1.2）"
    fi

    echo -n "[3/7] Apple Development 签名证书："
    local id_out id_count
    id_out="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    id_count="$(echo "${id_out}" | grep -c "Apple Development" || true)"
    if [[ "${id_count}" -gt 0 ]]; then
        echo "正常（发现 ${id_count} 张有效 Apple Development 证书）"
        echo "${id_out}" | grep "Apple Development" | sed 's/^/      /'
    else
        echo "缺失！请打开 Xcode → Settings → Accounts 登录免费 Apple ID 并点击 Manage Certificates 创建证书"
    fi

    echo -n "[4/7] macOS 防休眠策略（pmset）："
    local sleep_val
    sleep_val="$(pmset -g 2>/dev/null | awk '$1=="sleep" {print $2; exit}')"
    if [[ "${sleep_val}" == "0" ]]; then
        echo "正常（sleep=0，不会休眠掉线）"
    else
        echo "需加固（当前 sleep=${sleep_val:-未知}，休眠会导致 Tailscale 与无线续签失联）"
        echo "      建议执行：sudo pmset -a sleep 0 disksleep 0 womp 1 autorestart 1"
    fi

    echo -n "[5/7] 登录钥匙串自动锁定检查："
    local kc_info
    kc_info="$(security show-keychain-info "${HOME}/Library/Keychains/login.keychain-db" 2>&1 || true)"
    if echo "${kc_info}" | grep -Fq "no-timeout"; then
        echo "正常（无超时自动锁定）"
    else
        echo "注意（${kc_info}）"
        echo "      建议执行：security set-keychain-settings ~/Library/Keychains/login.keychain-db"
    fi

    echo -n "[6/7] GitHub Release 连通性："
    local repo api_url http_proxy curl_proxy_args=()
    repo="$(cfg_get github_repo)"
    http_proxy="$(cfg_get http_proxy)"
    [[ -n "${http_proxy}" ]] && curl_proxy_args=(--proxy "${http_proxy}")
    api_url="https://api.github.com/repos/${repo}/releases/latest"
    local gh_ok=0 cand_url code
    while IFS= read -r cand_url; do
        [[ -n "${cand_url}" ]] || continue
        code="$(curl -sS -o /dev/null -w "%{http_code}" --connect-timeout 8 --max-time 15 ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} "${cand_url}" 2>/dev/null || echo 000)"
        if [[ "${code}" == "200" ]]; then
            echo "正常（HTTP 200 via ${cand_url}）"
            gh_ok=1
            break
        fi
    done < <(/usr/bin/python3 "${COMMON_PY}" api-urls "${CONFIG_FILE}" "${api_url}")
    if [[ "${gh_ok}" -eq 0 ]]; then
        local redir_json
        if redir_json="$(resolve_latest_stable_via_web_redirect "${repo}" "${http_proxy}")"; then
            local r_ver
            r_ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("version") or "")' "${redir_json}")"
            echo "正常（API 限流回退：通过 releases/latest 零限流直连识别到 v${r_ver}）"
            gh_ok=1
        fi
    fi
    if [[ "${gh_ok}" -eq 0 ]]; then
        echo "不可达（可在 ${CONFIG_FILE} 配置 http_proxy / github_api_proxy / github_download_mirrors，或使用本地收件箱 ${INBOX_DIR}）"
    fi

    echo "[7/7] 公司 Wi-Fi 无线隧道探测（验证 AP 隔离）："
    local plan_json
    plan_json="$(compute_plan_json "auto")"
    /usr/bin/python3 - "${plan_json}" <<'PY'
import json, sys
plan = json.loads(sys.argv[1])
devs = plan.get("devices", [])
if not devs:
    print("      暂未发现已配对物理 iPhone。请先用 USB 连接 1 台测试 iPhone 完成配对后再拔线测 Wi-Fi。")
    sys.exit(0)
wifi_ok = [d for d in devs if d["online"] and d["transport"] == "localNetwork"]
wired_ok = [d for d in devs if d["online"] and d["transport"] == "wired"]
offline = [d for d in devs if not d["online"]]
print(f"      已配对 {len(devs)} 台：Wi-Fi 在线 {len(wifi_ok)} 台，USB 在线 {len(wired_ok)} 台，离线 {len(offline)} 台")
for d in devs:
    print(f"      - {d['name']} ({d['udid']}): transport={d['transport'] or '-'}, tunnel={d['tunnelState']}")
if not wifi_ok and offline:
    print("      [提示] 若确认手机已亮屏连上公司 Wi-Fi 却持续显示 unavailable，说明该 Wi-Fi 可能开启了 AP 客户端隔离或跨 VLAN 拦截了 mDNS；")
    print("             请将本 Mac 与手机连到同一非隔离办公 Wi-Fi，或旁挂小型路由器/开启 Mac 无线热点。")
PY
}

install_launch_agent() {
    ensure_config_and_migrate_state
    mkdir -p "${BIN_DIR}" "${HOME}/Library/LaunchAgents"

    # 复制脚本到不受 ~/Desktop TCC 拦截的标准目录（docs/踩坑记录.md 1.14）
    if [[ "${SCRIPT_DIR}" != "${BIN_DIR}" ]]; then
        cp "${SCRIPT_DIR}/ios_lan_distributor.sh" "${INSTALLED_SCRIPT}"
        cp "${SCRIPT_DIR}/ios_dist_common.py" "${INSTALLED_COMMON_PY}"
        chmod +x "${INSTALLED_SCRIPT}" "${INSTALLED_COMMON_PY}"
    fi

    /usr/bin/python3 "${INSTALLED_COMMON_PY}" ensure-stub "${STUB_DIR}" >/dev/null

    local poll_sec
    poll_sec="$(cfg_get poll_interval_sec)"
    poll_sec="${poll_sec:-600}"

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
        <string>${INSTALLED_SCRIPT}</string>
        <string>--auto</string>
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
    <integer>${poll_sec}</integer>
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
    log "已部署并启动单位 Mac 局域网无感分发守护任务（每 $((poll_sec / 60)) 分钟巡检）：${LAUNCH_AGENT_PLIST}"
    show_status
}

uninstall_launch_agent() {
    launchctl bootout "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
    rm -f "${LAUNCH_AGENT_PLIST}"
    log "已卸载单位 Mac 局域网分发守护任务：${LAUNCH_AGENT_LABEL}"
}

onboard_wired_devices() {
    ensure_config_and_migrate_state
    log "[新设备接入] 正在扫描当前 USB 连接的已配对物理 iPhone..."
    local plan_json
    plan_json="$(compute_plan_json "auto")"
    local wired_csv
    wired_csv="$(/usr/bin/python3 - "${plan_json}" <<'PY'
import json, sys
plan = json.loads(sys.argv[1])
wired = [d["udid"] for d in plan.get("devices", []) if d["online"] and d["transport"] == "wired"]
print(",".join(wired))
PY
)"
    if [[ -z "${wired_csv}" ]]; then
        cat <<EOF
未检测到已配对且通过 USB 连接的 iPhone。请引导同事按以下 3 步完成首次连接（仅需 2 分钟）：
  1. 用数据线将 iPhone 插入本 Mac，解锁手机并点击「信任此电脑」；
  2. 在手机「设置 → 隐私与安全性 → 开发者模式」开启开发者模式（若尚未开启）；
  3. 在本 Mac 打开 Xcode → Window → Devices and Simulators，勾选该手机的「Connect via network」；
完成后重新执行：$(basename "$0") --onboard
EOF
        exit 1
    fi

    log "[新设备接入] 发现 USB 在线设备：${wired_csv}，开始强制签发并首次无损安装..."
    FILTER_DEVICES_CSV="${wired_csv}"
    FORCE_PUSH=1
    MODE="sync"
    perform_distribution
    cat <<EOF

首次安装已完成！请提醒同事做最后 1 次确认：
  - 若是首次使用免费签名：在手机「设置 → 通用 → VPN 与设备管理 → 开发者 App」点击「信任」；
  - 确认 Xcode → Devices and Simulators 已勾选「Connect via network」；
此后拔掉数据线，只要同事每 7 天内连过一次公司 Wi-Fi，新版本更新与 7 天续签将全自动静默完成！
EOF
}

perform_resign_only() {
    ensure_config_and_migrate_state
    acquire_lock
    trap 'restore_backed_up_profiles; rm -rf "${LOCK_DIR}"' EXIT

    sync_from_inbox
    if [[ "${FORCE_GITHUB_SYNC}" -eq 1 ]]; then
        sync_from_github
    fi

    local latest_json
    latest_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
    local ver bname bnum app_path
    ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("version") or "")' "${latest_json}")"
    if [[ -z "${ver}" ]]; then
        sync_from_github
        latest_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
        ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("version") or "")' "${latest_json}")"
    fi
    if [[ -z "${ver}" ]]; then
        log "[本地重签自检] 尚无本地无签名安装包，请先运行 publish_ios_artifact.sh --build-only 并放入 ${INBOX_DIR}，或上传 GitHub Release。"
        exit 1
    fi

    bname="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_name"])' "${latest_json}")"
    bnum="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_number"])' "${latest_json}")"
    app_path="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["app_path"])' "${latest_json}")"

    local def_key team_id bundle_id cert_sha1
    def_key="$(cfg_get default_profile)"
    team_id="$(cfg_get "profiles.${def_key}.team_id")"
    bundle_id="$(cfg_get "profiles.${def_key}.bundle_id")"
    cert_sha1="$(cfg_get "profiles.${def_key}.cert_sha1")"

    mint_and_resign_for_profile \
        "${def_key}" "${team_id}" "${bundle_id}" "${team_id}.${bundle_id}" "${cert_sha1}" \
        "" "${app_path}" "${bname}" "${bnum}" "generic"

    log "[本地重签自检] 验证成功！产物位于：${SIGNED_DIR}/${def_key}/Runner.app"
}

perform_distribution() {
    ensure_config_and_migrate_state
    trim_log_file
    acquire_lock
    trap 'restore_backed_up_profiles; rm -rf "${LOCK_DIR}"' EXIT

    # 1. 先同步本地收件箱与（节流后的）GitHub Releases
    sync_from_inbox
    sync_from_github

    local latest_json
    latest_json="$(/usr/bin/python3 "${COMMON_PY}" latest-artifact "${ARTIFACTS_DIR}")"
    local latest_ver latest_bname latest_bnum latest_app
    latest_ver="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("version") or "")' "${latest_json}")"
    if [[ -z "${latest_ver}" ]]; then
        log "本地尚无已校验的 iOS 无签名包（GitHub 未发现且收件箱为空），等待发版或手动投递至 ${INBOX_DIR}。"
        [[ "${MODE}" == "auto" ]] && return 0 || exit 1
    fi
    latest_bname="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_name"])' "${latest_json}")"
    latest_bnum="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_number"])' "${latest_json}")"
    latest_app="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["app_path"])' "${latest_json}")"

    # 2. 轻量扫描在线设备并计算双触发计划（新版本升级 OR 剩余有效期 <= 阈值）
    local plan_mode="auto"
    [[ "${MODE}" != "auto" ]] && plan_mode="manual"
    local plan_json
    plan_json="$(compute_plan_json "${plan_mode}")"

    local total_count due_online_count due_offline_count
    total_count="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["total"])' "${plan_json}")"
    due_online_count="$(/usr/bin/python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["due_online"]))' "${plan_json}")"
    due_offline_count="$(/usr/bin/python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["due_offline"]))' "${plan_json}")"

    if [[ "${total_count}" -eq 0 ]]; then
        log "未发现任何已配对物理 iPhone。新同事请先插 USB 执行 --onboard。"
        [[ "${MODE}" == "auto" ]] && return 0 || exit 1
    fi

    if [[ "${due_online_count}" -eq 0 ]]; then
        if [[ "${MODE}" == "auto" ]]; then
            if [[ "${due_offline_count}" -gt 0 ]]; then
                local offline_desc
                offline_desc="$(/usr/bin/python3 -c 'import json,sys; print("、".join("%s(%s)" % (d["name"], "/".join(d["reasons"])) for d in json.loads(sys.argv[1])["due_offline"]))' "${plan_json}")"
                log "[自动巡检] 有 ${due_offline_count} 台待处理设备当前离线（${offline_desc}），待其连入公司 Wi-Fi 后自动推送 v${latest_ver}。"
            else
                log "[自动巡检] 全部 ${total_count} 台设备均为最新 v${latest_ver} 且证书有效期充裕，无需推送。"
            fi
            return 0
        else
            log "[手动分发] 当前无在线待处理设备（总计 ${total_count} 台，离线待处理 ${due_offline_count} 台；若需强推请加 --force）。"
            return 0
        fi
    fi

    local online_summary
    online_summary="$(/usr/bin/python3 -c 'import json,sys; print("、".join("%s[%s]" % (d["name"], "+".join(d["reasons"])) for d in json.loads(sys.argv[1])["due_online"]))' "${plan_json}")"
    log "[$([[ "${MODE}" == "auto" ]] && echo "自动巡检" || echo "手动分发")] 本轮目标在线设备 ${due_online_count} 台（目标包 v${latest_ver}）：${online_summary}"

    # 3. 按签名账号组分别重签并逐台推送（单账号默认仅 1 组；多账号池自动分组，互不干扰）
    local group_keys
    group_keys="$(/usr/bin/python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["groups"].keys()))' "${plan_json}")"

    local success_count=0
    local fail_count=0
    local success_names=()

    local pkey
    while IFS= read -r pkey; do
        [[ -n "${pkey}" ]] || continue
        local g_meta
        g_meta="$(/usr/bin/python3 - "${plan_json}" "${pkey}" <<'PY'
import json, sys
grp = json.loads(sys.argv[1])["groups"][sys.argv[2]]
first = grp[0]
print(json.dumps({
    "team_id": first["team_id"],
    "bundle_id": first["bundle_id"],
    "app_id": first["app_id"],
    "cert_sha1": first.get("cert_sha1", ""),
    "udids_csv": ",".join(d["udid"] for d in grp),
    "lines": ["%s\t%s" % (d["udid"], d["name"]) for d in grp],
}, ensure_ascii=False))
PY
)"
        local g_team g_bid g_appid g_sha1 g_udids g_lines
        g_team="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["team_id"])' "${g_meta}")"
        g_bid="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["bundle_id"])' "${g_meta}")"
        g_appid="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["app_id"])' "${g_meta}")"
        g_sha1="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["cert_sha1"])' "${g_meta}")"
        g_udids="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["udids_csv"])' "${g_meta}")"
        g_lines="$(/usr/bin/python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["lines"]))' "${g_meta}")"

        if ! mint_and_resign_for_profile \
            "${pkey}" "${g_team}" "${g_bid}" "${g_appid}" "${g_sha1}" \
            "${g_udids}" "${latest_app}" "${latest_bname}" "${latest_bnum}" "device"; then
            local grp_fail
            grp_fail="$(echo "${g_lines}" | wc -l | tr -d ' ')"
            fail_count=$((fail_count + grp_fail))
            continue
        fi

        local signed_app="${SIGNED_DIR}/${pkey}/Runner.app"
        local emb_json new_uuid new_exp_epoch new_exp_bj
        emb_json="$(/usr/bin/python3 "${COMMON_PY}" inspect-profile --file "${signed_app}/embedded.mobileprovision")"
        new_uuid="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["uuid"])' "${emb_json}")"
        new_exp_epoch="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_epoch"])' "${emb_json}")"
        new_exp_bj="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_beijing"])' "${emb_json}")"

        local dev_udid dev_name
        while IFS=$'\t' read -r dev_udid dev_name; do
            [[ -n "${dev_udid}" ]] || continue
            log "  -> 正在向 ${dev_name} (${dev_udid}) 无线推送 v${latest_ver}..."
            if run_with_timeout 180 xcrun devicectl device install app --device "${dev_udid}" "${signed_app}" >/dev/null 2>&1 \
                && verify_app_installed_on_device "${dev_udid}" "${g_bid}" "${latest_bnum}"; then
                /usr/bin/python3 "${COMMON_PY}" record-state \
                    "${STATE_FILE}" "${dev_udid}" "${dev_name}" "${pkey}" "${g_bid}" \
                    "${new_uuid}" "${new_exp_epoch}" "${new_exp_bj}" "${latest_ver}" >/dev/null
                success_count=$((success_count + 1))
                success_names+=("${dev_name}")
                log "  -> [成功] ${dev_name} 已无损更新至 v${latest_ver}（新有效期至 ${new_exp_bj}）"
                if [[ "${LAUNCH_AFTER_INSTALL}" -eq 1 ]]; then
                    run_with_timeout 30 xcrun devicectl device process launch --device "${dev_udid}" "${g_bid}" >/dev/null 2>&1 || true
                fi
            else
                fail_count=$((fail_count + 1))
                log "  -> [失败] ${dev_name} (${dev_udid}) 推送或版本回读未通过，下个巡检周期将自动重试。"
            fi
        done <<< "${g_lines}"
    done <<< "${group_keys}"

    if [[ "${success_count}" -gt 0 ]]; then
        local joined_names
        joined_names="$(IFS='、'; echo "${success_names[*]}")"
        log "本轮分发完成：成功 ${success_count} 台（${joined_names}），失败 ${fail_count} 台，已装版本 v${latest_ver}"
        notify_macos "华云工时 iOS 无感分发完成 (${success_count}台)" "${joined_names} 已升级/续签至 v${latest_ver}"
    fi

    if [[ "${fail_count}" -gt 0 ]] && [[ "${MODE}" != "auto" ]]; then
        exit 1
    fi
}

parse_args "$@"

case "${MODE}" in
    status)
        show_status
        ;;
    check-env)
        check_environment
        ;;
    install-agent)
        install_launch_agent
        ;;
    uninstall-agent)
        uninstall_launch_agent
        ;;
    onboard)
        onboard_wired_devices
        ;;
    resign-only)
        perform_resign_only
        ;;
    auto|sync)
        perform_distribution
        ;;
esac
