import Foundation

/// Fixes Krisp noise suppression in patched Phoenix builds.
///
/// Newer macOS builds run the Krisp host-signature check inside
/// `libdiscord_media_core.dylib`: it calls `SecStaticCodeCheckValidity` and maps
/// a zero return code to "allowed". A patched (ad-hoc signed) app fails the
/// check, so forcing the call to return zero keeps Krisp enabled.
///
/// Ported from the Phoenix installer builder's `patchUnixMediaCore`.
public enum KrispPatcher {
    /// ARM64: the instructions right after the `bl SecStaticCodeCheckValidity`.
    private static let armMediaCoreCheck: [Int?] = [0x08, 0x40, 0x40, 0x11, 0x1f, 0xd9, 0x17, 0x31]

    /// x64: the instructions right after the `call SecStaticCodeCheckValidity`.
    private static let x64MediaCoreCheck: [Int?] = [
        0x3d, 0x0a, 0xfa, 0xfe, 0xff, 0x74, nil,
        0x3d, 0x16, 0xfa, 0xfe, 0xff, 0x74, nil,
        0x85, 0xc0, 0x75, nil,
        0x48, 0xc7, 0x03, 0x02, 0x00, 0x00, 0x00
    ]

    public struct Outcome: Sendable {
        public let patchedFileOffsets: [Int]
        /// True when the media core was present but no Krisp check was found.
        public let notFound: Bool
    }

    /// Patches `Contents/Frameworks/libdiscord_media_core.dylib` inside `appURL`.
    @discardableResult
    public static func patchAppBundle(at appURL: URL) throws -> Outcome {
        let dylibURL = appURL.appendingPathComponent("Contents/Frameworks/libdiscord_media_core.dylib")
        guard FileManager.default.fileExists(atPath: dylibURL.path) else {
            return Outcome(patchedFileOffsets: [], notFound: true)
        }
        var data = try Data(contentsOf: dylibURL)
        let offsets = try patch(data: &data)
        if !offsets.isEmpty {
            try data.write(to: dylibURL, options: .atomic)
        }
        return Outcome(patchedFileOffsets: offsets, notFound: offsets.isEmpty)
    }

    /// Patches the Krisp host check in a media-core image. Returns patched file offsets.
    public static func patch(data: inout Data) throws -> [Int] {
        let arm = findMatches(in: data, pattern: armMediaCoreCheck)
        let x64 = findMatches(in: data, pattern: x64MediaCoreCheck)
        if arm.isEmpty && x64.isEmpty {
            return []
        }
        guard arm.count <= 1, x64.count <= 1 else {
            throw PatcherError.krispPatchFailed("The Krisp media core patch matches more than one place in this build.")
        }

        var patched: [Int] = []
        for match in arm {
            let call = match - 4
            guard call >= 0, readUInt32LE(data, at: call) & 0xfc00_0000 == 0x9400_0000 else {
                throw PatcherError.krispPatchFailed("The Krisp media core patch found an unexpected ARM64 call site.")
            }
            // mov w0, #0
            writeUInt32LE(&data, at: call, 0x5280_0000)
            patched.append(call)
        }
        for match in x64 {
            let call = match - 5
            guard call >= 0, data[call] == 0xe8 else {
                throw PatcherError.krispPatchFailed("The Krisp media core patch found an unexpected x64 call site.")
            }
            // xor eax, eax; nop; nop; nop
            let bytes: [UInt8] = [0x31, 0xc0, 0x90, 0x90, 0x90]
            for (i, byte) in bytes.enumerated() {
                data[call + i] = byte
            }
            patched.append(call)
        }
        return patched
    }

    private static func findMatches(in data: Data, pattern: [Int?]) -> [Int] {
        guard let first = pattern.first ?? nil, data.count >= pattern.count else { return [] }
        let bytes = [UInt8](data)
        var matches: [Int] = []
        var index = 0
        let firstByte = UInt8(first)
        while index <= bytes.count - pattern.count {
            if bytes[index] == firstByte {
                var ok = true
                for (offset, value) in pattern.enumerated() {
                    if let value, bytes[index + offset] != UInt8(value) {
                        ok = false
                        break
                    }
                }
                if ok {
                    matches.append(index)
                }
            }
            index += 1
        }
        return matches
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value |= UInt32(data[offset + i]) << (8 * UInt32(i))
        }
        return value
    }

    private static func writeUInt32LE(_ data: inout Data, at offset: Int, _ value: UInt32) {
        for i in 0..<4 {
            data[offset + i] = UInt8((value >> (8 * UInt32(i))) & 0xff)
        }
    }
}
