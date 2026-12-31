import SwiftUI
import UIKit

/// Immagini in diretta dalla Canon. È separato dal resto dello stato
/// così ogni fotogramma ridisegna solo il riquadro.
final class LiveFeed: ObservableObject {
    enum State { case off, starting, running, paused, unavailable }

    @Published var frame: UIImage?
    @Published var state: State = .off
}

/// Riquadro in diretta con lo stesso taglio della foto stampata, a specchio per chi si mette in posa.
struct LiveFrameView: View {
    @ObservedObject var hub: CameraHub
    let resume: () -> Void

    var body: some View {
        Color.black
            .aspectRatio(StripRenderer.photoRatio, contentMode: .fit)
            .overlay {
                if hub.usesCanon {
                    CanonFeedView(feed: hub.canon.live, resume: resume)
                } else if hub.ipad.canShoot {
                    IPadPreview(camera: hub.ipad)
                } else {
                    LiveMessage(icon: "video.slash.fill", text: "Inquadratura non disponibile")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white, lineWidth: 5))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Inquadratura in diretta")
    }
}

private struct LiveMessage: View {
    let icon: String
    let text: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 44))
            Text(text)
        }
        .font(.title2.weight(.semibold))
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(20)
    }
}

private struct CanonFeedView: View {
    @ObservedObject var feed: LiveFeed
    let resume: () -> Void

    var body: some View {
        ZStack {
            Color.black
            if let frame = feed.frame {
                Color.clear.overlay {
                    Image(uiImage: frame)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(x: -1, y: 1)
                }
            } else {
                switch feed.state {
                case .paused: LiveMessage(icon: "hand.tap.fill", text: "Toccate per vedervi")
                case .unavailable:
                    LiveMessage(icon: "video.slash.fill",
                                text: "Inquadratura non disponibile.\nPotete scattare lo stesso.")
                default: ProgressView().controlSize(.large).tint(.white)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if feed.state == .paused { resume() } }
    }
}

/// Mostra l'anteprima della fotocamera dell'iPad, spostando l'unica vista da una schermata all'altra.
private struct IPadPreview: UIViewRepresentable {
    let camera: IPadCamera

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        let preview = camera.previewView
        preview.frame = host.bounds
        preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(preview)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {}
}
