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

/// Riceve una singola foto da AVFoundation.
private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    private let done: (Result<Data, Error>) -> Void
    private var result: Result<Data, Error> = .failure(AppError("foto non ricevuta"))

    init(done: @escaping (Result<Data, Error>) -> Void) { self.done = done }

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

/// Fotocamere dell'iPad e webcam USB. Lo stato vive sulla coda principale,
/// la sessione video su una coda sua.
final class IPadCamera: NSObject, ObservableObject {
    @Published private(set) var devices: [AVCaptureDevice] = []
    @Published private(set) var device: AVCaptureDevice?
    @Published private(set) var isDenied = false
    /// Cambia a ogni nuova configurazione, così l'anteprima si riallinea.
    @Published private(set) var configuration = 0

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "fotocamera-ipad")
    private var wantsRunning = false
    private var isBursting = false
    private var receivers: [Int64: PhotoReceiver] = [:]
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var preferredID: String?

    var canShoot: Bool { device != nil && !isDenied }

    override init() {
        super.init()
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
        rotation = chosen.map { AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: nil) }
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
            }
            if !session.isRunning { session.startRunning() }
            logLine("Fotocamera iPad attiva: \(session.isRunning)")
            DispatchQueue.main.async { self.configuration += 1 }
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
    private func capture() async throws -> Data {
        guard session.isRunning, let connection = output.connection(with: .video), connection.isActive else {
            throw AppError("La fotocamera dell'iPad si è fermata")
        }
        if let angle = rotation?.videoRotationAngleForHorizonLevelCapture,
           connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        // La foto resta dritta: solo l'anteprima è a specchio.
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        let id = settings.uniqueID
        return try await withCheckedThrowingContinuation { continuation in
            let receiver = PhotoReceiver { result in
                DispatchQueue.main.async {
                    self.receivers[id] = nil
                    continuation.resume(with: result)
                }
            }
            receivers[id] = receiver
            output.capturePhoto(with: settings, delegate: receiver)
        }
    }

    @MainActor
    func shootBurst(count: Int, interval: Double, firstDelay: Double,
                    onNext: (Int, Date) -> Void, onShot: (Int) -> Void,
                    onPhotos: ([UIImage]) -> Void) async throws -> [UIImage] {
        guard canShoot else { throw AppError("La fotocamera dell'iPad non è disponibile") }
        isBursting = true
        defer {
            isBursting = false
            if !wantsRunning { stop() }
        }
        try await waitUntilRunning()
        var pending: [Task<Data, Error>] = []
        var due = Date().addingTimeInterval(firstDelay)
        for index in 0..<count {
            onNext(index, due)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            pending.append(Task { @MainActor in try await self.capture() })
            onShot(index)
            due = due.addingTimeInterval(interval)
        }
        var images: [UIImage] = []
        for task in pending {
            guard let image = decodePhoto(try await task.value) else { throw AppError("Foto non leggibile") }
            images.append(image)
            onPhotos(images)
        }
        logLine("Foto dall'iPad: \(images.count)")
        return images
    }
}
