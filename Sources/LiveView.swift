import SwiftUI
import UIKit

/// Immagini in diretta dalla Canon. È separato dal resto dello stato
/// così ogni fotogramma ridisegna solo il riquadro.
final class LiveFeed: ObservableObject {
    enum State { case off, starting, running, paused, unavailable }

    @Published var frame: UIImage?
    @Published var state: State = .off
}

/// Riquadro con lo stesso taglio della foto stampata, a specchio per chi si mette in posa.
struct LiveFrameView: View {
    @ObservedObject var feed: LiveFeed
    let resume: () -> Void

    var body: some View {
        Color.black
            .aspectRatio(StripRenderer.photoRatio, contentMode: .fit)
            .overlay {
                if let frame = feed.frame {
                    Image(uiImage: frame)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(x: -1, y: 1)
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white, lineWidth: 5))
            .contentShape(Rectangle())
            .onTapGesture { if feed.state == .paused { resume() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Inquadratura in diretta")
            .accessibilityAction { if feed.state == .paused { resume() } }
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            switch feed.state {
            case .paused:
                Image(systemName: "hand.tap.fill").font(.system(size: 44))
                Text("Toccate per vedervi")
            case .unavailable:
                Image(systemName: "video.slash.fill").font(.system(size: 44))
                Text("Inquadratura non disponibile.\nPotete scattare lo stesso.")
            default:
                ProgressView().controlSize(.large).tint(.white)
            }
        }
        .font(.title2.weight(.semibold))
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(20)
    }
}
