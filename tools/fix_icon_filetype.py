#!/usr/bin/env python3
"""修正 XcodeGen 生成的 .icon 文件类型。

XcodeGen 2.x 把 Icon Composer 文档写成旧的 wrapper.icon UTI，
Xcode 26 需要 folder.iconcomposer.icon 才能编译成液态玻璃图标。
由 project.yml 的 options.postGenCommand 在 generate 后调用。
"""
from pathlib import Path
import sys

PROJECT = Path("SLtool.xcodeproj/project.pbxproj")
OLD = "lastKnownFileType = wrapper.icon;"
NEW = "lastKnownFileType = folder.iconcomposer.icon;"

if not PROJECT.exists():
    print("[icon-type] project not generated yet, skip")
    sys.exit(0)

text = PROJECT.read_text(encoding="utf-8")
count = text.count(OLD)
if count:
    PROJECT.write_text(text.replace(OLD, NEW), encoding="utf-8")
print(f"[icon-type] fixed {count} .icon file reference(s) -> {NEW}")
