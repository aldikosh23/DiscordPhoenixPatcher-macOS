import Foundation

public enum NativeReferences {
    /// Decodes an ARM64 `ADR` or `ADRP` PC-relative target address.
    @inline(__always)
    public static func arm64PcRelativeAddress(instruction: UInt32, pc: UInt64) -> UInt64 {
        let immLo = (instruction >> 29) & 0x3
        let immHi = (instruction >> 5) & 0x7ffff
        let raw = Int32(bitPattern: (immHi << 2) | immLo)
        let displacement = Int64((raw << 11) >> 11)
        if (instruction & 0x8000_0000) != 0 {
            let pageBase = pc & ~UInt64(0xfff)
            return UInt64(bitPattern: Int64(bitPattern: pageBase) &+ displacement * 4096)
        } else {
            return UInt64(bitPattern: Int64(bitPattern: pc) &+ displacement)
        }
    }

    /// Scans an ARM64 code section for `ADRP` followed within 16 bytes by `ADD` or `LDR` targeting `slots`.
    public static func arm64References(in data: Data, code: MappedSection, slots: Set<UInt64>) -> [CodeReference] {
        guard !slots.isEmpty, code.count >= 8 else { return [] }
        var results: [CodeReference] = []

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = code.fileRange.lowerBound
            let count = code.count
            let limit = count - 8
            var offset = 0
            while offset <= limit {
                let instruction = BinaryReader.readUInt32LE(raw, at: base + offset)
                if (instruction & 0x9f00_0000) == 0x9000_0000 {
                    let pc = code.address &+ UInt64(offset)
                    let page = arm64PcRelativeAddress(instruction: instruction, pc: pc)
                    let reg = instruction & 31
                    let end = min(offset + 16, count - 4)
                    var next = offset + 4
                    while next <= end {
                        let partner = BinaryReader.readUInt32LE(raw, at: base + next)
                        if ((partner >> 5) & 31) == reg {
                            let opcode = partner & 0xffc0_0000
                            if opcode == 0x9100_0000 || opcode == 0xf940_0000 {
                                let displacement = UInt64((partner >> 10) & 0xfff)
                                let target = page &+ (opcode == 0xf940_0000 ? displacement * 8 : displacement)
                                if slots.contains(target) {
                                    results.append(
                                        CodeReference(
                                            start: pc,
                                            end: code.address &+ UInt64(next + 4),
                                            target: target
                                        )
                                    )
                                    break
                                }
                            }
                        }
                        next += 4
                    }
                }
                offset += 4
            }
        }

        return results
    }

    /// Scans an x86_64 code section for RIP-relative `MOV` (`0x8b`) or `LEA` (`0x8d`) targeting `slots`.
    public static func x64References(in data: Data, code: MappedSection, slots: Set<UInt64>) -> [CodeReference] {
        guard !slots.isEmpty, code.count >= 7 else { return [] }
        var results: [CodeReference] = []

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = code.fileRange.lowerBound
            let count = code.count
            let lastIndex = count - 6
            for opcode: UInt8 in [0x8b, 0x8d] {
                var index = 1
                while index <= lastIndex {
                    if raw[base + index] == opcode {
                        let prefix = raw[base + index - 1]
                        if (prefix == 0x48 || prefix == 0x4c) && (raw[base + index + 1] & 0xc7) == 5 {
                            let pc = code.address &+ UInt64(index - 1)
                            let disp = Int64(BinaryReader.readInt32LE(raw, at: base + index + 2))
                            let target = UInt64(bitPattern: Int64(bitPattern: pc &+ 7) &+ disp)
                            if slots.contains(target) {
                                results.append(CodeReference(start: pc, end: pc &+ 7, target: target))
                            }
                        }
                    }
                    index += 1
                }
            }
        }

        return results
    }
}
