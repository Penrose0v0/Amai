#!/bin/zsh
# 把同一套脱敏规则的 Go 与 Rust 实现分别链接进一个 Swift 进程，比较体积、内存、线程数与调用耗时。
# Go 要先复制一份 Hub 源码：cgo 必须进入真实目录，而 textrules 在 internal/ 里，只有 Hub 模块内的包能导入。
# 用法：run.sh <librules_rs.a 所在目录>
set -euo pipefail
here=${0:a:h} repo=$(git -C ${0:a:h} rev-parse --show-toplevel) rust=$1 tmp=$(mktemp -d)
trap 'rm -rf $tmp' EXIT
rsync -a $repo/src/hub/ $tmp/hub/
mkdir -p $tmp/hub/cmd/e29carchive && cp $here/go_core.go.txt $tmp/hub/cmd/e29carchive/main.go
(cd $tmp/hub && CGO_ENABLED=1 go build -buildmode=c-archive -ldflags '-s -w' -o $tmp/libgo.a ./cmd/e29carchive)
swiftc -O $here/main.swift -o $tmp/base
swiftc -O -D CORE $here/main.swift $rust/librules_rs.a -o $tmp/rust
swiftc -O -D CORE $here/main.swift $tmp/libgo.a -framework CoreFoundation -framework Security -lresolv -o $tmp/go
for b in base rust go; do strip -x $tmp/$b; print "== $b $(stat -f %z $tmp/$b) bytes"; for i in 1 2 3; do $tmp/$b | paste -sd'|' -; done; done
