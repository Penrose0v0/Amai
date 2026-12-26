#!/usr/bin/env bash
#
# 设置发布版本号。Swift 版、跨平台 Node 与 Hub 用同一个：
#   - src/node/macos/Resources/Info.plist 的 CFBundleShortVersionString（Swift 版；Hub 由构建脚本照它写入）；
#   - src/node/Cargo.toml 的 workspace.package.version，与 Cargo.lock 里工作区的各个包（跨平台 Node；它带的 Hub 与界面照它写入）；
#   - 两份 Info.plist 的 CFBundleVersion（构建号）加 1。
# 只改这几行，不重排文件。
#
# 用法：
#   ./scripts/set-version.sh 0.2.0
#
set -euo pipefail

cd "$(dirname "$0")/.."

NEW="${1:?usage: set-version.sh X.Y.Z}"
if ! [[ "${NEW}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "✗ version must be X.Y.Z" >&2
    exit 1
fi

python3 - "${NEW}" <<'PYTHON'
import pathlib, re, sys

version = sys.argv[1]
SWIFT, NODE = "src/node/macos/Resources/Info.plist", "src/node/app/bundle/macos/Info.plist"
MANIFEST, LOCK = "src/node/Cargo.toml", "src/node/Cargo.lock"
files = {path: pathlib.Path(path).read_text() for path in (SWIFT, NODE, MANIFEST, LOCK)}


def key(name):
    return rf"(<key>{name}</key>\s*<string>)([^<]*)(</string>)"


def replace(path, pattern, value, is_repeated=False):
    files[path], count = re.subn(pattern, rf"\g<1>{value}\g<3>", files[path])
    assert count == 1 or is_repeated and count > 1, f"{path}: {count} places for {pattern}"


SHORT, BUILD = key("CFBundleShortVersionString"), key("CFBundleVersion")
before, build = (re.search(pattern, files[SWIFT])[2] for pattern in (SHORT, BUILD))
next_build = int(build) + 1
replace(SWIFT, SHORT, version)
for path in (SWIFT, NODE):
    replace(path, BUILD, next_build)
replace(MANIFEST, r'(\[workspace\.package\]\nversion = ")([^"]+)(")', version)
# 工作区自己的包没有 source 这一行。
replace(LOCK, r'(\[\[package\]\]\nname = "amai-[a-z-]+"\nversion = ")([^"]+)("\n(?!source))', version, is_repeated=True)

# 全部对得上之后才写。
for path, text in files.items():
    pathlib.Path(path).write_text(text)
print(f"✓ {before} ({build}) → {version} ({next_build})")
PYTHON

plutil -lint src/node/macos/Resources/Info.plist src/node/app/bundle/macos/Info.plist >/dev/null
