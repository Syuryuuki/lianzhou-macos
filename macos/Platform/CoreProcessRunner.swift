import Darwin
import Foundation

@MainActor
final class CoreProcessRunner {
    enum Stream: CaseIterable, Sendable {
        case stdout, stderr
    }

    /// 正常退出和信号终止可能上报相同的状态值，保留退出原因以便区分。
    struct Termination: Sendable {
        let status: Int32
        let reason: Process.TerminationReason
    }

    enum Event: Sendable {
        case bytes(Stream, Data)
        case endOfOutput(Stream)
        case warning(String)
        case callbackWriteFailed
        case exited(Termination)
    }

    static let maximumInputBytes = Int(PIPE_BUF)
    static let maximumCallbackBytes = 8 * 1024

    let runID: UUID

    private let process = Process()
    private let input = Pipe()
    private let onEvent: @MainActor (UUID, Event) -> Void
    private var readers: [Stream: (fd: Int32, source: any DispatchSourceRead)] = [:]
    private var callbackWriter: (any DispatchSourceWrite)?
    private var pendingCallback = Data()
    private var termination: Termination?
    private var didFinish = false
    private var stopRequested = false

    init(runID: UUID, onEvent: @escaping @MainActor (UUID, Event) -> Void) {
        self.runID = runID
        self.onEvent = onEvent
    }

    func start(_ spec: CoreLaunchSpec) throws {
        let output = Pipe()
        let errorOutput = Pipe()
        let stdinFD = input.fileHandleForWriting.fileDescriptor
        let descriptors = [stdinFD, output.fileHandleForReading.fileDescriptor, errorOutput.fileHandleForReading.fileDescriptor]
        guard descriptors.allSatisfy({ fd in
            let flags = fcntl(fd, F_GETFL)
            return flags != -1 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1
        }), fcntl(stdinFD, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }

        process.executableURL = spec.executableURL
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
        process.terminationHandler = { [weak self] finished in
            let termination = Termination(
                status: finished.terminationStatus,
                reason: finished.terminationReason
            )
            DispatchQueue.main.async { [weak self] in self?.processExited(termination) }
        }
        try process.run()
        watch(output.fileHandleForReading, stream: .stdout)
        watch(errorOutput.fileHandleForReading, stream: .stderr)
    }

    func write(_ bytes: Data) -> Bool {
        guard !stopRequested, process.isRunning, pendingCallback.isEmpty,
              !bytes.isEmpty, bytes.count <= Self.maximumInputBytes else { return false }
        // 短输入保持在 PIPE_BUF 内，一次写完。F_SETNOSIGPIPE 仍处理核心先退出的情况。
        return writeAvailableInput(bytes) == bytes.count
    }

    func writeSSOCallback(_ bytes: Data) -> Bool {
        if bytes.count <= Self.maximumInputBytes { return write(bytes) }
        guard !stopRequested, process.isRunning, pendingCallback.isEmpty,
              bytes.count <= Self.maximumCallbackBytes else { return false }

        // OAuth 回跳可能超过 PIPE_BUF。等写端就绪再继续，避免阻塞主线程或丢掉尾部。
        let watchFD = fcntl(input.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard watchFD >= 0 else { return false }
        pendingCallback = bytes
        let writer = DispatchSource.makeWriteSource(fileDescriptor: watchFD, queue: .main)
        writer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.writePendingCallback() }
        }
        writer.setCancelHandler { _ = close(watchFD) }
        callbackWriter = writer
        writer.activate()
        return true
    }

    private func writeAvailableInput(_ bytes: Data) -> Int {
        let descriptor = input.fileHandleForWriting.fileDescriptor
        return bytes.withUnsafeBytes { buffer in
            var written: Int
            repeat {
                written = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
            } while written == -1 && errno == EINTR
            return written
        }
    }

    private func writePendingCallback() {
        guard !pendingCallback.isEmpty, !stopRequested else { return }
        let written = writeAvailableInput(pendingCallback)
        if written > 0 {
            pendingCallback.removeFirst(written)
            if pendingCallback.isEmpty { clearCallbackWriter() }
        } else if written == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
            stop()
            onEvent(runID, .callbackWriteFailed)
        }
    }

    private func clearCallbackWriter() {
        callbackWriter?.cancel()
        callbackWriter = nil
        pendingCallback.removeAll()
    }

    func stop(afterInput: Bool = false) {
        guard !stopRequested else { return }
        stopRequested = true
        let callbackInProgress = !pendingCallback.isEmpty
        clearCallbackWriter()
        // 正在写回跳时保持管道打开，避免截断的地址被核心当成 EOF 结尾的完整输入。
        if !callbackInProgress { try? input.fileHandleForWriting.close() }
        if afterInput {
            // Give a waiting reader time to consume the cancellation bytes before signalling it.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                self?.terminate()
            }
        } else {
            terminate()
        }
    }

    private func terminate() {
        guard termination == nil, process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, self.termination == nil, self.process.isRunning else { return }
            _ = kill(self.process.processIdentifier, SIGKILL)
        }
    }

    private func watch(_ handle: FileHandle, stream: Stream) {
        let fd = handle.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // The core reports a captcha on stderr before asking for its text on stdout.
                self?.readAvailable(.stderr)
                self?.readAvailable(.stdout)
            }
        }
        source.setCancelHandler { try? handle.close() }
        readers[stream] = (fd, source)
        source.activate()
    }

    private func readAvailable(_ stream: Stream, maximumChunks: Int = 4) {
        guard let fd = readers[stream]?.fd else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<maximumChunks {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                onEvent(runID, .bytes(stream, Data(buffer.prefix(count))))
            } else if count == 0 {
                endOutput(stream)
                return
            } else if errno != EINTR {
                if errno != EAGAIN && errno != EWOULDBLOCK {
                    onEvent(runID, .warning("无法继续读取核心输出。"))
                    endOutput(stream)
                }
                return
            }
        }
    }

    private func endOutput(_ stream: Stream) {
        guard let reader = readers.removeValue(forKey: stream) else { return }
        reader.source.cancel()
        onEvent(runID, .endOfOutput(stream))
        finishIfDrained()
    }

    private func processExited(_ termination: Termination) {
        self.termination = termination
        clearCallbackWriter()
        try? input.fileHandleForWriting.close()
        finishIfDrained()
        guard !readers.isEmpty else { return }

        // A descendant can hold a pipe open even after the owned process has exited.
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, !self.readers.isEmpty else { return }
            for stream in Stream.allCases { self.readAvailable(stream, maximumChunks: 32) }
            if !self.readers.isEmpty {
                self.onEvent(self.runID, .warning("核心已退出，但输出管道未关闭；已停止等待。"))
                for stream in Stream.allCases { self.endOutput(stream) }
            }
        }
    }

    private func finishIfDrained() {
        guard !didFinish, readers.isEmpty, let termination else { return }
        didFinish = true
        onEvent(runID, .exited(termination))
    }

    deinit {
        callbackWriter?.cancel()
        for reader in readers.values { reader.source.cancel() }
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
}
