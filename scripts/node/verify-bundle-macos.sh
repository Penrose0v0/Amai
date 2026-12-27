#!/usr/bin/env bash
#
# 检查 scripts/node/bundle-macos.sh 打出的 .app 完整、可分发，并且能原地接替 scripts/bundle.sh 打出的同一变体：
#   - Info.plist 的每一个键、图标、各语言的说明文字与现有应用的相同；
#   - 包里只有该有的文件；三个程序是 arm64、最低系统版本与 Info.plist 一致，只链接系统的库，没有 rpath，也没有构建机器的路径；
#   - 编进去的是真正的界面，不是外壳的测试页面；第三方许可在；
#   - 签名完整。给出 --like 时，签名的指定要求（系统授权、钥匙串条目靠它认应用）与那一份逐字相同；
#   - amai-hub、amai-mcp 的版本与联通，amai-agent 能启动（scripts/node/check-programs.mjs）。
# 只在临时目录里启动 amai-hub、amai-mcp 与 amai-agent，不启动应用本身。
#
# 用法：
#   scripts/node/verify-bundle-macos.sh <App> [--like <现有的 App>] [--debug] [--without-agent]
#       --without-agent   打包时没有给出 AMAI_AGENT_SOURCE：能用，但不能发布
#       --debug   开发构建：二进制里有构建机器的路径，不算失败
#
set -euo pipefail

APP="${1:?usage: verify-bundle-macos.sh <App> [--like <App>] [--debug] [--without-agent]}"
shift
LIKE="" DEBUG=0 PROGRAMS=(amai-agent amai-hub amai-mcp)
while [ $# -gt 0 ]; do
    case "$1" in
        --like) LIKE="$2"; shift 2 ;;
        --debug) DEBUG=1; shift ;;
        --without-agent) PROGRAMS=(amai-hub amai-mcp); shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done
APP="$(cd "${APP}" && pwd)"
[ -z "${LIKE}" ] || LIKE="$(cd "${LIKE}" && pwd)"
cd "$(dirname "$0")/../.."

MACOS="${APP}/Contents/MacOS"
RES="${APP}/Contents/Resources"
SWIFT="src/node/macos/Resources"
failures=0
ok()   { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; failures=$((failures + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got \"$2\", expected \"$3\""; fi; }

echo "→ verifying ${APP}"
VERSION="$(sed -nE 's/^version = "([^"]+)"$/\1/p' src/node/Cargo.toml | head -1)"

# Info.plist：与现有应用的同一变体逐键相同。Swift 版还在仓库里时，从它的 Info.plist 推出应有的内容。
json() { plutil -convert json -o - "$1"; }
REFERENCE="${SWIFT}/Info.plist"
[ -f "${REFERENCE}" ] || REFERENCE=src/node/app/bundle/macos/Info.plist
if node - "$(json "${APP}/Contents/Info.plist")" "$(json "${REFERENCE}")" "${VERSION}" <<'JS'
const [found, reference] = process.argv.slice(2, 4).map((text) => JSON.parse(text))
const expected = { ...reference, CFBundleShortVersionString: process.argv[4] }
const variant = found.AmaiInstanceVariant
if (variant !== undefined) {
  const name = variant === 'dev' ? 'Amai Dev' : `Amai Test ${variant.replace(/^test-/, '')}`
  Object.assign(expected, { AmaiInstanceVariant: variant, CFBundleIdentifier: `com.amai.app.${variant}`, CFBundleName: name, CFBundleDisplayName: name })
}
const different = [...new Set([...Object.keys(found), ...Object.keys(expected)])]
  .filter((key) => JSON.stringify(found[key]) !== JSON.stringify(expected[key]))
for (const key of different) console.log(`    ${key}: ${JSON.stringify(found[key])}, expected ${JSON.stringify(expected[key])}`)
process.exit(different.length > 0 ? 1 : 0)
JS
then ok "Info.plist: $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP}/Contents/Info.plist") ${VERSION}, same keys as the existing app"
else fail "Info.plist differs from the existing app's"; fi

for lang in zh-Hans en ja; do
    strings="${RES}/${lang}.lproj/InfoPlist.strings"
    if ! plutil -lint -s "${strings}" 2>/dev/null; then fail "missing or broken ${lang}.lproj/InfoPlist.strings"; continue; fi
    if [ -d "${SWIFT}" ] && ! cmp -s "${strings}" "${SWIFT}/InfoPlist/${lang}.lproj/InfoPlist.strings"; then
        fail "${lang}.lproj/InfoPlist.strings differs from the existing app's"
    else ok "${lang}.lproj"; fi
done
if [ -d "${SWIFT}" ]; then cmp -s "${RES}/AppIcon.icns" "${SWIFT}/AppIcon.icns" && ok "same icon" || fail "the icon differs from the existing app's"; fi

# 只有这些：旧的推理程序、测试程序或随手放进去的东西都会在这里露出来。
listing() { (cd "$1" && find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'); }
check "Contents" "$(listing "${APP}/Contents")" "Info.plist MacOS Resources _CodeSignature"
check "Contents/MacOS" "$(listing "${MACOS}")" "Amai ${PROGRAMS[*]}"
check "Contents/Resources" "$(listing "${RES}")" "AppIcon.icns ThirdPartyLicenses.txt en.lproj ja.lproj zh-Hans.lproj"

MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "${APP}/Contents/Info.plist")"
for exe in Amai "${PROGRAMS[@]}"; do
    program="${MACOS}/${exe}"
    [ -x "${program}" ] || { fail "missing executable ${exe}"; continue; }
    check "${exe} architecture" "$(lipo -archs "${program}")" arm64
    # Go 的程序由 Go 链接，最低版本由 Go 决定，只要不高于应用自己的。
    minos="$(vtool -show-build "${program}" | awk '$1 == "minos" {print $2}')"
    if [ "$(printf '%s\n%s\n' "${minos}" "${MINIMUM}" | sort -V | tail -1)" = "${MINIMUM}" ]; then
        [ "${exe}" = amai-hub ] || [ "${exe}" = amai-agent ] || [ "${minos}" = "${MINIMUM}" ] && ok "${exe} runs on macOS ${minos} and later" || fail "${exe} is built for macOS ${minos}, not ${MINIMUM}"
    else fail "${exe} needs macOS ${minos}, the app claims ${MINIMUM}"; fi
    outside="$(otool -L "${program}" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)' || true)"
    [ -z "${outside}" ] && ok "${exe} links only system libraries" || fail "${exe} links ${outside}"
    rpaths="$(otool -l "${program}" | awk '/LC_RPATH/{getline;getline;print $2}')"
    [ -z "${rpaths}" ] && ok "${exe} has no rpath" || fail "${exe} has rpaths: ${rpaths}"
    leaked="$(LC_ALL=C grep -aoE '/Users/[A-Za-z0-9._-]+/' "${program}" | LC_ALL=C sort -u | head -3 | tr '\n' ' ' || true)"
    if [ -z "${leaked}" ]; then ok "${exe} contains no local paths"
    elif [ "${DEBUG}" = 1 ]; then echo "  · ${exe} contains local paths (debug build)"
    else fail "${exe} contains local paths: ${leaked}"; fi
done

# 界面：dist 里的每个文件都编进了程序（Tauri 以路径为键），没有外壳的测试页面。
if [ -f src/node/ui/dist/index.html ]; then
    missing=0
    while IFS= read -r file; do
        LC_ALL=C grep -aqF "/${file}" "${MACOS}/Amai" || { missing=$((missing + 1)); echo "    not embedded: ${file}"; }
    done < <(cd src/node/ui/dist && find . -type f | sed 's|^\./||')
    [ "${missing}" = 0 ] && ok "the interface in src/node/ui/dist is embedded" || fail "${missing} interface files are not embedded"
else fail "src/node/ui/dist is missing: cannot tell whether the interface is embedded"; fi
LC_ALL=C grep -aqF "/demo.js" "${MACOS}/Amai" && fail "the shell's test pages are embedded" || ok "no test pages"

for name in "tauri 2" "react 19" "modernc.org/sqlite" "The Rust standard library" "The Go standard library"; do
    grep -qF "${name}" "${RES}/ThirdPartyLicenses.txt" || fail "ThirdPartyLicenses.txt does not mention ${name}"
done
ok "third-party licenses: $(grep -cE '^    .+ — https?://' "${RES}/ThirdPartyLicenses.txt") packages"

requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^designated => //p'; }
if codesign --verify --strict --deep "${APP}" 2>/dev/null; then
    ok "code signature: $(codesign -dvv "${APP}" 2>&1 | awk -F= '/^Authority=/{print $2; exit}' | sed -E 's/: .*/: …/')"
else fail "code signature invalid"; fi
for exe in "${PROGRAMS[@]}"; do
    codesign --verify --strict "${MACOS}/${exe}" 2>/dev/null && ok "${exe} signed" || fail "${exe} signature invalid"
done
if [ -n "${LIKE}" ]; then
    [ "$(requirement "${APP}")" = "$(requirement "${LIKE}")" ] && ok "same designated requirement as ${LIKE##*/}: permissions carry over" \
        || fail "the designated requirement differs from ${LIKE}: the system will ask for its permissions again"
    for exe in "${PROGRAMS[@]}"; do
        if [ ! -f "${LIKE}/Contents/MacOS/${exe}" ]; then echo "  · ${LIKE##*/} is older and has no ${exe} to compare with"
        elif [ "$(requirement "${MACOS}/${exe}")" = "$(requirement "${LIKE}/Contents/MacOS/${exe}")" ]; then ok "same designated requirement for ${exe}"
        else fail "the designated requirement of ${exe} differs: keychain items will ask again"; fi
    done
fi

node scripts/node/check-programs.mjs "${MACOS}" "${VERSION}" </dev/null || failures=$((failures + 1))

if [ "${failures}" -gt 0 ]; then echo "✗ ${failures} check(s) failed"; exit 1; fi
echo "✓ bundle looks complete"
