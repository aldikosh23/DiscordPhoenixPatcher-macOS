import AppKit
import Foundation
import PhoenixPatcherCore
import SwiftUI
import UniformTypeIdentifiers

enum PatcherTab: String, CaseIterable, Identifiable {
    case download = "Download"
    case localDistro = "Local .distro"
    case existingApp = "Existing .app"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .download: "arrow.down.circle.fill"
        case .localDistro: "archivebox.fill"
        case .existingApp: "app.badge.checkmark.fill"
        }
    }
}

@MainActor
final class PatcherViewModel: ObservableObject {
    @Published var selectedTab: PatcherTab = .download
    @Published var architecture: MacArchitecture = .host
    @Published var enableExperiments: Bool = true
    @Published var overwriteExisting: Bool = true
    @Published var signIdentity: String = "-"
    @Published var showAdvanced: Bool = false

    // Download mode
    @Published var latestPackage: DesktopPackageInfo?
    @Published var manifestError: String?
    @Published var isLoadingManifest: Bool = false
    @Published var destinationURL: URL = PatcherViewModel.defaultDestinationURL()

    // Local distro mode
    @Published var distroURL: URL?
    @Published var expectedSHA256: String = ""

    // Existing app mode
    @Published var existingAppURL: URL? = PatcherViewModel.detectInstalledDiscordApp()
    @Published var existingAppMode: ExistingAppPatchMode = .full
    @Published var patchInPlace: Bool = true
    @Published var existingAppOutputURL: URL = PatcherViewModel.defaultDestinationURL()

    // Execution state
    @Published var isRunning: Bool = false
    @Published var progressStage: String = ""
    @Published var progressDetail: String = ""
    @Published var progressFraction: Double?
    @Published var progressBytesText: String = ""
    @Published var logs: [String] = []
    @Published var showLogs: Bool = false
    @Published var outcome: PatchOutcome?
    @Published var errorMessage: String?

    private var activeTask: Task<Void, Never>?

    static func defaultDestinationURL() -> URL {
        let fm = FileManager.default
        if fm.isWritableFile(atPath: "/Applications") {
            return PatchPipeline.defaultInstallURL
        }
        return fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications")
            .appendingPathComponent("Discord Development.app")
    }

    static func detectInstalledDiscordApp() -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/Applications/Discord Development.app"),
            URL(fileURLWithPath: "/Applications/Discord Phoenix.app"),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Discord Development.app")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func refreshManifest() {
        let targetArch = architecture
        isLoadingManifest = true
        manifestError = nil
        Task {
            do {
                let info = try await DiscordManifestClient.fetchLatestPackage(architecture: targetArch)
                if self.architecture == targetArch {
                    self.latestPackage = info
                    self.isLoadingManifest = false
                }
            } catch {
                if self.architecture == targetArch {
                    self.latestPackage = nil
                    self.manifestError = error.localizedDescription
                    self.isLoadingManifest = false
                }
            }
        }
    }

    var canStart: Bool {
        guard !isRunning else { return false }
        switch selectedTab {
        case .download:
            return true
        case .localDistro:
            return distroURL != nil
        case .existingApp:
            return existingAppURL != nil
        }
    }

    var primaryButtonTitle: String {
        switch selectedTab {
        case .download:
            return "Download, Patch & Install"
        case .localDistro:
            return "Patch .distro & Install"
        case .existingApp:
            switch existingAppMode {
            case .full: return "Patch & Re-sign .app"
            case .experimentsOnly: return "Enable Experiments & Re-sign"
            case .resignOnly: return "Fix macOS Signature"
            }
        }
    }

    func start() {
        guard canStart else { return }

        isRunning = true
        outcome = nil
        errorMessage = nil
        logs = []
        progressStage = "Preparing…"
        progressDetail = ""
        progressFraction = nil
        progressBytesText = ""

        let tab = selectedTab
        let options = PatchOptions(
            architecture: architecture,
            enableExperiments: enableExperiments,
            signIdentity: signIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "-"
                : signIdentity.trimmingCharacters(in: .whitespacesAndNewlines),
            overwriteExisting: overwriteExisting
        )
        let dest = destinationURL
        let localDistro = distroURL
        let sha = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        let srcApp = existingAppURL
        let appMode = existingAppMode
        let appOut = patchInPlace ? nil : existingAppOutputURL

        appendLog("Starting job (\(tab.rawValue), arch: \(options.architecture.rawValue))")

        activeTask = Task { [weak self] in
            guard let self else { return }
            let progressHandler: @Sendable (PatchProgress) -> Void = { [weak self] progress in
                Task { @MainActor in
                    self?.applyProgress(progress)
                }
            }
            let warningHandler: @Sendable (String) -> Void = { [weak self] warning in
                Task { @MainActor in
                    self?.appendLog("Warning: \(warning)")
                }
            }

            do {
                let result: PatchOutcome
                switch tab {
                case .download:
                    result = try await PatchPipeline.downloadAndPatchLatest(
                        destinationAppURL: dest,
                        options: options,
                        onProgress: progressHandler,
                        onWarning: warningHandler
                    )
                case .localDistro:
                    guard let localDistro else {
                        throw PatcherError.ioError("No .distro archive selected.")
                    }
                    result = try await Task.detached(priority: .userInitiated) {
                        try PatchPipeline.patchLocalDistro(
                            distroURL: localDistro,
                            expectedSHA256: sha.isEmpty ? nil : sha,
                            destinationAppURL: dest,
                            options: options,
                            onProgress: progressHandler,
                            onWarning: warningHandler
                        )
                    }.value
                case .existingApp:
                    guard let srcApp else {
                        throw PatcherError.ioError("No .app bundle selected.")
                    }
                    result = try await Task.detached(priority: .userInitiated) {
                        try PatchPipeline.patchExistingApp(
                            sourceAppURL: srcApp,
                            destinationAppURL: appOut,
                            mode: appMode,
                            options: options,
                            onProgress: progressHandler,
                            onWarning: warningHandler
                        )
                    }.value
                }

                self.outcome = result
                self.progressStage = "Done"
                self.progressDetail = result.appURL.path
                self.progressFraction = 1.0
                self.appendLog("Done: \(result.appURL.path)")
                if !result.codeSignReport.strippedRestrictedEntitlements.isEmpty {
                    self.appendLog(
                        "Stripped restricted entitlements: " +
                        result.codeSignReport.strippedRestrictedEntitlements.joined(separator: ", ")
                    )
                }
                self.appendLog("codesign --verify --deep --strict: OK")
                self.existingAppURL = result.appURL
            } catch {
                self.errorMessage = error.localizedDescription
                self.appendLog("Error: \(error.localizedDescription)")
            }

            self.isRunning = false
            self.activeTask = nil
        }
    }

    func cancel() {
        activeTask?.cancel()
        appendLog("Cancellation requested…")
    }

    func launchPatchedApp() {
        guard let appURL = outcome?.appURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.errorMessage = "Could not launch app: \(error.localizedDescription)"
                }
            }
        }
    }

    func revealInFinder() {
        guard let appURL = outcome?.appURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([appURL])
    }

    func pickDestinationFolder(forExistingAppOutput: Bool = false) {
        let panel = NSSavePanel()
        panel.title = "Choose where to install Discord Development.app"
        panel.nameFieldStringValue = "Discord Development.app"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.applicationBundle]
        let currentDir = (forExistingAppOutput ? existingAppOutputURL : destinationURL).deletingLastPathComponent()
        panel.directoryURL = currentDir
        if panel.runModal() == .OK, let url = panel.url {
            if forExistingAppOutput {
                existingAppOutputURL = url
            } else {
                destinationURL = url
            }
        }
    }

    func pickDistroFile() {
        let panel = NSOpenPanel()
        panel.title = "Select full.distro Archive"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            distroURL = url
        }
    }

    func pickExistingApp() {
        let panel = NSOpenPanel()
        panel.title = "Select Discord Development.app or Discord Phoenix.app"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url {
            existingAppURL = url
        }
    }

    private func applyProgress(_ progress: PatchProgress) {
        if progress.stage != progressStage {
            appendLog(progress.stage)
        }
        progressStage = progress.stage
        progressDetail = progress.detail
        progressFraction = progress.fraction
        if progress.total > 1024 {
            let doneMB = Double(progress.completed) / (1024.0 * 1024.0)
            let totalMB = Double(progress.total) / (1024.0 * 1024.0)
            progressBytesText = String(format: "%.1f / %.1f MB", doneMB, totalMB)
        } else {
            progressBytesText = ""
        }
    }

    private func appendLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("[\(formatter.string(from: Date()))] \(line)")
    }
}

struct ContentView: View {
    @StateObject private var vm = PatcherViewModel()
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Mode", selection: $vm.selectedTab) {
                        ForEach(PatcherTab.allCases) { tab in
                            Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(vm.isRunning)

                    modeCard
                    optionsCard

                    if vm.isRunning || !vm.progressStage.isEmpty {
                        progressCard
                    }

                    if let error = vm.errorMessage {
                        errorCard(error)
                    }

                    if let outcome = vm.outcome {
                        successCard(outcome)
                    }

                    if !vm.logs.isEmpty {
                        logDisclosure
                    }
                }
                .padding(22)
            }

            Divider()

            footerBar
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .frame(minWidth: 560, idealWidth: 600, minHeight: 580, idealHeight: 670)
        .onAppear {
            vm.refreshManifest()
        }
        .onChange(of: vm.architecture) { _ in
            vm.refreshManifest()
        }
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.35, green: 0.40, blue: 0.95), Color(red: 0.56, green: 0.33, blue: 0.95)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                Image(systemName: "flame.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Discord Phoenix Patcher")
                    .font(.title2.weight(.bold))
                Text("Access gate patching, Experiments & proper macOS codesigning")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(MacArchitecture.host == .arm64 ? "Apple Silicon" : "Intel Mac")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .foregroundStyle(Color.accentColor)
        }
    }

    @ViewBuilder
    private var modeCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                switch vm.selectedTab {
                case .download:
                    downloadTabContent
                case .localDistro:
                    localDistroTabContent
                case .existingApp:
                    existingAppTabContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var downloadTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Architecture")
                    .font(.callout.weight(.medium))
                Spacer()
                Picker("", selection: $vm.architecture) {
                    ForEach(MacArchitecture.allCases) { arch in
                        Text(arch.displayName).tag(arch)
                    }
                }
                .labelsHidden()
                .frame(width: 210)
                .disabled(vm.isRunning)
            }

            HStack(spacing: 8) {
                if vm.isLoadingManifest {
                    ProgressView().controlSize(.small)
                    Text("Checking latest version on Discord's servers…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if let pkg = vm.latestPackage {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    let sizeMB = Double(pkg.size) / (1024.0 * 1024.0)
                    Text(String(format: "Latest version %@ available (%.1f MB)", pkg.version, sizeMB))
                        .font(.callout)
                } else if let err = vm.manifestError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    vm.refreshManifest()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(vm.isLoadingManifest || vm.isRunning)
                .help("Refresh version info")
            }

            Divider()

            destinationRow(url: vm.destinationURL) {
                vm.pickDestinationFolder(forExistingAppOutput: false)
            }
        }
    }

    private var localDistroTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Architecture")
                    .font(.callout.weight(.medium))
                Spacer()
                Picker("", selection: $vm.architecture) {
                    ForEach(MacArchitecture.allCases) { arch in
                        Text(arch.displayName).tag(arch)
                    }
                }
                .labelsHidden()
                .frame(width: 210)
                .disabled(vm.isRunning)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("full.distro Archive")
                        .font(.callout.weight(.medium))
                    Text(vm.distroURL?.path ?? "Drag and drop a file here or click Browse")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Browse…") {
                    vm.pickDistroFile()
                }
                .disabled(vm.isRunning)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [5, 4])
                    )
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers, expectApp: false)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Expected SHA-256 (optional)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("64-character hex digest or sha256-...", text: $vm.expectedSHA256)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .disabled(vm.isRunning)
            }

            Divider()

            destinationRow(url: vm.destinationURL) {
                vm.pickDestinationFolder(forExistingAppOutput: false)
            }
        }
    }

    private var existingAppTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Source App Bundle (.app)")
                        .font(.callout.weight(.medium))
                    Text(vm.existingAppURL?.path ?? "Select Discord Development.app")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Browse…") {
                    vm.pickExistingApp()
                }
                .disabled(vm.isRunning)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [5, 4])
                    )
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers, expectApp: true)
            }

            HStack {
                Text("Action")
                    .font(.callout.weight(.medium))
                Spacer()
                Picker("", selection: $vm.existingAppMode) {
                    Text("Full patch + re-sign").tag(ExistingAppPatchMode.full)
                    Text("Experiments only + re-sign").tag(ExistingAppPatchMode.experimentsOnly)
                    Text("Fix signature only").tag(ExistingAppPatchMode.resignOnly)
                }
                .labelsHidden()
                .frame(width: 240)
                .disabled(vm.isRunning)
            }

            Toggle("Update app bundle in-place", isOn: $vm.patchInPlace)
                .disabled(vm.isRunning)

            if !vm.patchInPlace {
                Divider()
                destinationRow(url: vm.existingAppOutputURL) {
                    vm.pickDestinationFolder(forExistingAppOutput: true)
                }
            }
        }
    }

    private func destinationRow(url: URL, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Install Destination")
                    .font(.callout.weight(.medium))
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Change…", action: action)
                .disabled(vm.isRunning)
        }
    }

    private var optionsCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if vm.selectedTab != .existingApp || vm.existingAppMode == .full {
                    Toggle("Enable Discord Experiments in Settings", isOn: $vm.enableExperiments)
                        .disabled(vm.isRunning)
                }

                if vm.selectedTab != .existingApp || !vm.patchInPlace {
                    Toggle("Overwrite existing .app at destination", isOn: $vm.overwriteExisting)
                        .disabled(vm.isRunning)
                }

                DisclosureGroup("Advanced Code Signing Options", isExpanded: $vm.showAdvanced) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("codesign identity:")
                                .font(.caption)
                            TextField("- (ad-hoc)", text: $vm.signIdentity)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .disabled(vm.isRunning)
                        }
                        Text(
                            "Defaults to local ad-hoc signing ('-') while stripping restricted Apple entitlements " +
                            "and embedded.provisionprofile so macOS and AMFI launch the patched app cleanly."
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var progressCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(vm.progressStage)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if !vm.progressBytesText.isEmpty {
                        Text(vm.progressBytesText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if let fraction = vm.progressFraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let fraction = vm.progressFraction {
                    ProgressView(value: fraction)
                } else if vm.isRunning {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                if !vm.progressDetail.isEmpty {
                    Text(vm.progressDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private func errorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("Operation Failed")
                    .font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.25))
        )
    }

    private func successCard(_ outcome: PatchOutcome) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ready to Launch!")
                        .font(.callout.weight(.semibold))
                    Text(outcome.appURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 4) {
                if let version = outcome.version {
                    Label("Phoenix version: \(version)", systemImage: "tag")
                        .font(.caption)
                }
                if outcome.gatePatchedFunctions > 0 {
                    Label(
                        "Access gate removed (\(outcome.gatePatchedFunctions) function(s) patched)",
                        systemImage: "lock.open.fill"
                    )
                    .font(.caption)
                } else if outcome.gateAlreadyPatched {
                    Label("Access gate was already patched", systemImage: "lock.open")
                        .font(.caption)
                }
                Label(
                    "Experiments: \(outcome.experimentsEnabled ? "enabled" : "unchanged")",
                    systemImage: "flask.fill"
                )
                .font(.caption)
                Label(
                    "macOS signature verified (codesign --verify --deep --strict: OK)",
                    systemImage: "checkmark.shield.fill"
                )
                .font(.caption)
            }
            .foregroundStyle(.secondary)

            if !outcome.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(outcome.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.top, 2)
            }

            HStack(spacing: 10) {
                Button {
                    vm.launchPatchedApp()
                } label: {
                    Label("Launch Discord Development", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    vm.revealInFinder()
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.28))
        )
    }

    private var logDisclosure: some View {
        DisclosureGroup("Activity Log (\(vm.logs.count))", isExpanded: $vm.showLogs) {
            VStack(alignment: .trailing, spacing: 6) {
                ScrollView {
                    Text(vm.logs.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(height: 130)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                Button("Copy Log") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vm.logs.joined(separator: "\n"), forType: .string)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.top, 6)
        }
        .font(.callout)
    }

    private var footerBar: some View {
        HStack {
            if vm.isRunning {
                Button("Cancel", role: .cancel) {
                    vm.cancel()
                }
                .buttonStyle(.bordered)
            }
            Spacer()
            Button {
                vm.start()
            } label: {
                Text(vm.primaryButtonTitle)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!vm.canStart)
        }
    }

    private func handleDrop(providers: [NSItemProvider], expectApp: Bool) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }
            Task { @MainActor in
                if expectApp {
                    if url.pathExtension.lowercased() == "app" {
                        vm.existingAppURL = url
                    }
                } else {
                    vm.distroURL = url
                }
            }
        }
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct DiscordPhoenixPatcherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("Discord Phoenix Patcher") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
    }
}
