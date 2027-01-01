#!/usr/bin/env bash
#
# 测试入口（AGENTS.md §8.1）。只把命令与参数固定下来，不做测试管理。
#
#   scripts/test.sh                全量：Swift 全部测试 + Go（vet、-race、两个构建标签）。一项功能或重构完成后、合并之前跑一次
#   scripts/test.sh swift [过滤]   Swift：给过滤（`swift test --filter` 的正则，如 AmaiSealingTests、HubReadySync）只跑相关的测试
#   scripts/test.sh go [包 …]      Go：给包（如 ./internal/toolloop/...）只跑这些包，不给是全部包
#   scripts/test.sh rust [参数 …]  跨平台 Node 的 Rust：契约描述符是否过期、clippy、测试；参数原样给 cargo test（如 -p amai-node-core rules::）
#   scripts/test.sh ui             跨平台 Node 的界面：类型检查、lint、单元测试，界面与外壳的译文是否过期
#
# 跨平台 Node（src/node/{contract,core,platform,app,ui}）替代 Swift 版之前，rust 与 ui 不在全量里，改动它们时单独跑。
#
# 不重复的约定：
#   - Go 只跑 -race：它已经包含普通的测试，不再另跑一遍不带 -race 的；
#   - 构建标签 amai_testcontrol / amai_faultinject 只改变用到它们的包（现在是 src/hub 的 cmd/amai-hub、internal/testcontrol 与 internal/assistant），
#     带标签的一轮只跑这些包，不把全部包再跑两遍；
#   - Swift 先编译一次（含测试），再 `--skip-build` 运行。
#
# Benchmark、界面走查、打包与安装检查不在这里：它们只在相关变更或发布验收时手动执行（AGENTS.md §8.1）。
#
# 环境：AMAI_SWIFT_FLAGS 覆盖 Swift 的构建参数（缺省 `--build-system native`）；AMAI_HUB_BIN 是 rust 的集成测试用的 amai-hub，
# 没有设置时用 go 现构建一个，构建不了时这些测试自己跳过并说明。
#
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

# 起真实 Hub 的 Swift 测试要用 go 构建 amai-hub。
command -v go >/dev/null 2>&1 || PATH="${HOME}/go/bin:${PATH}"
read -r -a SWIFT_FLAGS <<< "${AMAI_SWIFT_FLAGS:---build-system native}"
# Swift 包在 src/node/macos，构建产物放在仓库根目录的 .build（与 bundle.sh 相同）。
SWIFT_FLAGS=(--package-path src/node/macos --scratch-path .build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"})

swift_tests() {
    echo "→ swift build --build-tests"
    swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --build-tests
    if [ -n "${1:-}" ]; then
        echo "→ swift test --filter $1"
        swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --skip-build --filter "$1"
    else
        echo "→ swift test (all)"
        swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --skip-build
    fi
}

# 用到某个构建标签的包：源文件的 //go:build 约束里出现这个标签（含取反）。
tagged_packages() {
    # go 要以 ./ 开头的相对路径（否则当作导入路径）；不同的 grep 输出的路径有的带 ./、有的不带。
    grep -rlE --include='*.go' "^//go:build .*\\b$1\\b" . | xargs -n1 dirname | sed 's|^\./||; s|^|./|' | sort -u
}

go_tests() {
    cd "${ROOT}/src/hub"
    local packages=("$@")
    [ ${#packages[@]} -eq 0 ] && packages=(./...)
    echo "→ go vet ${packages[*]}"
    go vet "${packages[@]}"
    echo "→ go test -race ${packages[*]}"
    # store 单独约 9 分钟，缺省的 10 分钟上限在机器有负载时不够。
    go test -race -timeout 20m "${packages[@]}"
    # 只在跑全部包时补带标签的一轮；只跑某几个包时，它们用到标签的话自己加 -tags。
    if [ "${packages[*]}" = "./..." ]; then
        local tag tagged
        for tag in amai_testcontrol amai_faultinject; do
            tagged="$(tagged_packages "${tag}" | tr '\n' ' ')"
            [ -z "${tagged}" ] && continue
            echo "→ go vet / test -race -tags ${tag} ${tagged}"
            # shellcheck disable=SC2086 # 包名里没有空白
            go vet -tags "${tag}" ${tagged}
            # shellcheck disable=SC2086
            go test -race -tags "${tag}" ${tagged}
        done
    fi
    cd "${ROOT}"
}

rust_tests() {
    echo "→ generate-node-protos.sh --check"
    scripts/generate-node-protos.sh --check
    if [ -z "${AMAI_HUB_BIN:-}" ] && command -v go >/dev/null 2>&1; then
        mkdir -p .build
        echo "→ go build amai-hub"
        (cd src/hub && go build -o "${ROOT}/.build/amai-hub-for-node-tests" ./cmd/amai-hub)
        export AMAI_HUB_BIN="${ROOT}/.build/amai-hub-for-node-tests"
    fi
    cd "${ROOT}/src/node"
    # 外壳不在缺省的成员里，要明确带上；它的 demo 是在真机上检查窗口、托盘与面板的程序，这里只编译。
    echo "→ cargo clippy"
    cargo clippy --workspace --all-targets -- -D warnings
    cargo clippy -p amai-node-app --all-targets --features demo -- -D warnings
    [ $# -eq 0 ] && set -- --workspace
    echo "→ cargo test $*"
    cargo test "$@"
    cd "${ROOT}"
}

ui_tests() {
    cd "${ROOT}/src/node/ui"
    [ -d node_modules ] || npm ci
    echo "→ npm run typecheck / lint / test"
    npm run typecheck
    npm run lint
    npm test
    cd "${ROOT}"
    echo "→ export-shell-strings.mjs --check"
    node scripts/node/export-shell-strings.mjs --check
}

case "${1:-all}" in
    all)
        swift_tests
        go_tests
        echo "✓ all tests passed"
        ;;
    swift)
        swift_tests "${2:-}"
        ;;
    go)
        shift
        go_tests "$@"
        ;;
    rust)
        shift
        rust_tests "$@"
        ;;
    ui)
        ui_tests
        ;;
    *)
        sed -n '3,12p' "$0" >&2
        exit 2
        ;;
esac
