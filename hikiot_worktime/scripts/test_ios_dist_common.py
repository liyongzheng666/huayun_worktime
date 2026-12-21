#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ios_dist_common.py 单元测试（覆盖版本比较、双触发决策、多账号池、镜像与本地收件箱校验）。"""

import json
import os
import plistlib
import tempfile
import unittest

import ios_dist_common as dist


class IosDistCommonTest(unittest.TestCase):
    def test_parse_version_handles_crlf_and_prefix(self):
        parsed = dist.parse_version("v2.14.1+35\r\n")
        self.assertEqual(
            parsed,
            {
                "raw": "2.14.1+35",
                "tag": "v2.14.1+35",
                "build_name": "2.14.1",
                "build_number": 35,
            },
        )
        self.assertIsNone(dist.parse_version("2.14.1"))
        self.assertEqual(
            dist.artifact_zip_name("2.14.1+35"),
            "huayun-worktime-v2.14.1+35-ios-unsigned.zip",
        )

    def test_select_release_asset_stable_ignores_apk_and_prerelease(self):
        releases = [
            {
                "tag_name": "v2.15.0+36-ios",
                "draft": False,
                "prerelease": True,
                "assets": [
                    {
                        "name": "huayun-worktime-v2.15.0+36-ios-unsigned.zip",
                        "browser_download_url": "https://github.com/u/r/releases/download/v2.15.0+36-ios/huayun-worktime-v2.15.0+36-ios-unsigned.zip",
                        "size": 1000,
                    },
                    {
                        "name": "huayun-worktime-v2.15.0+36-ios-unsigned.zip.sha256",
                        "browser_download_url": "https://github.com/u/r/releases/download/v2.15.0+36-ios/huayun-worktime-v2.15.0+36-ios-unsigned.zip.sha256",
                        "size": 100,
                    },
                ],
            },
            {
                "tag_name": "v2.14.1+35",
                "draft": False,
                "prerelease": False,
                "assets": [
                    {
                        "name": "huayun-worktime-v2.14.1+35.apk",
                        "browser_download_url": "https://github.com/u/r/releases/download/v2.14.1+35/huayun-worktime-v2.14.1+35.apk",
                    },
                    {
                        "name": "huayun-worktime-v2.14.1+35-ios-unsigned.zip",
                        "browser_download_url": "https://github.com/u/r/releases/download/v2.14.1+35/huayun-worktime-v2.14.1+35-ios-unsigned.zip",
                        "size": 2048,
                    },
                    {
                        "name": "huayun-worktime-v2.14.1+35-ios-unsigned.zip.sha256",
                        "browser_download_url": "https://github.com/u/r/releases/download/v2.14.1+35/huayun-worktime-v2.14.1+35-ios-unsigned.zip.sha256",
                        "size": 128,
                    },
                ],
            },
        ]

        stable = dist.select_release_ios_asset(releases, channel="stable")
        self.assertIsNotNone(stable)
        self.assertEqual(stable["version"], "2.14.1+35")
        self.assertEqual(stable["build_number"], 35)

        preview = dist.select_release_ios_asset(releases, channel="prerelease")
        self.assertIsNotNone(preview)
        self.assertEqual(preview["version"], "2.15.0+36")
        self.assertTrue(preview["prerelease"])

    def test_select_release_asset_rejects_missing_sha256_or_tag_mismatch(self):
        bad_no_sha = {
            "tag_name": "v2.14.1+35",
            "assets": [
                {
                    "name": "huayun-worktime-v2.14.1+35-ios-unsigned.zip",
                    "browser_download_url": "https://github.com/a/b/x.zip",
                }
            ],
        }
        self.assertIsNone(dist.select_release_ios_asset(bad_no_sha, channel="stable"))

        bad_tag = {
            "tag_name": "v2.14.0+34",
            "assets": [
                {
                    "name": "huayun-worktime-v2.14.1+35-ios-unsigned.zip",
                    "browser_download_url": "https://github.com/a/b/x.zip",
                },
                {
                    "name": "huayun-worktime-v2.14.1+35-ios-unsigned.zip.sha256",
                    "browser_download_url": "https://github.com/a/b/x.zip.sha256",
                },
            ],
        }
        self.assertIsNone(dist.select_release_ios_asset(bad_tag, channel="stable"))

    def test_candidate_urls_with_mirrors_and_direct_fallback(self):
        origin = "https://github.com/liyongzheng666/huayun_worktime/releases/download/v2.14.1+35/a.zip"
        urls = dist.build_candidate_urls(
            origin,
            mirrors=["https://gh-proxy.com", "https://mirror.corp/get?u={url}"],
        )
        self.assertEqual(
            urls,
            [
                f"https://gh-proxy.com/{origin}",
                f"https://mirror.corp/get?u={origin}",
                origin,
            ],
        )

    def test_scan_inbox_validates_sha256_and_orders_descending(self):
        with tempfile.TemporaryDirectory() as tmp:
            z1 = os.path.join(tmp, "huayun-worktime-v2.14.1+35-ios-unsigned.zip")
            with open(z1, "wb") as f:
                f.write(b"fake-zip-35")
            sha1 = dist.compute_file_sha256(z1)
            with open(z1 + ".sha256", "w", encoding="utf-8") as f:
                f.write(f"{sha1}  huayun-worktime-v2.14.1+35-ios-unsigned.zip\n")

            z2 = os.path.join(tmp, "huayun-worktime-v2.14.2+36-ios-unsigned.zip")
            with open(z2, "wb") as f:
                f.write(b"fake-zip-36")
            with open(z2 + ".sha256", "w", encoding="utf-8") as f:
                f.write("0" * 64 + "  corrupted.zip\n")

            items = dist.scan_inbox_artifacts(tmp)
            self.assertEqual(len(items), 1)
            self.assertEqual(items[0]["build_number"], 35)

    def test_dual_trigger_planner_and_multi_account_pool_grouping(self):
        now = 1_800_000_000
        config = dist.default_config()
        config["profiles"]["pool_b"] = {
            "team_id": "TEAMBBBBBB",
            "bundle_id": "com.hikiot.worktime.poolb",
            "cert_sha1": "",
        }
        config["device_profiles"] = {"UDID-3": "pool_b"}

        devicectl = {
            "result": {
                "devices": [
                    {
                        "hardwareProperties": {
                            "reality": "physical",
                            "platform": "iOS",
                            "udid": "UDID-1",
                            "marketingName": "iPhone 18 Pro Max",
                        },
                        "connectionProperties": {
                            "pairingState": "paired",
                            "tunnelState": "connected",
                            "transportType": "localNetwork",
                        },
                        "deviceProperties": {"name": "设备A-需升级"},
                    },
                    {
                        "hardwareProperties": {
                            "reality": "physical",
                            "platform": "iOS",
                            "udid": "UDID-2",
                            "marketingName": "iPhone 16",
                        },
                        "connectionProperties": {
                            "pairingState": "paired",
                            "tunnelState": "connected",
                            "transportType": "localNetwork",
                        },
                        "deviceProperties": {"name": "设备B-正常跳过"},
                    },
                    {
                        "hardwareProperties": {
                            "reality": "physical",
                            "platform": "iOS",
                            "udid": "UDID-3",
                            "marketingName": "iPhone 17",
                        },
                        "connectionProperties": {
                            "pairingState": "paired",
                            "tunnelState": "connected",
                            "transportType": "localNetwork",
                        },
                        "deviceProperties": {"name": "设备C-池B待续签"},
                    },
                    {
                        "hardwareProperties": {
                            "reality": "physical",
                            "platform": "iOS",
                            "udid": "UDID-4",
                            "marketingName": "iPhone 15",
                        },
                        "connectionProperties": {
                            "pairingState": "paired",
                            "tunnelState": "unavailable",
                            "transportType": "",
                        },
                        "deviceProperties": {"name": "设备D-离线待升级"},
                    },
                ]
            }
        }

        state = {
            "devices": {
                # 证书还剩 150h，但版本落后 34 < 35 → 应触发版本升级
                "UDID-1": {
                    "installed_version": "2.14.0+34",
                    "installed_expires_epoch": now + 150 * 3600,
                    "installed_expires_beijing": "2026-12-28 10:00:00",
                },
                # 已装最新 35 且剩余 150h > 96h → 跳过
                "UDID-2": {
                    "installed_version": "2.14.1+35",
                    "installed_expires_epoch": now + 150 * 3600,
                    "installed_expires_beijing": "2026-12-28 10:00:00",
                },
                # 已装最新 35 但剩余 70h <= 96h → 触发续签保活，且归入 pool_b 组
                "UDID-3": {
                    "installed_version": "2.14.1+35",
                    "installed_expires_epoch": now + 70 * 3600,
                    "installed_expires_beijing": "2026-12-24 10:00:00",
                },
                # 版本落后 34 且当前离线 → 进入 due_offline
                "UDID-4": {
                    "installed_version": "2.14.0+34",
                    "installed_expires_epoch": now + 150 * 3600,
                },
            }
        }
        latest_artifact = {
            "version": "2.14.1+35",
            "build_name": "2.14.1",
            "build_number": 35,
        }

        plan = dist.plan_devices(
            devicectl,
            state,
            config,
            latest_artifact,
            mode="auto",
            now_epoch=now,
        )
        self.assertEqual([d["udid"] for d in plan["due_online"]], ["UDID-1", "UDID-3"])
        self.assertEqual([d["udid"] for d in plan["due_offline"]], ["UDID-4"])
        self.assertEqual([d["udid"] for d in plan["ok_list"]], ["UDID-2"])
        self.assertIn("default", plan["groups"])
        self.assertIn("pool_b", plan["groups"])
        self.assertEqual(plan["groups"]["pool_b"][0]["team_id"], "TEAMBBBBBB")
        self.assertTrue(any("版本升级" in r for r in plan["groups"]["default"][0]["reasons"]))
        self.assertTrue(any("续签保活" in r for r in plan["groups"]["pool_b"][0]["reasons"]))

    def test_match_signing_identity_disambiguates_multiple_certs(self):
        identities = dist.parse_codesigning_identities(
            '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: userA@a.com (AAA)"\n'
            '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Apple Development: userB@b.com (BBB)"\n'
        )
        matched = dist.match_signing_identity(
            ["BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"], identities
        )
        self.assertIsNotNone(matched)
        self.assertEqual(matched["sha1"], "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB")

    def test_verify_installed_app_payload_checks_bundle_and_build(self):
        payload = {
            "result": {
                "apps": [
                    {
                        "bundleIdentifier": "com.hikiot.worktime.todaypreview",
                        "version": "2.14.1",
                        "bundleVersion": "35",
                    }
                ]
            }
        }
        ok, _ = dist.verify_installed_app_payload(
            payload, "com.hikiot.worktime.todaypreview", "35"
        )
        self.assertTrue(ok)
        ok_bad, msg = dist.verify_installed_app_payload(
            payload, "com.hikiot.worktime.todaypreview", "36"
        )
        self.assertFalse(ok_bad)
        self.assertIn("构建号不符", msg)

    def test_build_asset_from_redirect_location_handles_encoded_plus(self):
        res = dist.build_asset_from_redirect_location(
            "liyongzheng666/huayun_worktime",
            "https://github.com/liyongzheng666/huayun_worktime/releases/tag/v2.14.1%2B35",
        )
        self.assertIsNotNone(res)
        self.assertEqual(res["version"], "2.14.1+35")
        self.assertEqual(res["build_number"], 35)
        self.assertEqual(res["zip_name"], "huayun-worktime-v2.14.1+35-ios-unsigned.zip")
        self.assertIn("v2.14.1%2B35", res["zip_url"])
        self.assertIsNone(
            dist.build_asset_from_redirect_location(
                "liyongzheng666/huayun_worktime",
                "https://github.com/liyongzheng666/huayun_worktime/releases",
            )
        )

    def test_prune_old_artifacts_keeps_latest_n(self):
        with tempfile.TemporaryDirectory() as tmp:
            for b in (32, 33, 34, 35):
                d = os.path.join(tmp, f"v2.14.0+{b}", "Runner.app")
                os.makedirs(d, exist_ok=True)
                with open(os.path.join(d, "Info.plist"), "wb") as f:
                    plistlib.dump({"CFBundleVersion": str(b)}, f)
            removed = dist.prune_old_artifacts(tmp, keep=2)
            self.assertEqual(len(removed), 2)
            latest = dist.find_latest_cached_artifact(tmp)
            self.assertEqual(latest["build_number"], 35)


if __name__ == "__main__":
    unittest.main()
