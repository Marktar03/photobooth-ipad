import Photos
import UIKit

/// Una striscia già salvata.
struct SavedStrip: Identifiable, Equatable {
    enum Source: Equatable {
        case photo(PHAsset)
        case file(URL)
        case sample(UIImage)
    }

    let id: String
    let date: Date
    let source: Source
}

/// Elenco delle strisce salvate, dalla più recente.
@MainActor
final class StripLibrary: ObservableObject {
    @Published private(set) var strips: [SavedStrip] = []
    @Published private(set) var needsPermission = false

    func reload() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BOOTH_DEMO"] != nil {
            strips = BoothModel.demoStrips()
            return
        }
        #endif
        needsPermission = PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized
        var found: [SavedStrip] = []
        for name in StripSaver.albumNames {
            guard let album = StripSaver.findAlbum(name) else { continue }
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image else { return }
                found.append(SavedStrip(id: asset.localIdentifier, date: asset.creationDate ?? .distantPast,
                                        source: .photo(asset)))
            }
        }
        for (url, date) in StripSaver.savedFiles() {
            found.append(SavedStrip(id: url.lastPathComponent, date: date, source: .file(url)))
        }
        strips = found.sorted { $0.date > $1.date }
    }

    nonisolated static func image(for strip: SavedStrip, width: CGFloat) async -> UIImage? {
        switch strip.source {
        case .sample(let image):
            return image
        case .file(let url):
            return UIImage(contentsOfFile: url.path)
        case .photo(let asset):
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .exact
            options.isNetworkAccessAllowed = true
            let size = CGSize(width: width, height: width * 4)
            return await withCheckedContinuation { continuation in
                PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                                      options: options) { image, _ in
                    continuation.resume(returning: image)
                }
            }
        }
    }
}
