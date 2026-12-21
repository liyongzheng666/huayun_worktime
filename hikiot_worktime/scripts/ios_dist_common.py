#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
华云工时 iOS 局域网无感分发与自动续签共享核心模块。

职责边界（遵循 KISS / SOLID / 相似相溶 / 拓展预留原则）：
- 版本号与资产命名解析（与 Android AppUpdateService 的 build_number 比较口径一致）
- 多账号池预留的配置管理（默认单免费 Apple ID，支持按设备 UDID 映射到独立 Team/Bundle ID）
- 描述文件解析、证书 SHA-1 自动匹配与 Keychain 权限清单提取
- GitHub Release 资产筛选（stable / prerelease）、镜像 URL 改写与本地收件箱校验
- 双触发设备调度（新版发布立即升级 + 剩余 <= 阈值小时自动续签保活）
- 极简空白签名占位 Xcode 工程生成（使单位 Mac 无需安装 Flutter / CocoaPods 即可 1 秒向 Apple 续签）
"""

import argparse
import datetime
import glob
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
from typing import Any, Dict, List, Optional, Tuple

# [AI-ANCHOR: IOS_DIST_CONSTANTS]
DEFAULT_GITHUB_REPO = "liyongzheng666/huayun_worktime"
DEFAULT_TEAM_ID = "M8CJHU44FL"
DEFAULT_BUNDLE_ID = "com.hikiot.worktime.todaypreview"
DEFAULT_POLL_INTERVAL_SEC = 600
DEFAULT_GITHUB_CHECK_INTERVAL_SEC = 1800
DEFAULT_RENEW_THRESHOLD_HOURS = 96
DEFAULT_KEEP_ARTIFACTS = 3
MIN_REUSE_REMAINING_SEC = 144 * 3600  # 至少剩余 6 天才直接复用已签包

VERSION_PATTERN = re.compile(r"^v?(\d+\.\d+\.\d+)\+(\d+)$")
IOS_ZIP_PATTERN = re.compile(
    r"^huayun-worktime-v(\d+\.\d+\.\d+)\+(\d+)-ios-unsigned\.zip$"
)
SHA256_LINE_PATTERN = re.compile(r"^([a-fA-F0-9]{64})(?:\s|$)")
KEYCHAIN_ID_PATTERN = re.compile(r"^\s*\d+\)\s+([A-Fa-f0-9]{40})\s+\"([^\"]+)\"")

TZ_BEIJING = datetime.timezone(datetime.timedelta(hours=8))


def now_beijing_str(epoch: Optional[int] = None) -> str:
    """将时间戳格式化为北京时间字符串。"""
    dt = (
        datetime.datetime.fromtimestamp(epoch, tz=TZ_BEIJING)
        if epoch is not None
        else datetime.datetime.now(TZ_BEIJING)
    )
    return dt.strftime("%Y-%m-%d %H:%M:%S")


def parse_version(raw: str) -> Optional[Dict[str, Any]]:
    """解析形如 2.14.1+35 或 v2.14.1+35 的完整版本号。"""
    if not raw:
        return None
    cleaned = raw.strip().replace("\r", "")
    match = VERSION_PATTERN.match(cleaned)
    if not match:
        return None
    build_name = match.group(1)
    build_number = int(match.group(2))
    return {
        "raw": f"{build_name}+{build_number}",
        "tag": f"v{build_name}+{build_number}",
        "build_name": build_name,
        "build_number": build_number,
    }


def parse_pubspec_version(pubspec_path: str) -> Dict[str, Any]:
    """从 Flutter pubspec.yaml 读取版本（自动剥离 CRLF）。"""
    with open(pubspec_path, "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("version:"):
                raw = line.split(":", 1)[1].strip().replace("\r", "")
                parsed = parse_version(raw)
                if parsed is None:
                    raise ValueError(f"pubspec.yaml 版本号格式非法：{raw}")
                return parsed
    raise ValueError(f"在 {pubspec_path} 中未找到 version 字段")


def artifact_zip_name(version_raw: str) -> str:
    """生成统一的 iOS 无签名产物文件名。"""
    parsed = parse_version(version_raw)
    if parsed is None:
        raise ValueError(f"非法版本号：{version_raw}")
    return f"huayun-worktime-v{parsed['raw']}-ios-unsigned.zip"


def parse_sha256_text(text: str) -> Optional[str]:
    """从 .sha256 文件文本中提取小写 64 位 SHA-256。"""
    if not text:
        return None
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        match = SHA256_LINE_PATTERN.match(stripped)
        if match:
            return match.group(1).lower()
    return None


def compute_file_sha256(path: str) -> str:
    """流式计算文件 SHA-256，避免大文件占内存。"""
    hasher = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            hasher.update(chunk)
    return hasher.hexdigest().lower()


def verify_file_sha256(file_path: str, expected_sha256: str) -> bool:
    """校验文件实际 SHA-256 与预期一致。"""
    if not os.path.isfile(file_path):
        return False
    expected = (expected_sha256 or "").strip().lower()
    if len(expected) != 64:
        return False
    return compute_file_sha256(file_path) == expected


# [AI-ANCHOR: IOS_DIST_CONFIG]
def default_config(
    team_id: str = DEFAULT_TEAM_ID,
    bundle_id: str = DEFAULT_BUNDLE_ID,
    github_repo: str = DEFAULT_GITHUB_REPO,
) -> Dict[str, Any]:
    """生成默认分发站配置（预留 profiles / device_profiles 多免费账号池结构）。"""
    return {
        "github_repo": github_repo,
        "github_channel": "stable",
        "github_api_proxy": "",
        "github_download_mirrors": [],
        "http_proxy": "",
        "poll_interval_sec": DEFAULT_POLL_INTERVAL_SEC,
        "github_check_interval_sec": DEFAULT_GITHUB_CHECK_INTERVAL_SEC,
        "renew_threshold_hours": DEFAULT_RENEW_THRESHOLD_HOURS,
        "keep_artifacts": DEFAULT_KEEP_ARTIFACTS,
        "default_profile": "default",
        "profiles": {
            "default": {
                "team_id": team_id,
                "bundle_id": bundle_id,
                "cert_sha1": "",
            }
        },
        "device_profiles": {},
    }


def load_or_init_config(
    config_path: str,
    team_id: str = DEFAULT_TEAM_ID,
    bundle_id: str = DEFAULT_BUNDLE_ID,
    github_repo: str = DEFAULT_GITHUB_REPO,
    create_if_missing: bool = False,
) -> Dict[str, Any]:
    """读取并补齐默认字段的分发站配置。"""
    base = default_config(team_id=team_id, bundle_id=bundle_id, github_repo=github_repo)
    if os.path.isfile(config_path):
        with open(config_path, "r", encoding="utf-8") as f:
            loaded = json.load(f)
        if isinstance(loaded, dict):
            for key, value in loaded.items():
                if key == "profiles" and isinstance(value, dict):
                    merged_profiles = dict(base["profiles"])
                    for pkey, pval in value.items():
                        if isinstance(pval, dict):
                            merged_profiles[pkey] = {
                                "team_id": str(pval.get("team_id") or team_id),
                                "bundle_id": str(pval.get("bundle_id") or bundle_id),
                                "cert_sha1": str(pval.get("cert_sha1") or "").strip(),
                            }
                    base["profiles"] = merged_profiles
                elif key == "device_profiles" and isinstance(value, dict):
                    base["device_profiles"] = {
                        str(k).strip(): str(v).strip()
                        for k, v in value.items()
                        if str(k).strip() and str(v).strip()
                    }
                else:
                    base[key] = value
    elif create_if_missing:
        os.makedirs(os.path.dirname(config_path), exist_ok=True)
        with open(config_path, "w", encoding="utf-8") as f:
            json.dump(base, f, ensure_ascii=False, indent=2)
            f.write("\n")
    return base


def resolve_device_profile(config: Dict[str, Any], udid: str) -> Dict[str, str]:
    """根据设备 UDID 解析其归属签名账号配置（未单独指定时回退到 default_profile）。"""
    profiles = config.get("profiles") or {}
    default_key = str(config.get("default_profile") or "default")
    mapped_key = (config.get("device_profiles") or {}).get(udid, default_key)
    if mapped_key not in profiles:
        mapped_key = default_key if default_key in profiles else next(iter(profiles))
    prof = profiles[mapped_key]
    team_id = str(prof.get("team_id") or DEFAULT_TEAM_ID).strip()
    bundle_id = str(prof.get("bundle_id") or DEFAULT_BUNDLE_ID).strip()
    return {
        "profile_key": mapped_key,
        "team_id": team_id,
        "bundle_id": bundle_id,
        "app_id": f"{team_id}.{bundle_id}",
        "cert_sha1": str(prof.get("cert_sha1") or "").strip().upper(),
    }


def build_candidate_urls(
    original_url: str,
    mirrors: Optional[List[str]] = None,
    prefer_mirrors: bool = True,
) -> List[str]:
    """
    构造 GitHub 下载候选地址列表（支持国内加速镜像前缀或 {url} 模板，并始终保留直连兜底）。
    """
    candidates: List[str] = []
    cleaned_original = (original_url or "").strip()
    if not cleaned_original:
        return candidates

    mirror_urls: List[str] = []
    for raw_mirror in mirrors or []:
        m = str(raw_mirror or "").strip()
        if not m:
            continue
        if "{url}" in m:
            url = m.replace("{url}", cleaned_original)
        else:
            if not m.endswith("/"):
                m += "/"
            url = f"{m}{cleaned_original}"
        if url not in mirror_urls:
            mirror_urls.append(url)

    ordered = mirror_urls + [cleaned_original] if prefer_mirrors else [cleaned_original] + mirror_urls
    for u in ordered:
        if u not in candidates:
            candidates.append(u)
    return candidates


def rewrite_github_api_url(api_url: str, api_proxy: str) -> List[str]:
    """构造 GitHub API 请求地址列表（配置了代理前缀时优先代理并保留直连回退）。"""
    cleaned = (api_url or "").strip()
    proxy = (api_proxy or "").strip()
    if not cleaned:
        return []
    if not proxy:
        return [cleaned]
    if "{url}" in proxy:
        proxied = proxy.replace("{url}", cleaned)
    else:
        proxied = f"{proxy.rstrip('/')}/{cleaned.lstrip('/')}"
        if cleaned.startswith("https://api.github.com/"):
            rel = cleaned[len("https://api.github.com/"):]
            proxied = f"{proxy.rstrip('/')}/{rel}"
    return [proxied, cleaned] if proxied != cleaned else [cleaned]


# [AI-ANCHOR: IOS_DIST_RELEASE_PARSER]
def select_release_ios_asset(
    release_payload: Any,
    channel: str = "stable",
) -> Optional[Dict[str, Any]]:
    """
    从 GitHub Releases JSON 中筛选最高版本的有效 iOS 无签名包（要求 .zip 与同名 .sha256 成对存在）。

    - stable 渠道：接收单个 latest release 对象或 release 列表，忽略 draft/prerelease，
      且严格校验 tag_name == v<build_name>+<build_number>。
    - prerelease 渠道：接收 release 列表或单个对象，允许正式版与预发布版，
      接受 tag_name 为 v<ver> 或 v<ver>-*，取 build_number 最大者。
    """
    if isinstance(release_payload, dict):
        releases = [release_payload]
    elif isinstance(release_payload, list):
        releases = [r for r in release_payload if isinstance(r, dict)]
    else:
        return None

    best: Optional[Dict[str, Any]] = None
    for rel in releases:
        if rel.get("draft"):
            continue
        is_pre = bool(rel.get("prerelease"))
        if channel == "stable" and is_pre:
            continue

        tag_name = str(rel.get("tag_name") or "").strip()
        assets = rel.get("assets")
        if not isinstance(assets, list):
            continue

        by_name: Dict[str, Dict[str, Any]] = {}
        for item in assets:
            if isinstance(item, dict) and isinstance(item.get("name"), str):
                by_name[item["name"]] = item

        for name, asset in by_name.items():
            match = IOS_ZIP_PATTERN.match(name)
            if not match:
                continue
            build_name = match.group(1)
            build_number = int(match.group(2))
            version_raw = f"{build_name}+{build_number}"
            expected_tag = f"v{version_raw}"

            if channel == "stable":
                if tag_name != expected_tag:
                    continue
            else:
                if tag_name != expected_tag and not tag_name.startswith(f"{expected_tag}-"):
                    continue

            checksum_name = f"{name}.sha256"
            checksum_asset = by_name.get(checksum_name)
            if not checksum_asset:
                continue

            zip_url = str(asset.get("browser_download_url") or "").strip()
            sha_url = str(checksum_asset.get("browser_download_url") or "").strip()
            if not zip_url.startswith("https://") or not sha_url.startswith("https://"):
                continue

            candidate = {
                "version": version_raw,
                "build_name": build_name,
                "build_number": build_number,
                "tag_name": tag_name,
                "prerelease": is_pre,
                "zip_name": name,
                "zip_url": zip_url,
                "zip_size": int(asset.get("size") or 0),
                "checksum_name": checksum_name,
                "checksum_url": sha_url,
                "published_at": str(rel.get("published_at") or ""),
                "html_url": str(rel.get("html_url") or ""),
            }
            if best is None or candidate["build_number"] > best["build_number"]:
                best = candidate

    return best


def build_asset_from_redirect_location(
    repo: str,
    location_url: str,
) -> Optional[Dict[str, Any]]:
    """
    从 github.com/<repo>/releases/latest 的 302 Location 头解析最新正式版本（绕开共享 IP 的 api.github.com 60次/h 限流）。
    支持原始 + 或 URL 编码 %2B（如 .../releases/tag/v2.14.1%2B35）。
    """
    loc = (location_url or "").strip()
    if "/releases/tag/" not in loc:
        return None
    raw_tag = loc.rsplit("/releases/tag/", 1)[1].split("?", 1)[0].split("#", 1)[0].strip()
    tag_name = urllib.parse.unquote(raw_tag)
    parsed = parse_version(tag_name)
    if not parsed:
        return None
    expected_tag = parsed["tag"]
    if tag_name != expected_tag:
        return None
    zip_name = artifact_zip_name(parsed["raw"])
    checksum_name = f"{zip_name}.sha256"
    tag_encoded = urllib.parse.quote(expected_tag, safe="")
    base_dl = f"https://github.com/{repo}/releases/download/{tag_encoded}"
    return {
        "version": parsed["raw"],
        "build_name": parsed["build_name"],
        "build_number": parsed["build_number"],
        "tag_name": expected_tag,
        "prerelease": False,
        "zip_name": zip_name,
        "zip_url": f"{base_dl}/{urllib.parse.quote(zip_name, safe='')}",
        "zip_size": 0,
        "checksum_name": checksum_name,
        "checksum_url": f"{base_dl}/{urllib.parse.quote(checksum_name, safe='')}",
        "published_at": "",
        "html_url": f"https://github.com/{repo}/releases/tag/{tag_encoded}",
    }


def scan_inbox_artifacts(inbox_dir: str) -> List[Dict[str, Any]]:
    """扫描本地收件箱中通过 SHA-256 校验的 iOS 无签名压缩包（按 build_number 降序）。"""
    if not os.path.isdir(inbox_dir):
        return []
    found: List[Dict[str, Any]] = []
    for entry in sorted(os.listdir(inbox_dir)):
        match = IOS_ZIP_PATTERN.match(entry)
        if not match:
            continue
        zip_path = os.path.join(inbox_dir, entry)
        sha_path = f"{zip_path}.sha256"
        if not os.path.isfile(zip_path) or not os.path.isfile(sha_path):
            continue
        try:
            with open(sha_path, "r", encoding="utf-8") as f:
                expected = parse_sha256_text(f.read())
        except OSError:
            continue
        if not expected or not verify_file_sha256(zip_path, expected):
            continue
        build_name = match.group(1)
        build_number = int(match.group(2))
        found.append(
            {
                "version": f"{build_name}+{build_number}",
                "build_name": build_name,
                "build_number": build_number,
                "zip_name": entry,
                "zip_path": zip_path,
                "sha256": expected,
                "source": "inbox",
            }
        )
    found.sort(key=lambda item: item["build_number"], reverse=True)
    return found


def find_latest_cached_artifact(artifacts_dir: str) -> Optional[Dict[str, Any]]:
    """查找本地 artifacts 目录中 build_number 最高的已解压校验包。"""
    if not os.path.isdir(artifacts_dir):
        return None
    best: Optional[Dict[str, Any]] = None
    for entry in os.listdir(artifacts_dir):
        parsed = parse_version(entry)
        if not parsed:
            continue
        ver_dir = os.path.join(artifacts_dir, entry)
        app_path = os.path.join(ver_dir, "Runner.app")
        meta_path = os.path.join(ver_dir, "artifact.json")
        if not os.path.isdir(app_path) or not os.path.isfile(os.path.join(app_path, "Info.plist")):
            continue
        meta: Dict[str, Any] = {}
        if os.path.isfile(meta_path):
            try:
                with open(meta_path, "r", encoding="utf-8") as f:
                    meta = json.load(f)
            except Exception:
                meta = {}
        item = {
            "version": parsed["raw"],
            "build_name": parsed["build_name"],
            "build_number": parsed["build_number"],
            "dir": ver_dir,
            "app_path": app_path,
            "sha256": str(meta.get("sha256") or ""),
            "source": str(meta.get("source") or "cache"),
            "synced_at_beijing": str(meta.get("synced_at_beijing") or ""),
        }
        if best is None or item["build_number"] > best["build_number"]:
            best = item
    return best


def build_asset_from_redirect_location(
    repo: str,
    location_url: str,
) -> Optional[Dict[str, Any]]:
    """
    从 github.com/<repo>/releases/latest 的 302 Location 头解析最新正式版本（绕开共享 IP 的 api.github.com 60次/h 限流）。
    支持原始 + 或 URL 编码 %2B（如 .../releases/tag/v2.14.1%2B35）。
    """
    loc = (location_url or "").strip()
    if "/releases/tag/" not in loc:
        return None
    raw_tag = loc.rsplit("/releases/tag/", 1)[1].split("?", 1)[0].split("#", 1)[0].strip()
    tag_name = urllib.parse.unquote(raw_tag)
    parsed = parse_version(tag_name)
    if not parsed:
        return None
    expected_tag = parsed["tag"]
    if tag_name != expected_tag:
        return None
    zip_name = artifact_zip_name(parsed["raw"])
    checksum_name = f"{zip_name}.sha256"
    tag_encoded = urllib.parse.quote(expected_tag, safe="")
    base_dl = f"https://github.com/{repo}/releases/download/{tag_encoded}"
    return {
        "version": parsed["raw"],
        "build_name": parsed["build_name"],
        "build_number": parsed["build_number"],
        "tag_name": expected_tag,
        "prerelease": False,
        "zip_name": zip_name,
        "zip_url": f"{base_dl}/{urllib.parse.quote(zip_name, safe='')}",
        "zip_size": 0,
        "checksum_name": checksum_name,
        "checksum_url": f"{base_dl}/{urllib.parse.quote(checksum_name, safe='')}",
        "published_at": "",
        "html_url": f"https://github.com/{repo}/releases/tag/{tag_encoded}",
    }


def prune_old_artifacts(artifacts_dir: str, keep: int = DEFAULT_KEEP_ARTIFACTS) -> List[str]:
    """保留最近 keep 个版本缓存，清理更早版本以节省磁盘空间。"""
    if not os.path.isdir(artifacts_dir) or keep < 1:
        return []
    entries: List[Tuple[int, str]] = []
    for entry in os.listdir(artifacts_dir):
        parsed = parse_version(entry)
        if not parsed:
            continue
        full = os.path.join(artifacts_dir, entry)
        if os.path.isdir(full):
            entries.append((parsed["build_number"], full))
    entries.sort(key=lambda pair: pair[0], reverse=True)
    removed: List[str] = []
    for _, path in entries[keep:]:
        shutil.rmtree(path, ignore_errors=True)
        removed.append(path)
    return removed


# [AI-ANCHOR: IOS_DIST_PROFILE_CRYPTO]
def decode_mobileprovision(path: str) -> Optional[Dict[str, Any]]:
    """调用 macOS security cms 解码 .mobileprovision 为 plist 字典。"""
    if not os.path.isfile(path):
        return None
    try:
        raw = subprocess.check_output(
            ["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL
        )
        return plistlib.loads(raw)
    except Exception:
        return None


def parse_profile_plist(plist: Dict[str, Any], path: str = "") -> Optional[Dict[str, Any]]:
    """从已解码的 .mobileprovision 字典提取到期时间、设备列表与签发证书 SHA-1。"""
    ent = plist.get("Entitlements") or {}
    app_id = ent.get("application-identifier") or ""
    team_ids = plist.get("TeamIdentifier") or []
    team_id = ent.get("com.apple.developer.team-identifier") or (
        team_ids[0] if team_ids else ""
    )
    exp = plist.get("ExpirationDate")
    cre = plist.get("CreationDate")
    if not isinstance(exp, datetime.datetime):
        return None
    if exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    if isinstance(cre, datetime.datetime) and cre.tzinfo is None:
        cre = cre.replace(tzinfo=datetime.timezone.utc)

    cert_sha1s: List[str] = []
    for cert_der in plist.get("DeveloperCertificates") or []:
        if isinstance(cert_der, (bytes, bytearray)):
            cert_sha1s.append(hashlib.sha1(cert_der).hexdigest().upper())

    exp_epoch = int(exp.timestamp())
    return {
        "found": True,
        "path": path,
        "uuid": str(plist.get("UUID") or ""),
        "name": str(plist.get("Name") or ""),
        "app_id": str(app_id),
        "team_id": str(team_id),
        "devices": list(plist.get("ProvisionedDevices") or []),
        "cert_sha1s": cert_sha1s,
        "entitlements": ent,
        "creation_beijing": (
            cre.astimezone(TZ_BEIJING).strftime("%Y-%m-%d %H:%M:%S")
            if isinstance(cre, datetime.datetime)
            else ""
        ),
        "expires_epoch": exp_epoch,
        "expires_beijing": exp.astimezone(TZ_BEIJING).strftime("%Y-%m-%d %H:%M:%S"),
    }


def inspect_profile(
    app_id: str,
    target_file: str = "",
    search_dirs: Optional[List[str]] = None,
) -> Dict[str, Any]:
    """检查指定 .mobileprovision 或在系统目录查找匹配 app_id 的最新描述文件。"""
    candidates: List[str] = []
    if target_file:
        if os.path.isfile(target_file):
            candidates.append(target_file)
    else:
        for d in search_dirs or []:
            if os.path.isdir(d):
                candidates.extend(glob.glob(os.path.join(d, "*.mobileprovision")))

    best: Optional[Dict[str, Any]] = None
    for path in candidates:
        plist = decode_mobileprovision(path)
        if not plist:
            continue
        parsed = parse_profile_plist(plist, path=path)
        if not parsed:
            continue
        if app_id and parsed["app_id"] != app_id:
            continue
        if best is None or parsed["expires_epoch"] > best["expires_epoch"]:
            best = parsed

    if best is None:
        return {"found": False}
    # 去掉无法直接 JSON 序列化的 datetime 等原始字段
    clean = dict(best)
    clean.pop("entitlements", None)
    return clean


def parse_codesigning_identities(raw_output: str) -> List[Dict[str, str]]:
    """解析 `security find-identity -v -p codesigning` 输出。"""
    results: List[Dict[str, str]] = []
    for line in (raw_output or "").splitlines():
        match = KEYCHAIN_ID_PATTERN.match(line)
        if match:
            results.append({"sha1": match.group(1).upper(), "name": match.group(2)})
    return results


def match_signing_identity(
    profile_cert_sha1s: List[str],
    keychain_identities: List[Dict[str, str]],
    preferred_sha1: str = "",
) -> Optional[Dict[str, str]]:
    """
    将描述文件允许的 DeveloperCertificates 与本机钥匙串有效签名证书做精确交集匹配，
    避免多免费 Apple ID 共存时 codesign 报证书重名歧义。
    """
    by_sha1 = {item["sha1"].upper(): item for item in keychain_identities}
    pref = (preferred_sha1 or "").strip().upper()
    if pref:
        if pref in by_sha1 and (not profile_cert_sha1s or pref in profile_cert_sha1s):
            return by_sha1[pref]
        return None
    for sha1 in profile_cert_sha1s:
        key = sha1.upper()
        if key in by_sha1:
            return by_sha1[key]
    return None


def write_entitlements_from_profile(
    profile_path: str,
    team_id: str,
    bundle_id: str,
    out_plist_path: str,
) -> Dict[str, Any]:
    """
    根据最新 .mobileprovision 生成重签用 entitlements.plist，
    强制锁死 keychain-access-groups 为 [<team_id>.<bundle_id>] 以保留华天记住密码与本地凭据。
    """
    plist = decode_mobileprovision(profile_path)
    if not plist:
        raise ValueError(f"无法解码描述文件：{profile_path}")
    prof_ent = dict(plist.get("Entitlements") or {})
    app_id = f"{team_id}.{bundle_id}"
    resolved: Dict[str, Any] = {
        "application-identifier": app_id,
        "com.apple.developer.team-identifier": team_id,
        "get-task-allow": bool(prof_ent.get("get-task-allow", True)),
        "keychain-access-groups": [app_id],
    }
    os.makedirs(os.path.dirname(out_plist_path), exist_ok=True)
    with open(out_plist_path, "wb") as f:
        plistlib.dump(resolved, f, fmt=plistlib.FMT_XML)
    return resolved


# [AI-ANCHOR: IOS_DIST_STATE_AND_PLANNER]
def load_state(state_file: str) -> Dict[str, Any]:
    """读取 state.json，兼容旧版 renew_ios_wireless.sh 单机与多机结构。"""
    data: Dict[str, Any] = {"devices": {}}
    if not os.path.isfile(state_file):
        return data
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            raw = json.load(f)
    except Exception:
        return data
    if not isinstance(raw, dict):
        return data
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
    return data


def save_state(state_file: str, state: Dict[str, Any]) -> None:
    """原子写入 state.json，防止并发或中途断电损坏状态文件。"""
    os.makedirs(os.path.dirname(state_file), exist_ok=True)
    tmp_path = f"{state_file}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp_path, state_file)


def record_device_state(
    state_file: str,
    udid: str,
    dev_name: str,
    profile_key: str,
    bundle_id: str,
    profile_uuid: str,
    expires_epoch: int,
    expires_beijing: str,
    version: str,
    installed_at: Optional[str] = None,
) -> Dict[str, Any]:
    """记录单台手机最新一次成功安装/续签状态。"""
    state = load_state(state_file)
    now_str = installed_at or now_beijing_str()
    prev = state["devices"].get(udid) or {}
    state["devices"][udid] = {
        **prev,
        "name": dev_name or prev.get("name") or "iPhone",
        "profile_key": profile_key,
        "bundle_id": bundle_id,
        "installed_profile_uuid": profile_uuid,
        "installed_expires_epoch": int(expires_epoch),
        "installed_expires_beijing": expires_beijing,
        "installed_at_beijing": now_str,
        "installed_version": version,
        "last_seen_beijing": now_str,
        "last_error": "",
    }
    save_state(state_file, state)
    return state["devices"][udid]


def parse_whitelist(whitelist_file: str, filter_csv: str = "") -> set:
    """解析设备过滤白名单（命令行 --device 优先级高于 devices.txt）。"""
    allowed = set()
    if filter_csv and filter_csv.strip():
        for part in filter_csv.split(","):
            if part.strip():
                allowed.add(part.strip())
    elif whitelist_file and os.path.isfile(whitelist_file):
        with open(whitelist_file, "r", encoding="utf-8") as f:
            for line in f:
                clean = line.split("#", 1)[0].strip()
                if clean:
                    allowed.add(clean)
    return allowed


def plan_devices(
    devicectl_payload: Optional[Dict[str, Any]],
    state: Dict[str, Any],
    config: Dict[str, Any],
    latest_artifact: Optional[Dict[str, Any]],
    mode: str = "auto",
    force: bool = False,
    allowed_udids: Optional[set] = None,
    local_profiles_by_app_id: Optional[Dict[str, Dict[str, Any]]] = None,
    now_epoch: Optional[int] = None,
) -> Dict[str, Any]:
    """
    核心双触发调度计划：
    1. 版本升级触发：latest_artifact.build_number > 设备已装 build_number
    2. 续签保活触发：设备描述文件剩余小时 <= renew_threshold_hours（默认 96h）或无记录
    3. 强制模式（--force / manual）：所有在线目标设备纳入本轮推送
    """
    now_ts = int(now_epoch if now_epoch is not None else time.time())
    threshold_hours = int(
        config.get("renew_threshold_hours", DEFAULT_RENEW_THRESHOLD_HOURS)
    )
    allowed = allowed_udids or set()
    state_devices = state.get("devices") or {}
    local_profs = local_profiles_by_app_id or {}

    discovered: Dict[str, Dict[str, Any]] = {}
    raw_devices = (
        (devicectl_payload or {}).get("result", {}).get("devices", [])
        if isinstance(devicectl_payload, dict)
        else []
    )
    for dev in raw_devices:
        if not isinstance(dev, dict):
            continue
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        dp = dev.get("deviceProperties") or {}
        if hw.get("reality") != "physical":
            continue
        if hw.get("platform") not in ("iOS", None):
            continue
        udid = str(hw.get("udid") or "").strip()
        if not udid:
            continue
        if conn.get("pairingState") != "paired":
            continue
        if allowed and udid not in allowed:
            continue
        tunnel = str(conn.get("tunnelState") or "unavailable")
        transport = str(conn.get("transportType") or "")
        online = tunnel != "unavailable" and transport in ("localNetwork", "wired")
        discovered[udid] = {
            "udid": udid,
            "name": dp.get("name") or hw.get("marketingName") or "iPhone",
            "model": hw.get("marketingName") or hw.get("productType") or "iOS Device",
            "transport": transport,
            "tunnelState": tunnel,
            "online": online,
        }

    all_udids = list(discovered.keys())
    for extra in list(allowed) + list(state_devices.keys()):
        if allowed and extra not in allowed:
            continue
        if extra not in discovered and extra not in all_udids:
            all_udids.append(extra)

    latest_build = (
        int(latest_artifact["build_number"])
        if latest_artifact and latest_artifact.get("build_number")
        else 0
    )
    latest_ver = str(latest_artifact.get("version") or "") if latest_artifact else ""

    devices_report: List[Dict[str, Any]] = []
    due_online: List[Dict[str, Any]] = []
    due_offline: List[Dict[str, Any]] = []
    ok_list: List[Dict[str, Any]] = []

    for udid in all_udids:
        st = state_devices.get(udid) or {}
        base = discovered.get(
            udid,
            {
                "udid": udid,
                "name": st.get("name") or "已登记iPhone",
                "model": "iOS Device",
                "transport": "",
                "tunnelState": "unavailable",
                "online": False,
            },
        )
        prof_cfg = resolve_device_profile(config, udid)
        exp_epoch = int(st.get("installed_expires_epoch") or 0)
        exp_bj = str(st.get("installed_expires_beijing") or "")
        prof_uuid = str(st.get("installed_profile_uuid") or "")
        installed_ver = str(st.get("installed_version") or "")
        source = "device_state" if exp_epoch > 0 else "none"

        if source == "none":
            lp = local_profs.get(prof_cfg["app_id"]) or {}
            if lp.get("found") and udid in (lp.get("devices") or []):
                source = "local_profile"
                exp_epoch = int(lp["expires_epoch"])
                exp_bj = str(lp.get("expires_beijing") or "")
                prof_uuid = str(lp.get("uuid") or "")

        installed_parsed = parse_version(installed_ver)
        installed_build = installed_parsed["build_number"] if installed_parsed else 0

        rem_sec = exp_epoch - now_ts if exp_epoch > 0 else -999999
        rem_hours = rem_sec // 3600 if exp_epoch > 0 else -999

        version_outdated = latest_build > 0 and latest_build > installed_build
        profile_due = (exp_epoch == 0) or (rem_hours <= threshold_hours)
        reasons: List[str] = []
        if version_outdated:
            old_label = installed_ver or "未知版本"
            reasons.append(f"版本升级 {old_label}→{latest_ver}")
        if exp_epoch == 0:
            reasons.append("首次建立续签记录")
        elif rem_hours <= 0:
            reasons.append(f"证书已过期({abs(rem_hours)}h)")
        elif rem_hours <= threshold_hours:
            reasons.append(f"续签保活(剩余{rem_hours}h≤{threshold_hours}h)")
        if force and not reasons:
            reasons.append("强制重推")

        due = bool(force or version_outdated or profile_due)
        item = {
            **base,
            **prof_cfg,
            "source": source,
            "profile_uuid": prof_uuid,
            "expires_epoch": exp_epoch,
            "expires_beijing": exp_bj,
            "installed_at_beijing": str(st.get("installed_at_beijing") or ""),
            "installed_version": installed_ver,
            "installed_build": installed_build,
            "remaining_sec": rem_sec,
            "remaining_hours": rem_hours,
            "version_outdated": version_outdated,
            "profile_due": profile_due,
            "due": due,
            "reasons": reasons,
        }
        devices_report.append(item)

        if mode == "manual" and force:
            if item["online"]:
                due_online.append(item)
            else:
                due_offline.append(item)
        else:
            if item["due"]:
                if item["online"]:
                    due_online.append(item)
                else:
                    due_offline.append(item)
            else:
                ok_list.append(item)

    # 按签名账号 profile_key 分组，每个账号每轮仅签发 1 次
    groups: Dict[str, List[Dict[str, Any]]] = {}
    for d in due_online:
        groups.setdefault(d["profile_key"], []).append(d)

    return {
        "total": len(devices_report),
        "devices": devices_report,
        "due_online": due_online,
        "due_offline": due_offline,
        "ok_list": ok_list,
        "groups": groups,
    }


def can_reuse_signed_app(
    signed_app_path: str,
    target_udids: List[str],
    expected_build_name: str,
    expected_build_number: str,
    expected_bundle_id: str,
    expected_app_id: str,
    now_epoch: Optional[int] = None,
) -> bool:
    """判断已重签缓存包是否仍新鲜（>6天有效期）、版本号一致且覆盖本轮全部目标设备。"""
    now_ts = int(now_epoch if now_epoch is not None else time.time())
    info_plist_path = os.path.join(signed_app_path, "Info.plist")
    prof_path = os.path.join(signed_app_path, "embedded.mobileprovision")
    if not os.path.isfile(info_plist_path) or not os.path.isfile(prof_path):
        return False
    prof = inspect_profile(expected_app_id, target_file=prof_path)
    if not prof.get("found"):
        return False
    if int(prof["expires_epoch"]) - now_ts < MIN_REUSE_REMAINING_SEC:
        return False
    prov_devices = set(prof.get("devices") or [])
    if not all(u in prov_devices for u in target_udids):
        return False
    try:
        with open(info_plist_path, "rb") as f:
            info = plistlib.load(f)
    except Exception:
        return False
    return (
        info.get("CFBundleIdentifier") == expected_bundle_id
        and str(info.get("CFBundleShortVersionString") or "") == str(expected_build_name)
        and str(info.get("CFBundleVersion") or "") == str(expected_build_number)
    )


def verify_installed_app_payload(
    apps_payload: Dict[str, Any],
    expected_bundle_id: str,
    expected_build_number: str = "",
) -> Tuple[bool, str]:
    """核验 devicectl device info apps --json-output 回读结果（同时校验 Bundle ID 与构建号）。"""
    apps = (apps_payload or {}).get("result", {}).get("apps", [])
    for app in apps:
        if app.get("bundleIdentifier") != expected_bundle_id:
            continue
        actual_ver = str(app.get("version") or "")
        actual_build = str(app.get("bundleVersion") or "")
        if expected_build_number and actual_build and actual_build != str(expected_build_number):
            return False, f"构建号不符：预期 {expected_build_number}，设备实读 {actual_build} ({actual_ver})"
        return True, f"{actual_ver} ({actual_build})"
    return False, f"未在设备上找到 {expected_bundle_id}"


# [AI-ANCHOR: IOS_DIST_SIGN_STUB]
def ensure_sign_stub_project(stub_dir: str) -> str:
    """
    在指定目录生成极简 iOS 签名占位 Xcode 工程（零 Flutter / 零 CocoaPods 依赖）。
    用于让单位 Mac 1~3 秒内调用 xcodebuild -allowProvisioningUpdates 向 Apple 刷新 7 天描述文件。
    """
    xcodeproj = os.path.join(stub_dir, "SignStub.xcodeproj")
    schemes_dir = os.path.join(xcodeproj, "xcshareddata", "xcschemes")
    sources_dir = os.path.join(stub_dir, "Sources")
    os.makedirs(schemes_dir, exist_ok=True)
    os.makedirs(sources_dir, exist_ok=True)

    main_m = os.path.join(sources_dir, "main.m")
    if not os.path.isfile(main_m):
        with open(main_m, "w", encoding="utf-8") as f:
            f.write("int main(int argc, char *argv[]) { return 0; }\n")

    info_plist = os.path.join(sources_dir, "Info.plist")
    if not os.path.isfile(info_plist):
        with open(info_plist, "w", encoding="utf-8") as f:
            f.write(
                """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
    <key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
</dict>
</plist>
"""
            )

    pbxproj = os.path.join(xcodeproj, "project.pbxproj")
    if not os.path.isfile(pbxproj):
        with open(pbxproj, "w", encoding="utf-8") as f:
            f.write(
                """// !$*UTF8*$!
{
\tarchiveVersion = 1;
\tclasses = {
\t};
\tobjectVersion = 54;
\tobjects = {
\t\t110000000000000000000001 /* main.m in Sources */ = {isa = PBXBuildFile; fileRef = 110000000000000000000002 /* main.m */; };
\t\t110000000000000000000002 /* main.m */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.objc; path = Sources/main.m; sourceTree = "<group>"; };
\t\t110000000000000000000003 /* SignStub.app */ = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = SignStub.app; sourceTree = BUILT_PRODUCTS_DIR; };
\t\t110000000000000000000004 /* Frameworks */ = {isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
\t\t110000000000000000000005 /* Main Group */ = {isa = PBXGroup; children = (110000000000000000000002 /* main.m */, 110000000000000000000006 /* Products */); sourceTree = "<group>"; };
\t\t110000000000000000000006 /* Products */ = {isa = PBXGroup; children = (110000000000000000000003 /* SignStub.app */); name = Products; sourceTree = "<group>"; };
\t\t110000000000000000000007 /* SignStub */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = 11000000000000000000000B /* Build configuration list for PBXNativeTarget "SignStub" */;
\t\t\tbuildPhases = (110000000000000000000008 /* Sources */, 110000000000000000000004 /* Frameworks */);
\t\t\tbuildRules = ();
\t\t\tdependencies = ();
\t\t\tname = SignStub;
\t\t\tproductName = SignStub;
\t\t\tproductReference = 110000000000000000000003 /* SignStub.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t};
\t\t110000000000000000000008 /* Sources */ = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (110000000000000000000001 /* main.m in Sources */); runOnlyForDeploymentPostprocessing = 0; };
\t\t110000000000000000000009 /* Project object */ = {
\t\t\tisa = PBXProject;
\t\t\tattributes = {
\t\t\t\tLastUpgradeCheck = 1500;
\t\t\t\tTargetAttributes = {
\t\t\t\t\t110000000000000000000007 = {
\t\t\t\t\t\tProvisioningStyle = Automatic;
\t\t\t\t\t};
\t\t\t\t};
\t\t\t};
\t\t\tbuildConfigurationList = 11000000000000000000000A /* Build configuration list for PBXProject "SignStub" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (en);
\t\t\tmainGroup = 110000000000000000000005 /* Main Group */;
\t\t\tproductRefGroup = 110000000000000000000006 /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (110000000000000000000007 /* SignStub */);
\t\t};
\t\t11000000000000000000000A /* Build configuration list for PBXProject "SignStub" */ = {
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (11000000000000000000000C /* Release */);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t};
\t\t11000000000000000000000B /* Build configuration list for PBXNativeTarget "SignStub" */ = {
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (11000000000000000000000D /* Release */);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t};
\t\t11000000000000000000000C /* Release */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 15.0;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t};
\t\t\tname = Release;
\t\t};
\t\t11000000000000000000000D /* Release */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tINFOPLIST_FILE = Sources/Info.plist;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSUPPORTED_PLATFORMS = iphoneos;
\t\t\t};
\t\t\tname = Release;
\t\t};
\t};
\trootObject = 110000000000000000000009 /* Project object */;
}
"""
            )

    xcscheme = os.path.join(schemes_dir, "SignStub.xcscheme")
    if not os.path.isfile(xcscheme):
        with open(xcscheme, "w", encoding="utf-8") as f:
            f.write(
                """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1500" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "NO" buildForRunning = "YES" buildForProfiling = "NO" buildForArchiving = "YES" buildForAnalyzing = "NO">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "110000000000000000000007" BuildableName = "SignStub.app" BlueprintName = "SignStub" ReferencedContainer = "container:SignStub.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "NO"/>
</Scheme>
"""
            )
    return xcodeproj


# ==============================================================================
# CLI 入口（供 publish_ios_artifact.sh 与 ios_lan_distributor.sh 调用）
# ==============================================================================
def _cli_main(argv: List[str]) -> int:
    parser = argparse.ArgumentParser(description="华云工时 iOS 无线分发共享核心工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_ver = sub.add_parser("pubspec-version")
    p_ver.add_argument("pubspec_path")

    p_cfg = sub.add_parser("load-config")
    p_cfg.add_argument("config_path")
    p_cfg.add_argument("--init", action="store_true")
    p_cfg.add_argument("--team-id", default=DEFAULT_TEAM_ID)
    p_cfg.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID)
    p_cfg.add_argument("--github-repo", default=DEFAULT_GITHUB_REPO)

    p_prof = sub.add_parser("inspect-profile")
    p_prof.add_argument("--app-id", default="")
    p_prof.add_argument("--file", default="")
    p_prof.add_argument("--dirs", nargs="*", default=[])

    p_match = sub.add_parser("match-identity")
    p_match.add_argument("profile_path")
    p_match.add_argument("--preferred-sha1", default="")

    p_ent = sub.add_parser("write-entitlements")
    p_ent.add_argument("profile_path")
    p_ent.add_argument("team_id")
    p_ent.add_argument("bundle_id")
    p_ent.add_argument("out_plist")

    p_rel = sub.add_parser("select-release-asset")
    p_rel.add_argument("release_json_path")
    p_rel.add_argument("--channel", default="stable")

    p_redir = sub.add_parser("asset-from-redirect")
    p_redir.add_argument("repo")
    p_redir.add_argument("location_url")

    p_urls = sub.add_parser("candidate-urls")
    p_urls.add_argument("config_path")
    p_urls.add_argument("original_url")

    p_api = sub.add_parser("api-urls")
    p_api.add_argument("config_path")
    p_api.add_argument("api_url")

    p_inbox = sub.add_parser("scan-inbox")
    p_inbox.add_argument("inbox_dir")

    p_latest = sub.add_parser("latest-artifact")
    p_latest.add_argument("artifacts_dir")

    p_prune = sub.add_parser("prune-artifacts")
    p_prune.add_argument("artifacts_dir")
    p_prune.add_argument("--keep", type=int, default=DEFAULT_KEEP_ARTIFACTS)

    p_plan = sub.add_parser("plan")
    p_plan.add_argument("--devicectl-json", required=True)
    p_plan.add_argument("--state-file", required=True)
    p_plan.add_argument("--config-file", required=True)
    p_plan.add_argument("--artifacts-dir", required=True)
    p_plan.add_argument("--whitelist-file", default="")
    p_plan.add_argument("--filter-csv", default="")
    p_plan.add_argument("--mode", default="auto")
    p_plan.add_argument("--force", action="store_true")
    p_plan.add_argument("--profile-dirs", nargs="*", default=[])

    p_reuse = sub.add_parser("can-reuse")
    p_reuse.add_argument("signed_app")
    p_reuse.add_argument("udids_csv")
    p_reuse.add_argument("build_name")
    p_reuse.add_argument("build_number")
    p_reuse.add_argument("bundle_id")
    p_reuse.add_argument("app_id")

    p_rec = sub.add_parser("record-state")
    p_rec.add_argument("state_file")
    p_rec.add_argument("udid")
    p_rec.add_argument("dev_name")
    p_rec.add_argument("profile_key")
    p_rec.add_argument("bundle_id")
    p_rec.add_argument("profile_uuid")
    p_rec.add_argument("expires_epoch", type=int)
    p_rec.add_argument("expires_beijing")
    p_rec.add_argument("version")

    p_vapp = sub.add_parser("verify-installed")
    p_vapp.add_argument("apps_json_path")
    p_vapp.add_argument("bundle_id")
    p_vapp.add_argument("--build-number", default="")

    p_stub = sub.add_parser("ensure-stub")
    p_stub.add_argument("stub_dir")

    p_sha = sub.add_parser("verify-sha256")
    p_sha.add_argument("file_path")
    p_sha.add_argument("sha256_file")

    args = parser.parse_args(argv)

    if args.cmd == "pubspec-version":
        info = parse_pubspec_version(args.pubspec_path)
        info["zip_name"] = artifact_zip_name(info["raw"])
        print(json.dumps(info, ensure_ascii=False))
        return 0

    if args.cmd == "load-config":
        cfg = load_or_init_config(
            args.config_path,
            team_id=args.team_id,
            bundle_id=args.bundle_id,
            github_repo=args.github_repo,
            create_if_missing=args.init,
        )
        print(json.dumps(cfg, ensure_ascii=False))
        return 0

    if args.cmd == "inspect-profile":
        res = inspect_profile(args.app_id, target_file=args.file, search_dirs=args.dirs)
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.cmd == "match-identity":
        prof = inspect_profile("", target_file=args.profile_path)
        if not prof.get("found"):
            print(json.dumps({"found": False}, ensure_ascii=False))
            return 1
        raw_ids = subprocess.check_output(
            ["security", "find-identity", "-v", "-p", "codesigning"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        identities = parse_codesigning_identities(raw_ids)
        matched = match_signing_identity(
            prof.get("cert_sha1s") or [],
            identities,
            preferred_sha1=args.preferred_sha1,
        )
        if not matched:
            print(json.dumps({"found": False}, ensure_ascii=False))
            return 1
        print(json.dumps({"found": True, **matched}, ensure_ascii=False))
        return 0

    if args.cmd == "write-entitlements":
        res = write_entitlements_from_profile(
            args.profile_path, args.team_id, args.bundle_id, args.out_plist
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.cmd == "select-release-asset":
        with open(args.release_json_path, "r", encoding="utf-8") as f:
            payload = json.load(f)
        res = select_release_ios_asset(payload, channel=args.channel)
        print(json.dumps(res or {"found": False}, ensure_ascii=False))
        return 0

    if args.cmd == "asset-from-redirect":
        res = build_asset_from_redirect_location(args.repo, args.location_url)
        print(json.dumps(res or {"found": False}, ensure_ascii=False))
        return 0

    if args.cmd == "candidate-urls":
        cfg = load_or_init_config(args.config_path)
        urls = build_candidate_urls(
            args.original_url, mirrors=cfg.get("github_download_mirrors") or []
        )
        for u in urls:
            print(u)
        return 0

    if args.cmd == "api-urls":
        cfg = load_or_init_config(args.config_path)
        for u in rewrite_github_api_url(args.api_url, cfg.get("github_api_proxy") or ""):
            print(u)
        return 0

    if args.cmd == "scan-inbox":
        items = scan_inbox_artifacts(args.inbox_dir)
        print(json.dumps(items, ensure_ascii=False))
        return 0

    if args.cmd == "latest-artifact":
        item = find_latest_cached_artifact(args.artifacts_dir)
        print(json.dumps(item or {"found": False}, ensure_ascii=False))
        return 0

    if args.cmd == "prune-artifacts":
        removed = prune_old_artifacts(args.artifacts_dir, keep=args.keep)
        print(json.dumps({"removed": removed}, ensure_ascii=False))
        return 0

    if args.cmd == "plan":
        dev_payload: Dict[str, Any] = {}
        if os.path.isfile(args.devicectl_json):
            try:
                with open(args.devicectl_json, "r", encoding="utf-8") as f:
                    dev_payload = json.load(f)
            except Exception:
                dev_payload = {}
        cfg = load_or_init_config(args.config_file)
        st = load_state(args.state_file)
        latest = find_latest_cached_artifact(args.artifacts_dir)
        allowed = parse_whitelist(args.whitelist_file, args.filter_csv)
        local_profs: Dict[str, Dict[str, Any]] = {}
        for p in (cfg.get("profiles") or {}).values():
            app_id = f"{p.get('team_id', DEFAULT_TEAM_ID)}.{p.get('bundle_id', DEFAULT_BUNDLE_ID)}"
            if app_id not in local_profs:
                local_profs[app_id] = inspect_profile(app_id, search_dirs=args.profile_dirs)
        plan = plan_devices(
            dev_payload,
            st,
            cfg,
            latest,
            mode=args.mode,
            force=args.force,
            allowed_udids=allowed,
            local_profiles_by_app_id=local_profs,
        )
        print(json.dumps(plan, ensure_ascii=False))
        return 0

    if args.cmd == "can-reuse":
        udids = [u.strip() for u in args.udids_csv.split(",") if u.strip()]
        ok = can_reuse_signed_app(
            args.signed_app,
            udids,
            args.build_name,
            args.build_number,
            args.bundle_id,
            args.app_id,
        )
        print("1" if ok else "0")
        return 0

    if args.cmd == "record-state":
        rec = record_device_state(
            args.state_file,
            args.udid,
            args.dev_name,
            args.profile_key,
            args.bundle_id,
            args.profile_uuid,
            args.expires_epoch,
            args.expires_beijing,
            args.version,
        )
        print(json.dumps(rec, ensure_ascii=False))
        return 0

    if args.cmd == "verify-installed":
        with open(args.apps_json_path, "r", encoding="utf-8") as f:
            payload = json.load(f)
        ok, detail = verify_installed_app_payload(
            payload, args.bundle_id, expected_build_number=args.build_number
        )
        print(detail)
        return 0 if ok else 1

    if args.cmd == "ensure-stub":
        proj = ensure_sign_stub_project(args.stub_dir)
        print(proj)
        return 0

    if args.cmd == "verify-sha256":
        with open(args.sha256_file, "r", encoding="utf-8") as f:
            expected = parse_sha256_text(f.read())
        if not expected or not verify_file_sha256(args.file_path, expected):
            return 1
        print(expected)
        return 0

    return 1


if __name__ == "__main__":
    sys.exit(_cli_main(sys.argv[1:]))
