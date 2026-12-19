import Foundation

public struct HostGatePatchResult: Sendable {
    public let patchedOffsets: [Int]
    public let patchLength: Int
    public let matchedExperiments: [String]
}

public enum HostGatePatcher {
    /// The access gate moved from a shared experiment to a desktop-specific one in 2.0.101024;
    /// every experiment present in the host is patched.
    public static let experimentNames = [
        "2026-11-phoenix-app-access",
        "2026-12-phoenix-app-access",
        "2026-12-phoenix-app-access-desktop",
        "2027-01-phoenix-app-access",
        "2027-01-phoenix-app-access-desktop",
        "2027-02-phoenix-app-access",
        "2027-02-phoenix-app-access-desktop",
        "2027-03-phoenix-app-access",
        "2027-03-phoenix-app-access-desktop"
    ]

    /// Rust `Some(true)` -> return `1` in the low byte of the return register.
    public static let arm64ReturnTrue: [UInt8] = [0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6] // mov w0, #1; ret
    public static let x64ReturnTrue: [UInt8] = [0xb0, 0x01, 0xc3] // mov al, 1; ret

    /// Patches the Phoenix access gate across all 64-bit Mach-O slices in `bytes`.
    @discardableResult
    public static func patch(bytes: inout Data, expectedArchitecture: MacArchitecture? = nil) throws -> HostGatePatchResult {
        let slices = try MachOImage.parseAllSlices(from: bytes)
        var allOffsets: [Int] = []
        var allExperiments = Set<String>()
        var lastPatchLength = 0

        for slice in slices {
            if let expectedArchitecture, slices.count == 1, slice.cpuType != expectedArchitecture.machOCpuType {
                throw PatcherError.unsupportedArchitecture(
                    "Expected \(expectedArchitecture.rawValue) binary, got Mach-O cpuType=0x\(String(slice.cpuType, radix: 16))."
                )
            }
            guard slice.isArm64 || slice.isX64 else {
                throw PatcherError.unsupportedArchitecture("cpuType=0x\(String(slice.cpuType, radix: 16))")
            }

            let result = try patchSlice(bytes: &bytes, image: slice)
            allOffsets.append(contentsOf: result.patchedOffsets)
            allExperiments.formUnion(result.matchedExperiments)
            lastPatchLength = result.patchLength
        }

        return HostGatePatchResult(
            patchedOffsets: allOffsets.sorted(),
            patchLength: lastPatchLength,
            matchedExperiments: experimentNames.filter { allExperiments.contains($0) }
        )
    }

    private static func patchSlice(bytes: inout Data, image: MachOImage) throws -> HostGatePatchResult {
        let code = try image.section("__TEXT,__text", executable: true)
        let rodata = try image.section("__TEXT,__const")
        let returnTrue = image.isArm64 ? arm64ReturnTrue : x64ReturnTrue
        let functionLookup = try image.buildFunctionLookup(in: bytes, code: code)

        var evaluators = Set<Int>()
        var matchedExperiments: [String] = []

        for experiment in experimentNames {
            let slots: Set<UInt64>
            do {
                slots = try experimentSlots(in: bytes, image: image, rodata: rodata, experiment: experiment)
            } catch PatcherError.missingPhoenixExperiment, PatcherError.missingExperimentTable {
                // Builds older than the experiment simply do not carry it.
                continue
            }

            matchedExperiments.append(experiment)
            let references = image.isArm64
                ? NativeReferences.arm64References(in: bytes, code: code, slots: slots)
                : NativeReferences.x64References(in: bytes, code: code, slots: slots)

            for reference in references {
                let fnRange = try functionLookup.findRange(for: reference.range, patchSize: returnTrue.count)
                let codeOffset = Int(fnRange.start - code.address)
                evaluators.insert(codeOffset)
            }
        }

        guard !matchedExperiments.isEmpty else {
            throw PatcherError.missingPhoenixExperiment(experimentNames)
        }
        guard !evaluators.isEmpty else {
            throw PatcherError.missingExperimentReferences(experimentNames)
        }

        let sortedOffsets = evaluators.sorted().map { code.fileRange.lowerBound + $0 }
        bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for fileOffset in sortedOffsets {
                for (i, byte) in returnTrue.enumerated() {
                    raw[fileOffset + i] = byte
                }
            }
        }

        return HostGatePatchResult(
            patchedOffsets: sortedOffsets,
            patchLength: returnTrue.count,
            matchedExperiments: matchedExperiments
        )
    }

    private static func experimentSlots(
        in data: Data,
        image: MachOImage,
        rodata: MappedSection,
        experiment: String
    ) throws -> Set<UInt64> {
        let needle = Array(experiment.utf8)
        var stringAddresses = Set<UInt64>()
        for offset in BinaryReader.byteSequenceOffsets(in: data, range: rodata.fileRange, needle: needle) {
            stringAddresses.insert(rodata.address &+ UInt64(offset))
        }
        if stringAddresses.isEmpty, let cstring = image.sections["__TEXT,__cstring"] {
            for offset in BinaryReader.byteSequenceOffsets(in: data, range: cstring.fileRange, needle: needle) {
                stringAddresses.insert(cstring.address &+ UInt64(offset))
            }
        }
        guard !stringAddresses.isEmpty else {
            throw PatcherError.missingPhoenixExperiment(experimentNames)
        }

        let width = 8
        let expectedLen = UInt64(needle.count)
        var slots = Set<UInt64>()

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for segment in image.dataSegments {
                let segBase = segment.fileRange.lowerBound
                let segLen = segment.count
                guard segLen >= 2 * width else { continue }
                let alignment = Int((UInt64(width) - (segment.address % UInt64(width))) % UInt64(width))
                var offset = alignment
                let limit = segLen - 2 * width
                while offset <= limit {
                    let lengthField = BinaryReader.readUInt64LE(raw, at: segBase + offset + width)
                    if lengthField == expectedLen {
                        let ptrValue = BinaryReader.readUInt64LE(raw, at: segBase + offset)
                        if let pointer = image.decodePointer(ptrValue), stringAddresses.contains(pointer) {
                            slots.insert(segment.address &+ UInt64(offset))
                        }
                    }
                    offset += width
                }
            }
        }

        guard !slots.isEmpty else {
            throw PatcherError.missingExperimentTable(experiment)
        }

        // Experiment definitions may place slice fields (such as treatment values) before the
        // name slice. Walk up to two preceding small-length entries that point into the image.
        let imageEnd = max(
            rodata.endAddress,
            image.dataSegments.map(\.endAddress).max() ?? 0
        )
        let nameSlots = slots
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for slot in nameSlots {
                guard let segment = image.dataSegments.first(where: { slot >= $0.address && slot < $0.endAddress }) else {
                    continue
                }
                let segBase = segment.fileRange.lowerBound
                let offset = Int(slot - segment.address)
                for step in 1...2 {
                    let prev = offset - step * 2 * width
                    if prev < 0 { break }
                    let lengthField = BinaryReader.readUInt64LE(raw, at: segBase + prev + width)
                    if lengthField == 0 || lengthField > 256 { break }
                    let ptrValue = BinaryReader.readUInt64LE(raw, at: segBase + prev)
                    guard let pointer = image.decodePointer(ptrValue),
                          pointer >= rodata.address, pointer < imageEnd else {
                        break
                    }
                    slots.insert(segment.address &+ UInt64(prev))
                }
            }
        }

        // Follow one level of pointer-table indirection (e.g. GOT / const pointer table).
        let definitions = slots
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for segment in image.dataSegments {
                let segBase = segment.fileRange.lowerBound
                let segLen = segment.count
                guard segLen >= width else { continue }
                let alignment = Int((UInt64(width) - (segment.address % UInt64(width))) % UInt64(width))
                var offset = alignment
                let limit = segLen - width
                while offset <= limit {
                    let ptrValue = BinaryReader.readUInt64LE(raw, at: segBase + offset)
                    if let pointer = image.decodePointer(ptrValue), definitions.contains(pointer) {
                        slots.insert(segment.address &+ UInt64(offset))
                    }
                    offset += width
                }
            }
        }

        return slots
    }
}
