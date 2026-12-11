import Compression
import CryptoKit
import Foundation

/// Streams a Brotli-compressed Discord `full.distro` tar archive directly into an output directory,
/// verifying optional SHA-256 on the compressed stream, validating tar checksums and GNU long-name records,
/// and returning extracted relative file paths.
public enum BrotliTarExtractor {
    public struct ExtractionResult: Sendable {
        public let sha256: String
        public let extractedFiles: [String]
        public let compressedBytes: Int64
    }

    public static func extractDistro(
        from distroURL: URL,
        to destinationDirectory: URL,
        expectedSHA256: String? = nil,
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil
    ) throws -> ExtractionResult {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: distroURL.path)
        let totalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let inputHandle = try FileHandle(forReadingFrom: distroURL)
        defer { try? inputHandle.close() }

        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        // Initialize Apple Compression Brotli decoder stream
        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPtr),
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw PatcherError.brotliDecompressionFailed("Failed to initialize Apple Brotli decoder.")
        }
        defer { compression_stream_destroy(&stream) }

        let tarSink = StreamingTarWriter(destinationRoot: destinationDirectory)
        var hasher = SHA256()
        let readChunkSize = 256 * 1024
        let outBufferSize = 512 * 1024
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outBufferSize)
        defer { outBuffer.deallocate() }

        var compressedRead: Int64 = 0
        var lastReported: Int64 = 0
        let reportStep: Int64 = 512 * 1024
        var finished = false

        onProgress?(PatchProgress(stage: "Extracting archive…", completed: 0, total: totalSize))

        while !finished {
            if Task.isCancelled {
                tarSink.abort()
                throw PatcherError.cancelled
            }

            let chunk = try inputHandle.read(upToCount: readChunkSize) ?? Data()
            let isEOF = chunk.isEmpty
            if !isEOF {
                hasher.update(data: chunk)
                compressedRead += Int64(chunk.count)
            }

            let flags: Int32 = isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try chunk.withUnsafeBytes { (rawIn: UnsafeRawBufferPointer) in
                let baseIn = rawIn.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_ptr = baseIn
                stream.src_size = chunk.count

                while true {
                    stream.dst_ptr = outBuffer
                    stream.dst_size = outBufferSize

                    let status = compression_stream_process(&stream, flags)
                    let produced = outBufferSize - stream.dst_size
                    if produced > 0 {
                        try tarSink.feed(UnsafeBufferPointer(start: outBuffer, count: produced))
                    }

                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.dst_size == 0 {
                            continue
                        }
                        if stream.src_size == 0 {
                            if isEOF {
                                throw PatcherError.brotliDecompressionFailed("Unexpected end of Brotli stream.")
                            }
                            return
                        }
                    case COMPRESSION_STATUS_END:
                        finished = true
                        return
                    default:
                        tarSink.abort()
                        throw PatcherError.brotliDecompressionFailed("Corrupted Brotli stream (status \(status.rawValue)).")
                    }
                }
            }

            if compressedRead - lastReported >= reportStep || finished {
                lastReported = compressedRead
                let detail = tarSink.currentEntryName ?? ""
                onProgress?(
                    PatchProgress(
                        stage: "Extracting archive…",
                        detail: detail,
                        completed: compressedRead,
                        total: totalSize
                    )
                )
            }
        }

        try tarSink.finish()

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, digest != expectedSHA256.lowercased() {
            throw PatcherError.sha256Mismatch(expected: expectedSHA256.lowercased(), actual: digest)
        }

        return ExtractionResult(
            sha256: digest,
            extractedFiles: tarSink.extractedFiles,
            compressedBytes: compressedRead
        )
    }
}

/// Incremental POSIX/GNU tar writer that consumes arbitrary byte chunks without requiring an intermediate tar file.
private final class StreamingTarWriter {
    private enum State {
        case header
        case longName(remaining: Int, padding: Int)
        case skipData(remaining: Int)
        case fileData(handle: FileHandle, remaining: Int, padding: Int, path: String)
        case eof
    }

    private let destinationRoot: URL
    private let fm = FileManager.default
    private var state: State = .header
    private var headerBuffer = [UInt8]()
    private var longNameBytes = [UInt8]()
    private var pendingLongName: String?
    private var seenNames = Set<String>()
    private(set) var extractedFiles: [String] = []
    private(set) var currentEntryName: String?

    init(destinationRoot: URL) {
        self.destinationRoot = destinationRoot
        self.headerBuffer.reserveCapacity(512)
    }

    func abort() {
        if case .fileData(let handle, _, _, _) = state {
            try? handle.close()
        }
        state = .eof
    }

    func feed(_ buffer: UnsafeBufferPointer<UInt8>) throws {
        var cursor = 0
        let total = buffer.count

        while cursor < total {
            switch state {
            case .eof:
                return

            case .header:
                let needed = 512 - headerBuffer.count
                let take = min(needed, total - cursor)
                headerBuffer.append(contentsOf: buffer[cursor..<(cursor + take)])
                cursor += take
                if headerBuffer.count == 512 {
                    try processHeader(headerBuffer)
                    headerBuffer.removeAll(keepingCapacity: true)
                }

            case .longName(let remaining, let padding):
                let take = min(remaining, total - cursor)
                longNameBytes.append(contentsOf: buffer[cursor..<(cursor + take)])
                cursor += take
                let nextRem = remaining - take
                if nextRem == 0 {
                    pendingLongName = Self.decodeCString(longNameBytes)
                    longNameBytes.removeAll(keepingCapacity: true)
                    state = padding > 0 ? .skipData(remaining: padding) : .header
                } else {
                    state = .longName(remaining: nextRem, padding: padding)
                }

            case .skipData(let remaining):
                let take = min(remaining, total - cursor)
                cursor += take
                let nextRem = remaining - take
                state = nextRem == 0 ? .header : .skipData(remaining: nextRem)

            case .fileData(let handle, let remaining, let padding, let path):
                let take = min(remaining, total - cursor)
                if take > 0, let baseAddress = buffer.baseAddress {
                    let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: cursor)),
                                     count: take,
                                     deallocator: .none)
                    try handle.write(contentsOf: slice)
                }
                cursor += take
                let nextRem = remaining - take
                if nextRem == 0 {
                    try handle.close()
                    extractedFiles.append(path)
                    state = padding > 0 ? .skipData(remaining: padding) : .header
                } else {
                    state = .fileData(handle: handle, remaining: nextRem, padding: padding, path: path)
                }
            }
        }
    }

    func finish() throws {
        switch state {
        case .eof:
            return
        case .header where headerBuffer.isEmpty:
            return
        default:
            abort()
            throw PatcherError.invalidTarArchive("Incomplete desktop tar archive.")
        }
    }

    private func processHeader(_ rawHeader: [UInt8]) throws {
        if rawHeader.allSatisfy({ $0 == 0 }) {
            state = .eof
            return
        }

        let checksum = try Self.parseOctal(Array(rawHeader[148..<156]))
        var sum = 0
        for i in 0..<512 {
            sum += (i >= 148 && i < 156) ? 32 : Int(rawHeader[i])
        }
        guard sum == checksum else {
            throw PatcherError.invalidTarArchive("Invalid desktop tar header checksum.")
        }

        let size = try Self.parseOctal(Array(rawHeader[124..<136]))
        let padding = (512 - (size % 512)) % 512
        let typeFlag = rawHeader[156]

        if typeFlag == 0x4c { // GNU LongLink ('L')
            longNameBytes.removeAll(keepingCapacity: true)
            longNameBytes.reserveCapacity(size)
            state = .longName(remaining: size, padding: padding)
            return
        }

        let rawPath = pendingLongName ?? Self.decodeCString(Array(rawHeader[0..<100]))
        pendingLongName = nil

        if rawPath == "delta_manifest.json" {
            let skipTotal = size + padding
            state = skipTotal > 0 ? .skipData(remaining: skipTotal) : .header
            return
        }

        guard (typeFlag == 0 || typeFlag == 0x30), rawPath.hasPrefix("files/") else {
            throw PatcherError.invalidTarArchive("Unexpected desktop tar entry: \(rawPath)")
        }

        let relativePath = String(rawPath.dropFirst("files/".count))
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) ||
            relativePath.contains("\\") ||
            relativePath.contains("\0") ||
            !seenNames.insert(relativePath).inserted {
            throw PatcherError.invalidTarArchive("Invalid or duplicate desktop file path: \(relativePath)")
        }

        let permissions = (try Self.parseOctal(Array(rawHeader[100..<108]))) & 0o777
        let destinationURL = parts.reduce(destinationRoot) { $0.appendingPathComponent(String($1)) }
        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(
            atPath: destinationURL.path,
            contents: nil,
            attributes: [.posixPermissions: NSNumber(value: permissions)]
        ) else {
            throw PatcherError.ioError("Failed to create file \(relativePath).")
        }

        currentEntryName = relativePath
        if size == 0 {
            extractedFiles.append(relativePath)
            state = padding > 0 ? .skipData(remaining: padding) : .header
        } else {
            let handle = try FileHandle(forWritingTo: destinationURL)
            state = .fileData(handle: handle, remaining: size, padding: padding, path: relativePath)
        }
    }

    private static func decodeCString(_ bytes: [UInt8]) -> String {
        if let zeroIndex = bytes.firstIndex(of: 0) {
            return String(decoding: bytes[..<zeroIndex], as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func parseOctal(_ bytes: [UInt8]) throws -> Int {
        let field = decodeCString(bytes).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !field.isEmpty, field.allSatisfy({ $0 >= "0" && $0 <= "7" }), let value = Int(field, radix: 8) else {
            throw PatcherError.invalidTarArchive("Invalid octal field in desktop tar header.")
        }
        return value
    }
}
