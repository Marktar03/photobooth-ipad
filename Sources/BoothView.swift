import SwiftUI

private enum Palette {
    static let curtain = Color(red: 0.30, green: 0.04, blue: 0.09)
    static let curtainFold = Color(red: 0.38, green: 0.06, blue: 0.12)
    static let paper = Color(red: 0.98, green: 0.96, blue: 0.92)
    static let bulb = Color(red: 1.0, green: 0.78, blue: 0.30)
    static let ink = Color(red: 0.16, green: 0.02, blue: 0.05)
}

/// Schermata per gli ospiti: striscia a sinistra, comandi a destra.
struct BoothView: View {
    @ObservedObject var model: BoothModel
    @ObservedObject var camera: CanonCamera
    @ObservedObject var printer: ThermalPrinter
    @State private var showsPanel = false

    var body: some View {
        GeometryReader { space in
            let stripHeight = min(space.size.height - 72,
                                  space.size.width * 0.40 * StripRenderer.height / StripRenderer.width)
            HStack(spacing: 0) {
                strip(height: stripHeight)
                    .frame(width: space.size.width * 0.44)
                controls
                    .padding(.trailing, 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .background(curtain)
        .overlay {
            Color.white
                .opacity(model.flash ? 0.85 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) { panelCorner }
        .fullScreenCover(isPresented: $showsPanel) {
            ContentView(camera: camera, printer: printer, log: DiagnosticLog.shared)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { model.start() }
    }

    private var curtain: some View {
        GeometryReader { space in
            HStack(spacing: 0) {
                ForEach(0..<12, id: \.self) { _ in
                    LinearGradient(colors: [Palette.curtain, Palette.curtainFold, Palette.curtain],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: space.size.width / 12 + 0.5)
                }
            }
        }
        .ignoresSafeArea()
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
    private var controls: some View {
        switch model.step {
        case .welcome: welcome
        case .shooting: countdown
        case .receiving:
            waiting("Fatto!", "Sto preparando la striscia…")
        case .review: review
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

    private var welcome: some View {
        VStack(spacing: 44) {
            heading("4 foto,\nuna striscia", "Una foto ogni 2 secondi.\nGuardate l'obiettivo!")
            Button { model.shoot() } label: {
                Text("SCATTO")
                    .font(.system(size: 42, weight: .black))
                    .fontWidth(.expanded)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(.horizontal, 24)
                    .foregroundStyle(Palette.ink)
                    .frame(width: 270, height: 270)
                    .background(Palette.bulb, in: Circle())
                    .overlay(Circle().stroke(Palette.paper, lineWidth: 10))
            }
            .buttonStyle(PressStyle())
            .disabled(!camera.canShoot)
            .opacity(camera.canShoot || isDemo ? 1 : 0.4)
            VStack(spacing: 6) {
                if !isDemo {
                    if !camera.canShoot { Text("Attendo la Canon: controlla che sia accesa e collegata") }
                    if !printer.isReady { Text("Attendo la stampantina: controlla che sia accesa") }
                }
            }
            .font(.title3)
            .foregroundStyle(Palette.paper.opacity(0.85))
            .multilineTextAlignment(.center)
        }
    }

    private var countdown: some View {
        VStack(spacing: 28) {
            Text("Foto \(model.shotIndex + 1) di 4")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(Palette.paper)
            TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
                Text(countText(at: timeline.date))
                    .font(.system(size: 280, weight: .black))
                    .fontWidth(.expanded)
                    .monospacedDigit()
                    .minimumScaleFactor(0.3)
                    .lineLimit(1)
                    .foregroundStyle(Palette.bulb)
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
        return "\(min(3, max(1, Int(ceil(next.timeIntervalSince(date))))))"
    }

    private var review: some View {
        message("Vi piace?", "La copia a colori viene salvata quando stampate.") {
            BigButton("Stampa", filled: true) { model.confirm() }
            BigButton("Rifai", filled: false) { model.shoot() }
        }
    }

    private var done: some View {
        message("Ecco fatto!", model.wasSaved ? "Ritirate la vostra striscia."
                : "Ritirate la striscia. La copia a colori non è stata salvata.") {
            BigButton("Nuove foto", filled: true) { model.goHome() }
        }
    }

    private func waiting(_ title: String, _ text: String) -> some View {
        VStack(spacing: 40) {
            heading(title, text)
            ProgressView()
                .controlSize(.extraLarge)
                .tint(Palette.bulb)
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
                .font(.system(size: 54, weight: .black))
                .fontWidth(.expanded)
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

private struct BigButton: View {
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
                        Capsule().fill(Palette.bulb)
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

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
