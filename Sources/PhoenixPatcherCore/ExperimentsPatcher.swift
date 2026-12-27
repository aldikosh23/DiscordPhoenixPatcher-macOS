import Foundation

public struct ExperimentsPatchResult: Sendable {
    public let patchedFileOffsets: [Int]
    public let entrySize: Int
    public let alreadyEnabled: Bool
}

public enum ExperimentsPatcher {
    private static let titles = ["DESKTOP_EXPERIMENTS", "Build Overrides", "Developer Options"]
    private static let maxPanels = 256

    private struct JumpTable {
        let address: UInt64
        let branchBase: UInt64
        let entrySize: Int
        let scale: Int64
        let end: Int // offset relative to code section start
        let index: UInt32
        let extraWritten: [UInt32]
        let knownOne: UInt32?
        let x64Table: UInt32
        let x64Target: UInt32
    }

    private struct VisibilityDispatch {
        let table: JumpTable
        let start: Int // offset relative to code section start
        let firstPanel: Int
        let count: Int
        let visibleTarget: (CodeRange) -> (UInt64) -> Bool
    }

    private struct TableTargets {
        let section: MappedSection
        let offset: Int // relative to section.fileRange.lowerBound
        let targets: [UInt64]
    }

    /// Patches the Experiments settings visibility jump table across all 64-bit Mach-O slices in `bytes`.
    @discardableResult
    public static func patch(bytes: inout Data) throws -> ExperimentsPatchResult {
        let slices = try MachOImage.parseAllSlices(from: bytes)
        var patchedOffsets: [Int] = []
        var entrySize = 0
        var allAlreadyEnabled = true

        for slice in slices {
            guard slice.isArm64 || slice.isX64 else {
                throw PatcherError.experimentsPatchFailed(
                    "Experiments settings patching requires a 64-bit x64 or ARM64 Phoenix executable."
                )
            }
            let result = try patchSlice(bytes: &bytes, image: slice)
            patchedOffsets.append(contentsOf: result.patchedFileOffsets)
            entrySize = result.entrySize
            if !result.alreadyEnabled {
                allAlreadyEnabled = false
            }
        }

        return ExperimentsPatchResult(
            patchedFileOffsets: patchedOffsets,
            entrySize: entrySize,
            alreadyEnabled: allAlreadyEnabled
        )
    }

    private static func patchSlice(bytes: inout Data, image: MachOImage) throws -> ExperimentsPatchResult {
        let code = try image.section("__TEXT,__text", executable: true)
        let rodata = try image.section("__TEXT,__const")
        let cstring = try image.section("__TEXT,__cstring")
        let strings = [cstring, rodata]
        let sections = [rodata, code]
        let functionLookup = try image.buildFunctionLookup(in: bytes, code: code)
        let isArm64 = image.isArm64

        let (table, panels) = try findTitleTable(
            in: bytes,
            code: code,
            strings: strings,
            sections: sections,
            functionLookup: functionLookup,
            isArm64: isArm64
        )

        var nearby = Set<UInt64>()
        let maxPanel = panels.max() ?? 0
        if maxPanel + 1 <= maxPanels {
            for count in (maxPanel + 1)...maxPanels {
                nearby.insert(table.address &+ UInt64(count * table.entrySize))
            }
        }

        let refs = isArm64
            ? NativeReferences.arm64References(in: bytes, code: code, slots: nearby)
            : NativeReferences.x64References(in: bytes, code: code, slots: nearby)

        struct Candidate {
            let section: MappedSection
            let entrySize: Int
            let offset: Int
            let source: Int
            let alreadyEnabled: Bool
        }

        var candidates: [Candidate] = []
        for reference in refs {
            let relOffset = Int(reference.start - code.address)
            let dispatch: VisibilityDispatch? = isArm64
                ? readArm64VisibilityDispatch(in: bytes, code: code, offset: relOffset)
                : readX64VisibilityDispatch(in: bytes, code: code, offset: relOffset)
            guard let dispatch,
                  dispatch.table.address == reference.target,
                  dispatch.count <= maxPanels else {
                continue
            }

            let indices = panels.map { $0 - dispatch.firstPanel }
            if indices.contains(where: { $0 < 0 || $0 >= dispatch.count }) {
                continue
            }

            let refRange = CodeRange(
                start: code.address &+ UInt64(dispatch.start),
                end: code.address &+ UInt64(dispatch.table.end)
            )
            let range = try functionLookup.findRange(for: refRange)
            let inlineTable = dispatch.table.address >= code.address && dispatch.table.address < code.endAddress
            let end = inlineTable ? min(range.end, dispatch.table.address) : range.end
            guard let entries = readTargets(
                in: bytes,
                sections: sections,
                table: dispatch.table,
                start: range.start,
                end: end,
                count: dispatch.count
            ), entries.targets.count == dispatch.count else {
                continue
            }

            let experimentsIdx = indices[0]
            let buildOverridesIdx = indices[1]
            let developerOptionsIdx = indices[2]
            let targets = entries.targets
            let returnsTrue = dispatch.visibleTarget(range)
            let restricted = targets[buildOverridesIdx]
            if restricted != targets[developerOptionsIdx] || returnsTrue(restricted) {
                continue
            }

            let visibleSet = Set(targets.enumerated().compactMap { idx, target in
                (idx != experimentsIdx && returnsTrue(target)) ? target : nil
            })
            if visibleSet.count == 1, let visibleTarget = visibleSet.first,
               (targets[experimentsIdx] == restricted || targets[experimentsIdx] == visibleTarget),
               let sourceIndex = targets.firstIndex(of: visibleTarget) {
                let entrySize = dispatch.table.entrySize
                let offset = entries.offset + experimentsIdx * entrySize
                let source = entries.offset + sourceIndex * entrySize
                candidates.append(
                    Candidate(
                        section: entries.section,
                        entrySize: entrySize,
                        offset: offset,
                        source: source,
                        alreadyEnabled: targets[experimentsIdx] == visibleTarget
                    )
                )
            }
        }

        if candidates.isEmpty, isArm64,
           let rangeOffsets = patchArm64VisibilityRange(in: &bytes, code: code, titleBase: table.branchBase, panels: panels) {
            return ExperimentsPatchResult(patchedFileOffsets: rangeOffsets, entrySize: 4, alreadyEnabled: false)
        }

        guard candidates.count == 1, let candidate = candidates.first else {
            throw PatcherError.experimentsPatchFailed(
                "Could not uniquely identify the Phoenix Experiments settings visibility entry."
            )
        }

        let dstFileOffset = candidate.section.fileRange.lowerBound + candidate.offset
        let srcFileOffset = candidate.section.fileRange.lowerBound + candidate.source
        if !candidate.alreadyEnabled {
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                for i in 0..<candidate.entrySize {
                    raw[dstFileOffset + i] = raw[srcFileOffset + i]
                }
            }
        }

        return ExperimentsPatchResult(
            patchedFileOffsets: [dstFileOffset],
            entrySize: candidate.entrySize,
            alreadyEnabled: candidate.alreadyEnabled
        )
    }

    /// Some builds follow the title switch with a range check instead of a visibility table.
    /// Excludes only Experiments from the restricted range. Returns patched file offsets.
    private static func patchArm64VisibilityRange(
        in bytes: inout Data,
        code: MappedSection,
        titleBase: UInt64,
        panels: [Int]
    ) -> [Int]? {
        guard panels.count >= 3 else { return nil }
        let experiments = panels[0]
        let overrides = panels[1]
        let developer = panels[2]
        guard overrides == experiments + 1, developer == overrides + 1 else { return nil }

        let codeLength = code.count
        guard codeLength > 124 else { return nil }
        let start = titleBase >= code.address ? Int(titleBase - code.address) : 0
        let end = min(start + 4096, codeLength - 124)
        guard end >= start else { return nil }

        let base = code.fileRange.lowerBound
        var matches: [Int] = []
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            @inline(__always) func read(_ off: Int) -> UInt32 {
                BinaryReader.readUInt32LE(raw, at: base + off)
            }
            @inline(__always) func imm(_ instruction: UInt32) -> Int {
                Int((instruction >> 10) & 0xfff)
            }
            @inline(__always) func matchesOp(_ instruction: UInt32, _ mask: UInt32, _ opcode: UInt32) -> Bool {
                ((instruction ^ opcode) & mask) == 0
            }

            var offset = start
            while offset <= end {
                // SUB w8, w9, #first; CMP w8, #count; B.HS default; LSR x8, x1, #56
                let sub = read(offset)
                let first = imm(sub)
                let expMinusTwo = UInt32(truncatingIfNeeded: experiments - 2) << 10
                if matchesOp(sub, 0xffc0_03ff, 0x5100_0128),
                   first == experiments || first == overrides,
                   read(offset + 4) == (0x7100_011f | (UInt32(developer + 1 - first) << 10)),
                   read(offset + 8) == 0x5400_0142,
                   read(offset + 12) == 0xd378_fc28,
                   // The default case skips two other panels and returns true.
                   read(offset + 48) == (0x7100_013f | expMinusTwo),
                   read(offset + 52) == 0x5400_00a0,
                   read(offset + 56) == (0x7100_013f | (UInt32(developer + 1) << 10)),
                   read(offset + 60) == 0x5400_01e1,
                   read(offset + 120) == 0x5280_0028 {
                    matches.append(offset)
                }
                offset += 4
            }
        }

        guard matches.count == 1 else { return nil }
        let first = base + matches[0]
        let words: [UInt32] = [
            0x5100_0128 | (UInt32(overrides) << 10),
            0x7100_011f | (UInt32(2) << 10)
        ]
        for (index, word) in words.enumerated() {
            var little = word.littleEndian
            let fileOffset = first + index * 4
            withUnsafeBytes(of: &little) { (p: UnsafeRawBufferPointer) in
                for i in 0..<4 {
                    bytes[fileOffset + i] = p[i]
                }
            }
        }
        return [first, first + 4]
    }

    private static func stringAddresses(in data: Data, sections: [MappedSection], string: String) -> [UInt64] {
        let needle = Array(string.utf8)
        var result: [UInt64] = []
        for section in sections {
            for offset in BinaryReader.byteSequenceOffsets(in: data, range: section.fileRange, needle: needle) {
                result.append(section.address &+ UInt64(offset))
            }
        }
        return result
    }

    private static func readTargets(
        in data: Data,
        sections: [MappedSection],
        table: JumpTable,
        start: UInt64,
        end: UInt64,
        count: Int = maxPanels
    ) -> TableTargets? {
        guard let section = sections.first(where: { table.address >= $0.address && table.address < $0.endAddress }) else {
            return nil
        }

        let offset = Int(table.address - section.address)
        let limit = min(offset + count * table.entrySize, section.count)
        var targets: [UInt64] = []
        targets.reserveCapacity(min(count, maxPanels))

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = section.fileRange.lowerBound
            var entry = offset
            while entry + table.entrySize <= limit {
                let displacement: Int64
                if table.entrySize == 1 {
                    displacement = Int64(raw[base + entry])
                } else if table.entrySize == 2 {
                    displacement = Int64(BinaryReader.readUInt16LE(raw, at: base + entry))
                } else {
                    displacement = Int64(BinaryReader.readInt32LE(raw, at: base + entry))
                }
                let targetSigned = Int64(bitPattern: table.branchBase) &+ displacement * table.scale
                let target = UInt64(bitPattern: targetSigned)
                if target < start || target >= end {
                    break
                }
                targets.append(target)
                entry += table.entrySize
            }
        }

        return TableTargets(section: section, offset: offset, targets: targets)
    }

    private static func findTitleTable(
        in data: Data,
        code: MappedSection,
        strings: [MappedSection],
        sections: [MappedSection],
        functionLookup: FunctionLookup,
        isArm64: Bool
    ) throws -> (table: JumpTable, panels: [Int]) {
        let labels = titles.map { stringAddresses(in: data, sections: strings, string: $0) }
        let labelSets = labels.map { Set($0) }
        let allLabels = Set(labels.flatMap { $0 })
        let references = isArm64
            ? NativeReferences.arm64References(in: data, code: code, slots: allLabels)
            : NativeReferences.x64References(in: data, code: code, slots: allLabels)

        let step = isArm64 ? 4 : 1
        var candidates: [(table: JumpTable, panels: [Int])] = []
        var checkedFunctions = Set<UInt64>()

        for reference in references where labelSets[0].contains(reference.target) {
            let fnRange = try functionLookup.findRange(for: reference.range)
            if !checkedFunctions.insert(fnRange.start).inserted {
                continue
            }
            let within = references.filter { $0.start >= fnRange.start && $0.end <= fnRange.end }
            let branches = labelSets.map { addresses in
                within.filter { addresses.contains($0.target) }
            }
            if branches.contains(where: { $0.isEmpty }) {
                continue
            }
            guard let minStart = within.map(\.start).min() else { continue }
            let firstTitle = Int(minStart - code.address)
            var offset = Int(fnRange.start - code.address)
            while offset < firstTitle {
                let table = isArm64
                    ? readArm64JumpTable(in: data, code: code, offset: offset)
                    : readX64JumpTable(in: data, code: code, offset: offset)
                if let table, table.end <= firstTitle,
                   let entries = readTargets(
                       in: data,
                       sections: sections,
                       table: table,
                       start: code.address &+ UInt64(table.end),
                       end: fnRange.end
                   )?.targets,
                   !entries.isEmpty {
                    let panels: [Int] = branches.map { matches in
                        let indices = Set(matches.map { match -> Int in
                            guard let target = entries.filter({ $0 <= match.start }).max(),
                                  let firstIndex = entries.firstIndex(of: target),
                                  let lastIndex = entries.lastIndex(of: target),
                                  firstIndex == lastIndex else {
                                return -1
                            }
                            return firstIndex
                        })
                        return indices.count == 1 ? (indices.first ?? -1) : -1
                    }
                    if panels.allSatisfy({ $0 >= 0 }) && Set(panels).count == titles.count {
                        candidates.append((table, panels))
                    }
                }
                offset += step
            }
        }

        if candidates.count == 1 {
            return candidates[0]
        }
        if candidates.isEmpty,
           ["devtools-experiments", "settings-show-dev-tools"].allSatisfy({
               !stringAddresses(in: data, sections: strings, string: $0).isEmpty
           }) {
            throw PatcherError.experimentsPatchFailed(
                "This build places Experiments inside Dev Tools and has no standalone Experiments entry."
            )
        }
        throw PatcherError.experimentsPatchFailed(
            "Could not uniquely identify the Phoenix settings panel title table."
        )
    }

    // MARK: - ARM64 Jump Table & Visibility Dispatch

    @inline(__always)
    private static func matchesMask(_ instruction: UInt32, _ mask: UInt32, _ opcode: UInt32) -> Bool {
        ((instruction ^ opcode) & mask) == 0
    }

    @inline(__always)
    private static func reg(_ instruction: UInt32, shift: UInt32 = 0) -> UInt32 {
        (instruction >> shift) & 31
    }

    @inline(__always)
    private static func imm12(_ instruction: UInt32) -> UInt32 {
        (instruction >> 10) & 0xfff
    }

    @inline(__always)
    private static func moveOne(_ instruction: UInt32) -> UInt32? {
        matchesMask(instruction, 0xffff_ffe0, 0x5280_0020) ? reg(instruction) : nil
    }

    private static func readArm64JumpTable(in data: Data, code: MappedSection, offset: Int) -> JumpTable? {
        guard offset >= 0, offset <= code.count - 32 else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> JumpTable? in
            let base = code.fileRange.lowerBound
            @inline(__always) func read(_ off: Int) -> UInt32 {
                BinaryReader.readUInt32LE(raw, at: base + off)
            }

            let page = read(offset)
            guard matchesMask(page, 0x9f00_0000, 0x9000_0000) else { return nil }

            let add = read(offset + 4)
            let tableReg = reg(page)
            guard matchesMask(add, 0xffc0_03ff, 0x9100_0000 | (tableReg << 5) | tableReg) else {
                return nil
            }

            let extra = read(offset + 8)
            let bitExtract = matchesMask(extra, 0xffc0_0000, 0xd340_0000)
            let baseOffset = offset + (bitExtract ? 12 : 8)
            let adrInsn = read(baseOffset)
            let load = read(baseOffset + 4)
            let addOffset = read(baseOffset + 8)
            let targetReg = reg(adrInsn)
            let indexReg = reg(load, shift: 16)
            let loadReg = reg(load)
            let entrySize: Int
            if matchesMask(load, 0xffe0_fc00, 0x3860_6800) {
                entrySize = 1
            } else if matchesMask(load, 0xffe0_fc00, 0x7860_7800) {
                entrySize = 2
            } else {
                return nil
            }

            guard matchesMask(adrInsn, 0x9f00_0000, 0x1000_0000),
                  reg(load, shift: 5) == tableReg,
                  tableReg != indexReg,
                  targetReg != tableReg,
                  targetReg != indexReg,
                  loadReg != targetReg,
                  !(bitExtract && (reg(extra) == tableReg || reg(extra) == indexReg)),
                  addOffset == (0x8b00_0800 | (loadReg << 16) | (targetReg << 5) | targetReg) else {
                return nil
            }

            let knownOne = moveOne(read(baseOffset + 12))
            let branchOffset = baseOffset + (knownOne == nil ? 12 : 16)
            guard read(branchOffset) == (0xd61f_0000 | (targetReg << 5)),
                  knownOne != targetReg else {
                return nil
            }

            var written: [UInt32] = [tableReg, targetReg, loadReg]
            if bitExtract {
                written.append(reg(extra))
            }

            let tableAddr = NativeReferences.arm64PcRelativeAddress(
                instruction: page,
                pc: code.address &+ UInt64(offset)
            ) &+ UInt64(imm12(add))
            let branchBase = NativeReferences.arm64PcRelativeAddress(
                instruction: adrInsn,
                pc: code.address &+ UInt64(baseOffset)
            )

            return JumpTable(
                address: tableAddr,
                branchBase: branchBase,
                entrySize: entrySize,
                scale: 4,
                end: branchOffset + 4,
                index: indexReg,
                extraWritten: written,
                knownOne: knownOne,
                x64Table: 0,
                x64Target: 0
            )
        }
    }

    private static func readArm64VisibilityDispatch(
        in data: Data,
        code: MappedSection,
        offset: Int
    ) -> VisibilityDispatch? {
        guard offset >= 20, let table = readArm64JumpTable(in: data, code: code, offset: offset) else {
            return nil
        }

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> VisibilityDispatch? in
            let base = code.fileRange.lowerBound
            @inline(__always) func read(_ off: Int) -> UInt32 {
                BinaryReader.readUInt32LE(raw, at: base + off)
            }

            let bitExtract = matchesMask(read(offset - 4), 0xffc0_0000, 0xd340_0000)
            let bounds = offset - (bitExtract ? 8 : 4)
            let compare = read(bounds - 4)
            let cset = matchesMask(read(bounds - 8), 0xffff_0fe0, 0x1a9f_07e0)
            let start = bounds - (cset ? 12 : 8)
            guard start >= 0 else { return nil }
            let sub = read(start)

            guard matchesMask(read(bounds), 0xff00_001f, 0x5400_0008),
                  matchesMask(compare, 0xffc0_03ff, 0x7100_001f | (table.index << 5)),
                  matchesMask(sub, 0xffc0_001f, 0x5100_0000 | table.index),
                  !(cset && reg(read(bounds - 8)) == table.index),
                  !(bitExtract && reg(read(offset - 4)) == table.index) else {
                return nil
            }

            var written = [table.index] + table.extraWritten
            if cset {
                written.append(reg(read(bounds - 8)))
            }
            if bitExtract {
                written.append(reg(read(offset - 4)))
            }

            let capturedKnownOne = table.knownOne
            let capturedWritten = written
            let capturedData = data

            return VisibilityDispatch(
                table: table,
                start: start,
                firstPanel: Int(imm12(sub)),
                count: Int(imm12(compare)) + 1,
                visibleTarget: { range in
                    arm64VisibleTarget(
                        in: capturedData,
                        code: code,
                        switchStart: start,
                        knownOne: capturedKnownOne,
                        written: capturedWritten,
                        range: range
                    )
                }
            )
        }
    }

    private static func arm64VisibleTarget(
        in data: Data,
        code: MappedSection,
        switchStart: Int,
        knownOne initialKnownOne: UInt32?,
        written: [UInt32],
        range: CodeRange
    ) -> (UInt64) -> Bool {
        let first = Int(range.start - code.address)
        let end = Int(range.end - code.address)
        var resolvedKnownOne = initialKnownOne

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = code.fileRange.lowerBound
            @inline(__always) func read(_ off: Int) -> UInt32 {
                BinaryReader.readUInt32LE(raw, at: base + off)
            }

            for offset in [first, first + 4] {
                if resolvedKnownOne != nil || offset + 8 > switchStart || offset < 0 {
                    break
                }
                let initialized = moveOne(read(offset))
                let branch = read(offset + 4)
                let imm14 = Int((Int32(bitPattern: branch) << 13) >> 18)
                let target = offset + 4 + imm14 * 4
                if let initialized,
                   matchesMask(branch, 0x7f00_0000, 0x3600_0000),
                   target == switchStart,
                   !written.contains(initialized) {
                    resolvedKnownOne = initialized
                }
            }
        }

        let finalKnownOne = resolvedKnownOne
        return { address in
            guard address >= code.address else { return false }
            var offset = Int(address - code.address)
            guard offset >= first, offset <= end - 4 else { return false }

            return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                let base = code.fileRange.lowerBound
                @inline(__always) func read(_ off: Int) -> UInt32 {
                    BinaryReader.readUInt32LE(raw, at: base + off)
                }

                let initialized = moveOne(read(offset))
                let result = initialized ?? finalKnownOne
                if initialized != nil {
                    offset += 4
                }
                guard let result, result != 31, offset <= end - 4 else {
                    return false
                }
                let branch = read(offset)
                let outlined = matchesMask(branch, 0xfc00_0000, 0x1400_0000)
                if outlined {
                    let imm26 = Int((Int32(bitPattern: branch) << 6) >> 6)
                    offset += imm26 * 4
                }
                let maxLimit = outlined ? code.count : end
                return offset >= 0 &&
                    offset <= maxLimit - 8 &&
                    read(offset) == (0x1200_0000 | (result << 5)) &&
                    read(offset + 4) == 0xd65f_03c0
            }
        }
    }

    // MARK: - x86_64 Jump Table & Visibility Dispatch

    private static func readX64JumpTable(in data: Data, code: MappedSection, offset: Int) -> JumpTable? {
        guard offset >= 0, offset <= code.count - 16 else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> JumpTable? in
            let base = code.fileRange.lowerBound
            @inline(__always) func byte(_ off: Int) -> UInt8 { raw[base + off] }

            let b0 = byte(offset)
            guard (b0 & 0xfb) == 0x48, byte(offset + 1) == 0x8d else { return nil }

            let lea = byte(offset + 2)
            let table = UInt32(((b0 & 4) << 1) | ((lea >> 3) & 7))
            let rex = byte(offset + 7)
            let operand = byte(offset + 9)
            let sib = byte(offset + 10)
            let target = UInt32(((rex & 4) << 1) | ((operand >> 3) & 7))
            let index = UInt32(((rex & 2) << 2) | ((sib >> 3) & 7))

            let moveRexBits: UInt32 = 0x48 | ((target >> 3) << 2) | ((index >> 3) << 1) | (table >> 3)
            let moveOperandBits: UInt32 = 4 | ((target & 7) << 3)
            let moveSibBits: UInt32 = 0x80 | ((index & 7) << 3) | (table & 7)
            let moveRex = UInt8(moveRexBits)
            let moveOperand = UInt8(moveOperandBits)
            let moveSib = UInt8(moveSibBits)

            guard (lea & 0xc7) == 5,
                  byte(offset + 7) == moveRex,
                  byte(offset + 8) == 0x63,
                  byte(offset + 9) == moveOperand,
                  byte(offset + 10) == moveSib,
                  (table & 7) != 5,
                  table != 4,
                  index != 4,
                  target != 4,
                  table != index,
                  target != table else {
                return nil
            }

            let add = offset + 11
            let opcode = byte(add + 1)
            guard opcode == 0x01 || opcode == 0x03 else { return nil }
            let (r, rm) = opcode == 0x01 ? (table, target) : (target, table)
            let addRexBits: UInt32 = 0x48 | ((r >> 3) << 2) | (rm >> 3)
            let addOperandBits: UInt32 = 0xc0 | ((r & 7) << 3) | (rm & 7)
            let addRex = UInt8(addRexBits)
            let addOperand = UInt8(addOperandBits)
            let jump: [UInt8] = target < 8
                ? [0xff, UInt8(0xe0 | target)]
                : [0x41, 0xff, UInt8(0xe0 | (target & 7))]

            guard add + 3 + jump.count <= code.count,
                  byte(add) == addRex,
                  byte(add + 1) == opcode,
                  byte(add + 2) == addOperand else {
                return nil
            }
            for (i, expected) in jump.enumerated() where byte(add + 3 + i) != expected {
                return nil
            }

            let disp = Int64(BinaryReader.readInt32LE(raw, at: base + offset + 3))
            let tableAddr = UInt64(bitPattern: Int64(bitPattern: code.address &+ UInt64(offset + 7)) &+ disp)

            return JumpTable(
                address: tableAddr,
                branchBase: tableAddr,
                entrySize: 4,
                scale: 1,
                end: add + 3 + jump.count,
                index: index,
                extraWritten: [],
                knownOne: nil,
                x64Table: table,
                x64Target: target
            )
        }
    }

    private static func readX64VisibilityDispatch(
        in data: Data,
        code: MappedSection,
        offset: Int
    ) -> VisibilityDispatch? {
        guard let table = readX64JumpTable(in: data, code: code, offset: offset),
              table.index != 0, table.x64Table != 0, table.x64Target != 0 else {
            return nil
        }

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> VisibilityDispatch? in
            let base = code.fileRange.lowerBound
            @inline(__always) func byte(_ off: Int) -> UInt8 { raw[base + off] }

            let compare = offset - 5
            let indexLow = UInt8(table.index & 7)
            let extendedIndex = table.index >= 8 ? 1 : 0
            let lea = compare - 3 - extendedIndex * 2
            let start = lea - 2
            guard start >= 0, compare + 3 < code.count else { return nil }

            let operand = byte(lea + extendedIndex + 1)
            let displacement = byte(lea + extendedIndex + 2)
            let firstPanel = -Int(Int8(bitPattern: displacement))
            let limit = Int(byte(compare + 2))

            guard byte(start) == 0xb0,
                  byte(start + 1) == 0x01,
                  (extendedIndex == 0 || (byte(lea) == 0x44 && byte(compare - 1) == 0x41)),
                  byte(lea + extendedIndex) == 0x8d,
                  (operand & 0xf8) == (0x40 | (indexLow << 3)),
                  (operand & 7) != 4,
                  firstPanel >= 0,
                  limit <= 0x7f,
                  byte(compare) == 0x83,
                  byte(compare + 1) == (0xf8 | indexLow),
                  byte(compare + 3) == 0x77 else {
                return nil
            }

            let capturedData = data
            return VisibilityDispatch(
                table: table,
                start: start,
                firstPanel: firstPanel,
                count: limit + 1,
                visibleTarget: { range in
                    { target in
                        x64ReturnsTrue(in: capturedData, code: code, target: target, functionStart: range.start)
                    }
                }
            )
        }
    }

    private static func x64ReturnsTrue(
        in data: Data,
        code: MappedSection,
        target: UInt64,
        functionStart: UInt64
    ) -> Bool {
        guard target >= code.address, functionStart >= code.address else { return false }
        let offset = Int(target - code.address)
        let fnOff = Int(functionStart - code.address)
        guard offset >= 0, offset < code.count else { return false }

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let base = code.fileRange.lowerBound
            if raw[base + offset] == 0xc3 {
                return true
            }
            guard fnOff >= 0, fnOff + 4 <= code.count, offset + 2 <= code.count else {
                return false
            }
            return raw[base + fnOff] == 0x55 &&
                raw[base + fnOff + 1] == 0x48 &&
                raw[base + fnOff + 2] == 0x89 &&
                raw[base + fnOff + 3] == 0xe5 &&
                raw[base + offset] == 0x5d &&
                raw[base + offset + 1] == 0xc3
        }
    }
}
