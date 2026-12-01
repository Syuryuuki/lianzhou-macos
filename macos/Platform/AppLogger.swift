import Foundation

/// 只写调用方已脱敏的日志行。内部串行队列、私有文件权限和总量上限，避免日志无限增长。
final class AppLogger: @unchecked Sendable {
    static let maximumTotalBytes = 10 * 1024 * 1024
    static let defaultFileCount = 4

    let logURL: URL

    private let directory: URL
    private let queue: DispatchQueue
    private let maximumFileBytes: Int
    private let fileCount: Int
    private var currentSize = 0
    private var isWritable = true

    convenience init(directory: URL) {
        self.init(
            directory: directory,
            maximumTotalBytes: Self.maximumTotalBytes,
            fileCount: Self.defaultFileCount
        )
    }

    /// 测试可传更小的上限，正常调用使用上面的便捷初始化。
    init(directory: URL, maximumTotalBytes: Int, fileCount: Int) {
        self.directory = directory
        logURL = directory.appendingPathComponent("EZ4Connect.log", isDirectory: false)
        queue = DispatchQueue(
            label: "com.github.chenx-dust.EZ4Connect.app-logger",
            qos: .utility
        )
        self.fileCount = max(1, fileCount)
        self.maximumFileBytes = max(1, max(1, maximumTotalBytes) / self.fileCount)
        prepare()
    }

    /// 同步写入，保证同一会话内的日志顺序；调用方已经在写盘前完成脱敏。
    func append(_ line: String) {
        queue.sync {
            guard isWritable else { return }
            let data = Self.lineData(line, maximumBytes: maximumFileBytes)
            guard !data.isEmpty else { return }
            if currentSize > 0, currentSize + data.count > maximumFileBytes {
                rotate()
            }
            guard isWritable else { return }
            write(data)
        }
    }

    private func prepare() {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                isWritable = false
                return
            }
        } else {
            do {
                try fileManager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                isWritable = false
                return
            }
        }

        if fileManager.fileExists(atPath: logURL.path) {
            setPrivatePermissions(logURL)
            currentSize = fileSize(logURL)
            if currentSize > maximumFileBytes { rotate() }
        } else {
            createCurrentFile()
        }
        if !fileManager.fileExists(atPath: logURL.path) { isWritable = false }
    }

    private func write(_ data: Data) {
        do {
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            currentSize += data.count
        } catch {
            isWritable = false
        }
    }

    /// 当前文件达到单文件上限后移到 .1，其余归档依次后移；旧归档删除，总量不超过配置上限。
    private func rotate() {
        let fileManager = FileManager.default
        if fileCount > 1 {
            try? fileManager.removeItem(at: archiveURL(fileCount - 1))
            if fileCount > 2 {
                for index in stride(from: fileCount - 2, through: 1, by: -1) {
                    let source = archiveURL(index)
                    guard fileManager.fileExists(atPath: source.path) else { continue }
                    try? fileManager.moveItem(at: source, to: archiveURL(index + 1))
                }
            }
            if fileManager.fileExists(atPath: logURL.path) {
                try? fileManager.moveItem(at: logURL, to: archiveURL(1))
            }
        }
        // 移动失败时删除旧文件也比突破总量上限安全。
        if fileManager.fileExists(atPath: logURL.path) {
            try? fileManager.removeItem(at: logURL)
        }
        createCurrentFile()
        currentSize = 0
    }

    private func createCurrentFile() {
        let fileManager = FileManager.default
        _ = fileManager.createFile(
            atPath: logURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        setPrivatePermissions(logURL)
    }

    private func setPrivatePermissions(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func fileSize(_ url: URL) -> Int {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            return 0
        }
        return size.intValue
    }

    private func archiveURL(_ index: Int) -> URL {
        directory.appendingPathComponent("EZ4Connect.log.\(index)", isDirectory: false)
    }

    private static func lineData(_ line: String, maximumBytes: Int) -> Data {
        var data = truncatedUTF8(line, maximumBytes: maximumBytes)
        if !line.hasSuffix("\n"), data.count < maximumBytes {
            data.append(0x0A)
        }
        return data
    }

    private static func truncatedUTF8(_ text: String, maximumBytes: Int) -> Data {
        let encoded = Data(text.utf8)
        guard encoded.count > maximumBytes else { return encoded }
        var result = Data()
        result.reserveCapacity(maximumBytes)
        for scalar in text.unicodeScalars {
            let bytes = String(scalar).utf8
            if result.count + bytes.count > maximumBytes { break }
            result.append(contentsOf: bytes)
        }
        return result
    }
}
