import CryptoKit
import Darwin
import Foundation

struct GitHubRepository: Equatable {
    let name: String

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if let url = URL(string: value), url.scheme != nil {
            guard url.scheme == "https", url.host == "github.com", url.user == nil, url.port == nil,
                  url.query == nil, url.fragment == nil else { return nil }
            path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            path = value
        }
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }) else { return nil }
        name = parts.joined(separator: "/")
    }
}

struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadUrl: URL
        let digest: String?
        let size: Int
    }

    let tagName: String
    let htmlUrl: URL
    let assets: [Asset]
    let draft: Bool
    let prerelease: Bool

    func isNewer(than installed: String) -> Bool {
        !draft && !prerelease && GitHubUpdater.isNewer(tagName, than: installed)
    }
}

enum UpdateError: LocalizedError {
    case http(Int)
    case invalidRelease
    case invalidPackage
    case commandFailed
    case applicationsRequired

    var errorDescription: String? {
        switch self {
        case .http(404): return "GitHub could not find a published release for this public repository."
        case .http(let code): return "GitHub returned HTTP \(code). Try again later."
        case .invalidRelease: return "This release is missing the File-Sorter-macOS.zip asset or its SHA-256 digest."
        case .invalidPackage: return "The downloaded app did not pass the update checks."
        case .commandFailed: return "macOS could not unpack or verify the update."
        case .applicationsRequired: return "Move File Sorter to Applications and open it there to install updates."
        }
    }
}

struct GitHubUpdater {
    static let assetName = "File-Sorter-macOS.zip"
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2.0"
    }

    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        func components(_ value: String) -> [Int]? {
            let text = value.hasPrefix("v") ? String(value.dropFirst()) : value
            let fields = text.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(fields.count),
                  fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            let numbers = fields.compactMap { Int($0) }
            guard numbers.count == fields.count else { return nil }
            return numbers + Array(repeating: 0, count: 3 - numbers.count)
        }
        guard let next = components(candidate), let current = components(installed) else { return false }
        return current.lexicographicallyPrecedes(next)
    }

    func latest(in repository: GitHubRepository) async throws -> GitHubRelease {
        let url = URL(string: "https://api.github.com/repos/\(repository.name)/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.http(status) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(GitHubRelease.self, from: data)
    }

    func asset(for release: GitHubRelease, in repository: GitHubRepository) throws -> GitHubRelease.Asset {
        guard release.isNewer(than: Self.currentVersion),
              let asset = release.assets.first(where: { $0.name == Self.assetName }),
              let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71,
              digest.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              asset.size > 0, asset.size <= 50_000_000,
              asset.browserDownloadUrl.scheme == "https", asset.browserDownloadUrl.host == "github.com",
              asset.browserDownloadUrl.path.lowercased().hasPrefix("/\(repository.name.lowercased())/releases/download/"),
              asset.browserDownloadUrl.lastPathComponent == Self.assetName else { throw UpdateError.invalidRelease }
        return asset
    }

    func install(_ release: GitHubRelease, from repository: GitHubRepository) async throws {
        let asset = try asset(for: release, in: repository)
        let files = FileManager.default
        let (download, response) = try await URLSession.shared.download(from: asset.browserDownloadUrl)
        defer { try? files.removeItem(at: download) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.http(status) }
        try installArchive(download, size: asset.size, digest: asset.digest, tag: release.tagName,
                           replacing: Bundle.main.bundleURL.standardizedFileURL)
    }

    func installArchive(_ download: URL, size: Int, digest: String?, tag: String, replacing installed: URL) throws {
        let files = FileManager.default
        let parent = installed.deletingLastPathComponent()
        guard installed.pathExtension == "app", files.isWritableFile(atPath: parent.path),
              !installed.path.contains("/AppTranslocation/") else { throw UpdateError.applicationsRequired }
        guard let installedBundle = Bundle(url: installed),
              let installedVersion = installedBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let identifier = installedBundle.bundleIdentifier else { throw UpdateError.invalidPackage }
        let attributes = try files.attributesOfItem(atPath: download.path)
        guard (attributes[.size] as? NSNumber)?.intValue == size else { throw UpdateError.invalidPackage }
        let data = try Data(contentsOf: download, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == "sha256:" + hash else { throw UpdateError.invalidPackage }

        let stage = parent.appendingPathComponent(".FileSorterUpdate-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        try run("/usr/bin/ditto", arguments: ["-x", "-k", download.path, stage.path])
        let app = stage.appendingPathComponent("File Sorter.app", isDirectory: true)
        guard let resource = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              resource.isDirectory == true, resource.isSymbolicLink != true,
              let bundle = Bundle(url: app), bundle.bundleIdentifier == identifier,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !Self.isNewer(tag, than: version), !Self.isNewer(version, than: tag),
              Self.isNewer(version, than: installedVersion) else { throw UpdateError.invalidPackage }
        #if arch(arm64)
        let architecture = NSBundleExecutableArchitectureARM64
        #else
        let architecture = NSBundleExecutableArchitectureX86_64
        #endif
        guard bundle.executableArchitectures?.contains(NSNumber(value: architecture)) == true else {
            throw UpdateError.invalidPackage
        }
        try run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", app.path])
        try Self.swap(installed: installed, replacement: app)
    }

    static func swap(installed: URL, replacement: URL) throws {
        // Both bundles are on the same volume. The original stays intact if the exchange fails.
        let result = installed.withUnsafeFileSystemRepresentation { current in
            replacement.withUnsafeFileSystemRepresentation { incoming in
                renameatx_np(AT_FDCWD, current, AT_FDCWD, incoming, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func run(_ path: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.commandFailed }
    }
}
