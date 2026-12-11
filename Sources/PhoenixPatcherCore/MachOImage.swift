import Foundation

/// Parsed 64-bit Mach-O slice (inside either a thin Mach-O binary or a Universal/Fat binary).
public struct MachOImage: Sendable {
    public let sliceOffset: Int
    public let sliceSize: Int
    public let cpuType: UInt32
    public let textBase: UInt64
    public let pointerFormat: UInt16?
    public let sections: [String: MappedSection]
    public let dataSegments: [MappedSection]
    public let functionStartsRange: Range<Int>?

    public var isArm64: Bool { cpuType == 0x0100_000c }
    public var isX64: Bool { cpuType == 0x0100_0007 }

    // S_ZEROFILL (0x1), S_GB_ZEROFILL (0xc), S_THREAD_LOCAL_ZEROFILL (0x12) have no file contents.
    private static let zeroFillTypes: Set<UInt32> = [0x1, 0xc, 0x12]

    /// Extracts all 64-bit Mach-O slices from `data` (handles thin Mach-O and Universal/Fat binaries).
    public static func parseAllSlices(from data: Data) throws -> [MachOImage] {
        guard data.count >= 8 else {
            throw PatcherError.invalidMachO("File is too small to be a valid Mach-O executable.")
        }

        let magicLE = data.withUnsafeBytes { BinaryReader.readUInt32LE($0, at: 0) }
        if magicLE == 0xfeed_facf {
            return [try parseSlice(from: data, sliceOffset: 0, sliceSize: data.count)]
        }

        let magicBE = data.withUnsafeBytes { BinaryReader.readUInt32BE($0, at: 0) }
        if magicBE == 0xcafe_babe || magicBE == 0xcafe_babf {
            let isFat64 = (magicBE == 0xcafe_babf)
            let archCount = Int(data.withUnsafeBytes { BinaryReader.readUInt32BE($0, at: 4) })
            let entrySize = isFat64 ? 32 : 20
            guard archCount > 0, 8 + archCount * entrySize <= data.count else {
                throw PatcherError.invalidMachO("Invalid Universal (Fat) Mach-O header.")
            }

            var slices: [MachOImage] = []
            for index in 0..<archCount {
                let entryOffset = 8 + index * entrySize
                let (offset, size): (Int, Int) = try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    if isFat64 {
                        let offU64 = BinaryReader.readUInt64BE(raw, at: entryOffset + 8)
                        let szU64 = BinaryReader.readUInt64BE(raw, at: entryOffset + 16)
                        guard let off = Int(exactly: offU64), let sz = Int(exactly: szU64) else {
                            throw PatcherError.invalidMachO("Fat Mach-O slice offset or size overflows.")
                        }
                        return (off, sz)
                    } else {
                        let off = Int(BinaryReader.readUInt32BE(raw, at: entryOffset + 8))
                        let sz = Int(BinaryReader.readUInt32BE(raw, at: entryOffset + 12))
                        return (off, sz)
                    }
                }
                guard offset >= 0, size >= 32, offset + size <= data.count else {
                    throw PatcherError.invalidMachO("Fat Mach-O slice is outside the file.")
                }
                let sliceMagic = data.withUnsafeBytes { BinaryReader.readUInt32LE($0, at: offset) }
                if sliceMagic == 0xfeed_facf {
                    slices.append(try parseSlice(from: data, sliceOffset: offset, sliceSize: size))
                }
            }
            guard !slices.isEmpty else {
                throw PatcherError.invalidMachO("Universal binary contains no 64-bit Mach-O slices.")
            }
            return slices
        }

        throw PatcherError.invalidMachO("Expected a 64-bit Mach-O executable.")
    }

    public static func parseSlice(from data: Data, sliceOffset: Int, sliceSize: Int) throws -> MachOImage {
        guard sliceSize >= 32, sliceOffset >= 0, sliceOffset + sliceSize <= data.count else {
            throw PatcherError.invalidMachO("Expected a 64-bit Mach-O executable.")
        }

        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let magic = BinaryReader.readUInt32LE(raw, at: sliceOffset)
            guard magic == 0xfeed_facf else {
                throw PatcherError.invalidMachO("Expected a 64-bit Mach-O binary (magic 0xfeedfacf).")
            }

            func readFixedName(at absoluteOffset: Int) -> String {
                var end = 0
                while end < 16 && raw[absoluteOffset + end] != 0 {
                    end += 1
                }
                let bytes = (0..<end).map { raw[absoluteOffset + $0] }
                return String(decoding: bytes, as: UTF8.self)
            }

            let cpuType = BinaryReader.readUInt32LE(raw, at: sliceOffset + 4)
            let ncmds = BinaryReader.readUInt32LE(raw, at: sliceOffset + 16)

            var dataSegments: [MappedSection] = []
            var sections: [String: MappedSection] = [:]
            var functionStartsRange: Range<Int>?
            var pointerFormat: UInt16?
            var textBase: UInt64 = 0

            var command = 32
            for _ in 0..<ncmds {
                guard command + 8 <= sliceSize else {
                    throw PatcherError.invalidMachO("Mach-O load command is outside the file.")
                }
                let cmdAbs = sliceOffset + command
                let type = BinaryReader.readUInt32LE(raw, at: cmdAbs)
                let size = Int(BinaryReader.readUInt32LE(raw, at: cmdAbs + 4))
                guard size >= 8, command + size <= sliceSize else {
                    throw PatcherError.invalidMachO("Invalid Mach-O load command.")
                }

                if type == 0x19 { // LC_SEGMENT_64
                    guard size >= 72 else {
                        throw PatcherError.invalidMachO("Truncated LC_SEGMENT_64 load command.")
                    }
                    let segmentName = readFixedName(at: cmdAbs + 8)
                    let address = BinaryReader.readUInt64LE(raw, at: cmdAbs + 24)
                    guard let fileOffset = Int(exactly: BinaryReader.readUInt64LE(raw, at: cmdAbs + 40)),
                          let fileSize = Int(exactly: BinaryReader.readUInt64LE(raw, at: cmdAbs + 48)) else {
                        throw PatcherError.invalidMachO("Mach-O segment \(segmentName) has invalid offset or size.")
                    }
                    let initProt = BinaryReader.readUInt32LE(raw, at: cmdAbs + 60)
                    let executable = (initProt & 4) != 0
                    let nsects = Int(BinaryReader.readUInt32LE(raw, at: cmdAbs + 64))

                    guard fileOffset >= 0, fileSize >= 0, fileOffset <= sliceSize - fileSize else {
                        throw PatcherError.invalidMachO("Mach-O segment \(segmentName) is outside the file.")
                    }
                    if segmentName == "__TEXT" {
                        textBase = address
                    }
                    if fileSize > 0 && segmentName != "__LINKEDIT" && !executable {
                        let absStart = sliceOffset + fileOffset
                        dataSegments.append(
                            MappedSection(
                                address: address,
                                fileRange: absStart..<(absStart + fileSize),
                                executable: false
                            )
                        )
                    }

                    guard 72 + nsects * 80 <= size else {
                        throw PatcherError.invalidMachO("Sections of segment \(segmentName) exceed LC_SEGMENT_64 size.")
                    }
                    for sectionIdx in 0..<nsects {
                        let header = cmdAbs + 72 + sectionIdx * 80
                        let flags = BinaryReader.readUInt32LE(raw, at: header + 64)
                        if Self.zeroFillTypes.contains(flags & 0xff) {
                            continue
                        }
                        let sectionOffset = Int(BinaryReader.readUInt32LE(raw, at: header + 48))
                        guard let sectionSize = Int(exactly: BinaryReader.readUInt64LE(raw, at: header + 40)),
                              sectionOffset >= 0, sectionSize >= 0, sectionOffset <= sliceSize - sectionSize else {
                            throw PatcherError.invalidMachO("Mach-O section is outside the file.")
                        }
                        let secName = readFixedName(at: header)
                        let secSegName = readFixedName(at: header + 16)
                        let secAddr = BinaryReader.readUInt64LE(raw, at: header + 32)
                        let secExec = (flags & 0x8000_0400) != 0
                        let absStart = sliceOffset + sectionOffset
                        sections["\(secSegName),\(secName)"] = MappedSection(
                            address: secAddr,
                            fileRange: absStart..<(absStart + sectionSize),
                            executable: secExec
                        )
                    }
                } else if type == 0x26 { // LC_FUNCTION_STARTS
                    guard size >= 16 else {
                        throw PatcherError.invalidMachO("Truncated LC_FUNCTION_STARTS load command.")
                    }
                    let offset = Int(BinaryReader.readUInt32LE(raw, at: cmdAbs + 8))
                    let dataSize = Int(BinaryReader.readUInt32LE(raw, at: cmdAbs + 12))
                    guard offset >= 0, dataSize >= 0, offset + dataSize <= sliceSize else {
                        throw PatcherError.invalidMachO("LC_FUNCTION_STARTS is outside the file.")
                    }
                    let absStart = sliceOffset + offset
                    functionStartsRange = absStart..<(absStart + dataSize)
                } else if type == 0x8000_0034 { // LC_DYLD_CHAINED_FIXUPS
                    guard size >= 16 else {
                        throw PatcherError.invalidMachO("Truncated LC_DYLD_CHAINED_FIXUPS load command.")
                    }
                    let fixups = Int(BinaryReader.readUInt32LE(raw, at: cmdAbs + 8))
                    guard fixups >= 0, fixups + 8 <= sliceSize else {
                        throw PatcherError.invalidMachO("LC_DYLD_CHAINED_FIXUPS is outside the file.")
                    }
                    let startsRel = Int(BinaryReader.readUInt32LE(raw, at: sliceOffset + fixups + 4))
                    let starts = fixups + startsRel
                    guard starts >= 0, starts + 4 <= sliceSize else {
                        throw PatcherError.invalidMachO("dyld chained starts table is outside the file.")
                    }
                    let segCount = Int(BinaryReader.readUInt32LE(raw, at: sliceOffset + starts))
                    guard starts + 4 + segCount * 4 <= sliceSize else {
                        throw PatcherError.invalidMachO("dyld chained segment offsets are outside the file.")
                    }
                    for segment in 0..<segCount {
                        let segInfoOffset = Int(BinaryReader.readUInt32LE(raw, at: sliceOffset + starts + 4 + segment * 4))
                        if segInfoOffset != 0 {
                            let fmtOffset = starts + segInfoOffset + 6
                            guard fmtOffset + 2 <= sliceSize else {
                                throw PatcherError.invalidMachO("dyld chained segment header is outside the file.")
                            }
                            pointerFormat = BinaryReader.readUInt16LE(raw, at: sliceOffset + fmtOffset)
                        }
                    }
                }

                command += size
            }

            if let pointerFormat, pointerFormat != 2 && pointerFormat != 6 {
                throw PatcherError.invalidMachO("Unsupported Mach-O chained pointer format \(pointerFormat).")
            }

            return MachOImage(
                sliceOffset: sliceOffset,
                sliceSize: sliceSize,
                cpuType: cpuType,
                textBase: textBase,
                pointerFormat: pointerFormat,
                sections: sections,
                dataSegments: dataSegments,
                functionStartsRange: functionStartsRange
            )
        }
    }

    public func section(_ name: String, executable: Bool = false) throws -> MappedSection {
        guard let entry = sections[name], entry.count > 0, (!executable || entry.executable) else {
            throw PatcherError.invalidMachO("Missing Mach-O section \(name).")
        }
        return entry
    }

    /// Decodes either a plain 64-bit pointer or a dyld chained rebase pointer (formats 2 and 6).
    @inline(__always)
    public func decodePointer(_ value: UInt64) -> UInt64? {
        guard let pointerFormat else {
            return value
        }
        // Chained binds have bit 63 set; skip them.
        if (value >> 63) != 0 {
            return nil
        }
        // Chained rebases store the target in the low 36 bits and the top byte in bits 36..43.
        let low36 = value & 0x0000_000f_ffff_ffff
        let high8 = ((value >> 36) & 0xff) << 56
        let target = low36 &+ high8
        return pointerFormat == 6 ? (textBase &+ target) : target
    }

    public func buildFunctionLookup(in data: Data, code: MappedSection) throws -> FunctionLookup {
        guard let fnRange = functionStartsRange else {
            throw PatcherError.invalidMachO("Phoenix host patching requires Mach-O LC_FUNCTION_STARTS.")
        }
        var starts: [UInt64] = []
        starts.reserveCapacity(fnRange.count / 2)

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var address = textBase
            var offset = fnRange.lowerBound
            let limit = fnRange.upperBound
            while offset < limit && raw[offset] != 0 {
                var delta: UInt64 = 0
                var shift: UInt64 = 0
                var byte: UInt8
                repeat {
                    guard offset < limit else { break }
                    byte = raw[offset]
                    offset += 1
                    delta &+= UInt64(byte & 0x7f) << shift
                    shift &+= 7
                } while (byte & 0x80) != 0
                address &+= delta
                starts.append(address)
            }
        }

        return FunctionLookup(starts: starts, codeStart: code.address, codeEnd: code.endAddress)
    }
}

public struct FunctionLookup: Sendable {
    public let starts: [UInt64]
    public let codeStart: UInt64
    public let codeEnd: UInt64

    public func findRange(for reference: CodeRange, patchSize: Int = 0) throws -> CodeRange {
        var low = 0
        var high = starts.count
        while low < high {
            let middle = (low + high) >> 1
            if starts[middle] <= reference.start {
                low = middle + 1
            } else {
                high = middle
            }
        }

        let index = low - 1
        guard index >= 0 else {
            throw PatcherError.invalidMachO("Phoenix host experiment reference has no function boundary.")
        }
        let start = starts[index]
        let nextStart = (index + 1 < starts.count) ? starts[index + 1] : codeEnd
        let end = min(nextStart, codeEnd)
        guard start >= codeStart, reference.end <= end, start &+ UInt64(patchSize) <= end else {
            throw PatcherError.invalidMachO("Phoenix host experiment reference is outside a patchable function.")
        }
        return CodeRange(start: start, end: end)
    }
}
