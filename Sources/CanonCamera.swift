import Foundation
import ImageCaptureCore
import ImageIO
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
    private var catalogReady = false
    private var usesCard = false
    private var cardValue = EOS.destinationCard
    private var lastReceived: (name: String, wasRAW: Bool, date: Date)?
    /// File annunciati da iPadOS invece che dalla Canon, in attesa di essere letti.
    private var systemFiles: [(file: ICCameraFile, date: Date)] = []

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
                let reply = try await require(EOS.getEvent)
                readProperties(PTP.events(reply.data))
                if reply.data.count <= 8 { break }
            }
            let storages = PTP.array32((try? await send(PTPCode.getStorageIDs))?.data ?? Data())
            logLine("Memorie: \(storages.map { String($0, radix: 16) })")
            try await setDestination(card: storages.contains { $0 & 0xFFFF != 0 })

            canShoot = true
            status = "Pronta"
            startPolling()
        } catch {
            canShoot = false
            status = "Collegata, ma lo scatto dall'iPad non funziona: \(error.localizedDescription)"
            logLine("Preparazione fallita: \(error)")
        }
    }

    /// Con la scheda inserita le foto restano anche lì; senza scheda vanno solo all'iPad.
    @MainActor
    private func setDestination(card: Bool) async throws {
        usesCard = card
        var property = Data()
        property.appendLE(UInt32(12))
        property.appendLE(EOS.propCaptureDestination)
        property.appendLE(card ? cardValue : EOS.destinationHost)
        let reply = try await send(EOS.setProperty, data: property)
        logLine("Destinazione \(card ? "scheda" : "iPad"): \(String(reply.code, radix: 16))")
        if !card {
            let capacity = try await send(EOS.hostCapacity, [0x0FFF_FFFF, 0x1000, 1])
            logLine("Spazio dichiarato: \(String(capacity.code, radix: 16))")
        }
    }

    private func readProperties(_ events: [(type: UInt32, record: Data)]) {
        for (type, record) in events where type == EOS.eventPropertyChanged {
            if record.u32(8) == EOS.propCaptureDestination {
                let value = record.u32(12)
                logLine("Destinazione attuale: \(value)")
                if value != EOS.destinationHost, value != 0 { cardValue = value }
            } else if record.u32(8) == EOS.propImageFormat {
                logLine("Qualità immagine: \(record.hexPreview)")
            }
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
            let before = usesCard ? await cardHandles() : nil
            try await pressShutter()
            status = "Ricevo la foto…"
            let start = Date()
            var nextSearch = 6.0
            while Date().timeIntervalSince(start) < 30 {
                if try await receivePending() {
                    status = "Pronta"
                    return
                }
                // La Canon non ha annunciato nulla: cerca il file nuovo sulla scheda.
                if let before, Date().timeIntervalSince(start) > nextSearch {
                    nextSearch += 5
                    if try await receiveNewFiles(before: before) {
                        status = "Pronta"
                        return
                    }
                }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            let storages = PTP.array32((try? await send(PTPCode.getStorageIDs))?.data ?? Data())
            let hasCard = storages.contains { $0 & 0xFFFF != 0 }
            logLine("Nessuna foto in 30 secondi, scheda presente: \(hasCard)")
            if usesCard || hasCard {
                try await setDestination(card: !usesCard)
                throw AppError("foto non arrivata. Ho cambiato modalità di ricezione: scatta di nuovo")
            }
            throw AppError("foto non arrivata")
        } catch {
            status = "Errore: \(error.localizedDescription)"
            logLine("Scatto fallito: \(error)")
        }
    }

    @MainActor
    private func cardHandles() async -> Set<UInt32>? {
        do {
            let reply = try await require(PTPCode.getObjectHandles, [0xFFFF_FFFF, 0, 0])
            return Set(PTP.array32(reply.data))
        } catch {
            logLine("Elenco scheda non disponibile: \(error.localizedDescription)")
            return nil
        }
    }

    @MainActor
    private func receiveNewFiles(before: Set<UInt32>) async throws -> Bool {
        guard let now = await cardHandles() else { return false }
        let new = now.subtracting(before).sorted()
        logLine("Ricerca sulla scheda: \(now.count) elementi, \(new.count) nuovi")
        var objects: [EOSObject] = []
        for handle in new {
            let info = try await send(PTPCode.getObjectInfo, [handle])
            if let object = PTP.objectInfo(info.data, handle: handle) { objects.append(object) }
        }
        return try await receive(objects, route: "ricerca sulla scheda")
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

    /// Scarica le foto in attesa. Restituisce true se ne è arrivata almeno una.
    @MainActor
    private func receivePending() async throws -> Bool {
        let reply = try await require(EOS.getEvent)
        let events = PTP.events(reply.data)
        readProperties(events)
        let types = Set(events.map { $0.type }).subtracting([0xC189, 0xC18A])
        if !types.isEmpty {
            logLine("Eventi Canon: \(types.sorted().map { String($0, radix: 16) }.joined(separator: " "))")
        }
        if try await receive(PTP.objects(in: events), route: "evento Canon") { return true }
        return await receiveSystemFiles()
    }

    @MainActor
    private func receive(_ objects: [EOSObject], route: String) async throws -> Bool {
        var received = false
        let hasJPEG = objects.contains { $0.isJPEG }
        for object in objects {
            logLine("Foto da \(route): \(object.name), \(object.size) byte, memoria interna: \(object.inCameraMemory)")
            if object.isJPEG || (object.isRAW && !hasJPEG) {
                if isDuplicate(object.name) {
                    logLine("Già ricevuta: \(object.name)")
                } else {
                    received = accept(try await download(object), name: object.name) || received
                }
            }
            if object.inCameraMemory {
                _ = try await send(EOS.transferComplete, [object.handle])
            }
        }
        return received
    }

    /// Foto segnalate da iPadOS e non dalla Canon.
    @MainActor
    private func receiveSystemFiles() async -> Bool {
        let due = systemFiles.filter { Date().timeIntervalSince($0.date) > 2 }
        systemFiles.removeAll { item in due.contains { $0.file === item.file } }
        let hasJPEG = due.contains { !($0.file.name ?? "").lowercased().hasSuffix(".cr2") }
        var received = false
        for (file, _) in due {
            let name = file.name ?? ""
            let isRAW = name.lowercased().hasSuffix(".cr2")
            guard !(isRAW && hasJPEG), !isSameShot(name) else { continue }
            logLine("Foto da iPadOS: \(name), \(file.fileSize) byte")
            let data: Data? = await withCheckedContinuation { continuation in
                file.requestReadData(atOffset: 0, length: file.fileSize) { data, error in
                    if let error { logLine("Lettura fallita: \(error)") }
                    continuation.resume(returning: data)
                }
            }
            if let data { received = accept(data, name: name) || received }
        }
        return received
    }

    private func base(_ name: String) -> String {
        (name.lowercased() as NSString).deletingPathExtension
    }

    /// Stesso scatto già ricevuto per un'altra strada.
    private func isSameShot(_ name: String) -> Bool {
        guard let last = lastReceived else { return false }
        return last.name == base(name) && Date().timeIntervalSince(last.date) < 60
    }

    /// Il JPEG di uno scatto di cui è già arrivato il RAW.
    private func isDuplicate(_ name: String) -> Bool {
        guard let last = lastReceived, last.wasRAW else { return false }
        return last.name == base(name) && Date().timeIntervalSince(last.date) < 15
    }

    @MainActor
    private func download(_ object: EOSObject) async throws -> Data {
        var data = Data()
        let total = Int(object.size)
        while data.count < total {
            let amount = min(1_048_576, total - data.count)
            let part = try await send(EOS.getPartialObject,
                                      [object.handle, UInt32(data.count), UInt32(amount)])
            if part.code != PTPCode.ok || part.data.isEmpty {
                logLine("Lettura a blocchi: \(String(part.code, radix: 16)), provo il file intero")
                let whole = try await send(PTPCode.getObject, [object.handle], timeout: 40)
                guard whole.code == PTPCode.ok, !whole.data.isEmpty else {
                    throw AppError("trasferimento foto interrotto (\(String(whole.code, radix: 16)))")
                }
                return whole.data
            }
            data.append(part.data)
        }
        return data
    }

    /// Decodifica JPEG e RAW, già raddrizzati e ridotti a una misura comoda.
    private func accept(_ data: Data, name: String) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            logLine("Immagine non leggibile: \(name), \(data.count) byte, \(data.hexPreview)")
            return false
        }
        lastReceived = (base(name), name.lowercased().hasSuffix(".cr2"), Date())
        photos.append(UIImage(cgImage: image))
        if photos.count > 4 { photos.removeFirst(photos.count - 4) }
        logLine("Foto ricevuta: \(name), \(image.width)×\(image.height)")
        return true
    }

    private func disconnected() {
        pollTask?.cancel()
        camera = nil
        isConnected = false
        canShoot = false
        catalogReady = false
        systemFiles.removeAll()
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
        Task { @MainActor in
            self.catalogReady = true
            await self.prepareRemote()
        }
    }

    /// iPadOS segnala i file nuovi sulla scheda: servono se la Canon non li annuncia.
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        DispatchQueue.main.async {
            guard self.catalogReady else { return }
            for case let file as ICCameraFile in items {
                let name = (file.name ?? "").lowercased()
                logLine("iPadOS segnala: \(name)")
                guard name.hasSuffix(".jpg") || name.hasSuffix(".cr2") else { continue }
                self.systemFiles.append((file, Date()))
            }
            if !self.canShoot {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_200_000_000)
                    _ = await self.receiveSystemFiles()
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
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        logLine("Evento USB: \(eventData.hexPreview)")
    }
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
