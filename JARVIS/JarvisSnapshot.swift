import Foundation
import SwiftUI
import UIKit

/// A still the user explicitly requested. This is independent of the live preview.
nonisolated struct JarvisSnapshot: Codable, Identifiable, Sendable {
    let id: UUID
    let capturedAt: Date
    let fileName: String

    nonisolated var fileURL: URL {
        JarvisSnapshotStore.directory.appendingPathComponent(fileName)
    }
}

enum JarvisSnapshotStore {
    nonisolated static let didSaveNotification = Notification.Name("JARVISSnapshotDidSave")

    nonisolated static var directory: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("JARVIS", isDirectory: true)
            .appendingPathComponent("Snapshots", isDirectory: true)
    }

    private nonisolated static var metadataURL: URL {
        directory.appendingPathComponent("latest.json")
    }

    /// Returns the last explicit capture, never a frame from a running camera.
    nonisolated static func latest() throws -> JarvisSnapshot? {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(JarvisSnapshot.self, from: Data(contentsOf: metadataURL))
        guard snapshot.fileName == snapshot.id.uuidString + ".jpg",
              FileManager.default.fileExists(atPath: snapshot.fileURL.path) else {
            throw SnapshotStorageError.unavailable
        }
        return snapshot
    }

    /// Removes only JARVIS's explicitly captured stills and their metadata after a user asks.
    nonisolated static func clear() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didSaveNotification, object: nil)
        }
    }

    /// Only an explicit capture action calls this. No Photos or network access occurs.
    @MainActor
    static func save(_ image: UIImage, capturedAt: Date = .now) throws -> JarvisSnapshot {
        guard let data = image.jpegData(compressionQuality: 0.9), !data.isEmpty else {
            throw SnapshotStorageError.encoding
        }
        var destination = directory
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try destination.setResourceValues(resourceValues)

        let id = UUID()
        let snapshot = JarvisSnapshot(id: id, capturedAt: capturedAt, fileName: id.uuidString + ".jpg")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let metadata = try encoder.encode(snapshot)

        try data.write(to: snapshot.fileURL, options: [.atomic, .completeFileProtection])
        do {
            // Publish the pointer after the JPEG is complete. Earlier captures keep stable URLs
            // for Shortcuts and share sheets that are still using them.
            try metadata.write(to: metadataURL, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: snapshot.fileURL)
            throw error
        }
        NotificationCenter.default.post(name: didSaveNotification, object: nil)
        return snapshot
    }

    private nonisolated enum SnapshotStorageError: LocalizedError {
        case encoding, unavailable

        nonisolated var errorDescription: String? {
            switch self {
            case .encoding:
                return "The glasses frame could not be saved as a photo. Try capturing another snapshot."
            case .unavailable:
                return "The saved snapshot is unavailable. Capture another photo from the glasses."
            }
        }
    }
}

/// The system controls the destination. Sharing does not select a ChatGPT chat or start Voice.
struct JarvisSnapshotShareSheet: UIViewControllerRepresentable {
    let snapshot: JarvisSnapshot
    var onComplete: (@MainActor () -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Copy the actual image into the share controller so stopping the preview has no effect.
        let items: [Any]
        if let image = UIImage(contentsOfFile: snapshot.fileURL.path) {
            items = [image]
        } else {
            items = [snapshot.fileURL]
        }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        let completion = onComplete
        controller.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in completion?() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
