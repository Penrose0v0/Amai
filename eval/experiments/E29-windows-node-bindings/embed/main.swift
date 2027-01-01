import Foundation
#if CORE
@_silgen_name("amai_redact_count") func amai_redact_count(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt32
#endif
func footprint() -> Double {
    var info = task_vm_info_data_t(); var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return Double(info.phys_footprint) / 1048576
}
func threads() -> Int { var list: thread_act_array_t?; var n = mach_msg_type_number_t(0); task_threads(mach_task_self_, &list, &n); return Int(n) }
let text = Array(String(repeating: "Quarterly notes sk-abcdefghij0123456789abcdefghij 会议纪要 4111 1111 1111 1111\n", count: 150).utf8)
print(String(format: "start footprint=%.1fMB threads=%d", footprint(), threads()))
#if CORE
var total: UInt32 = 0
let t0 = DispatchTime.now(); total += amai_redact_count(text, text.count); let first = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
let t = DispatchTime.now(); for _ in 0..<200 { total += amai_redact_count(text, text.count) }
let each = Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 / 200
let tiny: [UInt8] = [97]; let t2 = DispatchTime.now(); for _ in 0..<100_000 { total += amai_redact_count(tiny, 1) }
let call = Double(DispatchTime.now().uptimeNanoseconds - t2.uptimeNanoseconds) / 1e5
print(String(format: "count=%d first=%.2fms each=%.2fms tiny_call=%.0fns", total, first, each, call))
#endif
print(String(format: "end footprint=%.1fMB threads=%d", footprint(), threads()))
