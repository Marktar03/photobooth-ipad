import Photos
import UIKit

/// Salva la striscia a colori nell'album "M&MarkTheMoment" dell'app Foto.
enum StripSaver {
    private static let albumName = "M&MarkTheMoment"

    static func requestPermission() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            logLine("Permesso Foto: \(status.rawValue)")
        }
    }

    static func save(_ image: UIImage) async -> Bool {
        guard let data = image.jpegData(compressionQuality: 0.95) else { return false }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        do {
            guard status == .authorized || status == .limited else {
                throw AppError("permesso Foto non concesso")
            }
            var album = status == .authorized ? findAlbum() : nil
            if album == nil, status == .authorized {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                }
                album = findAlbum()
            }
            let target = album
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                if let target, let asset = request.placeholderForCreatedAsset {
                    PHAssetCollectionChangeRequest(for: target)?.addAssets([asset] as NSArray)
                }
            }
            logLine("Striscia salvata in Foto")
            return true
        } catch {
            logLine("Salvataggio in Foto fallito: \(error.localizedDescription)")
            return saveToFiles(data)
        }
    }

    private static func findAlbum() -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", albumName)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular,
                                                       options: options).firstObject
    }

    /// Riserva: la cartella M&MarkTheMoment dell'app File.
    private static func saveToFiles(_ data: Data) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = folder.appendingPathComponent("Striscia \(formatter.string(from: Date())).jpg")
        do {
            try data.write(to: url)
            logLine("Striscia salvata in File")
            return true
        } catch {
            logLine("Salvataggio in File fallito: \(error)")
            return false
        }
    }
}
