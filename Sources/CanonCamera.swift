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
    @Published private(set) var photos: [UIImage] = []
    @Published var autofocus = UserDefaults.standard.object(forKey: "autofocus") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autofocus, forKey: "autofocus") }
    }

    private let browser = ICDeviceBrowser()
    private var camera: ICCameraDevice?
    private var transaction: UInt32 = 1
    private var isBusy = false
    /// Uno scatto sta aspettando il suo turno: ha la precedenza sulla live view.
    private var shutterWaiting = false

    let live = LiveFeed()
    /// Impostata dall'interfaccia quando il riquadro è visibile.
    var wantsLive = false
    /// Una sequenza con la diretta accesa non ha dato tutte le foto: si torna al metodo classico.
    @Published var liveShotsFailed = false
    /// La diretta non funziona proprio con questa macchina o impostazione.
    private var liveBroken = false
    private var liveOn = false
    private var liveSince = Date()
    private var liveLastFrame = Date()
    private var started = false
    private var pollTask: Task<Void, Never>?
    private var catalogReady = false
    private var usesCard = false
    private var cardValue = EOS.destinationCard
    private var lastRAW: (name: String, date: Date)?
    /// Nomi dei file già presi dalla scheda, per non riceverli due volte.
    private var seen: [String: Date] = [:]
    /// File già presenti sulla scheda. L'elenco è lento se la scheda è piena,
    /// quindi si legge a macchina ferma e mai fra il pulsante e il primo scatto.
    private var knownHandles: Set<UInt32>?
    private var needsCardList = true
    /// Foto arrivate durante la sequenza in corso.
    private var incoming: [(name: String, image: UIImage)] = []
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
            let hasCard = storages.contains { $0 & 0xFFFF != 0 }
            let preferCard = UserDefaults.standard.object(forKey: "usesCard") as? Bool ?? true
            try await setDestination(card: hasCard && preferCard)

            liveBroken = false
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
        needsCardList = card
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
            var lastEvents = Date.distantPast
            var lastKeepOn = Date()
            while !Task.isCancelled {
                let pause: UInt64 = self?.liveOn == true ? 25_000_000 : 200_000_000
                try? await Task.sleep(nanoseconds: pause)
                guard let self, self.canShoot, !Task.isCancelled else { return }
                if self.isBusy || self.shutterWaiting { continue }
                self.isBusy = true
                await self.readCardListIfNeeded()
                await self.updateLive()
                do {
                    if Date().timeIntervalSince(lastEvents) > 0.8, !self.shutterWaiting {
                        lastEvents = Date()
                        _ = try await self.receivePending()
                    }
                    if Date().timeIntervalSince(lastKeepOn) > 20, !self.shutterWaiting {
                        lastKeepOn = Date()
                        _ = try await self.send(EOS.keepDeviceOn)
                    }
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

    // MARK: Live view

    /// Dopo tre minuti senza ospiti si mette in pausa, per non scaldare e scaricare la Canon.
    private static let liveLimit: TimeInterval = 180

    @MainActor
    func setLive(_ wanted: Bool) {
        if wanted {
            liveSince = Date()
            if !liveOn { live.state = .starting }
        } else {
            live.state = .off
            live.frame = nil
        }
        wantsLive = wanted
    }

    @MainActor
    private func setLiveProperty(_ property: UInt32, _ value: UInt32) async throws -> UInt16 {
        var data = Data()
        data.appendLE(UInt32(12))
        data.appendLE(property)
        data.appendLE(value)
        return try await send(EOS.setProperty, data: data, timeout: 6).code
    }

    /// Un passo della live view: la accende, la spegne o prende un fotogramma.
    /// I suoi errori non bloccano mai lo scatto.
    @MainActor
    private func updateLive() async {
        guard wantsLive else {
            await stopLive()
            return
        }
        guard live.state != .paused, live.state != .unavailable else { return }
        if Date().timeIntervalSince(liveSince) > Self.liveLimit {
            await stopLive()
            if wantsLive { live.frame = nil; live.state = .paused }
            return
        }
        do {
            if !liveOn {
                let mode = try await setLiveProperty(EOS.propLiveMode, 1)
                let output = try await setLiveProperty(EOS.propLiveOutput, 2)
                logLine("Live view: modo \(String(mode, radix: 16)), uscita \(String(output, radix: 16))")
                liveOn = true
                liveLastFrame = Date()
            }
            let reply = try await send(EOS.getLiveView, [0x0020_0000, 0, 0], timeout: 6)
            if reply.code == PTPCode.ok, let jpeg = PTP.liveJPEG(reply.data), let image = UIImage(data: jpeg) {
                liveLastFrame = Date()
                if wantsLive {
                    if live.state != .running {
                        live.state = .running
                        logLine("Live view attiva: \(Int(image.size.width))×\(Int(image.size.height))")
                    }
                    live.frame = image
                }
            } else if Date().timeIntervalSince(liveLastFrame) > 8 {
                throw AppError("nessuna immagine, codice \(String(reply.code, radix: 16)), \(reply.data.count) byte, \(reply.data.hexPreview)")
            }
        } catch {
            logLine("Live view non disponibile: \(error.localizedDescription)")
            liveBroken = true
            await stopLive()
            if wantsLive { live.frame = nil; live.state = .unavailable }
        }
    }

    @MainActor
    private func stopLive() async {
        guard liveOn else { return }
        liveOn = false
        let code = try? await setLiveProperty(EOS.propLiveOutput, 0)
        logLine("Live view spenta: \(String(code ?? 0, radix: 16))")
    }

    /// Aspetta fino all'istante indicato, continuando a mostrare la diretta se richiesta.
    @MainActor
    private func wait(until date: Date, live: Bool) async throws {
        while true {
            let remaining = date.timeIntervalSinceNow
            guard remaining > 0 else { return }
            guard live, wantsLive, !liveBroken, remaining > 0.15 else {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1e9))
                return
            }
            await updateLive()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Prende il controllo della Canon per scattare. Senza diretta abbassa lo specchio.
    @MainActor
    private func beginShooting(keepLive: Bool = false) async throws {
        shutterWaiting = true
        defer { shutterWaiting = false }
        while isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
        guard canShoot else { throw AppError("La Canon non è pronta") }
        isBusy = true
        if liveOn, !keepLive {
            await stopLive()
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    // MARK: Scatto

    @MainActor
    func shoot() async {
        do { try await beginShooting() } catch { return }
        defer { isBusy = false }
        status = "Scatto…"
        do {
            _ = try await receivePending()
            await readCardListIfNeeded()
            try await pressShutter(at: Date().addingTimeInterval(autofocus ? 0.6 : 0.1))
            status = "Ricevo la foto…"
            let start = Date()
            var nextSearch = 6.0
            while Date().timeIntervalSince(start) < 30 {
                if try await receivePending() {
                    rememberDestination()
                    status = "Pronta"
                    return
                }
                // La Canon non ha annunciato nulla: cerca il file nuovo sulla scheda.
                if usesCard, Date().timeIntervalSince(start) > nextSearch {
                    nextSearch += 5
                    if try await receiveNewFiles() {
                        rememberDestination()
                        status = "Pronta"
                        return
                    }
                }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            if try await switchDestination() {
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
    private func readCardListIfNeeded() async {
        guard usesCard, needsCardList else { return }
        needsCardList = false
        let start = Date()
        knownHandles = await cardHandles()
        logLine("Elenco scheda: \(knownHandles?.count ?? 0) elementi in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
    }

    @MainActor
    private func receiveNewFiles() async throws -> Bool {
        guard let known = knownHandles, let now = await cardHandles() else { return false }
        let new = now.subtracting(known).sorted()
        logLine("Ricerca sulla scheda: \(now.count) elementi, \(new.count) nuovi")
        var objects: [EOSObject] = []
        for handle in new {
            let info = try await send(PTPCode.getObjectInfo, [handle])
            guard let object = PTP.objectInfo(info.data, handle: handle) else { continue }
            if seen[base(object.name)] == nil {
                objects.append(object)
            } else {
                knownHandles?.insert(handle)
            }
        }
        return try await receive(objects, route: "ricerca sulla scheda")
    }

    /// Scatta una sequenza a intervalli regolari e poi riceve tutte le foto.
    /// Gli scatti hanno la precedenza sul trasferimento, così il ritmo resta costante.
    @MainActor
    func shootBurst(count: Int, interval: Double, firstDelay: Double, live useLive: Bool,
                    onNext: (Int, Date) -> Void, onShot: (Int) -> Void,
                    onPhotos: ([UIImage]) -> Void) async throws -> [UIImage] {
        try await beginShooting(keepLive: useLive)
        defer { isBusy = false }
        do {
            let pressed = Date()
            _ = try await receivePending()
            incoming.removeAll()
            await readCardListIfNeeded()
            logLine("Preparazione sequenza: \(String(format: "%.1f", Date().timeIntervalSince(pressed))) s")

            var due = Date().addingTimeInterval(firstDelay)
            for index in 0..<count {
                onNext(index, due)
                let withLive = useLive && !liveBroken
                let lead = autofocus ? min(withLive ? 1.8 : 1.3, interval * 0.6) : 0.15
                try await wait(until: due.addingTimeInterval(-lead), live: withLive)
                if withLive, liveOn {
                    try await pressShutterLive(at: due)
                } else {
                    try await pressShutter(at: due)
                }
                logLine("Scatto \(index + 1), ritardo \(String(format: "%.2f", -due.timeIntervalSinceNow)) s")
                onShot(index)
                due = max(due.addingTimeInterval(interval), Date().addingTimeInterval(interval - 0.3))
            }

            // Il trasferimento è più veloce con la diretta spenta.
            // Prima però si lascia finire l'ultimo scatto: spegnerla subito può disturbare il flash.
            let usedLive = liveOn
            if liveOn { try await Task.sleep(nanoseconds: 1_500_000_000) }
            await stopLive()

            var progress = Date()
            var nextSearch = 6.0
            while incoming.count < count, Date().timeIntervalSince(progress) < 20 {
                let had = incoming.count
                _ = try await receivePending()
                if incoming.count == had, usesCard,
                   Date().timeIntervalSince(progress) > nextSearch {
                    nextSearch += 5
                    _ = try await receiveNewFiles()
                }
                if incoming.count > had {
                    progress = Date()
                    nextSearch = 6
                    onPhotos(orderedIncoming(count))
                } else {
                    try await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            if incoming.count < count, usedLive {
                logLine("Mancano foto con la diretta accesa: la prossima sequenza sarà senza")
                liveShotsFailed = true
            } else if incoming.isEmpty {
                _ = try await switchDestination()
            }
            guard incoming.count >= count else {
                throw AppError("Sono arrivate \(incoming.count) foto su \(count)")
            }
            rememberDestination()
            status = "Pronta"
            return orderedIncoming(count)
        } catch {
            status = "Errore: \(error.localizedDescription)"
            logLine("Sequenza fallita: \(error)")
            // Le foto di questa sequenza non devono finire nella prossima.
            needsCardList = usesCard
            throw error
        }
    }

    private func orderedIncoming(_ count: Int) -> [UIImage] {
        let distinct = Set(incoming.map { $0.name }).count == incoming.count
        let ordered = distinct ? incoming.sorted { $0.name < $1.name } : incoming
        return ordered.suffix(count).map { $0.image }
    }

    private func rememberDestination() {
        UserDefaults.standard.set(usesCard, forKey: "usesCard")
    }

    /// Passa da scheda a iPad o viceversa quando le foto non arrivano.
    @MainActor
    private func switchDestination() async throws -> Bool {
        let storages = PTP.array32((try? await send(PTPCode.getStorageIDs))?.data ?? Data())
        let hasCard = storages.contains { $0 & 0xFFFF != 0 }
        logLine("Nessuna foto arrivata, scheda presente: \(hasCard)")
        guard usesCard || hasCard else { return false }
        try await setDestination(card: !usesCard)
        return true
    }

    /// Mette a fuoco e scatta all'istante indicato.
    @MainActor
    private func pressShutter(at due: Date) async throws {
        do {
            try await press(at: due, focus: autofocus)
        } catch where autofocus {
            logLine("Riprovo senza autofocus: \(error.localizedDescription)")
            try await press(at: due, focus: false)
        }
    }

    /// Scatto con la diretta accesa. Prima mette a fuoco, poi scatta senza aspettare
    /// la conferma del fuoco, così la foto parte comunque.
    @MainActor
    private func pressShutterLive(at due: Date) async throws {
        if autofocus {
            let half = try await sendWhenFree(EOS.releaseOn, [1, 0])
            try await wait(until: due.addingTimeInterval(-0.3), live: half.code == PTPCode.ok)
            _ = try await send(EOS.releaseOff, [1])
        }
        do {
            try await press(at: due, focus: false)
        } catch {
            logLine("Scatto in diretta rifiutato, passo al metodo classico: \(error.localizedDescription)")
            liveShotsFailed = true
            await stopLive()
            try await Task.sleep(nanoseconds: 400_000_000)
            try await pressShutter(at: Date().addingTimeInterval(autofocus ? 0.7 : 0.1))
        }
    }

    @MainActor
    private func press(at due: Date, focus: Bool) async throws {
        let flag: UInt32 = focus ? 0 : 1
        let half = try await sendWhenFree(EOS.releaseOn, [1, flag])
        if half.code == PTPCode.notSupported {
            let old = try await sendWhenFree(EOS.remoteRelease)
            guard old.code == PTPCode.ok, (old.params.first ?? 0) == 0 else {
                throw AppError("La Canon non ha scattato: controlla la messa a fuoco")
            }
            return
        }
        guard half.code == PTPCode.ok else {
            _ = try? await send(EOS.releaseOff, [1])
            throw AppError("La Canon non ha scattato (\(String(half.code, radix: 16)))")
        }
        let wait = due.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        do {
            let full = try await sendWhenFree(EOS.releaseOn, [2, flag])
            _ = try await send(EOS.releaseOff, [2])
            _ = try await send(EOS.releaseOff, [1])
            guard full.code == PTPCode.ok else {
                throw AppError("La Canon non ha scattato (\(String(full.code, radix: 16)))")
            }
        } catch {
            _ = try? await send(EOS.releaseOff, [1])
            throw error
        }
    }

    /// Ripete il comando finché la Canon è occupata, per esempio mentre salva la foto precedente.
    @MainActor
    private func sendWhenFree(_ code: UInt16, _ params: [UInt32] = []) async throws -> PTPReply {
        let limit = Date().addingTimeInterval(6)
        while true {
            let reply = try await send(code, params)
            if reply.code != PTPCode.busy || Date() > limit { return reply }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    /// Scarica le foto in attesa. Restituisce true se ne è arrivata almeno una.
    @MainActor
    private func receivePending() async throws -> Bool {
        let reply = try await require(EOS.getEvent)
        let events = PTP.events(reply.data)
        readProperties(events)
        let types = Set(events.map { $0.type }).subtracting([0xC189, 0xC18A])
        if !types.isEmpty, !liveOn {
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
                if isDuplicate(object) {
                    logLine("Già ricevuta: \(object.name)")
                } else {
                    received = accept(try await download(object), name: object.name,
                                      onCard: !object.inCameraMemory) || received
                }
            }
            if object.inCameraMemory {
                _ = try await send(EOS.transferComplete, [object.handle])
            } else {
                knownHandles?.insert(object.handle)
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
            guard !(isRAW && hasJPEG), !wasSeen(name) else { continue }
            logLine("Foto da iPadOS: \(name), \(file.fileSize) byte")
            let data: Data? = await withCheckedContinuation { continuation in
                file.requestReadData(atOffset: 0, length: file.fileSize) { data, error in
                    if let error { logLine("Lettura fallita: \(error)") }
                    continuation.resume(returning: data)
                }
            }
            if let data { received = accept(data, name: name, onCard: true) || received }
        }
        return received
    }

    private func base(_ name: String) -> String {
        (name.lowercased() as NSString).deletingPathExtension
    }

    private func wasSeen(_ name: String) -> Bool {
        guard let date = seen[base(name)] else { return false }
        return Date().timeIntervalSince(date) < 180
    }

    /// File già preso per un'altra strada, o JPEG di uno scatto di cui è già arrivato il RAW.
    private func isDuplicate(_ object: EOSObject) -> Bool {
        if !object.inCameraMemory, wasSeen(object.name) { return true }
        guard object.isJPEG, let last = lastRAW else { return false }
        return last.name == base(object.name) && Date().timeIntervalSince(last.date) < 15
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
    private func accept(_ data: Data, name: String, onCard: Bool) -> Bool {
        guard let photo = decodePhoto(data) else {
            logLine("Immagine non leggibile: \(name), \(data.count) byte, \(data.hexPreview)")
            return false
        }
        if onCard { seen[base(name)] = Date() }
        if name.lowercased().hasSuffix(".cr2") { lastRAW = (base(name), Date()) }
        incoming.append((base(name), photo))
        if incoming.count > 8 { incoming.removeFirst() }
        photos.append(photo)
        if photos.count > 4 { photos.removeFirst(photos.count - 4) }
        logLine("Foto ricevuta: \(name), \(Int(photo.size.width))×\(Int(photo.size.height))")
        return true
    }

    private func disconnected() {
        pollTask?.cancel()
        camera = nil
        isConnected = false
        canShoot = false
        catalogReady = false
        isBusy = false
        liveOn = false
        knownHandles = nil
        needsCardList = true
        live.frame = nil
        live.state = wantsLive ? .starting : .off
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
