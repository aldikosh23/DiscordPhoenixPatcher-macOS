import Darwin
import Foundation
import PhoenixPatcherCore

final class ConsoleProgress: @unchecked Sendable {
    private let isTTY = isatty(STDERR_FILENO) != 0
    private let lock = NSLock()
    private var lastLineLength = 0

    func update(_ progress: PatchProgress) {
        lock.lock()
        defer { lock.unlock() }

        let line: String
        if let fraction = progress.fraction, progress.total > 1 {
            let pct = Int((fraction * 100.0).rounded())
            let doneMB = Double(progress.completed) / (1024.0 * 1024.0)
            let totalMB = Double(progress.total) / (1024.0 * 1024.0)
            let suffix = progress.detail.isEmpty ? "" : " — \(progress.detail)"
            line = String(format: "[%3d%%] %@ (%.1f / %.1f MB)%@", pct, progress.stage, doneMB, totalMB, suffix)
        } else {
            line = progress.detail.isEmpty ? progress.stage : "\(progress.stage) — \(progress.detail)"
        }

        if isTTY {
            let padding = max(0, lastLineLength - line.count)
            let text = "\r\(line)\(String(repeating: " ", count: padding))"
            fputs(text, stderr)
            fflush(stderr)
            lastLineLength = line.count
        } else {
            fputs("\(line)\n", stderr)
            fflush(stderr)
        }
    }

    func warn(_ message: String) {
        clear()
        fputs("Warning: \(message)\n", stderr)
        fflush(stderr)
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        if isTTY && lastLineLength > 0 {
            fputs("\r\(String(repeating: " ", count: lastLineLength))\r", stderr)
            fflush(stderr)
            lastLineLength = 0
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if isTTY && lastLineLength > 0 {
            fputs("\n", stderr)
            fflush(stderr)
            lastLineLength = 0
        }
    }
}

struct CLIArguments {
    var inputPath: String?
    var outputPath: String?
    var architecture: MacArchitecture = .host
    var sha256: String?
    var enableExperiments: Bool = true
    var experimentsOnly: Bool = false
    var resignOnly: Bool = false
    var signIdentity: String = "-"
    var force: Bool = false
    var launch: Bool = false
    var showHelp: Bool = false
}

func printHelp() {
    let text = """
    Discord Phoenix Patcher (macOS Native CLI)

    Usage:
      phoenix-patcher [options]

    Modes:
      (default)                    Download the latest Discord Phoenix macOS build,
                                   patch it, re-sign with codesign, and install it.
      --input FILE.distro          Patch a local full.distro archive (works offline).
      --input PATH/App.app         Patch and/or re-sign an existing .app bundle.

    Options:
      -i, --input PATH             Input archive (.distro) or app bundle (.app).
      -o, --output PATH            Destination .app path or directory (defaults to
                                   /Applications/Discord Development.app, or in-place for .app).
      -a, --arch arm64|x64         Target macOS architecture (default: \(MacArchitecture.host.rawValue)).
      --sha256 HASH                Verify SHA-256 of a local .distro (hex or sha256-...).
      --no-experiments             Skip enabling the Experiments settings tab.
      --experiments-only           Only enable Experiments and re-sign (for .app input).
      --resign-only                Only sanitize entitlements, clear quarantine, and re-sign .app.
      --sign-identity ID           Signing identity for codesign (default: '-' ad-hoc).
      -f, --force                  Overwrite an existing .app at the destination.
      --launch                     Launch the patched app immediately upon completion.
      -h, --help                   Show this help message.

    Examples:
      phoenix-patcher --force --launch
      phoenix-patcher --input ~/Downloads/full.distro --output "/Applications/Discord Development.app" --force
      phoenix-patcher --input "/Applications/Discord Development.app" --resign-only
    """
    print(text)
}

func parseCLIArguments(_ args: [String]) throws -> CLIArguments {
    var parsed = CLIArguments()
    var index = 1

    func nextValue(for flag: String) throws -> String {
        index += 1
        guard index < args.count, !args[index].isEmpty else {
            throw PatcherError.ioError("Missing value for argument \(flag).")
        }
        return args[index]
    }

    while index < args.count {
        let arg = args[index]
        switch arg {
        case "-h", "--help":
            parsed.showHelp = true
        case "-i", "--input":
            parsed.inputPath = try nextValue(for: arg)
        case "-o", "--output":
            parsed.outputPath = try nextValue(for: arg)
        case "-a", "--arch", "--architecture":
            let value = try nextValue(for: arg)
            guard let arch = MacArchitecture(rawValue: value) else {
                throw PatcherError.unsupportedArchitecture("Specify --arch arm64 or x64.")
            }
            parsed.architecture = arch
        case "--sha256":
            parsed.sha256 = try nextValue(for: arg)
        case "--no-experiments":
            parsed.enableExperiments = false
        case "--experiments-only":
            parsed.experimentsOnly = true
        case "--resign-only":
            parsed.resignOnly = true
        case "--sign-identity":
            parsed.signIdentity = try nextValue(for: arg)
        case "-f", "--force":
            parsed.force = true
        case "--launch":
            parsed.launch = true
        default:
            throw PatcherError.ioError("Unknown argument: \(arg). Use --help for usage.")
        }
        index += 1
    }

    if parsed.experimentsOnly && parsed.resignOnly {
        throw PatcherError.ioError("--experiments-only and --resign-only cannot be used together.")
    }

    return parsed
}

func recommendedDefaultInstallURL() -> URL {
    let fm = FileManager.default
    if fm.isWritableFile(atPath: "/Applications") {
        return PatchPipeline.defaultInstallURL
    }
    return fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications")
        .appendingPathComponent("Discord Development.app")
}

func launchApp(at url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [url.path]
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw PatcherError.ioError("open exited with status \(process.terminationStatus).")
    }
}

@main
struct PhoenixPatcherCLIMain {
    static func main() async {
        let progress = ConsoleProgress()
        do {
            let cli = try parseCLIArguments(CommandLine.arguments)
            if cli.showHelp {
                printHelp()
                return
            }

            let options = PatchOptions(
                architecture: cli.architecture,
                enableExperiments: cli.enableExperiments,
                signIdentity: cli.signIdentity,
                overwriteExisting: cli.force
            )

            let outcome: PatchOutcome

            if let inputPath = cli.inputPath {
                let inputURL = URL(fileURLWithPath: (inputPath as NSString).expandingTildeInPath).standardizedFileURL
                let isAppBundle = inputURL.pathExtension.lowercased() == "app"

                if isAppBundle {
                    if cli.sha256 != nil {
                        throw PatcherError.ioError("--sha256 can only be used with a .distro archive.")
                    }
                    let mode: ExistingAppPatchMode = cli.resignOnly ? .resignOnly : (cli.experimentsOnly ? .experimentsOnly : .full)
                    let destURL = cli.outputPath.map {
                        URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL
                    }
                    outcome = try PatchPipeline.patchExistingApp(
                        sourceAppURL: inputURL,
                        destinationAppURL: destURL,
                        mode: mode,
                        options: options,
                        onProgress: { progress.update($0) },
                        onWarning: { progress.warn($0) }
                    )
                } else {
                    if cli.experimentsOnly || cli.resignOnly {
                        throw PatcherError.ioError("--experiments-only and --resign-only are only supported for .app bundles.")
                    }
                    let destURL = cli.outputPath.map {
                        URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL
                    } ?? recommendedDefaultInstallURL()

                    outcome = try PatchPipeline.patchLocalDistro(
                        distroURL: inputURL,
                        expectedSHA256: cli.sha256,
                        destinationAppURL: destURL,
                        options: options,
                        onProgress: { progress.update($0) },
                        onWarning: { progress.warn($0) }
                    )
                }
            } else {
                if cli.sha256 != nil {
                    throw PatcherError.ioError("--sha256 cannot be used without --input.")
                }
                if cli.experimentsOnly || cli.resignOnly {
                    throw PatcherError.ioError("--experiments-only and --resign-only require --input PATH/App.app.")
                }
                let destURL = cli.outputPath.map {
                    URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL
                } ?? recommendedDefaultInstallURL()

                outcome = try await PatchPipeline.downloadAndPatchLatest(
                    destinationAppURL: destURL,
                    options: options,
                    onProgress: { progress.update($0) },
                    onWarning: { progress.warn($0) }
                )
            }

            progress.finish()

            print("Done: \(outcome.appURL.path)")
            if let version = outcome.version {
                print("Discord Phoenix version: \(version)")
            }
            if outcome.gatePatchedFunctions > 0 {
                print("Access gate patch: \(outcome.gatePatchedFunctions) function(s) patched")
            } else if outcome.gateAlreadyPatched {
                print("Access gate patch: already applied")
            }
            print("Experiments settings: \(outcome.experimentsEnabled ? "enabled" : "skipped")")
            print(
                "macOS code signature: \(outcome.codeSignReport.identity == "-" ? "ad-hoc (-)" : outcome.codeSignReport.identity), " +
                "deep verify: \(outcome.codeSignReport.deepVerified ? "OK" : "FAIL")"
            )
            if !outcome.codeSignReport.strippedRestrictedEntitlements.isEmpty {
                print("Stripped restricted entitlements: \(outcome.codeSignReport.strippedRestrictedEntitlements.joined(separator: ", "))")
            }

            if cli.launch {
                print("Launching \(outcome.appURL.lastPathComponent)…")
                try launchApp(at: outcome.appURL)
            }
        } catch {
            progress.clear()
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
