import Foundation

public struct PatchOptions: Sendable {
    public var architecture: MacArchitecture
    public var enableExperiments: Bool
    public var signIdentity: String
    public var overwriteExisting: Bool

    public init(
        architecture: MacArchitecture = .host,
        enableExperiments: Bool = true,
        signIdentity: String = "-",
        overwriteExisting: Bool = true
    ) {
        self.architecture = architecture
        self.enableExperiments = enableExperiments
        self.signIdentity = signIdentity
        self.overwriteExisting = overwriteExisting
    }
}

public enum ExistingAppPatchMode: String, CaseIterable, Sendable {
    case full
    case experimentsOnly
    case resignOnly
}

public struct PatchOutcome: Sendable {
    public let appURL: URL
    public let version: String?
    public let gatePatchedFunctions: Int
    public let gateAlreadyPatched: Bool
    public let experimentsEnabled: Bool
    public let warnings: [String]
    public let codeSignReport: CodeSignReport
}

public enum PatchPipeline {
    public static let knownExecutableRelativePaths = [
        "Discord Development.app/Contents/MacOS/Discord Development",
        "Discord Phoenix.app/Contents/MacOS/Discord"
    ]

    public static let defaultInstallURL = URL(fileURLWithPath: "/Applications/Discord Development.app")

    /// Downloads the latest Discord Phoenix macOS build, verifies SHA-256, unpacks, patches,
    /// re-signs for macOS, and installs the resulting `.app` bundle to `destinationAppURL`.
    public static func downloadAndPatchLatest(
        destinationAppURL: URL = defaultInstallURL,
        options: PatchOptions = PatchOptions(),
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil,
        onWarning: (@Sendable (String) -> Void)? = nil
    ) async throws -> PatchOutcome {
        let targetAppURL = resolvedAppDestination(destinationAppURL)
        try validateDestinationWritable(targetAppURL, overwrite: options.overwriteExisting)

        onProgress?(PatchProgress(stage: "Fetching Discord Phoenix manifest (\(options.architecture.rawValue))…"))
        let package = try await DiscordManifestClient.fetchLatestPackage(architecture: options.architecture)

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("discord-phoenix-dl-\(UUID().uuidString)")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let distroURL = workDir.appendingPathComponent("full.distro")
        try await DiscordManifestClient.downloadPackage(package, to: distroURL, onProgress: onProgress)

        return try patchLocalDistro(
            distroURL: distroURL,
            expectedSHA256: nil, // Already verified during download
            destinationAppURL: destinationAppURL,
            options: options,
            knownVersion: package.version,
            onProgress: onProgress,
            onWarning: onWarning
        )
    }

    /// Patches a local Brotli-compressed `full.distro` archive, re-signs the resulting `.app`,
    /// and atomically installs it at `destinationAppURL`.
    public static func patchLocalDistro(
        distroURL: URL,
        expectedSHA256: String? = nil,
        destinationAppURL: URL,
        options: PatchOptions = PatchOptions(),
        knownVersion: String? = nil,
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil,
        onWarning: (@Sendable (String) -> Void)? = nil
    ) throws -> PatchOutcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: distroURL.path) else {
            throw PatcherError.ioError("Input archive not found: \(distroURL.path)")
        }

        let normalizedSHA = try expectedSHA256.map(parseSHA256)
        let targetAppURL = resolvedAppDestination(destinationAppURL)
        try validateDestinationWritable(targetAppURL, overwrite: options.overwriteExisting)

        let parentDir = targetAppURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        // Stage inside the same parent directory when possible for atomic rename,
        // falling back to temporary directory if parent directory is not writable for hidden temp folders.
        let stagingParent = fm.isWritableFile(atPath: parentDir.path) ? parentDir : fm.temporaryDirectory
        let stagingDir = stagingParent.appendingPathComponent(".discord-phoenix-stage-\(UUID().uuidString)")
        let extractDir = stagingDir.appendingPathComponent("extracted")
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        var keepBackup = false
        let backupURL = stagingDir.appendingPathComponent("previous.app")
        defer {
            if !keepBackup {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let extraction = try BrotliTarExtractor.extractDistro(
            from: distroURL,
            to: extractDir,
            expectedSHA256: normalizedSHA,
            onProgress: onProgress
        )

        guard let executableRelPath = knownExecutableRelativePaths.first(where: { extraction.extractedFiles.contains($0) }) else {
            throw PatcherError.missingExecutable(knownExecutableRelativePaths)
        }

        let appBundleName = executableRelPath.split(separator: "/").first.map(String.init) ?? "Discord Development.app"
        let stagedAppURL = extractDir.appendingPathComponent(appBundleName)
        let stagedExecutableURL = extractDir.appendingPathComponent(executableRelPath)

        let patchStats = try patchExecutableBinary(
            at: stagedExecutableURL,
            expectedArchitecture: options.architecture,
            enableExperiments: options.enableExperiments,
            mode: .full,
            allowAlreadyPatched: false,
            onProgress: onProgress,
            onWarning: onWarning
        )

        var warnings = patchStats.warnings
        onProgress?(PatchProgress(stage: "Fixing Krisp noise suppression…"))
        do {
            let krisp = try KrispPatcher.patchAppBundle(at: stagedAppURL)
            if krisp.notFound {
                let msg = "Krisp noise suppression check not found in libdiscord_media_core.dylib — skipped."
                warnings.append(msg)
                onWarning?(msg)
            }
        } catch {
            let msg = "Could not patch Krisp noise suppression: \(error.localizedDescription)"
            warnings.append(msg)
            onWarning?(msg)
        }

        let signReport = try MacOSCodeSigner.resignAppBundle(
            at: stagedAppURL,
            identity: options.signIdentity,
            onProgress: onProgress
        )

        let detectedVersion = knownVersion ?? readBundleVersion(at: stagedAppURL)

        onProgress?(PatchProgress(stage: "Installing \(targetAppURL.lastPathComponent)…"))
        try atomicallyInstall(
            stagedAppURL: stagedAppURL,
            to: targetAppURL,
            backupURL: backupURL,
            overwrite: options.overwriteExisting,
            keepBackup: &keepBackup
        )

        onProgress?(PatchProgress(stage: "Done!", completed: 1, total: 1))

        return PatchOutcome(
            appURL: targetAppURL,
            version: detectedVersion,
            gatePatchedFunctions: patchStats.gateCount,
            gateAlreadyPatched: patchStats.gateAlreadyPatched,
            experimentsEnabled: patchStats.experimentsEnabled,
            warnings: warnings,
            codeSignReport: signReport
        )
    }

    /// Patches and/or re-signs an already extracted macOS `.app` bundle (`Discord Development.app` or `Discord Phoenix.app`).
    /// If `destinationAppURL` is nil or equals `sourceAppURL`, modifies via atomic staging replacement.
    public static func patchExistingApp(
        sourceAppURL: URL,
        destinationAppURL: URL? = nil,
        mode: ExistingAppPatchMode = .full,
        options: PatchOptions = PatchOptions(),
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil,
        onWarning: (@Sendable (String) -> Void)? = nil
    ) throws -> PatchOutcome {
        let fm = FileManager.default
        let resolvedSource = sourceAppURL.standardizedFileURL
        guard fm.fileExists(atPath: resolvedSource.path) else {
            throw PatcherError.ioError("App bundle not found: \(resolvedSource.path)")
        }

        let targetAppURL = (destinationAppURL ?? resolvedSource).standardizedFileURL
        let isInPlace = (targetAppURL == resolvedSource)
        if !isInPlace {
            try validateDestinationWritable(targetAppURL, overwrite: options.overwriteExisting)
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingParent = fm.isWritableFile(atPath: parentDir.path) ? parentDir : fm.temporaryDirectory
        let stagingDir = stagingParent.appendingPathComponent(".discord-phoenix-stage-\(UUID().uuidString)")
        let stagedAppURL = stagingDir.appendingPathComponent(targetAppURL.lastPathComponent)
        let backupURL = stagingDir.appendingPathComponent("previous.app")
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        var keepBackup = false
        defer {
            if !keepBackup {
                try? fm.removeItem(at: stagingDir)
            }
        }

        onProgress?(PatchProgress(stage: "Copying app bundle to staging area…"))
        try fm.copyItem(at: resolvedSource, to: stagedAppURL)

        let executableURL = try findMainExecutable(inAppBundle: stagedAppURL)
        let patchStats: BinaryPatchStats

        if mode == .resignOnly {
            patchStats = BinaryPatchStats(gateCount: 0, gateAlreadyPatched: false, experimentsEnabled: false, warnings: [])
        } else {
            patchStats = try patchExecutableBinary(
                at: executableURL,
                expectedArchitecture: nil,
                enableExperiments: options.enableExperiments || mode == .experimentsOnly,
                mode: mode,
                allowAlreadyPatched: true,
                onProgress: onProgress,
                onWarning: onWarning
            )
        }

        var warnings = patchStats.warnings
        if mode != .resignOnly {
            onProgress?(PatchProgress(stage: "Fixing Krisp noise suppression…"))
            do {
                let krisp = try KrispPatcher.patchAppBundle(at: stagedAppURL)
                if krisp.notFound {
                    let msg = "Krisp noise suppression check not found in libdiscord_media_core.dylib — skipped."
                    warnings.append(msg)
                    onWarning?(msg)
                }
            } catch {
                let msg = "Could not patch Krisp noise suppression: \(error.localizedDescription)"
                warnings.append(msg)
                onWarning?(msg)
            }
        }

        let signReport = try MacOSCodeSigner.resignAppBundle(
            at: stagedAppURL,
            identity: options.signIdentity,
            onProgress: onProgress
        )

        let version = readBundleVersion(at: stagedAppURL)

        onProgress?(PatchProgress(stage: "Saving \(targetAppURL.lastPathComponent)…"))
        try atomicallyInstall(
            stagedAppURL: stagedAppURL,
            to: targetAppURL,
            backupURL: backupURL,
            overwrite: isInPlace || options.overwriteExisting,
            keepBackup: &keepBackup
        )

        onProgress?(PatchProgress(stage: "Done!", completed: 1, total: 1))

        return PatchOutcome(
            appURL: targetAppURL,
            version: version,
            gatePatchedFunctions: patchStats.gateCount,
            gateAlreadyPatched: patchStats.gateAlreadyPatched,
            experimentsEnabled: patchStats.experimentsEnabled,
            warnings: warnings,
            codeSignReport: signReport
        )
    }

    /// Finds the main Mach-O executable inside a `.app` bundle via `Info.plist` (`CFBundleExecutable`) or known paths.
    public static func findMainExecutable(inAppBundle appURL: URL) throws -> URL {
        let fm = FileManager.default
        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: infoPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let execName = plist["CFBundleExecutable"] as? String {
            let candidate = appURL.appendingPathComponent("Contents/MacOS").appendingPathComponent(execName)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        for name in ["Discord Development", "Discord"] {
            let candidate = appURL.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        throw PatcherError.missingExecutable(["Contents/MacOS/Discord Development", "Contents/MacOS/Discord"])
    }

    public static func readBundleVersion(at appURL: URL) -> String? {
        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String)
    }

    // MARK: - Private helpers

    private struct BinaryPatchStats {
        let gateCount: Int
        let gateAlreadyPatched: Bool
        let experimentsEnabled: Bool
        let warnings: [String]
    }

    private static func patchExecutableBinary(
        at executableURL: URL,
        expectedArchitecture: MacArchitecture?,
        enableExperiments: Bool,
        mode: ExistingAppPatchMode,
        allowAlreadyPatched: Bool,
        onProgress: (@Sendable (PatchProgress) -> Void)?,
        onWarning: (@Sendable (String) -> Void)?
    ) throws -> BinaryPatchStats {
        onProgress?(PatchProgress(stage: "Reading Mach-O binary \(executableURL.lastPathComponent)…"))
        var bytes = try Data(contentsOf: executableURL)

        var gateCount = 0
        var gateAlreadyPatched = false
        var experimentsEnabled = false
        var warnings: [String] = []

        if mode == .full {
            onProgress?(PatchProgress(stage: "Patching Phoenix access gate…"))
            do {
                let gateResult = try HostGatePatcher.patch(
                    bytes: &bytes,
                    expectedArchitecture: expectedArchitecture
                )
                gateCount = gateResult.patchedOffsets.count
            } catch PatcherError.missingExperimentReferences where allowAlreadyPatched {
                // When re-patching an already patched `.app`, the evaluator entries already start with `return true`,
                // so the original ADRP/LEA instructions were replaced.
                gateAlreadyPatched = true
                let msg = "No Phoenix access gate references found — the binary was likely already patched."
                warnings.append(msg)
                onWarning?(msg)
            }
        }

        if mode == .full {
            onProgress?(PatchProgress(stage: "Patching Phoenix build expiry…"))
            do {
                _ = try BuildExpiryPatcher.patch(bytes: &bytes, expectedArchitecture: expectedArchitecture)
            } catch {
                if allowAlreadyPatched {
                    let msg = "Phoenix build expiry checks not found — the binary was likely already patched."
                    warnings.append(msg)
                    onWarning?(msg)
                } else {
                    throw error
                }
            }
        }

        if enableExperiments {
            onProgress?(PatchProgress(stage: "Enabling Experiments settings…"))
            do {
                _ = try ExperimentsPatcher.patch(bytes: &bytes)
                experimentsEnabled = true
            } catch {
                if mode == .experimentsOnly {
                    throw error
                }
                let reason = error.localizedDescription
                let msg = "Could not enable Experiments in \(executableURL.lastPathComponent): \(reason)"
                warnings.append(msg)
                onWarning?(msg)
            }
        }

        onProgress?(PatchProgress(stage: "Writing patched binary…"))
        try bytes.write(to: executableURL, options: .atomic)

        return BinaryPatchStats(
            gateCount: gateCount,
            gateAlreadyPatched: gateAlreadyPatched,
            experimentsEnabled: experimentsEnabled,
            warnings: warnings
        )
    }

    private static func resolvedAppDestination(_ destination: URL) -> URL {
        if destination.pathExtension.lowercased() == "app" {
            return destination.standardizedFileURL
        }
        return destination.appendingPathComponent("Discord Development.app").standardizedFileURL
    }

    private static func validateDestinationWritable(_ targetAppURL: URL, overwrite: Bool) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetAppURL.path) && !overwrite {
            throw PatcherError.ioError("Destination already exists: \(targetAppURL.path). Pass --force (-f) to overwrite it.")
        }
        var ancestor = targetAppURL.deletingLastPathComponent()
        while !fm.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }
        if fm.fileExists(atPath: ancestor.path) && !fm.isWritableFile(atPath: ancestor.path) {
            throw PatcherError.ioError(
                "Permission denied: cannot write to \(ancestor.path). Choose a writable folder such as ~/Applications."
            )
        }
    }

    private static func atomicallyInstall(
        stagedAppURL: URL,
        to targetAppURL: URL,
        backupURL: URL,
        overwrite: Bool,
        keepBackup: inout Bool
    ) throws {
        let fm = FileManager.default
        let replacing = fm.fileExists(atPath: targetAppURL.path)
        if replacing {
            guard overwrite else {
                throw PatcherError.ioError("Destination already exists: \(targetAppURL.path)")
            }
            try fm.moveItem(at: targetAppURL, to: backupURL)
        }
        do {
            try fm.moveItem(at: stagedAppURL, to: targetAppURL)
        } catch {
            if replacing {
                do {
                    try fm.moveItem(at: backupURL, to: targetAppURL)
                } catch {
                    keepBackup = true
                    throw PatcherError.ioError(
                        "Could not replace or restore \(targetAppURL.path). Previous app backup is at \(backupURL.path)."
                    )
                }
            }
            throw error
        }
    }
}
