import SwiftUI

/// Le strisce già scattate, da riguardare e ristampare.
struct GalleryView: View {
    @ObservedObject var printer: ThermalPrinter
    @StateObject private var library = StripLibrary()
    @State private var selected: SavedStrip?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Le vostre foto")
                    .font(.system(size: 42, weight: .bold, design: .serif))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .foregroundStyle(Palette.paper)
                Spacer()
                SmallButton("Chiudi", icon: "xmark") { dismiss() }
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            if library.strips.isEmpty { empty } else { grid }
        }
        .background(Backdrop())
        .overlay {
            if let selected {
                StripDetail(strip: selected, printer: printer) { self.selected = nil }
                    .id(selected.id)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            library.reload()
            #if DEBUG
            if ProcessInfo.processInfo.environment["BOOTH_DEMO"] == "gallery-detail" {
                selected = library.strips.first
            }
            #endif
        }
    }

    private var empty: some View {
        Text(library.needsPermission
             ? "Per rivedere le strisce consentite l'accesso completo a Foto in Impostazioni > App > M&MarkTheMoment."
             : "Non c'è ancora nessuna striscia.\nScattate la prima!")
            .font(.system(size: 28, weight: .medium))
            .foregroundStyle(Palette.paper.opacity(0.85))
            .multilineTextAlignment(.center)
            .padding(60)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 28)], spacing: 32) {
                ForEach(library.strips) { strip in
                    Button { selected = strip } label: {
                        VStack(spacing: 10) {
                            StripImage(strip: strip, width: 400)
                            Text(strip.date, format: .dateTime.day().month().hour().minute().locale(Locale(identifier: "it_IT")))
                                .font(.headline)
                                .foregroundStyle(Palette.paper)
                        }
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel(Text("Striscia del ") + Text(strip.date, format: .dateTime.day().month().hour().minute().locale(Locale(identifier: "it_IT"))))
                }
            }
            .padding(.horizontal, 36)
            .padding(.bottom, 40)
        }
    }
}

private struct StripImage: View {
    let strip: SavedStrip
    let width: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Color.white.opacity(0.15)
                    .aspectRatio(StripRenderer.width / StripRenderer.height, contentMode: .fit)
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 10, y: 5)
        .task(id: strip.id) { image = await StripLibrary.image(for: strip, width: width) }
    }
}

/// Una striscia in grande, con il pulsante per ristamparla.
private struct StripDetail: View {
    let strip: SavedStrip
    @ObservedObject var printer: ThermalPrinter
    let close: () -> Void
    @State private var isWorking = false
    @State private var result: String?

    var body: some View {
        GeometryReader { space in
            HStack(spacing: 0) {
                StripImage(strip: strip, width: 1000)
                    .padding(.vertical, 36)
                    .padding(.horizontal, 24)
                    .frame(width: space.size.width * 0.44, height: space.size.height)
                VStack(spacing: 36) {
                    Text(strip.date, format: .dateTime.day().month(.wide).year().locale(Locale(identifier: "it_IT")))
                        .font(.system(size: 42, weight: .bold, design: .serif))
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(Palette.paper)
                    Text(message)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Palette.paper.opacity(0.85))
                    VStack(spacing: 20) {
                        BigButton("Ristampa", filled: true, action: reprint)
                            .disabled(isWorking || !printer.isReady || printer.isPrinting)
                        BigButton("Indietro", filled: false, action: close)
                            .disabled(isWorking)
                    }
                    .frame(maxWidth: 400)
                }
                .multilineTextAlignment(.center)
                .padding(.trailing, 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Backdrop())
    }

    private var message: String {
        if isWorking { return "La striscia sta uscendo…" }
        if let result { return result }
        return printer.isReady ? "Volete stamparla di nuovo?"
            : "Accendi la stampantina e attendi il collegamento."
    }

    private func reprint() {
        guard !isWorking else { return }
        isWorking = true
        result = nil
        Task {
            defer { isWorking = false }
            guard let image = await StripLibrary.image(for: strip, width: 1536) else {
                result = "Non riesco ad aprire questa striscia."
                return
            }
            let page = StripRenderer.reprint(image, date: strip.date, profile: .saved(for: strip.id))
            let printed = await printer.printRows(StripRenderer.rows(from: page, enhance: true))
            result = printed ? "Ecco fatto! Ritirate la striscia."
                : "Stampa non riuscita: controlla la carta e riprova."
        }
    }
}
