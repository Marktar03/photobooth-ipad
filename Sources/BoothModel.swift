import SwiftUI
import UIKit

/// Percorso dell'ospite: scatto, controllo, stampa.
@MainActor
final class BoothModel: ObservableObject {
    enum Step: Equatable {
        case welcome
        case shooting
        case receiving
        case review
        case saving
        case printing
        case done
        case shootingFailed(String)
        case printFailed
    }

    @Published private(set) var step: Step = .welcome {
        didSet { updateLive() }
    }
    /// Il pannello di controllo o la galleria coprono la schermata: la live view si ferma.
    var isCovered = false {
        didSet { updateLive() }
    }
    @Published private(set) var preview = StripRenderer.strip([], style: .preview)
    @Published private(set) var shotIndex = 0
    @Published private(set) var nextShot: Date?
    @Published private(set) var flash = false
    @Published private(set) var wasSaved = true
    @Published private(set) var wasPrinted = true
    @Published private(set) var saveFailed = false

    private let camera: CameraHub
    private let printer: ThermalPrinter
    private var photos: [UIImage] = []
    private var isSaved = false
    /// Giorno dello scatto: resta uguale fra anteprima, stampa e copia salvata.
    private var stripDate = Date()
    private var stripProfile = FooterProfile.selected
    private var clock: Task<Void, Never>?

    /// Scelto nelle impostazioni; vale dalla prossima striscia.
    @Published var profile = FooterProfile.selected {
        didSet {
            FooterProfile.selected = profile
            if step == .welcome { refreshEmptyStrip() }
        }
    }
    private var visit = 0

    init(camera: CameraHub, printer: ThermalPrinter) {
        self.camera = camera
        self.printer = printer
    }

    func start() {
        #if DEBUG
        if let demo = ProcessInfo.processInfo.environment["BOOTH_DEMO"] {
            showDemo(demo)
            return
        }
        #endif
        StripSaver.requestPermission()
        camera.canon.start()
        printer.start()
        updateLive()
        startClock()
    }

    func updateLive() {
        camera.setLive(!isCovered && (step == .welcome || (step == .shooting && camera.showsLiveWhileShooting)),
                       keepReady: !isCovered)
    }

    /// Vale sia per "Scatto" sia per "Rifai".
    func shoot() {
        guard step != .shooting, step != .receiving, step != .saving, step != .printing else { return }
        visit += 1
        camera.lock()
        refreshEmptyStrip()
        isSaved = false
        saveFailed = false
        nextShot = nil
        shotIndex = 0
        step = .shooting
        Task {
            do {
                let result = try await camera.shootBurst(
                    onNext: { index, date in
                        self.shotIndex = index
                        self.nextShot = date
                    },
                    onFlash: { self.flash = $0 },
                    onShot: { index in
                        if !self.camera.usesScreenFlash { self.blink() }
                        if index == 3 {
                            self.nextShot = nil
                            self.step = .receiving
                        }
                    },
                    onPhotos: { self.show($0) })
                show(result)
                step = .review
            } catch {
                nextShot = nil
                step = .shootingFailed(error.localizedDescription)
            }
        }
    }

    func confirm() {
        guard step == .review || step == .printFailed else { return }
        step = .printing
        Task {
            await saveStrip()
            let rows = StripRenderer.rows(from: StripRenderer.strip(photos, style: .print, date: stripDate, profile: stripProfile), enhance: true)
            if await printer.printRows(rows) {
                await finish(printed: true)
            } else {
                step = .printFailed
            }
        }
    }

    /// Salva la striscia a colori senza mandarla alla stampantina.
    func saveOnly() {
        guard step == .review else { return }
        step = .saving
        Task {
            await saveStrip()
            if isSaved {
                await finish(printed: false)
            } else {
                saveFailed = true
                step = .review
            }
        }
    }

    private func saveStrip() async {
        if !isSaved {
            isSaved = await StripSaver.save(StripRenderer.strip(photos, style: .color, date: stripDate, profile: stripProfile),
                                              date: stripDate, profile: stripProfile)
        }
        wasSaved = isSaved
    }

    /// Mostra la schermata finale e dopo un po' torna all'inizio.
    private func finish(printed: Bool) async {
        wasPrinted = printed
        step = .done
        let current = visit
        try? await Task.sleep(nanoseconds: 12_000_000_000)
        if step == .done, visit == current { goHome() }
    }

    func goHome() {
        visit += 1
        refreshEmptyStrip()
        step = .welcome
    }

    private func refreshEmptyStrip() {
        stripDate = Date()
        stripProfile = profile
        show([])
    }

    /// Nella prima pagina data e ora restano aggiornate.
    private func startClock() {
        clock?.cancel()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                if self.step == .welcome,
                   !Calendar.current.isDate(self.stripDate, equalTo: Date(), toGranularity: .minute) {
                    self.refreshEmptyStrip()
                }
            }
        }
    }

    private func show(_ new: [UIImage]) {
        photos = new
        preview = StripRenderer.strip(new, style: .preview, date: stripDate, profile: stripProfile)
    }

    private func blink() {
        flash = true
        Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            flash = false
        }
    }

    #if DEBUG
    static func demoStrips() -> [SavedStrip] {
        (0..<7).map { index in
            let image = StripRenderer.strip(demoPhotos(), style: .color)
            return SavedStrip(id: "\(index)", date: Date().addingTimeInterval(Double(index) * -4000),
                              source: .sample(image))
        }
    }

    private static func demoPhotos() -> [UIImage] {
        let colors: [UIColor] = [.systemTeal, .systemOrange, .systemPink, .systemIndigo]
        return colors.map { color in
            UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
                UIColor.white.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 330, y: 120, width: 240, height: 280))
                context.cgContext.fillEllipse(in: CGRect(x: 200, y: 430, width: 500, height: 400))
            }
        }
    }

    private func showDemo(_ name: String) {
        let samples = Self.demoPhotos()
        camera.isDemo = true
        if name.hasPrefix("welcome") || name == "shooting" {
            camera.canon.live.frame = samples[0]
            camera.canon.live.state = .running
        }
        if name == "welcome-land" {
            let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        }
        switch name {
        case "shooting":
            shotIndex = 1
            nextShot = Date().addingTimeInterval(60)
            step = .shooting
        case "time": profile = .dateTime; stripProfile = .dateTime; show(samples); step = .review
        case "time-print": step = .review; preview = StripRenderer.strip(samples, style: .print, profile: .dateTime)
        case "print": step = .review; preview = StripRenderer.strip(samples, style: .print)
        case "review": show(samples); step = .review
        case "printing": show(samples); step = .printing
        case "saved": show(samples); wasPrinted = false; step = .done
        case "done": show(samples); step = .done
        case "failed": step = .shootingFailed("Sono arrivate 3 foto su 4")
        default: break
        }
    }
    #endif
}
