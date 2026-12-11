import Foundation

public struct CodeSignReport: Sendable {
    public let identity: String
    public let strippedRestrictedEntitlements: [String]
    public let appliedEntitlements: [String]
    public let removedProvisioningProfile: Bool
    public let resignedNestedItems: Bool
    public let deepVerified: Bool
}

public enum MacOSCodeSigner {
    /// Entitlements that AMFI rejects on ad-hoc signed macOS apps without a matching Apple-signed provisioning profile.
    public static let restrictedEntitlementKeys: Set<String> = [
        "com.apple.application-identifier",
        "com.apple.developer.team-identifier",
        "com.apple.developer.associated-domains",
        "com.apple.developer.usernotifications.communication",
        "keychain-access-groups",
        "aps-environment",
        "beta-reports-active"
    ]

    /// Safe entitlements needed by Discord Phoenix's main executable on macOS when ad-hoc signed.
    public static let requiredMainSafeEntitlements: [String: Bool] = [
        "com.apple.security.device.audio-input": true,
        "com.apple.security.device.camera": true,
        "com.apple.security.network.client": true,
        "com.apple.security.cs.disable-library-validation": true,
        "com.apple.security.cs.allow-jit": true,
        "com.apple.security.cs.allow-unsigned-executable-memory": true
    ]

    /// Sanitizes an entitlements dictionary for ad-hoc signing by stripping restricted Apple entitlements
    /// and optionally ensuring required safe entitlements.
    public static func sanitizeEntitlements(
        _ original: [String: Any],
        ensureMainDefaults: Bool
    ) -> (sanitized: [String: Any], strippedKeys: [String]) {
        var result: [String: Any] = [:]
        var stripped: [String] = []

        for (key, value) in original {
            if isRestrictedKey(key) {
                stripped.append(key)
            } else {
                result[key] = value
            }
        }

        if ensureMainDefaults {
            for (key, value) in requiredMainSafeEntitlements {
                result[key] = value
            }
        }

        return (result, stripped.sorted())
    }

    public static func isRestrictedKey(_ key: String) -> Bool {
        if restrictedEntitlementKeys.contains(key) {
            return true
        }
        return key.hasPrefix("com.apple.developer.") || key.hasPrefix("com.apple.private.")
    }

    /// Prepares and re-signs a patched macOS `.app` bundle so AMFI & LaunchServices allow it to run cleanly.
    public static func resignAppBundle(
        at appURL: URL,
        identity: String = "-",
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil
    ) throws -> CodeSignReport {
        let fm = FileManager.default
        let contentsURL = appURL.appendingPathComponent("Contents")
        guard fm.fileExists(atPath: contentsURL.path) else {
            throw PatcherError.codeSigningFailed("Missing Contents directory in \(appURL.path).")
        }

        onProgress?(PatchProgress(stage: "Preparing macOS code signature…"))

        // 1. Read existing entitlements BEFORE removing signatures/profiles so we preserve non-restricted keys.
        let originalEntitlements = readEntitlements(at: appURL) ?? [:]
        let (sanitized, strippedKeys) = sanitizeEntitlements(originalEntitlements, ensureMainDefaults: true)

        // 2. Remove embedded.provisionprofile (ties bundle to Discord's TeamID and restricted entitlements)
        //    and stale top-level Contents/CodeResources.
        let profileURL = contentsURL.appendingPathComponent("embedded.provisionprofile")
        var removedProfile = false
        if fm.fileExists(atPath: profileURL.path) {
            try fm.removeItem(at: profileURL)
            removedProfile = true
        }
        let staleCodeResources = contentsURL.appendingPathComponent("CodeResources")
        if fm.fileExists(atPath: staleCodeResources.path) {
            try fm.removeItem(at: staleCodeResources)
        }

        // 3. Strip com.apple.quarantine recursively so Gatekeeper does not flag the modified app as damaged.
        stripQuarantine(at: appURL)

        // 4. Write sanitized entitlements plist to a temp file and sign the main app bundle.
        let tempDir = fm.temporaryDirectory.appendingPathComponent("phoenix-sign-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let entitlementsURL = tempDir.appendingPathComponent("entitlements.plist")
        try writePlist(sanitized, to: entitlementsURL)

        onProgress?(PatchProgress(stage: "Re-signing app bundle (codesign)…"))
        try runCodesign(arguments: [
            "--force",
            "--sign", identity,
            "--entitlements", entitlementsURL.path,
            appURL.path
        ])

        // 5. Verify deeply. Untouched CEF framework, dylibs, and Helper apps keep their valid signatures.
        //    If deep verification fails (for example, when re-signing a previously broken bundle),
        //    fall back to inside-out re-signing while preserving each helper's safe entitlements.
        onProgress?(PatchProgress(stage: "Verifying code signature…"))
        var resignedNested = false
        if !verifyDeep(at: appURL) {
            resignedNested = true
            onProgress?(PatchProgress(stage: "Re-signing nested components…"))
            try resignNestedComponentsInsideOut(appURL: appURL, identity: identity, tempDir: tempDir)
            try runCodesign(arguments: [
                "--force",
                "--sign", identity,
                "--entitlements", entitlementsURL.path,
                appURL.path
            ])
        }

        let deepVerified = verifyDeep(at: appURL)
        guard deepVerified else {
            let verifyOutput = runProcessCapture(executable: "/usr/bin/codesign", arguments: [
                "--verify", "--deep", "--strict", "--verbose=2", appURL.path
            ]).combinedOutput
            throw PatcherError.codeSigningFailed("Code signature verification failed:\n\(verifyOutput)")
        }

        // Re-strip quarantine just in case
        stripQuarantine(at: appURL)

        return CodeSignReport(
            identity: identity,
            strippedRestrictedEntitlements: strippedKeys,
            appliedEntitlements: sanitized.keys.sorted(),
            removedProvisioningProfile: removedProfile,
            resignedNestedItems: resignedNested,
            deepVerified: deepVerified
        )
    }

    public static func stripQuarantine(at url: URL) {
        _ = runProcessCapture(executable: "/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", url.path])
    }

    public static func verifyDeep(at appURL: URL) -> Bool {
        let result = runProcessCapture(executable: "/usr/bin/codesign", arguments: [
            "--verify", "--deep", "--strict", appURL.path
        ])
        return result.exitCode == 0
    }

    public static func readEntitlements(at targetURL: URL) -> [String: Any]? {
        let result = runProcessCapture(executable: "/usr/bin/codesign", arguments: [
            "-d", "--entitlements", "-", "--xml", targetURL.path
        ])
        guard result.exitCode == 0, !result.stdout.isEmpty else {
            return nil
        }
        guard let plist = try? PropertyListSerialization.propertyList(
            from: result.stdout,
            options: [],
            format: nil
        ) as? [String: Any] else {
            return nil
        }
        return plist
    }

    private static func resignNestedComponentsInsideOut(
        appURL: URL,
        identity: String,
        tempDir: URL
    ) throws {
        let fm = FileManager.default
        let contentsURL = appURL.appendingPathComponent("Contents")

        // Collect all nested .dylib, .framework, and nested .app bundles, deepest paths first.
        var dylibs: [URL] = []
        var frameworks: [URL] = []
        var helperApps: [URL] = []

        if let enumerator = fm.enumerator(
            at: contentsURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let itemURL as URL in enumerator {
                let ext = itemURL.pathExtension.lowercased()
                if ext == "dylib" {
                    dylibs.append(itemURL)
                } else if ext == "framework" {
                    frameworks.append(itemURL)
                } else if ext == "app" {
                    helperApps.append(itemURL)
                }
            }
        }

        // Sign deepest first: dylibs -> frameworks -> helper .apps
        let sortedDylibs = dylibs.sorted { $0.pathComponents.count > $1.pathComponents.count }
        for dylib in sortedDylibs {
            try runCodesign(arguments: ["--force", "--sign", identity, dylib.path])
        }

        let sortedFrameworks = frameworks.sorted { $0.pathComponents.count > $1.pathComponents.count }
        for framework in sortedFrameworks {
            try runCodesign(arguments: ["--force", "--sign", identity, framework.path])
        }

        let sortedHelpers = helperApps.sorted { $0.pathComponents.count > $1.pathComponents.count }
        for (index, helper) in sortedHelpers.enumerated() {
            let helperProfile = helper.appendingPathComponent("Contents/embedded.provisionprofile")
            if fm.fileExists(atPath: helperProfile.path) {
                try? fm.removeItem(at: helperProfile)
            }
            let existing = readEntitlements(at: helper) ?? [:]
            let (safeHelperEnts, _) = sanitizeEntitlements(existing, ensureMainDefaults: false)
            if !safeHelperEnts.isEmpty {
                let helperPlist = tempDir.appendingPathComponent("helper-\(index).plist")
                try writePlist(safeHelperEnts, to: helperPlist)
                try runCodesign(arguments: [
                    "--force", "--sign", identity,
                    "--entitlements", helperPlist.path,
                    helper.path
                ])
            } else {
                try runCodesign(arguments: ["--force", "--sign", identity, helper.path])
            }
        }
    }

    private static func writePlist(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private static func runCodesign(arguments: [String]) throws {
        let result = runProcessCapture(executable: "/usr/bin/codesign", arguments: arguments)
        guard result.exitCode == 0 else {
            throw PatcherError.codeSigningFailed(result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data

        var combinedOutput: String {
            let out = String(decoding: stdout, as: UTF8.self)
            let err = String(decoding: stderr, as: UTF8.self)
            return [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private static func runProcessCapture(executable: String, arguments: [String]) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return ProcessResult(
                exitCode: -1,
                stdout: Data(),
                stderr: Data(error.localizedDescription.utf8)
            )
        }

        // Read both pipes concurrently to avoid pipe buffer deadlocks.
        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let stdoutBox = DataBox()
        let stderrBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        return ProcessResult(exitCode: process.terminationStatus, stdout: stdoutBox.data, stderr: stderrBox.data)
    }
}
