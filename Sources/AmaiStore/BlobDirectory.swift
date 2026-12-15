import AmaiCore
import Darwin
import Foundation

/// 图像文件所在的目录：`<store>/blobs/<yyyy-MM-dd>/b-<32 位十六进制>.<扩展名>`。
///
/// 这里的每个操作都只接受符合上述格式的相对路径，并且只在这两层目录里动手：
/// 不递归，不跟随符号链接，不碰名字不是自己格式的任何东西。数据库里记的路径也要先过这道检查才会被用来读或删文件——
/// 一行写坏了的记录不能变成"删掉别处的文件"。
struct BlobDirectory: Sendable {
    static let directoryName = "blobs"
    private static let filePrefix = "b-"
    private static let temporarySuffix = ".tmp"

    let root: URL

    init(storeDirectory: URL) {
        root = storeDirectory.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    // MARK: - 路径

    /// 存放日期取 UTC：同一条感知数据在任何时区的机器上落在同一个目录。目录名只用来分散文件，不参与任何查询。
    static func dayName(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func isDayName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard bytes.count == 10 else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            index == 4 || index == 7 ? byte == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
    }

    /// `b-` + 32 位小写十六进制 + `.` + 已知的扩展名。
    static func isFileName(_ name: String) -> Bool {
        guard name.hasPrefix(filePrefix) else { return false }
        let rest = name.dropFirst(filePrefix.count)
        guard let dot = rest.firstIndex(of: ".") else { return false }
        let stem = rest[..<dot], ext = rest[rest.index(after: dot)...]
        guard stem.utf8.count == 32, stem.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return false }
        return ImageCodec.Format.allCases.contains { $0.fileExtension == ext }
    }

    static func isTemporaryFileName(_ name: String) -> Bool {
        name.hasSuffix(temporarySuffix) && isFileName(String(name.dropLast(temporarySuffix.count)))
    }

    static func isValidRelativePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && isDayName(String(parts[0])) && isFileName(String(parts[1]))
    }

    /// 一个新文件的相对路径。文件名是随机的：不含内容哈希，被删除的图像不会在文件名里留下指纹。
    static func newRelativePath(day: String, format: ImageCodec.Format) -> String {
        let name = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(day)/\(filePrefix)\(name).\(format.fileExtension)"
    }

    /// 相对路径所在的日期目录名。
    static func day(of relativePath: String) -> String? {
        isValidRelativePath(relativePath) ? String(relativePath.prefix(10)) : nil
    }

    private func absolutePath(_ relativePath: String) -> String? {
        Self.isValidRelativePath(relativePath) ? root.path + "/" + relativePath : nil
    }

    /// 图像目录本身必须是一个真正的目录。它若被换成了指向别处的符号链接，这里不写、不列、不删——
    /// 那不是这里建的目录，里面的东西不归这里管。
    private var rootIsDirectory: Bool {
        Self.status(root.path).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false
    }

    /// 删除之前对图像目录的检查：目录还没建过（没有文件可删）是 `.absent`；存在却不是真正的目录是失败，而不是"已经删了"。
    private var removalBlockedByRoot: Removal? {
        guard let info = Self.status(root.path) else { return .absent }
        return info.st_mode & S_IFMT == S_IFDIR ? nil : .failed(ENOTDIR)
    }

    // MARK: - 读写

    /// 写入一个图像文件：临时文件 → 同步 → 原子改名。文件 0600，目录 0700。
    ///
    /// 改名之后、数据库事务提交之前崩溃，会留下一个没有记录的文件；`AmaiDatabase.sweepBlobs()` 负责清掉它。
    /// 用的是 `fsync`（不是 `F_FULLFSYNC`）：断电时最近写的文件可能丢，届时记录指向不存在的文件，同样由清扫处理。
    func write(_ data: Data, to relativePath: String) throws {
        guard let final = absolutePath(relativePath), let day = Self.day(of: relativePath) else {
            throw ImageStoreError.io(operation: "path", code: EINVAL)
        }
        let temporary = final + Self.temporarySuffix
        try ensureDirectory(root.path)
        try ensureDirectory(root.path + "/" + day)
        var fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd < 0, errno == ENOENT {
            // 清扫刚好删掉了空的日期目录：重建一次。
            try ensureDirectory(root.path + "/" + day)
            fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { throw ImageStoreError.io(operation: "open", code: errno) }
        var failure: ImageStoreError?
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = .io(operation: "write", code: errno)
                    return
                }
                offset += written
            }
        }
        // 不受 umask 影响：权限必须正好是 0600。
        if failure == nil, fchmod(fd, 0o600) != 0 { failure = .io(operation: "chmod", code: errno) }
        if failure == nil, fsync(fd) != 0 { failure = .io(operation: "fsync", code: errno) }
        if close(fd) != 0, failure == nil { failure = .io(operation: "close", code: errno) }
        if failure == nil, rename(temporary, final) != 0 { failure = .io(operation: "rename", code: errno) }
        if let failure {
            unlink(temporary)
            throw failure
        }
    }

    private func ensureDirectory(_ path: String) throws {
        if mkdir(path, 0o700) == 0 {
            // 新建的目录：权限必须正好是 0700（mkdir 的权限会被 umask 削减，不会放宽，这里只是把它补齐）。
            guard chmod(path, 0o700) == 0 else { throw ImageStoreError.io(operation: "chmod", code: errno) }
            return
        }
        guard errno == EEXIST else { throw ImageStoreError.io(operation: "mkdir", code: errno) }
        var info = stat()
        // 已经存在的必须是真正的目录，不能是指向别处的符号链接。
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw ImageStoreError.io(operation: "mkdir", code: ENOTDIR)
        }
    }

    /// 文件内容；不存在（或路径不合格式）时为 nil。
    func read(_ relativePath: String) -> Data? {
        guard let path = absolutePath(relativePath), exists(relativePath) else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// 这个路径上是否有一个普通文件。
    func exists(_ relativePath: String) -> Bool {
        guard let path = absolutePath(relativePath) else { return false }
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    enum Removal: Equatable {
        case removed
        /// 本来就不在。
        case absent
        /// 路径不符合自己的格式：不删。
        case rejected
        case failed(Int32)
    }

    /// 删除一个图像文件。只接受符合格式的相对路径。
    @discardableResult
    func remove(_ relativePath: String) -> Removal {
        guard let path = absolutePath(relativePath) else { return .rejected }
        if let blocked = removalBlockedByRoot { return blocked }
        return Self.unlinkFile(path)
    }

    private static func unlinkFile(_ path: String) -> Removal {
        if unlink(path) == 0 { return .removed }
        return errno == ENOENT ? .absent : .failed(errno)
    }

    // MARK: - 清扫

    struct Entry: Equatable {
        /// 相对路径；临时文件的也带着 `.tmp`。
        let path: String
        let modified: Date
    }

    struct Listing {
        var files: [Entry] = []
        var temporaries: [Entry] = []
        /// 日期目录与它们的修改时间。
        var days: [Entry] = []
        var unrecognized = 0
    }

    /// 列出目录里**自己格式**的文件。只看两层：`blobs/<日期>/<文件>`；别的一律只计数。
    func scan() -> Listing {
        var listing = Listing()
        guard rootIsDirectory else { return listing }
        for day in Self.names(in: root.path) {
            let dayPath = root.path + "/" + day
            guard Self.isDayName(day), let info = Self.status(dayPath), info.st_mode & S_IFMT == S_IFDIR else {
                listing.unrecognized += 1
                continue
            }
            listing.days.append(Entry(path: day, modified: Self.modified(info)))
            for name in Self.names(in: dayPath) {
                let isFile = Self.isFileName(name), isTemporary = Self.isTemporaryFileName(name)
                guard isFile || isTemporary, let info = Self.status(dayPath + "/" + name), info.st_mode & S_IFMT == S_IFREG else {
                    listing.unrecognized += 1
                    continue
                }
                let entry = Entry(path: day + "/" + name, modified: Self.modified(info))
                if isFile { listing.files.append(entry) } else { listing.temporaries.append(entry) }
            }
        }
        return listing
    }

    /// 删除 `scan()` 列出的一个临时文件。
    func removeTemporary(_ entry: Entry) -> Removal {
        let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Self.isDayName(String(parts[0])), Self.isTemporaryFileName(String(parts[1])) else { return .rejected }
        if let blocked = removalBlockedByRoot { return blocked }
        return Self.unlinkFile(root.path + "/" + entry.path)
    }

    /// 删除一个**空的**日期目录。`rmdir` 对非空目录会失败——里面只要还有任何东西，就什么都不会被删。
    func removeDayIfEmpty(_ day: String) {
        guard Self.isDayName(day), rootIsDirectory else { return }
        rmdir(root.path + "/" + day)
    }

    private static func names(in path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    /// `lstat`：符号链接按它自己算，不跟过去。
    private static func status(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func modified(_ info: stat) -> Date {
        Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }
}
