import Foundation

/// Bypasses the Phoenix build-expiry checks that would otherwise disable a
/// patched build a couple of weeks after release.
///
/// Ported from the upstream desktop patcher (`src/desktop/expiry.ts`).
public enum BuildExpiryPatcher {
    private static let weekMs: UInt32 = 7 * 24 * 60 * 60 * 1000
    private static let twoWeeksMs: UInt32 = 2 * weekMs

    private static let x64Guards: [[UInt8]] = [
        [0x80, 0x7f, 0x11, 0, 0x74, 4, 0x31, 0xc0, 0x5d, 0xc3],
        [0x31, 0xc0, 0x80, 0x7e, 0x11, 0, 0x74, 7, 0x89, 7, 0x48, 0x89, 0xf8, 0x5d, 0xc3]
    ]

    private static func u32LE(_ value: UInt32) -> [UInt8] {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Array($0) }
    }

    private static func words(_ values: [UInt32]) -> [UInt8] {
        values.flatMap { u32LE($0) }
    }

    private static let arm64Guards: [[UInt8]] = [
        words([0x3940_4409, 0x3600_0089, 0xd280_0000, 0xaa09_03e1, 0xd65f_03c0]),
        words([0x3940_4409, 0x3600_0069, 0xb900_011f, 0xd65f_03c0])
    ]

    /// ARM64 materializes the millisecond constants with MOVZ/MOVK pairs.
    private static func arm64Constant(_ value: UInt32, register: UInt32) -> [UInt8] {
        let low = 0x5280_0000 | ((value & 0xffff) << 5) | register
        let high = 0x72a0_0000 | (((value >> 16) & 0xffff) << 5) | register
        return u32LE(low) + u32LE(high)
    }

    /// Patches the build-expiry branches in every 64-bit Mach-O slice in `bytes`.
    /// Returns the patched file offsets.
    @discardableResult
    public static func patch(bytes: inout Data, expectedArchitecture: MacArchitecture? = nil) throws -> [Int] {
        let slices = try MachOImage.parseAllSlices(from: bytes)
        var patched: [Int] = []
        for slice in slices {
            if let expectedArchitecture, slices.count == 1, slice.cpuType != expectedArchitecture.machOCpuType {
                throw PatcherError.unsupportedArchitecture(
                    "Expected \(expectedArchitecture.rawValue) binary, got Mach-O cpuType=0x\(String(slice.cpuType, radix: 16))."
                )
            }
            guard slice.isArm64 || slice.isX64 else {
                throw PatcherError.unsupportedArchitecture("cpuType=0x\(String(slice.cpuType, radix: 16))")
            }
            patched.append(contentsOf: try patchSlice(bytes: &bytes, image: slice))
        }
        return patched
    }

    private static func patchSlice(bytes: inout Data, image: MachOImage) throws -> [Int] {
        let code = try image.section("__TEXT,__text", executable: true)
        let arm64 = image.isArm64
        let guards = arm64 ? arm64Guards : x64Guards
        let warning = arm64 ? arm64Constant(weekMs, register: 10) : u32LE(weekMs)

        var branches: [Int] = []
        for (index, guardBytes) in guards.enumerated() {
            let expiry = arm64
                ? arm64Constant(twoWeeksMs, register: UInt32(9 + index))
                : u32LE(twoWeeksMs)
            // The x64 state guard starts with xor eax, eax before the comparison.
            let branch = (!arm64 && index == 1) ? 6 : 4

            var matches: [Int] = []
            for offset in BinaryReader.byteSequenceOffsets(in: bytes, range: code.fileRange, needle: guardBytes) {
                if arm64 && offset % 4 != 0 {
                    continue
                }
                let bodyStart = code.fileRange.lowerBound + offset
                let bodyCount = min(256, code.fileRange.upperBound - bodyStart)
                let body = Array(bytes[bodyStart..<(bodyStart + bodyCount)])

                if body[branch] == 0x75 {
                    let target = branch + 2 + Int(body[branch + 1])
                    let tail: [UInt8] = [0x89, 7, 0x48, 0x89, 0xf8, 0xc3]
                    if target + tail.count > body.count || Array(body[target..<(target + tail.count)]) != tail {
                        continue
                    }
                }

                guard let deadline = firstIndex(of: expiry, in: body),
                      let notice = firstIndex(of: warning, in: body),
                      deadline < notice else {
                    continue
                }
                matches.append(offset + branch)
            }

            guard matches.count == 1 else {
                throw PatcherError.buildExpiryPatchFailed(
                    "Could not uniquely identify the Phoenix build expiry check #\(index + 1) (found \(matches.count) matches)."
                )
            }
            branches.append(matches[0])
        }

        var patched: [Int] = []
        for branch in branches {
            let absolute = code.fileRange.lowerBound + branch
            if arm64 {
                let nop = u32LE(0xd503_201f)
                for (i, byte) in nop.enumerated() {
                    bytes[absolute + i] = byte
                }
            } else if bytes[absolute] == 0x75 {
                bytes[absolute] = 0xeb
            } else {
                bytes[absolute] = 0x90
                bytes[absolute + 1] = 0x90
            }
            patched.append(absolute)
        }
        return patched
    }

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        let limit = haystack.count - needle.count
        var i = 0
        while i <= limit {
            if haystack[i] == needle[0] {
                var ok = true
                var j = 1
                while j < needle.count {
                    if haystack[i + j] != needle[j] {
                        ok = false
                        break
                    }
                    j += 1
                }
                if ok { return i }
            }
            i += 1
        }
        return nil
    }
}
