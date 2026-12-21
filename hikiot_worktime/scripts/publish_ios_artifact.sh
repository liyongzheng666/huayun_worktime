#!/usr/bin/env bash
# ==============================================================================
# 华云工时 iOS 无签名 Release 产物编译与 GitHub Release 上传脚本（开发机 / CI 复用）
#
# 职责：
#   1. 编译纯净的无签名 iOS Release 包 Runner.app（不含私钥、不含描述文件、不含同事 UDID）；
#   2. 严格校验 arm64 架构、Release 体积、核心框架与版本号（规避 flutter build ios 静默退出码 0 坑）；
#   3. 打包为 huayun-worktime-v<版本>-ios-unsigned.zip 及同名 .sha256；
#   4. 上传至对应 GitHub Release，供单位 Mac 分发站自动拉取并通过 Wi-Fi 极速重签分发。
#
# 常用命令：
#   ./scripts/publish_ios_artifact.sh                   # 编译并追加上传到同版本正式 GitHub Release
#   ./scripts/publish_ios_artifact.sh --prerelease      # 编译并发布为 iOS 内部抢先 Pre-release（不影响 Android latest）
#   ./scripts/publish_ios_artifact.sh --build-only      # 仅本地打包（可用于 GitHub Actions 或离线投递到单位 Mac 收件箱）
#   ./scripts/publish_ios_artifact.sh --skip-tests      # 跳过静态分析与单测（已验证过时加速发版）
# ==============================================================================

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LANG="${LANG:-zh_CN.UTF-8}"
export LC_ALL="${LC_ALL:-zh_CN.UTF-8}"

# [AI-ANCHOR: IOS_PUBLISH_ARTIFACT_CONFIG]
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly COMMON_PY="${SCRIPT_DIR}/ios_dist_common.py"

BUILD_ONLY=0
SKIP_TESTS=0
PRERELEASE=0
CUSTOM_TAG=""
OUTPUT_DIR="${PROJECT_DIR}/build/ios/artifacts"
GITHUB_REPO="${HUAYUN_GITHUB_REPO:-liyongzheng666/huayun_worktime}"

usage() {
    cat <<EOF
用法：$(basename "$0") [选项]

选项：
  --build-only          仅编译、校验并生成 .zip 与 .sha256，不上传 GitHub
  --skip-tests          跳过 flutter analyze 与 flutter test
  --prerelease          发布为 iOS 内部抢先 Pre-release（默认 tag: v<版本>-ios，绝不覆盖 Android releases/latest）
  --tag <TAG>           指定目标 GitHub Release tag（默认正式版为 v<版本>，预发布版为 v<版本>-ios）
  --output-dir <DIR>    自定义产物输出目录（默认：${OUTPUT_DIR}）
  --repo <OWNER/REPO>   指定 GitHub 仓库（默认：${GITHUB_REPO}）
  -h, --help            显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            BUILD_ONLY=1
            shift
            ;;
        --skip-tests)
            SKIP_TESTS=1
            shift
            ;;
        --prerelease)
            PRERELEASE=1
            shift
            ;;
        --tag)
            CUSTOM_TAG="${2:?--tag 需要传入参数}"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:?--output-dir 需要传入目录}"
            shift 2
            ;;
        --repo)
            GITHUB_REPO="${2:?--repo 需要传入 owner/repo}"
            shift 2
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

log() {
    local ts
    ts="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    echo "[${ts}] $*"
}

VERSION_JSON="$(/usr/bin/python3 "${COMMON_PY}" pubspec-version "${PROJECT_DIR}/pubspec.yaml")"
APP_VERSION="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["raw"])' "${VERSION_JSON}")"
BUILD_NAME="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_name"])' "${VERSION_JSON}")"
BUILD_NUMBER="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["build_number"])' "${VERSION_JSON}")"
ZIP_NAME="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["zip_name"])' "${VERSION_JSON}")"

if [[ -n "${CUSTOM_TAG}" ]]; then
    TARGET_TAG="${CUSTOM_TAG}"
elif [[ "${PRERELEASE}" -eq 1 ]]; then
    TARGET_TAG="v${APP_VERSION}-ios"
else
    TARGET_TAG="v${APP_VERSION}"
fi

cd "${PROJECT_DIR}"

if [[ "${SKIP_TESTS}" -eq 0 ]]; then
    log "[1/4] 执行静态分析与单元测试..."
    flutter analyze --no-pub
    flutter test --no-pub
else
    log "[1/4] 已按 --skip-tests 跳过静态分析与单测"
fi

readonly DEPLOYMENT_TARGET="${HUAYUN_IOS_DEPLOYMENT_TARGET:-15.0}"

log "[2/4] 清理旧产物并构建无签名 iOS Release 包（${APP_VERSION}，目标 iOS >= ${DEPLOYMENT_TARGET}）..."
# 采用 flutter --config-only + 分步无签名 xcodebuild：
# 1. 强制 IPHONEOS_DEPLOYMENT_TARGET=15.0，彻底兼容 Xcode 27+（防止 Pods 默认 12.0/13.0 报 Target Integrity 错）；
# 2. 独立 derivedDataPath，彻底规避 Debug/Release 共用 build/ios/iphoneos/Runner.app 混包坑（docs/踩坑记录.md 1.13）。
BUILD_LOG="$(mktemp "${TMPDIR:-/tmp}/huayun_ios_build.XXXXXX.log")"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/huayun_ios_stage.XXXXXX")"
UNSIGNED_DERIVED_DIR="${PROJECT_DIR}/build/ios/unsigned-artifact-derived"
BUILT_APP="${UNSIGNED_DERIVED_DIR}/Build/Products/Release-iphoneos/Runner.app"
cleanup() {
    rm -f "${BUILD_LOG}"
    rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

rm -rf "${BUILT_APP}"

log "  -> [2.1] 生成 Flutter iOS 配置与 CocoaPods 依赖..."
flutter build ios --config-only --release --no-codesign \
    --build-name="${BUILD_NAME}" \
    --build-number="${BUILD_NUMBER}" > "${BUILD_LOG}" 2>&1 || {
    tail -n 30 "${BUILD_LOG}" >&2
    echo "flutter build ios --config-only 失败" >&2
    exit 1
}

log "  -> [2.2] 无签名编译 Pods-Runner (Release, generic/platform=iOS)..."
xcodebuild \
    -workspace ios/Runner.xcworkspace \
    -scheme Pods-Runner \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -derivedDataPath "${UNSIGNED_DERIVED_DIR}" \
    IPHONEOS_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    build > "${BUILD_LOG}" 2>&1 || {
    tail -n 40 "${BUILD_LOG}" >&2
    echo "Pods-Runner 无签名 Release 编译失败" >&2
    exit 1
}

log "  -> [2.3] 无签名编译 Runner (${APP_VERSION}, generic/platform=iOS)..."
xcodebuild \
    -project ios/Runner.xcodeproj \
    -scheme Runner \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -derivedDataPath "${UNSIGNED_DERIVED_DIR}" \
    IPHONEOS_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
    FLUTTER_BUILD_NAME="${BUILD_NAME}" \
    FLUTTER_BUILD_NUMBER="${BUILD_NUMBER}" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    build > "${BUILD_LOG}" 2>&1 || {
    tail -n 40 "${BUILD_LOG}" >&2
    echo "Runner 无签名 Release 编译失败" >&2
    exit 1
}

if [[ ! -d "${BUILT_APP}" ]] || [[ ! -f "${BUILT_APP}/Runner" ]] || [[ ! -f "${BUILT_APP}/Info.plist" ]]; then
    echo "构建产物缺失：未找到 ${BUILT_APP}/Runner 或 Info.plist" >&2
    exit 1
fi

ARCHS="$(lipo -archs "${BUILT_APP}/Runner" 2>/dev/null || true)"
if [[ "${ARCHS}" != *"arm64"* ]]; then
    echo "架构校验失败：Runner 可执行文件不包含 arm64（实测：${ARCHS}）" >&2
    exit 1
fi

SIZE_KB="$(du -sk "${BUILT_APP}" | awk '{print $1}')"
if [[ "${SIZE_KB}" -gt 95000 ]]; then
    echo "体积异常告警：Runner.app 体积 ${SIZE_KB} KB 超过 Release 阈值，疑似混入 Debug 产物！" >&2
    exit 1
fi

for req_fw in "App.framework" "Flutter.framework"; do
    if [[ ! -d "${BUILT_APP}/Frameworks/${req_fw}" ]]; then
        echo "框架校验失败：缺少 ${BUILT_APP}/Frameworks/${req_fw}" >&2
        exit 1
    fi
done

ACTUAL_NAME="$(plutil -extract CFBundleShortVersionString raw "${BUILT_APP}/Info.plist")"
ACTUAL_NUM="$(plutil -extract CFBundleVersion raw "${BUILT_APP}/Info.plist")"
if [[ "${ACTUAL_NAME}" != "${BUILD_NAME}" ]] || [[ "${ACTUAL_NUM}" != "${BUILD_NUMBER}" ]]; then
    echo "Info.plist 版本校验失败：预期 ${BUILD_NAME} (${BUILD_NUMBER})，实际 ${ACTUAL_NAME} (${ACTUAL_NUM})" >&2
    exit 1
fi

log "[3/4] 剥离潜在签名残留并打包 ${ZIP_NAME}..."
ditto "${BUILT_APP}" "${STAGE_DIR}/Runner.app"

# 彻底剥离任何签名目录与描述文件，确保上传至公开 Release 的产物零私钥、零证书、零设备 UDID
find "${STAGE_DIR}/Runner.app" -name "_CodeSignature" -type d -prune -exec rm -rf {} +
find "${STAGE_DIR}/Runner.app" -name "embedded.mobileprovision" -type f -delete

mkdir -p "${OUTPUT_DIR}"
ZIP_PATH="${OUTPUT_DIR}/${ZIP_NAME}"
SHA_PATH="${ZIP_PATH}.sha256"
rm -f "${ZIP_PATH}" "${SHA_PATH}"

ditto -c -k --sequesterRsrc --keepParent "${STAGE_DIR}/Runner.app" "${ZIP_PATH}"
(
    cd "${OUTPUT_DIR}"
    shasum -a 256 "${ZIP_NAME}" > "${ZIP_NAME}.sha256"
)

# 立即校验 SHA-256 与压缩包解压回环
VERIFIED_SHA="$(/usr/bin/python3 "${COMMON_PY}" verify-sha256 "${ZIP_PATH}" "${SHA_PATH}")"
ZIP_SIZE_MB="$(awk -v b="$(stat -f%z "${ZIP_PATH}")" 'BEGIN { printf "%.2f", b / 1048576 }')"
log "产物校验通过：${ZIP_PATH}（${ZIP_SIZE_MB} MB，Runner.app ${SIZE_KB} KB，SHA-256: ${VERIFIED_SHA}）"

if [[ "${BUILD_ONLY}" -eq 1 ]]; then
    log "[4/4] 已按 --build-only 完成本地打包，未上传 GitHub。"
    echo "无签名压缩包：${ZIP_PATH}"
    echo "SHA-256 校验：${SHA_PATH}"
    exit 0
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "未安装 GitHub CLI (gh)，无法上传 Release。请先 brew install gh && gh auth login，或改用 --build-only 后投递到单位 Mac 收件箱。" >&2
    exit 1
fi

log "[4/4] 正在上传至 GitHub Release（${GITHUB_REPO} / ${TARGET_TAG}）..."
if [[ "${PRERELEASE}" -eq 1 ]]; then
    if gh release view "${TARGET_TAG}" --repo "${GITHUB_REPO}" >/dev/null 2>&1; then
        gh release upload "${TARGET_TAG}" "${ZIP_PATH}" "${SHA_PATH}" --clobber --repo "${GITHUB_REPO}"
    else
        gh release create "${TARGET_TAG}" "${ZIP_PATH}" "${SHA_PATH}" \
            --prerelease \
            --latest=false \
            --title "${TARGET_TAG} (iOS 内部抢先无签名包)" \
            --notes "仅供单位 Mac iOS 无线分发站（prerelease 渠道）拉取重签分发，不影响 Android 正式版更新。" \
            --repo "${GITHUB_REPO}"
    fi
else
    # 保护 Android AppUpdateService：严禁创建不含 APK 的正式 Latest Release
    if ! gh release view "${TARGET_TAG}" --repo "${GITHUB_REPO}" >/dev/null 2>&1; then
        cat >&2 <<EOF
错误：正式 GitHub Release ${TARGET_TAG} 尚未创建！
为保护 Android 端 AppUpdateService（releases/latest 必须包含正式签名 APK），本脚本不会凭空创建缺少 APK 的正式 Release。
请选择以下任一方式：
  1. 正式双端发版：先推送标签 git tag ${TARGET_TAG} && git push origin ${TARGET_TAG}，待 Android Release 创建后再次运行本脚本（或等待 GitHub Actions 自动上传）；
  2. 仅推 iOS 内部试用包：运行 ./scripts/publish_ios_artifact.sh --prerelease（发布至 ${TARGET_TAG}-ios 预发布通道，不影响 Android）。
EOF
        exit 1
    fi
    gh release upload "${TARGET_TAG}" "${ZIP_PATH}" "${SHA_PATH}" --clobber --repo "${GITHUB_REPO}"
fi

log "上传完成！单位 Mac 分发站将在下一个巡检周期自动拉取 ${APP_VERSION} 并通过公司 Wi-Fi 静默重签推送。"
