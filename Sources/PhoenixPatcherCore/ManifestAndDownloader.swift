import CryptoKit
import Foundation

public struct DesktopPackageInfo: Sendable {
    public let version: String
    public let architecture: MacArchitecture
    public let url: URL
    public let sha256: String
    public let size: Int64

    public var defaultArchiveName: String {
        "discord-phoenix-\(version)-osx-\(architecture.rawValue)"
    }
}

public enum DiscordManifestClient {
    private static let manifestBaseURL = "https://updates.discord.com/distributions/phoenix/manifests/latest"
    private static let expectedHost = "development.dl2.discordapp.net"

    private struct ManifestResponse: Decodable {
        struct FullPackage: Decodable {
            let host_version: [Int]
            let package_sha256: String
            let package_size: Int64
            let url: String
        }
        let full: FullPackage?
    }

    public static func fetchLatestPackage(
        architecture: MacArchitecture = .host,
        session: URLSession = .shared
    ) async throws -> DesktopPackageInfo {
        guard var components = URLComponents(string: manifestBaseURL) else {
            throw PatcherError.invalidManifest("Could not parse Discord manifest base URL.")
        }
        components.queryItems = [
            URLQueryItem(name: "platform", value: "osx"),
            URLQueryItem(name: "arch", value: architecture.rawValue),
            URLQueryItem(name: "channel", value: "development")
        ]
        guard let manifestURL = components.url else {
            throw PatcherError.invalidManifest("Could not construct Discord manifest URL.")
        }

        let (data, response) = try await session.data(from: manifestURL)
        guard let http = response as? HTTPURLResponse else {
            throw PatcherError.invalidManifest("Unexpected non-HTTP response from Discord.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw PatcherError.manifestHTTPStatus(http.statusCode)
        }

        let decoded: ManifestResponse
        do {
            decoded = try JSONDecoder().decode(ManifestResponse.self, from: data)
        } catch {
            throw PatcherError.invalidManifest("Failed to parse manifest JSON: \(error.localizedDescription)")
        }

        guard let full = decoded.full,
              !full.host_version.isEmpty,
              full.host_version.allSatisfy({ $0 >= 0 }),
              full.package_size > 0,
              full.package_sha256.count == 64,
              full.package_sha256.allSatisfy({ $0.isHexDigit }) else {
            throw PatcherError.invalidManifest("Missing or invalid full package metadata in Discord's manifest.")
        }

        let version = full.host_version.map(String.init).joined(separator: ".")
        guard let downloadURL = URL(string: full.url),
              downloadURL.scheme == "https",
              downloadURL.host == expectedHost,
              downloadURL.path == "/distro/phoenix/development/osx/\(architecture.rawValue)/\(version)/full.distro" else {
            throw PatcherError.invalidManifest("Unexpected desktop package URL in Discord's manifest.")
        }

        return DesktopPackageInfo(
            version: version,
            architecture: architecture,
            url: downloadURL,
            sha256: full.package_sha256.lowercased(),
            size: full.package_size
        )
    }

    /// Downloads `package` to `destinationURL` using a high-throughput `URLSessionDownloadTask`,
    /// reporting progress and verifying exact file size and SHA-256 digest.
    public static func downloadPackage(
        _ package: DesktopPackageInfo,
        to destinationURL: URL,
        onProgress: (@Sendable (PatchProgress) -> Void)? = nil
    ) async throws {
        var request = URLRequest(url: package.url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let stageTitle = "Downloading Discord Phoenix \(package.version)…"
        onProgress?(PatchProgress(stage: stageTitle, completed: 0, total: package.size))

        let delegate = DownloadDelegate(
            destinationURL: destinationURL,
            expectedSize: package.size,
            stageTitle: stageTitle,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation, task: task)
            }
        } onCancel: {
            task.cancel()
        }

        onProgress?(
            PatchProgress(
                stage: "Verifying SHA-256…",
                completed: package.size,
                total: package.size
            )
        )

        let (actualSize, digest) = try computeFileSHA256(at: destinationURL)
        guard actualSize == package.size else {
            throw PatcherError.downloadSizeMismatch(expected: package.size, actual: actualSize)
        }
        guard digest == package.sha256 else {
            throw PatcherError.sha256Mismatch(expected: package.sha256, actual: digest)
        }
    }

    public static func computeFileSHA256(at url: URL) throws -> (size: Int64, hexDigest: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalSize: Int64 = 0
        let chunkSize = 1024 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            totalSize += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (totalSize, hex)
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let expectedSize: Int64
    private let stageTitle: String
    private let onProgress: (@Sendable (PatchProgress) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var movedFile = false
    private var failureError: Error?

    init(
        destinationURL: URL,
        expectedSize: Int64,
        stageTitle: String,
        onProgress: (@Sendable (PatchProgress) -> Void)?
    ) {
        self.destinationURL = destinationURL
        self.expectedSize = expectedSize
        self.stageTitle = stageTitle
        self.onProgress = onProgress
    }

    func start(continuation: CheckedContinuation<Void, Error>, task: URLSessionDownloadTask) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        guard let cont else { return }
        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedSize
        onProgress?(PatchProgress(stage: stageTitle, completed: totalBytesWritten, total: total))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse {
            guard http.statusCode == 200 else {
                lock.lock()
                failureError = PatcherError.downloadHTTPStatus(http.statusCode)
                lock.unlock()
                return
            }
            if let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
               let len = Int64(lenStr),
               len != expectedSize {
                lock.lock()
                failureError = PatcherError.downloadSizeMismatch(expected: expectedSize, actual: len)
                lock.unlock()
                return
            }
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            lock.lock()
            movedFile = true
            lock.unlock()
        } catch {
            lock.lock()
            failureError = PatcherError.ioError("Failed to save downloaded package: \(error.localizedDescription)")
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let capturedFailure = failureError
        let didMove = movedFile
        lock.unlock()

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finish(with: .failure(PatcherError.cancelled))
            } else {
                finish(with: .failure(error))
            }
            return
        }

        if let capturedFailure {
            finish(with: .failure(capturedFailure))
            return
        }

        if didMove {
            finish(with: .success(()))
        } else {
            finish(with: .failure(PatcherError.ioError("Download completed without producing a file.")))
        }
    }
}
