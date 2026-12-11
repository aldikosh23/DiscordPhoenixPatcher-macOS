import Compression
import CryptoKit
import Foundation
import XCTest
@testable import PhoenixPatcherCore

final class PhoenixPatcherCoreTests: XCTestCase {

    // MARK: - SHA-256 Parsing

    func testParseSHA256HexAndSRI() throws {
        let hex = "21555e6dec2bcceb5e2b5efdb976d0f92d1a1e75192a4be76527dc17ea7bf831"
        XCTAssertEqual(try parseSHA256(hex.uppercased()), hex)

        let rawBytes = stride(from: 0, to: hex.count, by: 2).map { idx -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: idx)
            let end = hex.index(start, offsetBy: 2)
            return UInt8(hex[start..<end], radix: 16)!
        }
        let sri = "sha256-\(Data(rawBytes).base64EncodedString())"
        XCTAssertEqual(try parseSHA256(sri), hex)

        XCTAssertThrowsError(try parseSHA256("not-a-hash"))
        XCTAssertThrowsError(try parseSHA256("sha256-AAAA"))
    }

    // MARK: - Entitlements Sanitization

    func testSanitizeEntitlementsStripsRestrictedKeys() {
        let original: [String: Any] = [
            "com.apple.application-identifier": "53Q6R32WPB.com.hnc.DiscordDevelopment",
            "com.apple.developer.team-identifier": "53Q6R32WPB",
            "com.apple.developer.associated-domains": ["webcredentials:discord.com"],
            "com.apple.developer.usernotifications.communication": true,
            "keychain-access-groups": ["53Q6R32WPB.com.hnc.DiscordDevelopment"],
            "com.apple.private.something": true,
            "com.apple.security.device.audio-input": true,
            "com.apple.security.device.camera": true,
            "com.apple.security.network.client": true
        ]

        let (sanitized, stripped) = MacOSCodeSigner.sanitizeEntitlements(original, ensureMainDefaults: true)

        XCTAssertTrue(stripped.contains("com.apple.application-identifier"))
        XCTAssertTrue(stripped.contains("com.apple.developer.team-identifier"))
        XCTAssertTrue(stripped.contains("com.apple.developer.associated-domains"))
        XCTAssertTrue(stripped.contains("com.apple.developer.usernotifications.communication"))
        XCTAssertTrue(stripped.contains("keychain-access-groups"))
        XCTAssertTrue(stripped.contains("com.apple.private.something"))

        XCTAssertNil(sanitized["com.apple.application-identifier"])
        XCTAssertNil(sanitized["keychain-access-groups"])
        XCTAssertEqual(sanitized["com.apple.security.device.audio-input"] as? Bool, true)
        XCTAssertEqual(sanitized["com.apple.security.device.camera"] as? Bool, true)
        XCTAssertEqual(sanitized["com.apple.security.cs.disable-library-validation"] as? Bool, true)
        XCTAssertEqual(sanitized["com.apple.security.cs.allow-jit"] as? Bool, true)
    }

    // MARK: - ARM64 PC-Relative Decoding

    func testArm64PcRelativeAddressPositiveAndNegative() {
        // ADRP x0, +2 pages (imm = 2 -> immlo = 2, immhi = 0)
        let adrpPos = encodeADRP(rd: 0, pc: 0x1_0000_4008, target: 0x1_0000_6000)
        XCTAssertEqual(
            NativeReferences.arm64PcRelativeAddress(instruction: adrpPos, pc: 0x1_0000_4008),
            0x1_0000_6000
        )

        // ADRP x3, -3 pages
        let adrpNeg = encodeADRP(rd: 3, pc: 0x1_0000_8014, target: 0x1_0000_5000)
        XCTAssertEqual(
            NativeReferences.arm64PcRelativeAddress(instruction: adrpNeg, pc: 0x1_0000_8014),
            0x1_0000_5000
        )

        // ADR x1, -16 bytes
        let adrNeg = encodeADR(rd: 1, delta: -16)
        XCTAssertEqual(
            NativeReferences.arm64PcRelativeAddress(instruction: adrNeg, pc: 0x1_0000_4020),
            0x1_0000_4010
        )
    }

    // MARK: - Synthetic ARM64 Mach-O Host Gate Patching (Chained Fixups Format 6 + GOT Indirection)

    func testHostGatePatchArm64WithChainedFixupsAndIndirection() throws {
        let textBase: UInt64 = 0x1_0000_0000
        let textAddr = textBase + 0x1000
        let constAddr = textBase + 0x2000
        let dataAddr = textBase + 0x3000

        let expName = "2026-12-phoenix-app-access-desktop"
        var constBytes = Data(expName.utf8)
        constBytes.append(0)

        // Data segment contains:
        //  offset 0x00: Rust &str { ptr (chained format 6 offset from textBase), len }
        //  offset 0x20: GOT/table entry pointing to dataAddr + 0x00 (chained format 6 offset)
        var dataBytes = Data(repeating: 0, count: 0x100)
        appendUInt64LE(into: &dataBytes, at: 0x00, value: constAddr - textBase)
        appendUInt64LE(into: &dataBytes, at: 0x08, value: UInt64(expName.utf8.count))
        appendUInt64LE(into: &dataBytes, at: 0x20, value: dataAddr - textBase)

        // Two functions in __TEXT,__text:
        //  fn1 at +0x00 (size 16): ADRP x0, dataAddr; ADD x0, x0, #0; NOP; RET
        //  fn2 at +0x10 (size 16): ADRP x1, dataAddr; LDR x1, [x1, #0x20]; NOP; RET
        var codeBytes = Data()
        appendUInt32LE(&codeBytes, encodeADRP(rd: 0, pc: textAddr + 0x00, target: dataAddr))
        appendUInt32LE(&codeBytes, encodeADDImm(rd: 0, rn: 0, imm12: 0x00))
        appendUInt32LE(&codeBytes, 0xd503_201f) // nop
        appendUInt32LE(&codeBytes, 0xd65f_03c0) // ret

        appendUInt32LE(&codeBytes, encodeADRP(rd: 1, pc: textAddr + 0x10, target: dataAddr))
        appendUInt32LE(&codeBytes, encodeLDR64UnsignedImm(rt: 1, rn: 1, byteOffset: 0x20))
        appendUInt32LE(&codeBytes, 0xd503_201f) // nop
        appendUInt32LE(&codeBytes, 0xd65f_03c0) // ret

        var macho = buildSyntheticMachO(
            cpuType: MacArchitecture.arm64.machOCpuType,
            textBase: textBase,
            codeBytes: codeBytes,
            constBytes: constBytes,
            cstringBytes: Data("unused\0".utf8),
            dataBytes: dataBytes,
            functionOffsetsFromTextBase: [0x1000, 0x1010],
            chainedPointerFormat: 6
        )

        let result = try HostGatePatcher.patch(bytes: &macho, expectedArchitecture: .arm64)
        XCTAssertEqual(result.matchedExperiments, [expName])
        XCTAssertEqual(result.patchedOffsets.count, 2)
        XCTAssertEqual(result.patchLength, 8)

        for offset in result.patchedOffsets {
            let patched = Array(macho[offset..<(offset + 8)])
            XCTAssertEqual(patched, HostGatePatcher.arm64ReturnTrue)
        }
    }

    // MARK: - Synthetic x86_64 Mach-O Host Gate Patching

    func testHostGatePatchX64() throws {
        let textBase: UInt64 = 0x1_0000_0000
        let textAddr = textBase + 0x1000
        let constAddr = textBase + 0x2000
        let dataAddr = textBase + 0x3000

        let expName = "2026-11-phoenix-app-access"
        var constBytes = Data(expName.utf8)
        constBytes.append(0)

        var dataBytes = Data(repeating: 0, count: 0x80)
        // Direct pointer (no chained fixups)
        appendUInt64LE(into: &dataBytes, at: 0x00, value: constAddr)
        appendUInt64LE(into: &dataBytes, at: 0x08, value: UInt64(expName.utf8.count))

        // Function at +0x00: LEA RAX, [RIP + disp32] -> dataAddr; RET
        var codeBytes = Data()
        let disp = Int32(Int64(bitPattern: dataAddr) - Int64(bitPattern: textAddr + 7))
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x05])
        appendInt32LE(&codeBytes, disp)
        codeBytes.append(0xc3) // ret

        var macho = buildSyntheticMachO(
            cpuType: MacArchitecture.x64.machOCpuType,
            textBase: textBase,
            codeBytes: codeBytes,
            constBytes: constBytes,
            cstringBytes: Data("unused\0".utf8),
            dataBytes: dataBytes,
            functionOffsetsFromTextBase: [0x1000],
            chainedPointerFormat: nil
        )

        let result = try HostGatePatcher.patch(bytes: &macho, expectedArchitecture: .x64)
        XCTAssertEqual(result.matchedExperiments, [expName])
        XCTAssertEqual(result.patchedOffsets.count, 1)
        let off = result.patchedOffsets[0]
        XCTAssertEqual(Array(macho[off..<(off + 3)]), HostGatePatcher.x64ReturnTrue)
    }

    // MARK: - Synthetic x86_64 Mach-O Experiments Patching

    func testExperimentsPatchX64() throws {
        let textBase: UInt64 = 0x1_0000_0000
        let textAddr = textBase + 0x1000
        let constAddr = textBase + 0x2000
        let cstringAddr = textBase + 0x2800
        let dataAddr = textBase + 0x3000

        // Strings in __TEXT,__cstring
        var cstringBytes = Data()
        let sExpAddr = cstringAddr + UInt64(cstringBytes.count)
        cstringBytes.append(contentsOf: "DESKTOP_EXPERIMENTS\0".utf8)
        let sBuildAddr = cstringAddr + UInt64(cstringBytes.count)
        cstringBytes.append(contentsOf: "Build Overrides\0".utf8)
        let sDevAddr = cstringAddr + UInt64(cstringBytes.count)
        cstringBytes.append(contentsOf: "Developer Options\0".utf8)

        // Two jump tables back-to-back in __TEXT,__const:
        // Title table at constAddr + 0x00: 4 int32 entries (panels 0..3)
        // Visibility table at constAddr + 0x10: 4 int32 entries (panels 0..3)
        let titleTableAddr = constAddr
        let visTableAddr = constAddr + 16

        // Build title function at textAddr + 0x00:
        //   LEA rcx, [rip + titleTable]      (7 bytes: 48 8d 0d disp32)  table=rcx(1)
        //   MOVSXD rdx, [rcx + rsi*4]        (4 bytes: 48 63 14 b1)      target=rdx(2), index=rsi(6)
        //   ADD rdx, rcx                     (3 bytes: 48 01 ca)
        //   JMP rdx                          (2 bytes: ff e2)
        //   Total dispatch = 16 bytes (0x00..0x10)
        //   Case 0 (panel 0, normal):        0x10: NOP; RET (2 bytes)
        //   Case 1 (panel 1, EXPERIMENTS):   0x12: LEA rax, [rip+sExp]; RET (8 bytes)
        //   Case 2 (panel 2, BuildOverrides):0x1a: LEA rax, [rip+sBuild]; RET (8 bytes)
        //   Case 3 (panel 3, DevOptions):    0x22: LEA rax, [rip+sDev]; RET (8 bytes)
        var codeBytes = Data()
        let titleFnStart = textAddr
        let tDisp = Int32(Int64(bitPattern: titleTableAddr) - Int64(bitPattern: titleFnStart + 7))
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x0d])
        appendInt32LE(&codeBytes, tDisp)
        codeBytes.append(contentsOf: [0x48, 0x63, 0x14, 0xb1])
        codeBytes.append(contentsOf: [0x48, 0x01, 0xca])
        codeBytes.append(contentsOf: [0xff, 0xe2])

        let tCase0 = textAddr + UInt64(codeBytes.count)
        codeBytes.append(contentsOf: [0x90, 0xc3])

        let tCase1 = textAddr + UInt64(codeBytes.count)
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x05])
        appendInt32LE(&codeBytes, Int32(Int64(bitPattern: sExpAddr) - Int64(bitPattern: tCase1 + 7)))
        codeBytes.append(0xc3)

        let tCase2 = textAddr + UInt64(codeBytes.count)
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x05])
        appendInt32LE(&codeBytes, Int32(Int64(bitPattern: sBuildAddr) - Int64(bitPattern: tCase2 + 7)))
        codeBytes.append(0xc3)

        let tCase3 = textAddr + UInt64(codeBytes.count)
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x05])
        appendInt32LE(&codeBytes, Int32(Int64(bitPattern: sDevAddr) - Int64(bitPattern: tCase3 + 7)))
        codeBytes.append(0xc3)

        // Pad to 0x40
        while codeBytes.count < 0x40 { codeBytes.append(0x90) }

        // Visibility function at textAddr + 0x40:
        //   0x40: MOV AL, 1                  (2 bytes: b0 01)
        //   0x42: LEA esi, [rdi - 0]         (3 bytes: 8d 77 00)  index=esi(6), firstPanel=0
        //   0x45: CMP esi, 3                 (3 bytes: 83 fe 03)  count=4
        //   0x48: JA default                 (2 bytes: 77 12)
        //   0x4a: LEA rcx, [rip + visTable]  (7 bytes: 48 8d 0d disp32)
        //   0x51: MOVSXD rdx, [rcx + rsi*4]  (4 bytes: 48 63 14 b1)
        //   0x55: ADD rdx, rcx               (3 bytes: 48 01 ca)
        //   0x58: JMP rdx                    (2 bytes: ff e2)
        //   0x5a (visible target): RET       (1 byte: c3)
        //   0x5b (restricted target): XOR EAX, EAX; RET (3 bytes: 31 c0 c3)
        let visFnOffset = codeBytes.count
        let visFnStart = textAddr + UInt64(visFnOffset)
        codeBytes.append(contentsOf: [0xb0, 0x01])
        codeBytes.append(contentsOf: [0x8d, 0x77, 0x00])
        codeBytes.append(contentsOf: [0x83, 0xfe, 0x03])
        codeBytes.append(contentsOf: [0x77, 0x11]) // jump to restricted
        let leaPC = textAddr + UInt64(codeBytes.count)
        let vDisp = Int32(Int64(bitPattern: visTableAddr) - Int64(bitPattern: leaPC + 7))
        codeBytes.append(contentsOf: [0x48, 0x8d, 0x0d])
        appendInt32LE(&codeBytes, vDisp)
        codeBytes.append(contentsOf: [0x48, 0x63, 0x14, 0xb1])
        codeBytes.append(contentsOf: [0x48, 0x01, 0xca])
        codeBytes.append(contentsOf: [0xff, 0xe2])
        let vVisibleTarget = textAddr + UInt64(codeBytes.count)
        codeBytes.append(0xc3)
        let vRestrictedTarget = textAddr + UInt64(codeBytes.count)
        codeBytes.append(contentsOf: [0x31, 0xc0, 0xc3])

        // Populate __TEXT,__const jump tables
        var constBytes = Data()
        for target in [tCase0, tCase1, tCase2, tCase3] {
            appendInt32LE(&constBytes, Int32(Int64(bitPattern: target) - Int64(bitPattern: titleTableAddr)))
        }
        // Visibility: panel 0 visible, panels 1(Experiments), 2(BuildOverrides), 3(DevOptions) restricted
        for target in [vVisibleTarget, vRestrictedTarget, vRestrictedTarget, vRestrictedTarget] {
            appendInt32LE(&constBytes, Int32(Int64(bitPattern: target) - Int64(bitPattern: visTableAddr)))
        }

        var macho = buildSyntheticMachO(
            cpuType: MacArchitecture.x64.machOCpuType,
            textBase: textBase,
            codeBytes: codeBytes,
            constBytes: constBytes,
            cstringBytes: cstringBytes,
            dataBytes: Data(repeating: 0, count: 0x40),
            functionOffsetsFromTextBase: [0x1000, UInt64(0x1000 + visFnOffset)],
            chainedPointerFormat: nil
        )

        let patchResult = try ExperimentsPatcher.patch(bytes: &macho)
        XCTAssertFalse(patchResult.alreadyEnabled)
        XCTAssertEqual(patchResult.entrySize, 4)

        // Re-running should detect alreadyEnabled == true (idempotent!)
        let secondResult = try ExperimentsPatcher.patch(bytes: &macho)
        XCTAssertTrue(secondResult.alreadyEnabled)
        XCTAssertEqual(visFnStart, textBase + 0x1040)
        XCTAssertEqual(dataAddr, textBase + 0x3000)
    }

    // MARK: - Brotli + GNU LongLink Tar Extraction

    func testBrotliTarExtractionWithLongPathAndSHA256() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("phoenix-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let longRelPath = "files/Discord Development.app/Contents/Frameworks/" +
            "Chromium Embedded Framework.framework/Resources/" +
            "very_long_nested_directory_name_exceeding_100_characters/hello.txt"
        XCTAssertGreaterThan(longRelPath.count, 100)

        var tar = Data()
        tar.append(makeTarEntry(path: "delta_manifest.json", content: Data("{}".utf8), mode: 0o644))
        tar.append(makeTarEntry(path: longRelPath, content: Data("hello phoenix".utf8), mode: 0o755))
        tar.append(Data(repeating: 0, count: 1024)) // EOF blocks

        let compressed = try compressBrotli(tar)
        let distroURL = tempDir.appendingPathComponent("test.distro")
        try compressed.write(to: distroURL)

        let expectedSHA = SHA256.hash(data: compressed).map { String(format: "%02x", $0) }.joined()
        let outDir = tempDir.appendingPathComponent("out")

        let result = try BrotliTarExtractor.extractDistro(
            from: distroURL,
            to: outDir,
            expectedSHA256: expectedSHA
        )
        XCTAssertEqual(result.sha256, expectedSHA)
        XCTAssertEqual(result.extractedFiles.count, 1)

        let extractedFile = outDir.appendingPathComponent(String(longRelPath.dropFirst("files/".count)))
        let content = try String(contentsOf: extractedFile, encoding: .utf8)
        XCTAssertEqual(content, "hello phoenix")

        let perms = (try fm.attributesOfItem(atPath: extractedFile.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o755)
    }

    // MARK: - Test Helpers

    private func encodeADRP(rd: UInt32, pc: UInt64, target: UInt64) -> UInt32 {
        let pcPage = Int64(bitPattern: pc & ~UInt64(0xfff))
        let targetPage = Int64(bitPattern: target & ~UInt64(0xfff))
        let deltaPages = (targetPage - pcPage) / 4096
        let imm21 = UInt32(bitPattern: Int32(deltaPages)) & 0x1f_ffff
        let immlo = imm21 & 3
        let immhi = (imm21 >> 2) & 0x7_ffff
        return 0x9000_0000 | (immlo << 29) | (immhi << 5) | (rd & 31)
    }

    private func encodeADR(rd: UInt32, delta: Int32) -> UInt32 {
        let imm21 = UInt32(bitPattern: delta) & 0x1f_ffff
        let immlo = imm21 & 3
        let immhi = (imm21 >> 2) & 0x7_ffff
        return 0x1000_0000 | (immlo << 29) | (immhi << 5) | (rd & 31)
    }

    private func encodeADDImm(rd: UInt32, rn: UInt32, imm12: UInt32) -> UInt32 {
        0x9100_0000 | ((imm12 & 0xfff) << 10) | ((rn & 31) << 5) | (rd & 31)
    }

    private func encodeLDR64UnsignedImm(rt: UInt32, rn: UInt32, byteOffset: UInt32) -> UInt32 {
        0xf940_0000 | (((byteOffset / 8) & 0xfff) << 10) | ((rn & 31) << 5) | (rt & 31)
    }

    private func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private func appendInt32LE(_ data: inout Data, _ value: Int32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private func appendUInt64LE(_ data: inout Data, _ value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private func appendUInt64LE(into data: inout Data, at offset: Int, value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { raw in
            for i in 0..<8 {
                data[offset + i] = raw[i]
            }
        }
    }

    private func fixed16(_ s: String) -> Data {
        var d = Data(s.utf8.prefix(16))
        while d.count < 16 { d.append(0) }
        return d
    }

    private func encodeULEB128(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private func buildSyntheticMachO(
        cpuType: UInt32,
        textBase: UInt64,
        codeBytes: Data,
        constBytes: Data,
        cstringBytes: Data,
        dataBytes: Data,
        functionOffsetsFromTextBase: [UInt64],
        chainedPointerFormat: UInt16?
    ) -> Data {
        let textFileOff = 0x1000
        let constFileOff = 0x2000
        let cstringFileOff = 0x2800
        let dataFileOff = 0x3000
        let linkeditFileOff = 0x4000

        // Build LC_FUNCTION_STARTS blob
        var fnStartsBlob = Data()
        var prev: UInt64 = 0
        for off in functionOffsetsFromTextBase.sorted() {
            fnStartsBlob.append(contentsOf: encodeULEB128(off - prev))
            prev = off
        }
        fnStartsBlob.append(0)

        // Build LC_DYLD_CHAINED_FIXUPS blob if requested
        var fixupsBlob = Data()
        if let fmt = chainedPointerFormat {
            // header: starts_offset = 16 at offset +4
            appendUInt32LE(&fixupsBlob, 0) // fixups_version
            appendUInt32LE(&fixupsBlob, 16) // starts_offset
            appendUInt32LE(&fixupsBlob, 0)
            appendUInt32LE(&fixupsBlob, 0)
            // dyld_chained_starts_in_image at +16: seg_count = 1, seg_info_offset[0] = 8
            appendUInt32LE(&fixupsBlob, 1)
            appendUInt32LE(&fixupsBlob, 8)
            // dyld_chained_starts_in_segment at +24: pointer_format at +6
            appendUInt32LE(&fixupsBlob, 24)
            appendUInt16LE(&fixupsBlob, 0x4000)
            appendUInt16LE(&fixupsBlob, fmt)
            appendUInt64LE(&fixupsBlob, 0)
        }

        let fnStartsFileOff = linkeditFileOff
        let fixupsFileOff = linkeditFileOff + 0x100

        // Build load commands
        var loadCommands = Data()
        var ncmds: UInt32 = 0

        // 1. LC_SEGMENT_64 __TEXT with 3 sections (__text, __const, __cstring)
        ncmds += 1
        let textCmdSize: UInt32 = 72 + 3 * 80
        appendUInt32LE(&loadCommands, 0x19)
        appendUInt32LE(&loadCommands, textCmdSize)
        loadCommands.append(fixed16("__TEXT"))
        appendUInt64LE(&loadCommands, textBase) // vmaddr
        appendUInt64LE(&loadCommands, 0x3000) // vmsize
        appendUInt64LE(&loadCommands, 0) // fileoff
        appendUInt64LE(&loadCommands, 0x3000) // filesize
        appendUInt32LE(&loadCommands, 5) // maxprot
        appendUInt32LE(&loadCommands, 5) // initprot (R|X)
        appendUInt32LE(&loadCommands, 3) // nsects
        appendUInt32LE(&loadCommands, 0) // flags

        func appendSection(name: String, seg: String, addr: UInt64, size: Int, fileOff: Int, flags: UInt32) {
            loadCommands.append(fixed16(name))
            loadCommands.append(fixed16(seg))
            appendUInt64LE(&loadCommands, addr)
            appendUInt64LE(&loadCommands, UInt64(size))
            appendUInt32LE(&loadCommands, UInt32(fileOff))
            appendUInt32LE(&loadCommands, 4) // align
            appendUInt32LE(&loadCommands, 0) // reloff
            appendUInt32LE(&loadCommands, 0) // nreloc
            appendUInt32LE(&loadCommands, flags)
            appendUInt32LE(&loadCommands, 0)
            appendUInt32LE(&loadCommands, 0)
            appendUInt32LE(&loadCommands, 0)
        }

        appendSection(name: "__text", seg: "__TEXT", addr: textBase + 0x1000, size: codeBytes.count, fileOff: textFileOff, flags: 0x8000_0400)
        appendSection(name: "__const", seg: "__TEXT", addr: textBase + 0x2000, size: constBytes.count, fileOff: constFileOff, flags: 0)
        appendSection(name: "__cstring", seg: "__TEXT", addr: textBase + 0x2800, size: cstringBytes.count, fileOff: cstringFileOff, flags: 2)

        // 2. LC_SEGMENT_64 __DATA
        ncmds += 1
        appendUInt32LE(&loadCommands, 0x19)
        appendUInt32LE(&loadCommands, 72)
        loadCommands.append(fixed16("__DATA"))
        appendUInt64LE(&loadCommands, textBase + 0x3000)
        appendUInt64LE(&loadCommands, 0x1000)
        appendUInt64LE(&loadCommands, UInt64(dataFileOff))
        appendUInt64LE(&loadCommands, UInt64(dataBytes.count))
        appendUInt32LE(&loadCommands, 3)
        appendUInt32LE(&loadCommands, 3) // R|W (non-executable)
        appendUInt32LE(&loadCommands, 0)
        appendUInt32LE(&loadCommands, 0)

        // 3. LC_FUNCTION_STARTS
        ncmds += 1
        appendUInt32LE(&loadCommands, 0x26)
        appendUInt32LE(&loadCommands, 16)
        appendUInt32LE(&loadCommands, UInt32(fnStartsFileOff))
        appendUInt32LE(&loadCommands, UInt32(fnStartsBlob.count))

        // 4. LC_DYLD_CHAINED_FIXUPS (optional)
        if chainedPointerFormat != nil {
            ncmds += 1
            appendUInt32LE(&loadCommands, 0x8000_0034)
            appendUInt32LE(&loadCommands, 16)
            appendUInt32LE(&loadCommands, UInt32(fixupsFileOff))
            appendUInt32LE(&loadCommands, UInt32(fixupsBlob.count))
        }

        // Assemble final binary image
        var file = Data(repeating: 0, count: 0x5000)
        var header = Data()
        appendUInt32LE(&header, 0xfeed_facf) // MH_MAGIC_64
        appendUInt32LE(&header, cpuType)
        appendUInt32LE(&header, 0) // cpusubtype
        appendUInt32LE(&header, 2) // MH_EXECUTE
        appendUInt32LE(&header, ncmds)
        appendUInt32LE(&header, UInt32(loadCommands.count))
        appendUInt32LE(&header, 0) // flags
        appendUInt32LE(&header, 0) // reserved

        file.replaceSubrange(0..<header.count, with: header)
        file.replaceSubrange(32..<(32 + loadCommands.count), with: loadCommands)
        file.replaceSubrange(textFileOff..<(textFileOff + codeBytes.count), with: codeBytes)
        file.replaceSubrange(constFileOff..<(constFileOff + constBytes.count), with: constBytes)
        file.replaceSubrange(cstringFileOff..<(cstringFileOff + cstringBytes.count), with: cstringBytes)
        file.replaceSubrange(dataFileOff..<(dataFileOff + dataBytes.count), with: dataBytes)
        file.replaceSubrange(fnStartsFileOff..<(fnStartsFileOff + fnStartsBlob.count), with: fnStartsBlob)
        if !fixupsBlob.isEmpty {
            file.replaceSubrange(fixupsFileOff..<(fixupsFileOff + fixupsBlob.count), with: fixupsBlob)
        }
        return file
    }

    private func makeTarHeader(name: String, size: Int, mode: Int, typeFlag: UInt8) -> Data {
        var header = Data(repeating: 0, count: 512)
        let nameBytes = Array(name.utf8.prefix(100))
        header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
        let modeStr = String(format: "%07o\0", mode)
        header.replaceSubrange(100..<(100 + modeStr.utf8.count), with: modeStr.utf8)
        let sizeStr = String(format: "%011o\0", size)
        header.replaceSubrange(124..<(124 + sizeStr.utf8.count), with: sizeStr.utf8)
        header[156] = typeFlag
        for i in 148..<156 { header[i] = 32 }
        let sum = header.reduce(0) { $0 + Int($1) }
        let chkStr = String(format: "%06o\0 ", sum)
        header.replaceSubrange(148..<(148 + chkStr.utf8.count), with: chkStr.utf8)
        return header
    }

    private func makeTarEntry(path: String, content: Data, mode: Int) -> Data {
        var out = Data()
        if path.utf8.count > 100 {
            var nameData = Data(path.utf8)
            nameData.append(0)
            out.append(makeTarHeader(name: "././@LongLink", size: nameData.count, mode: 0o644, typeFlag: 0x4c))
            out.append(nameData)
            let pad = (512 - (nameData.count % 512)) % 512
            out.append(Data(repeating: 0, count: pad))
        }
        out.append(makeTarHeader(name: path, size: content.count, mode: mode, typeFlag: 0x30))
        out.append(content)
        let pad = (512 - (content.count % 512)) % 512
        out.append(Data(repeating: 0, count: pad))
        return out
    }

    private func compressBrotli(_ input: Data) throws -> Data {
        let dstCapacity = max(input.count * 2, 4096)
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dst.deallocate() }
        let compressedSize = input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, dstCapacity, base, input.count, nil, COMPRESSION_BROTLI)
        }
        XCTAssertGreaterThan(compressedSize, 0)
        return Data(bytes: dst, count: compressedSize)
    }
}
