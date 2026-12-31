import SwiftUI

/// Colori presi dal logo.
enum Palette {
    static let night = Color(red: 0.02, green: 0.05, blue: 0.13)
    static let glow = Color(red: 0.06, green: 0.13, blue: 0.31)
    static let paper = Color.white
    static let accent = Color(red: 0.56, green: 0.68, blue: 0.95)
    static let ink = Color(red: 0.04, green: 0.09, blue: 0.24)
}

/// Sfondo blu sfumato, come quello del logo.
struct Backdrop: View {
    var body: some View {
        GeometryReader { space in
            RadialGradient(colors: [Palette.glow, Palette.night],
                           center: UnitPoint(x: 0.7, y: 0.6), startRadius: 0,
                           endRadius: max(space.size.width, space.size.height) * 0.75)
        }
        .ignoresSafeArea()
    }
}

/// Pulsante secondario con icona.
struct SmallButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    init(_ title: String, icon: String, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Palette.paper)
                .padding(.horizontal, 24)
                .frame(minHeight: 64)
                .background(Capsule().fill(Palette.glow))
                .overlay(Capsule().strokeBorder(Palette.paper, lineWidth: 3))
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

/// Schermata per gli ospiti: striscia a sinistra, comandi a destra.
struct BoothView: View {
    @ObservedObject var model: BoothModel
    @ObservedObject var camera: CameraHub
    @ObservedObject var printer: ThermalPrinter
    @State private var showsPanel = false
    @State private var showsGallery = false

    var body: some View {
        GeometryReader { space in
            let stripHeight = min(space.size.height - 72,
                                  space.size.width * 0.40 * StripRenderer.height / StripRenderer.width)
            HStack(spacing: 0) {
                strip(height: stripHeight)
                    .frame(width: space.size.width * 0.44)
                controls(height: space.size.height)
                    .padding(.trailing, 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) {
                        if model.step != .welcome {
                            logo.frame(maxWidth: 300)
                                .padding(.trailing, 36)
                                .padding(.bottom, 44)
                        }
                    }
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .background(Backdrop())
        .overlay {
            if model.step == .shooting, camera.showsLiveWhileShooting { liveCountdown }
        }
        .overlay {
            Color.white
                .opacity(model.flash ? 0.85 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) { panelCorner }
        .overlay(alignment: .bottomTrailing) {
            if model.step == .welcome {
                SmallButton("Le Foto", icon: "photo.stack") { showsGallery = true }
                    .padding(.trailing, 32)
                    .padding(.bottom, 32)
            }
        }
        .fullScreenCover(isPresented: $showsGallery) { GalleryView(printer: printer) }
        .fullScreenCover(isPresented: $showsPanel) {
            ContentView(model: model, hub: camera, camera: camera.canon, printer: printer, log: DiagnosticLog.shared)
        }
        .onChange(of: showsPanel || showsGallery) { _, open in model.isCovered = open }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            model.start()
            #if DEBUG
            if ProcessInfo.processInfo.environment["BOOTH_DEMO"]?.hasPrefix("gallery") == true {
                showsGallery = true
            }
            if ProcessInfo.processInfo.environment["BOOTH_DEMO"] == "settings" { showsPanel = true }
            #endif
        }
    }

    private var logo: some View {
        Image("LogoScreen")
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 560)
            .accessibilityLabel("M&MarkTheMoment")
    }

    /// Area invisibile: tenendola premuta due secondi si apre il pannello del gestore.
    private var panelCorner: some View {
        Color.clear
            .frame(width: 110, height: 110)
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 2) { showsPanel = true }
            .accessibilityLabel("Pannello di controllo")
            .accessibilityAction { showsPanel = true }
    }

    private func strip(height: CGFloat) -> some View {
        Image(uiImage: model.preview)
            .resizable()
            .scaledToFit()
            .grayscale(1)
            .frame(height: height)
            .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
            .accessibilityLabel("Anteprima della stampa")
    }

    @ViewBuilder
    private func controls(height: CGFloat) -> some View {
        switch model.step {
        case .welcome: welcome(height: height)
        case .shooting: countdown
        case .receiving:
            waiting("Fatto!", "Sto preparando la striscia…")
        case .review: review
        case .saving:
            waiting("Salvo", "La striscia va nell'album…")
        case .printing:
            waiting("In stampa", "La striscia sta uscendo…")
        case .done: done
        case .shootingFailed(let reason):
            message("Riproviamo", "\(reason). Rimettetevi in posa e scattate di nuovo.") {
                BigButton("Rifai", filled: true) { model.shoot() }
                    .disabled(!camera.canShoot)
                BigButton("Annulla", filled: false) { model.goHome() }
            }
        case .printFailed:
            message("Stampa non riuscita",
                    printer.isReady ? "Controlla la carta e riprova." : "Accendi la stampantina e attendi il collegamento.") {
                BigButton("Riprova la stampa", filled: true) { model.confirm() }
                    .disabled(!printer.isReady)
                BigButton("Esci", filled: false) { model.goHome() }
            }
        }
    }

    private func welcome(height: CGFloat) -> some View {
        VStack(spacing: 24) {
            logo
            Text("4 foto, \(camera.intervalText).\nGuardate l'obiettivo!")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Palette.paper.opacity(0.85))
                .multilineTextAlignment(.center)
            LiveFrameView(hub: camera) { model.updateLive() }
                .frame(maxHeight: height * 0.40)
            Button { model.shoot() } label: {
                Text("SCATTO")
                    .font(.system(size: 34, weight: .bold, design: .serif))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(.horizontal, 24)
                    .foregroundStyle(Palette.ink)
                    .frame(width: 190, height: 190)
                    .background(Palette.accent, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.paper, lineWidth: 8))
            }
            .buttonStyle(PressStyle())
            .disabled(!camera.canShoot)
            .opacity(camera.canShoot || isDemo ? 1 : 0.4)
            VStack(spacing: 6) {
                if !isDemo {
                    if !camera.canShoot { Text(camera.waitingText) }
                    if !printer.isReady { Text("Attendo la stampantina: controlla che sia accesa") }
                }
            }
            .font(.title3)
            .foregroundStyle(Palette.paper.opacity(0.85))
            .multilineTextAlignment(.center)
        }
    }

    /// Durante gli scatti: la diretta in grande con il conto alla rovescia sopra.
    private var liveCountdown: some View {
        GeometryReader { space in
            let height = min(space.size.height - 230, space.size.width * 0.92 / StripRenderer.photoRatio)
            VStack(spacing: 26) {
                Text("Foto \(model.shotIndex + 1) di 4")
                    .font(.system(size: 40, weight: .bold))
                LiveFrameView(hub: camera) {}
                    .frame(width: height * StripRenderer.photoRatio, height: height)
                    .overlay(alignment: .bottom) {
                        TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
                            Text(countText(at: timeline.date))
                                .font(.system(size: 190, weight: .bold, design: .serif))
                                .monospacedDigit()
                                .shadow(color: .black.opacity(0.7), radius: 14)
                        }
                    }
                Text("Guardate l'obiettivo!")
                    .font(.system(size: 34, weight: .bold))
            }
            .foregroundStyle(Palette.paper)
            .frame(width: space.size.width, height: space.size.height)
        }
        .background(Palette.night.opacity(0.88).ignoresSafeArea())
    }

    private var countdown: some View {
        VStack(spacing: 28) {
            Text("Foto \(model.shotIndex + 1) di 4")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(Palette.paper)
            TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
                Text(countText(at: timeline.date))
                    .font(.system(size: 280, weight: .bold, design: .serif))
                    .monospacedDigit()
                    .minimumScaleFactor(0.3)
                    .lineLimit(1)
                    .foregroundStyle(Palette.accent)
            }
            .frame(height: 300)
            Text("Guardate l'obiettivo!")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(Palette.paper)
                .multilineTextAlignment(.center)
        }
    }

    private func countText(at date: Date) -> String {
        guard let next = model.nextShot else { return " " }
        return "\(min(max(3, camera.interval), max(1, Int(ceil(next.timeIntervalSince(date))))))"
    }

    private var review: some View {
        message("Vi piace?", model.saveFailed
                ? "Salvataggio non riuscito: riprovate."
                : "La copia a colori viene salvata anche quando stampate.") {
            BigButton("Stampa", filled: true) { model.confirm() }
            BigButton("Salva senza stampare", filled: false) { model.saveOnly() }
            BigButton("Rifai", filled: false) { model.shoot() }
        }
    }

    private var done: some View {
        message("Ecco fatto!", doneText) {
            BigButton("Nuove foto", filled: true) { model.goHome() }
        }
    }

    private var doneText: String {
        if !model.wasPrinted { return "La vostra striscia è stata salvata." }
        return model.wasSaved ? "Ritirate la vostra striscia."
            : "Ritirate la striscia. La copia a colori non è stata salvata."
    }

    private func waiting(_ title: String, _ text: String) -> some View {
        VStack(spacing: 40) {
            heading(title, text)
            ProgressView()
                .controlSize(.extraLarge)
                .tint(Palette.accent)
        }
    }

    private func message<Buttons: View>(_ title: String, _ text: String,
                                        @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(spacing: 48) {
            heading(title, text)
            VStack(spacing: 20) { buttons() }
                .frame(maxWidth: 400)
        }
    }

    private func heading(_ title: String, _ text: String) -> some View {
        VStack(spacing: 18) {
            Text(title)
                .font(.system(size: 58, weight: .bold, design: .serif))
                .minimumScaleFactor(0.5)
                .foregroundStyle(Palette.paper)
            Text(text)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Palette.paper.opacity(0.85))
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var isDemo: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["BOOTH_DEMO"] != nil
        #else
        return false
        #endif
    }
}

struct BigButton: View {
    let title: String
    let filled: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, filled: Bool, action: @escaping () -> Void) {
        self.title = title
        self.filled = filled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 34, weight: .heavy))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, minHeight: 100)
                .foregroundStyle(filled ? Palette.ink : Palette.paper)
                .background {
                    if filled {
                        Capsule().fill(Palette.accent)
                    } else {
                        Capsule().strokeBorder(Palette.paper, lineWidth: 4)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .opacity(isEnabled ? 1 : 0.4)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
