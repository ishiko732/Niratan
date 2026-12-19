// test-sources: Features/Sync/GoogleDriveSync/GoogleDriveSyncHandler.swift Features/Sync/GoogleDriveSync/GoogleDriveSyncCache.swift
import Foundation

enum GoogleDriveError: Error { case invalidResponse }

@MainActor
final class GoogleDriveClient {
    static let shared = GoogleDriveClient()
    var files: [[String: Any]] = []
    var created: [String] = []
    var cancelAfterListing = false
    var failNextCreationNamed: String?

    func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil) async throws -> Data {
        if method == "POST" {
            let metadata = try JSONSerialization.jsonObject(with: body!) as! [String: Any]
            let name = metadata["name"] as! String
            if name == failNextCreationNamed {
                failNextCreationNamed = nil
                throw URLError(.timedOut)
            }
            created.append(name)
            let file: [String: Any] = ["id": name, "name": name, "mimeType": "application/vnd.google-apps.folder", "parents": metadata["parents"]!, "createdTime": "2026-01-01T00:00:00Z"]
            files.append(file)
            return try JSONSerialization.data(withJSONObject: file)
        }
        let filter = query.first { $0.name == "q" }!.value!
        let matches = files.filter { file in
            let parent = (file["parents"] as! [String])[0]
            return filter.contains("'\(parent)' in parents") && filter.contains("name='\(file["name"]!)'")
        }
        if cancelAfterListing {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return try JSONSerialization.data(withJSONObject: ["files": matches])
    }

    func write(file: URL, name: String, parent: String) async throws { fatalError("Unexpected upload") }
    func downloadFile(fileId: String, fileSize: Int64, onProgress: @MainActor @Sendable (Double) -> Void) async throws -> Data { fatalError("Unexpected download") }
    func trashFile(fileId: String) async throws { fatalError("Unexpected trash") }
}

@main
private enum LibraryCreationTests {
    @MainActor
    static func main() async throws {
        let client = GoogleDriveClient.shared
        let drive = GoogleDriveSyncHandler.shared
        do {
            _ = try await drive.layout()
            fatalError("Missing library must require an explicit choice")
        } catch GoogleDriveLibraryError.notFound { }
        precondition(client.created.isEmpty, "Ordinary sync must not create an invisible replacement")

        let first = try await drive.layout(createRoot: true)
        precondition(client.created == ["Hoshi Reader", "state", "books"])
        precondition(first.root == "Hoshi Reader" && first.state == "state" && first.books == "books")
        _ = try await drive.layout(createRoot: true)
        _ = try await drive.layout()
        precondition(client.created.count == 3, "Creation retries must reuse accessible folders")

        client.files = []
        client.created = []
        client.failNextCreationNamed = "state"
        do {
            _ = try await drive.layout(createRoot: true)
            fatalError("A failed subfolder request must propagate")
        } catch let error as URLError {
            precondition(error.code == .timedOut)
        }
        precondition(client.created == ["Hoshi Reader"], "A subfolder failure must preserve the created root")
        let recovered = try await drive.layout()
        precondition(client.created == ["Hoshi Reader", "state", "books"], "Ordinary retry must reuse the root and complete missing subfolders")
        precondition(recovered.root == "Hoshi Reader" && recovered.state == "state" && recovered.books == "books")

        client.files = []
        client.created = []
        client.cancelAfterListing = true
        let task = Task { @MainActor in try await drive.layout(createRoot: true) }
        do {
            _ = try await task.value
            fatalError("Cancelled creation must fail")
        } catch is CancellationError { }
        precondition(client.created.isEmpty, "Cancellation after lookup must prevent folder creation")

        let manager = try String(contentsOfFile: "Features/Sync/GoogleDriveSync/GoogleDriveSyncManager.swift", encoding: .utf8)
        precondition(manager.contains("connection == GoogleDriveClient.shared.connectionId, libraryMissing, !isSyncing"), "A stale confirmation or concurrent run must not create a library")
        precondition(manager.contains("runSync(book: book, createLibrary: connection != nil)"), "Creation must remain part of the cancellable sync task")
        print("PASS: explicit cloud library creation, reuse, partial-failure recovery and cancellation")
    }
}
