#!/bin/zsh
# E20：同一组合成请求分别走进程内的 MLXChatModel 与推理服务 + RemoteChatModel。
#
#   swift build --build-system native -c release --product amai-inference
#   swift build --build-system native -c release --product amai-inference-verify
#   cp <mlx.metallib> .build/arm64-apple-macosx/release/      # scripts/build-mlx-metallib.sh 的产物
#   eval/experiments/E20-mlx-inference-service/run.sh <模型标签> <结果文件名前缀> [场景,场景…|all] [remote-first]
#
# 会占用本机 GPU。两种方式先后运行（不同时加载两份权重）。只用合成内容，不读取任何用户数据。
set -euo pipefail

MODEL=$1
LABEL=$2
ONLY=${3:-all}
HERE=${0:A:h}
ROOT=${HERE:h:h:h}
BIN=$ROOT/.build/arm64-apple-macosx/release
OUT=$HERE/results
mkdir -p $OUT
[[ -f $BIN/mlx.metallib ]] || { echo "mlx.metallib is missing in $BIN" >&2; exit 1; }

# socket 路径有 104 字节的上限，所以放在 /tmp 下的私有目录里。
WORK=$(mktemp -d /tmp/amai-e20.XXXXXX)
chmod 700 $WORK
(umask 077; head -c 32 /dev/urandom | xxd -p -c 64 > $WORK/token)
SERVER=
cleanup() {
    [[ -n $SERVER ]] && kill $SERVER 2>/dev/null || true
    rm -rf $WORK
}
trap cleanup EXIT

only=()
[[ $ONLY != all ]] && only=(--only $ONLY)

inprocess() {
    $BIN/amai-inference-verify --mode inprocess --model $MODEL --out $OUT/$LABEL-inprocess.json $only 2> $OUT/$LABEL-inprocess.log
}

remote() {
    $BIN/amai-inference --socket $WORK/s.sock --tcp-port 0 --token-file $WORK/token --verbose 2> $OUT/$LABEL-server.log &
    SERVER=$!
    for _ in {1..100}; do [[ -S $WORK/s.sock ]] && break; sleep 0.1; done
    [[ -S $WORK/s.sock ]] || { echo "the service did not start" >&2; exit 1; }
    ls -l $WORK/s.sock | awk '{print "socket mode: " $1}' > $OUT/$LABEL-remote.log

    $BIN/amai-inference-verify --mode remote --socket $WORK/s.sock --token-file $WORK/token --model $MODEL \
        --out $OUT/$LABEL-remote.json $only 2>> $OUT/$LABEL-remote.log

    # 回环 TCP 只跑受传输影响的两项。
    PORT=$(grep -o 'listening on tcp 127.0.0.1:[0-9]*' $OUT/$LABEL-server.log | grep -o '[0-9]*$')
    if [[ $ONLY == all ]]; then
        $BIN/amai-inference-verify --mode remote --tcp-port $PORT --token-file $WORK/token --model $MODEL \
            --out $OUT/$LABEL-remote-tcp.json --only streaming,overhead 2>> $OUT/$LABEL-remote.log
    fi
    kill $SERVER
    wait $SERVER 2>/dev/null || true
    SERVER=
}

# 第四个参数为 remote-first 时先跑服务方式：用来分辨"先后顺序"带来的计时差别。
if [[ ${4:-} == remote-first ]]; then
    remote
    inprocess
else
    inprocess
    remote
fi
