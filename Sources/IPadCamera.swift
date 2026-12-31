import AVFoundation
import ImageIO
import UIKit

/// Decodifica una foto, già raddrizzata e ridotta a una misura comoda.
func decodePhoto(_ data: Data) -> UIImage? {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 2400
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: image)
}

/// Una foto in corso: prima viene esposta, poi arrivano i dati.
private final class PendingPhoto {
    var isExposed = false
    var result: Result<Data, Error>?
}

/// Riceve una singola foto da AVFoundation.
private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    private let exposed: () -> Void
    private let done: (Result<Data, Error>) -> Void
    private var result: Result<Data, Error> = .failure(AppError("foto non ricevuta"))

    init(exposed: @escaping () -> Void, done: @escaping (Result<Data, Error>) -> Void) {
        self.exposed = exposed
        self.done = done
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        exposed()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: (any Error)?) {
        if let error {
            result = .failure(error)
        } else if let data = photo.fileDataRepresentation() {
            result = .success(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: (any Error)?) {
        if let error { result = .failure(error) }
        done(result)
    }
}

/// Anteprima unica, sempre agganciata alla sessione: riagganciarla a ogni
/// cambio di schermata obbligherebbe la fotocamera a riconfigurarsi.
final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

/// Fotocamere dell'iPad e webcam USB. Lo stato vive sulla coda principale,
/// la sessione video su una coda sua.
final class IPadCamera: NSObject, ObservableObject {
    @Published private(set) var devices: [AVCaptureDevice] = []
    @Published private(set) var device: AVCaptureDevice?
    @Published private(set) var isDenied = false

    let session = AVCaptureSession()
    let previewView = CameraPreviewView()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "fotocamera-ipad")
    private var wantsRunning = false
    private var isBursting = false
    private var receivers: [Int64: PhotoReceiver] = [:]
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []
    private var preferredID: String?

    var canShoot: Bool { device != nil && !isDenied }

    override init() {
        super.init()
        previewView.previewLayer.session = session
        previewView.previewLayer.videoGravity = .resizeAspectFill
        isDenied = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))
        refreshDevices()
        let center = NotificationCenter.default
        for name in ["AVCaptureDeviceWasConnectedNotification", "AVCaptureDeviceWasDisconnectedNotification"] {
            center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.refreshDevices()
            }
        }
        center.addObserver(forName: Notification.Name("AVCaptureSessionRuntimeErrorNotification"),
                           object: session, queue: .main) { [weak self] note in
            logLine("Fotocamera iPad: errore \(note.userInfo ?? [:])")
            guard let self, self.wantsRunning else { return }
            self.run()
        }
    }

    static func name(of device: AVCaptureDevice) -> String {
        switch device.position {
        case .front: return "iPad – frontale"
        case .back: return "iPad – posteriore"
        default: return device.localizedName
        }
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external],
                                                   mediaType: .video, position: .unspecified).devices
            .sorted { rank($0) < rank($1) }
        select(preferredID)
    }

    private func rank(_ device: AVCaptureDevice) -> Int {
        switch device.position {
        case .front: return 0
        case .back: return 1
        default: return 2
        }
    }

    /// Senza preferenza, o se la fotocamera scelta non c'è più, usa la frontale.
    func select(_ id: String?) {
        preferredID = id
        let chosen = devices.first { $0.uniqueID == id } ?? devices.first
        guard chosen?.uniqueID != device?.uniqueID else { return }
        device = chosen
        rotation = chosen.map {
            AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: previewView.previewLayer)
        }
        observations = []
        if let rotation {
            observations.append(rotation.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
                DispatchQueue.main.async { self?.align() }
            })
            observations.append(rotation.observe(\.videoRotationAngleForHorizonLevelCapture) { [weak self] _, _ in
                DispatchQueue.main.async { self?.align() }
            })
        }
        if wantsRunning { run() }
    }

    func setRunning(_ wanted: Bool) {
        guard wanted != wantsRunning else { return }
        wantsRunning = wanted
        if wanted {
            run()
        } else if !isBursting {
            stop()
        }
    }

    private func stop() {
        queue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func run() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    logLine("Permesso fotocamera iPad: \(granted)")
                    self.isDenied = !granted
                    if granted, self.wantsRunning || self.isBursting { self.configureAndStart() }
                }
            }
        default:
            isDenied = true
        }
    }

    private func configureAndStart() {
        guard let device else { return }
        queue.async { [session, output] in
            let start = Date()
            let current = (session.inputs.first as? AVCaptureDeviceInput)?.device.uniqueID
            if current != device.uniqueID {
                session.beginConfiguration()
                session.inputs.forEach { session.removeInput($0) }
                if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    if session.canAddInput(input) { session.addInput(input) }
                } catch {
                    logLine("Fotocamera iPad non apribile: \(error.localizedDescription)")
                }
                if session.outputs.isEmpty, session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
            } else if session.isRunning {
                return
            }
            if !session.isRunning { session.startRunning() }
            // Prepara in anticipo le risorse, così il primo scatto è immediato come gli altri.
            output.setPreparedPhotoSettingsArray([Self.settings()], completionHandler: nil)
            logLine("Fotocamera iPad attiva: \(session.isRunning), in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
            DispatchQueue.main.async { self.align() }
        }
    }

    private static func settings() -> AVCapturePhotoSettings {
        AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
    }

    /// Raddrizza anteprima e foto. Tocca i collegamenti solo se serve davvero.
    private func align() {
        guard let rotation else { return }
        if let connection = previewView.previewLayer.connection {
            // L'anteprima è a specchio, la foto no.
            set(connection, angle: rotation.videoRotationAngleForHorizonLevelPreview, mirrored: true)
        }
        if let connection = output.connection(with: .video) {
            set(connection, angle: rotation.videoRotationAngleForHorizonLevelCapture, mirrored: false)
        }
    }

    private func set(_ connection: AVCaptureConnection, angle: CGFloat, mirrored: Bool) {
        if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if connection.isVideoMirroringSupported {
            if connection.automaticallyAdjustsVideoMirroring {
                connection.automaticallyAdjustsVideoMirroring = false
            }
            if connection.isVideoMirrored != mirrored { connection.isVideoMirrored = mirrored }
        }
    }

    // MARK: Scatto

    @MainActor
    private func waitUntilRunning() async throws {
        run()
        let limit = Date().addingTimeInterval(8)
        while Date() < limit {
            if isDenied { throw AppError("Consentite l'uso della fotocamera in Impostazioni") }
            if session.isRunning, output.connection(with: .video)?.isActive == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw AppError("La fotocamera dell'iPad non si avvia")
    }

    @MainActor
    private func capture() throws -> PendingPhoto {
        guard session.isRunning, let connection = output.connection(with: .video), connection.isActive else {
            throw AppError("La fotocamera dell'iPad si è fermata")
        }
        let photo = PendingPhoto()
        let settings = Self.settings()
        let id = settings.uniqueID
        let receiver = PhotoReceiver(
            exposed: { DispatchQueue.main.async { photo.isExposed = true } },
            done: { result in
                DispatchQueue.main.async {
                    self.receivers[id] = nil
                    photo.result = result
                }
            })
        receivers[id] = receiver
        output.capturePhoto(with: settings, delegate: receiver)
        return photo
    }

    @MainActor
    private func sleep(until date: Date) async throws {
        let wait = date.timeIntervalSinceNow
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
    }

    /// `screenFlash` illumina gli ospiti con lo schermo bianco: si accende prima dello
    /// scatto, così l'esposizione si adatta, e si spegne solo a foto esposta.
    @MainActor
    func shootBurst(count: Int, interval: Double, firstDelay: Double, screenFlash: Bool,
                    onNext: (Int, Date) -> Void, onFlash: (Bool) -> Void, onShot: (Int) -> Void,
                    onPhotos: ([UIImage]) -> Void) async throws -> [UIImage] {
        guard canShoot else { throw AppError("La fotocamera dell'iPad non è disponibile") }
        let brightness = UIScreen.main.brightness
        isBursting = true
        defer {
            onFlash(false)
            if screenFlash { UIScreen.main.brightness = brightness }
            isBursting = false
            if !wantsRunning { stop() }
        }
        // Il conto alla rovescia parte subito, mentre la fotocamera si prepara.
        let pressed = Date()
        var due = pressed.addingTimeInterval(firstDelay)
        onNext(0, due)
        if screenFlash { UIScreen.main.brightness = 1 }
        try await waitUntilRunning()
        logLine("Fotocamera iPad pronta dopo \(String(format: "%.1f", Date().timeIntervalSince(pressed))) s")
        due = max(due, Date().addingTimeInterval(1))

        var pending: [PendingPhoto] = []
        for index in 0..<count {
            onNext(index, due)
            if screenFlash {
                try await sleep(until: due.addingTimeInterval(-0.5))
                onFlash(true)
            }
            try await sleep(until: due)
            let photo = try capture()
            pending.append(photo)
            let limit = Date().addingTimeInterval(3)
            while !photo.isExposed, photo.result == nil, Date() < limit {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            logLine("Scatto iPad \(index + 1): esposto dopo \(String(format: "%.2f", -due.timeIntervalSinceNow)) s")
            onFlash(false)
            onShot(index)
            due = max(due.addingTimeInterval(interval), Date().addingTimeInterval(0.6))
        }

        var images: [UIImage] = []
        for photo in pending {
            let limit = Date().addingTimeInterval(10)
            while photo.result == nil, Date() < limit {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard let result = photo.result else { throw AppError("Una foto non è arrivata") }
            guard let image = decodePhoto(try result.get()) else { throw AppError("Una foto non è leggibile") }
            images.append(image)
            onPhotos(images)
        }
        logLine("Foto dall'iPad: \(images.count)")
        return images
    }
}
