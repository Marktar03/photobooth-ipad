import Photos
import UIKit

/// Salva la striscia a colori nell'album "M&MarkTheMoment" dell'app Foto.
enum StripSaver {
    private static let albumName = "M&MarkTheMoment"
    /// Compreso l'album usato dalla prima versione.
    static let albumNames = [albumName, "Photobooth"]

    static func requestPermission() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            logLine("Permesso Foto: \(status.rawValue)")
        }
    }

    static func save(_ image: UIImage, date: Date, profile: FooterProfile) async -> Bool {
        guard let data = image.jpegData(compressionQuality: 0.95) else { return false }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        do {
            guard status == .authorized || status == .limited else {
                throw AppError("permesso Foto non concesso")
            }
            var album = status == .authorized ? findAlbum(albumName) : nil
            if album == nil, status == .authorized {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                }
                album = findAlbum(albumName)
            }
            let target = album
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = date
                request.addResource(with: .photo, data: data, options: nil)
                if let id = request.placeholderForCreatedAsset?.localIdentifier { profile.remember(for: id) }
                if let target, let asset = request.placeholderForCreatedAsset {
                    PHAssetCollectionChangeRequest(for: target)?.addAssets([asset] as NSArray)
                }
            }
            logLine("Striscia salvata in Foto")
            return true
        } catch {
            logLine("Salvataggio in Foto fallito: \(error.localizedDescription)")
            return saveToFiles(data, date: date, profile: profile)
        }
    }

    static func findAlbum(_ name: String) -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", name)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular,
                                                       options: options).firstObject
    }

    private static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func savedFiles() -> [(url: URL, date: Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("Striscia ") && $0.pathExtension == "jpg" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) }
    }

    /// Riserva: la cartella M&MarkTheMoment dell'app File.
    private static func saveToFiles(_ data: Data, date: Date, profile: FooterProfile) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let url = folder.appendingPathComponent("Striscia \(formatter.string(from: date)).jpg")
        do {
            try data.write(to: url)
            profile.remember(for: url.lastPathComponent)
            logLine("Striscia salvata in File")
            return true
        } catch {
            logLine("Salvataggio in File fallito: \(error)")
            return false
        }
    }
}
