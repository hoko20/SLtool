#!/usr/bin/env python3
"""对比 SLtool 与上游 LiveContainer 多任务关键路径的 API 使用。

用法:
    python tools/compare_upstream.py [上游 MultitaskSupport 目录]

默认上游路径: tools/upstream_reference/ （已固化的上游文件 + 许可证）
若提供参数，则指向解压后的 LiveContainerSwiftUI/MultitaskSupport/ 目录。

输出:
    每个关键 API 在上游与 SLtool 两边的出现次数，以及"存在性"差异标记 (<<<)。
    存在性差异不代表 bug —— 启动/宿主集成等架构差异是预期的，见配套文档。
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

UP_DEFAULT = os.path.join(HERE, "upstream_reference")
UP = sys.argv[1] if len(sys.argv) > 1 else UP_DEFAULT

PAIRS = [
    ("AppScene",
     "AppSceneViewController.m",
     "SLtool/Core/ContainerRuntime/SLAppSceneViewController.m"),
    ("Decorated",
     "DecoratedAppSceneViewController.m",
     "SLtool/Core/ContainerRuntime/SLDecoratedAppSceneViewController.m"),
]

KEYS = [
    "foreground", "deactivationReasons", "createSceneWithDefinition",
    "configureParameters", "updateSettingsWithBlock",
    "updateClientSettingsWithBlock", "_registerSettingsDiffActionArray",
    "getpgid", "beginExtensionRequest", "handleForPredicate",
    "registerProcessForAuditToken", "invalidate", "deactivate",
    "destroyScene", "addChildViewController", "hostDidBecomeActive",
]


def features(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    return {k: len(re.findall(re.escape(k), text)) for k in KEYS}


def main():
    print("upstream dir:", UP)
    print()
    for name, upstream_file, sltool_rel in PAIRS:
        up_path = os.path.join(UP, upstream_file)
        sl_path = os.path.join(ROOT, sltool_rel)
        for p in (up_path, sl_path):
            if not os.path.isfile(p):
                print("missing:", p)
                return 1
        up, sl = features(up_path), features(sl_path)
        print("=== %s ===" % name)
        print("  %-34s %9s %9s" % ("key", "upstream", "SLtool"))
        for k in KEYS:
            diff = "" if (up[k] > 0) == (sl[k] > 0) else "  <<<"
            print("  %-34s %9d %9d%s" % (k, up[k], sl[k], diff))
        print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
