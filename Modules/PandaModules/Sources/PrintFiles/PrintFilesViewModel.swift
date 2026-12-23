import Foundation
import Networking
import PandaLogger
import PandaModels
import SwiftUI

private let logCategory = "PrintFiles"

@MainActor
@Observable
public final class PrintFilesViewModel {
    public enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    public private(set) var files: [PrintFile] = []
    public private(set) var loadState: LoadState = .idle
    public private(set) var thumbnailDataByPath: [String: Data] = [:]

    private let host: String
    private let accessCode: String

    public init(host: String, accessCode: String) {
        self.host = host
        self.accessCode = accessCode
    }

    /// Lists .gcode.3mf files and then loads their embedded plate previews
    /// sequentially. The list becomes usable before the slower FTPS downloads
    /// finish, and loading one file at a time avoids overwhelming the printer.
    public func loadFiles() async {
        loadState = .loading
        let service = FTPSService(host: host, accessCode: accessCode)
        do {
            try await service.connect()
            let entries = try await service.list()
            appLog(.info, category: logCategory, "loadFiles received \(entries.count) entries from service.list()")
            files = entries
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".gcode.3mf") }
                .map { PrintFile(path: $0.name, sizeBytes: $0.sizeBytes, modifiedDate: nil) }
                .sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }

            let currentPaths = Set(files.map(\.path))
            thumbnailDataByPath = thumbnailDataByPath.filter { currentPaths.contains($0.key) }
            loadState = .loaded
            appLog(.info, category: logCategory, "Listed \(files.count) print files")

            for file in files where thumbnailDataByPath[file.path] == nil {
                guard !Task.isCancelled else {
                    await service.disconnect()
                    return
                }

                do {
                    let archiveData = try await service.download(path: file.path)
                    if let thumbnailData = ThreeMFMetadataExtractor.extractThumbnail(from: archiveData) {
                        thumbnailDataByPath[file.path] = thumbnailData
                        appLog(.info, category: logCategory, "Loaded preview for \(file.path)")
                    }
                } catch {
                    appLog(.warning, category: logCategory, "Failed to load preview for \(file.path): \(error.localizedDescription)")
                }
            }
            await service.disconnect()
        } catch {
            await service.disconnect()
            appLog(.error, category: logCategory, "Failed to list SD card: \(error.localizedDescription)")
            loadState = .failed(error.localizedDescription)
        }
    }

    /// Deletes a file from the SD card. Removes it from `files` immediately
    /// (optimistic) so the swipe feels instant; puts it back if the FTP
    /// delete actually fails.
    public func deleteFile(_ file: PrintFile) async {
        guard let index = files.firstIndex(where: { $0.id == file.id }) else { return }
        files.remove(at: index)

        let service = FTPSService(host: host, accessCode: accessCode)
        do {
            try await service.connect()
            try await service.delete(path: file.path)
            await service.disconnect()
            appLog(.info, category: logCategory, "Deleted \(file.path)")
        } catch {
            appLog(.error, category: logCategory, "Failed to delete \(file.path): \(error.localizedDescription)")
            files.insert(file, at: min(index, files.count))
        }
    }
}
