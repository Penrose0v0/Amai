// E1 辅助：以"放弃责任进程归属"的方式启动一个子进程。
//
// 为什么需要：TCC 按"责任进程"归属权限。从终端 / IDE 里启动的命令行程序
// 会继承宿主应用已有的授权（输入监控、辅助功能、屏幕录制），于是测不出
// "完全没有权限时"的行为。用 responsibility_spawnattrs_setdisclaim 启动后，
// 子进程以自己的身份被 TCC 评估——一个从未被授权过的二进制，即零权限。
//
// 这只会"去掉"继承来的授权，不会获得任何新权限，也不会触发授权弹窗。
// responsibility_spawnattrs_setdisclaim 是未公开符号，只用于本实验，不进产品。
//
// 用法：disclaim_launcher <可执行文件绝对路径> [参数…]

import Darwin
import Foundation

@_silgen_name("responsibility_spawnattrs_setdisclaim")
private func responsibility_spawnattrs_setdisclaim(
    _ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ disclaim: Int32
) -> Int32

let arguments = Array(CommandLine.arguments.dropFirst())
guard let executable = arguments.first else {
    FileHandle.standardError.write(Data("usage: disclaim_launcher <executable> [args…]\n".utf8))
    exit(2)
}

var attributes: posix_spawnattr_t?
guard posix_spawnattr_init(&attributes) == 0 else { exit(3) }
let disclaimResult = responsibility_spawnattrs_setdisclaim(&attributes, 1)
guard disclaimResult == 0 else {
    FileHandle.standardError.write(Data("setdisclaim failed: \(disclaimResult)\n".utf8))
    exit(3)
}

var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
argv.append(nil)
var pid: pid_t = 0
let spawnResult = posix_spawn(&pid, executable, nil, &attributes, argv, environ)
posix_spawnattr_destroy(&attributes)
guard spawnResult == 0 else {
    FileHandle.standardError.write(Data("posix_spawn failed: \(spawnResult)\n".utf8))
    exit(4)
}

var status: Int32 = 0
waitpid(pid, &status, 0)
// 等价于 WIFEXITED / WEXITSTATUS。
exit((status & 0x7f) == 0 ? (status >> 8) & 0xff : 1)
