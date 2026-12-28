import Foundation
import ImageCaptureCore
import UIKit

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private final class ReplyBox: @unchecked Sendable {
    private var continuation: CheckedContinuation<PTPReply, Error>?
    init(_ c: CheckedContinuation<PTPReply, Error>) { continuation = c }
    /// Chiamata sempre dalla coda principale; vale solo la prima risposta.
    func finish(_ result: Result<PTPReply, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

/// Canon EOS via cavo USB. Tutto lo stato vive sulla coda principale.
final class CanonCamera: NSObject, ObservableObject {
    @Published private(set) var status = "Non collegata"
    @Published private(set) var isConnected = false
    @Published private(set) var canShoot = false
    @Published private(set) var isBusy = false
    @Published private(set) var photos: [UIImage] = []
    @Published var autofocus = true

    private let browser = ICDeviceBrowser()
    private var camera: ICCameraDevice?
    private var transaction: UInt32 = 1
    private var started = false
    private var pollTask: Task<Void, Never>?

    // MARK: Collegamento

    func start() {
        guard !started else { return }
        started = true
        status = "Chiedo il permesso…"
        browser.delegate = self
        browser.requestControlAuthorization { control in
            logLine("Permesso controllo fotocamera: \(control.rawValue)")
            DispatchQueue.main.async {
                self.browser.requestContentsAuthorization { contents in
                    logLine("Permesso lettura fotocamera: \(contents.rawValue)")
                    DispatchQueue.main.async {
                        self.status = "Cerco la Canon… collega il cavo e accendila"
                        self.browser.start()
                    }
                }
            }
        }
    }

    // MARK: Comandi

    @MainActor
    private func send(_ code: UInt16, _ params: [UInt32] = [], data: Data? = nil,
                      timeout: Double = 15) async throws -> PTPReply {
        guard let camera else { throw AppError("Canon non collegata") }
        let command = PTP.command(code, transaction: transaction, params: params)
        transaction += 1
        return try await withCheckedThrowingContinuation { continuation in
            let box = ReplyBox(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                box.finish(.failure(AppError("La Canon non risponde al comando \(String(code, radix: 16))")))
            }
            camera.requestSendPTPCommand(command, outData: data) { first, second, error in
                DispatchQueue.main.async {
                    if let error {
                        logLine("Comando \(String(code, radix: 16)): errore \(error)")
                        box.finish(.failure(error))
                    } else if let reply = PTP.reply(first, second) {
                        box.finish(.success(reply))
                    } else {
                        logLine("Comando \(String(code, radix: 16)): risposta sconosciuta A(\(first.count)) \(first.hexPreview) B(\(second.count)) \(second.hexPreview)")
                        box.finish(.failure(AppError("Risposta della Canon non riconosciuta")))
                    }
                }
            }
        }
    }

    @MainActor
    @discardableResult
    private func require(_ code: UInt16, _ params: [UInt32] = [], data: Data? = nil) async throws -> PTPReply {
        let reply = try await send(code, params, data: data)
        guard reply.code == PTPCode.ok else {
            throw AppError("Comando \(String(code, radix: 16)) rifiutato: \(String(reply.code, radix: 16))")
        }
        return reply
    }

    @MainActor
    private func prepareRemote() async {
        do {
            try await require(EOS.setRemoteMode, [1])
            try await require(EOS.setEventMode, [1])
            for _ in 0..<4 {
                let events = try await require(EOS.getEvent)
                if events.data.count <= 8 { break }
            }
            // Le foto vanno direttamente all'iPad, senza passare dalla scheda SD.
            var property = Data()
            property.appendLE(UInt32(12))
            property.appendLE(EOS.propCaptureDestination)
            property.appendLE(EOS.destinationHost)
            let destination = try await send(EOS.setProperty, data: property)
            logLine("Destinazione iPad: \(String(destination.code, radix: 16))")
            let capacity = try await send(EOS.hostCapacity, [0x0FFF_FFFF, 0x1000, 1])
            logLine("Spazio disponibile dichiarato: \(String(capacity.code, radix: 16))")

            canShoot = true
            status = "Pronta"
            startPolling()
        } catch {
            canShoot = false
            status = "Collegata, ma lo scatto dall'iPad non funziona: \(error.localizedDescription)"
            logLine("Preparazione fallita: \(error)")
        }
    }

    /// Riceve anche le foto scattate col pulsante della macchina.
    @MainActor
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            var failures = 0
            var turns = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard let self, self.canShoot, !Task.isCancelled else { return }
                if self.isBusy { continue }
                self.isBusy = true
                do {
                    _ = try await self.receivePending()
                    turns += 1
                    if turns % 30 == 0 { _ = try await self.send(EOS.keepDeviceOn) }
                    failures = 0
                } catch {
                    failures += 1
                    logLine("Controllo eventi fallito: \(error.localizedDescription)")
                }
                self.isBusy = false
                if failures >= 5 {
                    self.canShoot = false
                    self.status = "Comunicazione persa: spegni e riaccendi la Canon"
                    return
                }
            }
        }
    }

    // MARK: Scatto

    @MainActor
    func shoot() async {
        while isBusy {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard canShoot else { return }
        isBusy = true
        defer { isBusy = false }
        status = "Scatto…"
        do {
            _ = try await receivePending()
            try await pressShutter()
            status = "Ricevo la foto…"
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                if try await receivePending() {
                    status = "Pronta"
                    return
                }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            throw AppError("Nessuna foto JPEG arrivata entro 20 secondi")
        } catch {
            status = "Errore: \(error.localizedDescription)"
            logLine("Scatto fallito: \(error)")
        }
    }

    @MainActor
    private func pressShutter() async throws {
        let focusFlag: UInt32 = autofocus ? 0 : 1
        let half = try await send(EOS.releaseOn, [1, focusFlag])
        if half.code == PTPCode.notSupported {
            let old = try await require(EOS.remoteRelease)
            if let result = old.params.first, result != 0 {
                throw AppError("La Canon non ha scattato (codice \(result)): controlla la messa a fuoco")
            }
            return
        }
        guard half.code == PTPCode.ok else {
            throw AppError("Mezza pressione rifiutata: \(String(half.code, radix: 16))")
        }
        do {
            try await Task.sleep(nanoseconds: autofocus ? 500_000_000 : 100_000_000)
            let full = try await send(EOS.releaseOn, [2, focusFlag])
            _ = try await send(EOS.releaseOff, [2])
            _ = try await send(EOS.releaseOff, [1])
            guard full.code == PTPCode.ok else {
                throw AppError("La Canon non ha scattato (\(String(full.code, radix: 16))): controlla la messa a fuoco")
            }
        } catch {
            _ = try? await send(EOS.releaseOff, [1])
            throw error
        }
    }

    /// Scarica le foto in attesa. Restituisce true se è arrivato almeno un JPEG.
    @MainActor
    private func receivePending() async throws -> Bool {
        let events = try await require(EOS.getEvent)
        var received = false
        for object in PTP.objects(inEvents: events.data) {
            logLine("Foto annunciata: \(object.name), \(object.size) byte, memoria interna: \(object.inCameraMemory)")
            if object.isJPEG {
                let data = try await download(object)
                if let image = UIImage(data: data) {
                    addPhoto(image)
                    received = true
                } else {
                    logLine("JPEG non leggibile: \(data.count) byte, \(data.hexPreview)")
                }
            } else {
                logLine("File non JPEG ignorato: imposta la qualità su JPEG")
                status = "Imposta la qualità della Canon su JPEG"
            }
            if object.inCameraMemory {
                _ = try await send(EOS.transferComplete, [object.handle])
            }
        }
        return received
    }

    @MainActor
    private func download(_ object: EOSObject) async throws -> Data {
        var data = Data()
        let total = Int(object.size)
        while data.count < total {
            let amount = min(1_048_576, total - data.count)
            let part = try await require(EOS.getPartialObject,
                                         [object.handle, UInt32(data.count), UInt32(amount)])
            guard !part.data.isEmpty else { throw AppError("Trasferimento foto interrotto") }
            data.append(part.data)
        }
        return data
    }

    private func addPhoto(_ image: UIImage) {
        photos.append(image)
        if photos.count > 4 { photos.removeFirst(photos.count - 4) }
        logLine("Foto ricevuta: \(Int(image.size.width))×\(Int(image.size.height))")
    }

    private func disconnected() {
        pollTask?.cancel()
        camera = nil
        isConnected = false
        canShoot = false
        status = "Scollegata. Ricollega il cavo o riaccendi la Canon"
    }
}

// MARK: - Ricerca

extension CanonCamera: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        logLine("Trovato: \(device.name ?? "senza nome")")
        DispatchQueue.main.async {
            guard self.camera == nil, let found = device as? ICCameraDevice else { return }
            self.camera = found
            self.status = "Trovata \(found.name ?? "fotocamera"), apro il collegamento…"
            found.delegate = self
            found.requestOpenSession()
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        logLine("Rimosso: \(device.name ?? "senza nome")")
        DispatchQueue.main.async {
            if device === self.camera { self.disconnected() }
        }
    }
}

// MARK: - Fotocamera

extension CanonCamera: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        DispatchQueue.main.async {
            if device === self.camera { self.disconnected() }
        }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        logLine("Sessione aperta, errore: \(String(describing: error))")
        DispatchQueue.main.async {
            if let error {
                self.status = "Collegamento fallito: \(error.localizedDescription)"
            } else {
                self.isConnected = true
                self.status = "Collegata, attendo che sia pronta…"
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        logLine("Sessione chiusa, errore: \(String(describing: error))")
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        logLine("Pronta. Funzioni: \(device.capabilities)")
        Task { @MainActor in await self.prepareRemote() }
    }

    /// Riserva: se lo scatto dall'iPad non è disponibile, riceve le foto salvate sulla scheda.
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        DispatchQueue.main.async {
            guard self.isConnected, !self.canShoot, camera.contentCatalogPercentCompleted >= 100,
                  let file = items.compactMap({ $0 as? ICCameraFile }).last,
                  (file.name ?? "").lowercased().hasSuffix(".jpg") else { return }
            file.requestReadData(atOffset: 0, length: file.fileSize) { data, error in
                DispatchQueue.main.async {
                    if let data, let image = UIImage(data: data) {
                        self.addPhoto(image)
                    } else {
                        logLine("Lettura dalla scheda fallita: \(String(describing: error))")
                    }
                }
            }
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                      for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                      for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
