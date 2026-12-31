import Combine
import UIKit

/// Sceglie la fotocamera in uso e tiene le impostazioni di scatto.
@MainActor
final class CameraHub: ObservableObject {
    static let automatic = "auto"
    static let canonID = "canon"

    let canon = CanonCamera()
    let ipad = IPadCamera()

    /// "auto", "canon" oppure l'identificativo di una fotocamera dell'iPad.
    @Published var choice = UserDefaults.standard.string(forKey: "camera") ?? CameraHub.automatic {
        didSet {
            UserDefaults.standard.set(choice, forKey: "camera")
            ipad.select(choice == Self.automatic || choice == Self.canonID ? nil : choice)
            apply()
        }
    }
    @Published var interval = UserDefaults.standard.object(forKey: "interval") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(interval, forKey: "interval") }
    }
    @Published var liveWhileShooting = UserDefaults.standard.object(forKey: "liveWhileShooting") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveWhileShooting, forKey: "liveWhileShooting")
            canon.liveShotsFailed = false
        }
    }

    /// Lo schermo bianco fa da flash con la fotocamera frontale.
    @Published var screenFlash = UserDefaults.standard.object(forKey: "screenFlash") as? Bool ?? true {
        didSet { UserDefaults.standard.set(screenFlash, forKey: "screenFlash") }
    }

    private var wantsLive = false
    /// La fotocamera dell'iPad resta accesa per tutto il percorso, così è sempre pronta.
    private var keepsReady = false
    /// Durante una sequenza la fotocamera non cambia, neanche se la Canon si collega o si stacca.
    private var locked: Bool?
    private var subscriptions: Set<AnyCancellable> = []
    #if DEBUG
    var isDemo = false
    #endif

    init() {
        canon.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        ipad.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        canon.$canShoot.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.apply() }.store(in: &subscriptions)
        ipad.select(choice == Self.automatic || choice == Self.canonID ? nil : choice)
    }

    var usesCanon: Bool {
        #if DEBUG
        if isDemo { return true }
        #endif
        if let locked { return locked }
        return choice == Self.canonID || (choice == Self.automatic && canon.canShoot)
    }

    var usesScreenFlash: Bool { screenFlash && !usesCanon && ipad.device?.position == .front }

    var canShoot: Bool { usesCanon ? canon.canShoot : ipad.canShoot }

    /// Con la Canon la diretta può interferire con gli scatti: se succede si passa al metodo classico.
    var showsLiveWhileShooting: Bool {
        liveWhileShooting && !(usesCanon && canon.liveShotsFailed)
    }

    var activeName: String {
        if usesCanon { return canon.canShoot ? "Canon" : "Canon (non collegata)" }
        return ipad.device.map(IPadCamera.name) ?? "Nessuna"
    }

    var waitingText: String {
        usesCanon ? "Attendo la Canon: controlla che sia accesa e collegata"
            : "Consentite l'uso della fotocamera in Impostazioni > App > M&MarkTheMoment"
    }

    var intervalText: String {
        interval == 1 ? "una al secondo" : "una ogni \(interval) secondi"
    }

    func setLive(_ wanted: Bool, keepReady: Bool) {
        wantsLive = wanted
        keepsReady = keepReady
        canon.setLive(wanted && usesCanon)
        ipad.setRunning(keepReady && !usesCanon)
    }

    private func apply() {
        if canon.wantsLive != (wantsLive && usesCanon) { canon.setLive(wantsLive && usesCanon) }
        ipad.setRunning(keepsReady && !usesCanon)
    }

    /// Da chiamare appena parte la sequenza, prima di cambiare schermata.
    func lock() { locked = usesCanon }

    func shootBurst(onNext: (Int, Date) -> Void, onFlash: (Bool) -> Void, onShot: (Int) -> Void,
                    onPhotos: ([UIImage]) -> Void) async throws -> [UIImage] {
        defer {
            locked = nil
            apply()
        }
        if usesCanon {
            return try await canon.shootBurst(count: 4, interval: Double(interval), firstDelay: 3,
                                              live: showsLiveWhileShooting,
                                              onNext: onNext, onShot: onShot, onPhotos: onPhotos)
        }
        return try await ipad.shootBurst(count: 4, interval: Double(interval), firstDelay: 3,
                                         screenFlash: usesScreenFlash,
                                         onNext: onNext, onFlash: onFlash, onShot: onShot, onPhotos: onPhotos)
    }
}
