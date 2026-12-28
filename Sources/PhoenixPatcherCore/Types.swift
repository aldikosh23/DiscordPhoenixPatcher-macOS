import Darwin
import Foundation

public enum MacArchitecture: String, CaseIterable, Sendable, Identifiable {
    case arm64 = "arm64"
    case x64 = "x64"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .arm64: "Apple Silicon (arm64)"
        case .x64: "Intel (x64)"
        }
    }

    public var machOCpuType: UInt32 {
        switch self {
        case .arm64: 0x0100_000c
        case .x64: 0x0100_0007
        }
    }

    public static var host: MacArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x64
        #endif
    }
}

public struct PatchProgress: Sendable {
    public let stage: String
    public let detail: String
    public let completed: Int64
    public let total: Int64

    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(max(Double(completed) / Double(total), 0.0), 1.0)
    }

    public init(stage: String, detail: String = "", completed: Int64 = 0, total: Int64 = 0) {
        self.stage = stage
        self.detail = detail
        self.completed = completed
        self.total = total
    }
}

public enum PatcherError: LocalizedError, Sendable {
    case manifestHTTPStatus(Int)
    case invalidManifest(String)
    case downloadHTTPStatus(Int)
    case downloadSizeMismatch(expected: Int64, actual: Int64)
    case sha256Mismatch(expected: String, actual: String)
    case invalidSha256Format(String)
    case brotliDecompressionFailed(String)
    case invalidTarArchive(String)
    case missingExecutable([String])
    case invalidMachO(String)
    case unsupportedArchitecture(String)
    case missingPhoenixExperiment([String])
    case missingExperimentTable(String)
    case missingExperimentReferences([String])
    case experimentsPatchFailed(String)
    case buildExpiryPatchFailed(String)
    case krispPatchFailed(String)
    case codeSigningFailed(String)
    case ioError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .manifestHTTPStatus(let status):
            return "Discord's desktop manifest returned HTTP \(status)."
        case .invalidManifest(let detail):
            return "Invalid Discord manifest: \(detail)"
        case .downloadHTTPStatus(let status):
            return "Discord's package server returned HTTP \(status)."
        case .downloadSizeMismatch(let expected, let actual):
            return "Downloaded package size (\(actual) bytes) does not match manifest (\(expected) bytes)."
        case .sha256Mismatch(let expected, let actual):
            return "SHA-256 digest mismatch (expected \(expected), got \(actual))."
        case .invalidSha256Format(let value):
            return "Invalid SHA-256 format: \(value). Provide a 64-character hex digest or SRI hash (sha256-...)."
        case .brotliDecompressionFailed(let detail):
            return "Brotli decompression failed: \(detail)"
        case .invalidTarArchive(let detail):
            return "Invalid desktop tar archive: \(detail)"
        case .missingExecutable(let paths):
            return "The archive is missing \(paths.joined(separator: " or "))."
        case .invalidMachO(let detail):
            return "Invalid Mach-O binary: \(detail)"
        case .unsupportedArchitecture(let detail):
            return "Unsupported Mach-O architecture: \(detail)"
        case .missingPhoenixExperiment(let names):
            return "Missing Phoenix host access experiment (\(names.joined(separator: " or ")))."
        case .missingExperimentTable(let name):
            return "Missing Phoenix host table for experiment \(name)."
        case .missingExperimentReferences(let names):
            return "No Phoenix host function references \(names.joined(separator: " or "))."
        case .experimentsPatchFailed(let detail):
            return "Could not enable Experiments settings: \(detail)"
        case .buildExpiryPatchFailed(let detail):
            return "Could not patch the Phoenix build expiry checks: \(detail)"
        case .krispPatchFailed(let detail):
            return "Could not fix Krisp noise suppression: \(detail)"
        case .codeSigningFailed(let detail):
            return "macOS code signing failed: \(detail)"
        case .ioError(let detail):
            return "File system error: \(detail)"
        case .cancelled:
            return "Operation cancelled."
        }
    }
}

public struct CodeRange: Hashable, Sendable {
    public let start: UInt64
    public let end: UInt64

    public init(start: UInt64, end: UInt64) {
        self.start = start
        self.end = end
    }
}

public struct CodeReference: Hashable, Sendable {
    public let start: UInt64
    public let end: UInt64
    public let target: UInt64

    public var range: CodeRange {
        CodeRange(start: start, end: end)
    }
}

public struct MappedSection: Sendable {
    public let address: UInt64
    public let fileRange: Range<Int>
    public let executable: Bool

    public var count: Int { fileRange.count }
    public var endAddress: UInt64 { address &+ UInt64(fileRange.count) }
}

enum BinaryReader {
    @inline(__always)
    static func readUInt16LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        UInt16(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always)
    static func readUInt32LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    static func readInt32LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> Int32 {
        Int32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: Int32.self))
    }

    @inline(__always)
    static func readUInt32BE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(bigEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    static func readUInt64LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
        UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    @inline(__always)
    static func readUInt64BE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
        UInt64(bigEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    /// Fast `memmem`-backed substring search inside `data[range]`.
    /// Returns offsets relative to `range.lowerBound`.
    static func byteSequenceOffsets(in data: Data, range: Range<Int>, needle: [UInt8]) -> [Int] {
        guard !needle.isEmpty, range.count >= needle.count else { return [] }
        var offsets: [Int] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.advanced(by: range.lowerBound) else { return }
            let haystackLen = range.count
            needle.withUnsafeBytes { (needleRaw: UnsafeRawBufferPointer) in
                guard let needlePtr = needleRaw.baseAddress else { return }
                let needleLen = needle.count
                var cursor = 0
                while cursor <= haystackLen - needleLen {
                    guard let found = memmem(base.advanced(by: cursor), haystackLen - cursor, needlePtr, needleLen) else {
                        break
                    }
                    let offset = base.distance(to: found)
                    offsets.append(offset)
                    cursor = offset + 1
                }
            }
        }
        return offsets
    }
}

public func parseSHA256(_ value: String) throws -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.count == 64, trimmed.allSatisfy({ $0.isHexDigit }) {
        return trimmed.lowercased()
    }
    if trimmed.hasPrefix("sha256-") {
        let b64 = String(trimmed.dropFirst("sha256-".count))
        if let decoded = Data(base64Encoded: b64), decoded.count == 32 {
            return decoded.map { String(format: "%02x", $0) }.joined()
        }
    }
    throw PatcherError.invalidSha256Format(value)
}
