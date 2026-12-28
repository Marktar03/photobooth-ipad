import CoreBluetooth
import Foundation

/// Pacchetti della famiglia X6h: 51 78 comando 00 lunghezza 00 dati CRC FF.
enum X6h {
    static let width = 384
    static let pause = Data([0x51, 0x78, 0xAE, 0x01, 0x01, 0x00, 0x10, 0x70, 0xFF])
    static let resume = Data([0x51, 0x78, 0xAE, 0x01, 0x01, 0x00, 0x00, 0x00, 0xFF])

    static func crc8(_ bytes: [UInt8]) -> UInt8 {
        var crc: UInt8 = 0
        for b in bytes {
            crc ^= b
            for _ in 0..<8 {
                crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1
            }
        }
        return crc
    }

    static func packet(_ command: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [0x51, 0x78, command, 0x00, UInt8(payload.count), 0x00] + payload + [crc8(payload), 0xFF]
    }

    /// `rows`: 48 byte per riga, 1 = nero, il pixel più a sinistra è il bit meno significativo.
    static func job(rows: [[UInt8]], energy: UInt16) -> Data {
        var out: [UInt8] = []
        out += packet(0xA3, [0x00])
        out += packet(0xA4, [0x33])
        out += packet(0xBD, [30])
        out += packet(0xAF, [UInt8(energy & 0xFF), UInt8(energy >> 8)])
        out += packet(0xBE, [0x00])
        out += packet(0xA6, [0xAA, 0x55, 0x17, 0x38, 0x44, 0x5F, 0x5F, 0x5F, 0x44, 0x38, 0x2C])
        let blank = [UInt8](repeating: 0, count: width / 8)
        for _ in 0..<4 { out += packet(0xA2, blank) }
        for row in rows { out += packet(0xA2, row) }
        out += packet(0xA6, [0xAA, 0x55, 0x17, 0, 0, 0, 0, 0, 0, 0, 0x17])
        out += packet(0xBD, [8])
        out += packet(0xA1, [100, 0])
        out += packet(0xA3, [0x00])
        return Data(out)
    }
}

/// Stampantina Bluetooth. Tutto lo stato vive sulla coda principale.
final class ThermalPrinter: NSObject, ObservableObject {
    @Published private(set) var status = "Non collegata"
    @Published private(set) var isReady = false
    @Published private(set) var isPrinting = false
    @Published var darkness = UserDefaults.standard.object(forKey: "darkness") as? Double ?? 12000 {
        didSet { UserDefaults.standard.set(darkness, forKey: "darkness") }
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var paused = false
    private var seen = Set<UUID>()
    private let serviceIDs = [CBUUID(string: "AE30"), CBUUID(string: "AF30")]

    func start() {
        if let central {
            if central.state == .poweredOn, peripheral == nil { scan() }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func scan() {
        seen.removeAll()
        status = "Cerco la stampantina X6h…"
        central?.scanForPeripherals(withServices: nil)
    }

    /// Restituisce true quando tutti i dati sono stati consegnati alla stampantina.
    @MainActor
    @discardableResult
    func printRows(_ rows: [[UInt8]]) async -> Bool {
        guard isReady, !isPrinting, !rows.isEmpty, let peripheral, let writer else { return false }
        isPrinting = true
        defer { isPrinting = false }
        paused = false
        status = "Stampo…"

        let bytes = [UInt8](X6h.job(rows: rows, energy: UInt16(darkness)))
        let type: CBCharacteristicWriteType =
            writer.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunk = max(20, min(180, peripheral.maximumWriteValueLength(for: type)))
        logLine("Stampa: \(rows.count) righe, \(bytes.count) byte, blocchi da \(chunk)")

        var offset = 0
        var waited = 0.0
        while offset < bytes.count {
            guard isReady else {
                status = "Stampantina scollegata durante la stampa"
                return false
            }
            if paused || (type == .withoutResponse && !peripheral.canSendWriteWithoutResponse) {
                try? await Task.sleep(nanoseconds: 20_000_000)
                waited += 0.02
                if waited > 30 {
                    status = "La stampantina non risponde: controlla carta e batteria"
                    logLine("Stampa ferma al byte \(offset)")
                    return false
                }
                continue
            }
            waited = 0
            let end = min(offset + chunk, bytes.count)
            peripheral.writeValue(Data(bytes[offset..<end]), for: writer, type: type)
            offset = end
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        status = "Dati inviati alla stampantina"
        logLine("Dati di stampa inviati")
        return true
    }
}

extension ThermalPrinter: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        logLine("Stato Bluetooth: \(central.state.rawValue)")
        switch central.state {
        case .poweredOn: scan()
        case .poweredOff:
            isReady = false
            peripheral = nil
            status = "Accendi il Bluetooth"
        case .unauthorized: status = "Consenti il Bluetooth in Impostazioni"
        default: status = "Bluetooth non disponibile"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        if !name.isEmpty, seen.insert(peripheral.identifier).inserted {
            logLine("Bluetooth: \(name) \(services.map { $0.uuidString })")
        }
        guard self.peripheral == nil, name.lowercased().hasPrefix("x6h") else { return }
        self.peripheral = peripheral
        central.stopScan()
        status = "Trovata \(name), mi collego…"
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        logLine("Stampantina collegata")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: (any Error)?) {
        logLine("Collegamento stampantina fallito: \(String(describing: error))")
        self.peripheral = nil
        status = "Collegamento fallito: chiudi Tiny Print"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if self.peripheral == nil, central.state == .poweredOn { self.scan() }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: (any Error)?) {
        logLine("Stampantina scollegata: \(String(describing: error))")
        self.peripheral = nil
        writer = nil
        isReady = false
        if central.state == .poweredOn { scan() }
    }
}

extension ThermalPrinter: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        for service in peripheral.services ?? [] {
            logLine("Servizio \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
        if !(peripheral.services ?? []).contains(where: { serviceIDs.contains($0.uuid) }) {
            status = "Collegata, ma il servizio di stampa è diverso dal previsto"
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: (any Error)?) {
        for c in service.characteristics ?? [] {
            logLine("  \(service.uuid.uuidString)/\(c.uuid.uuidString) proprietà \(c.properties.rawValue)")
            guard serviceIDs.contains(service.uuid) else { continue }
            if c.uuid == CBUUID(string: "AE01") {
                writer = c
                isReady = true
                status = "Pronta"
            } else if c.uuid == CBUUID(string: "AE02") {
                peripheral.setNotifyValue(true, for: c)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: (any Error)?) {
        guard let value = characteristic.value else { return }
        if value == X6h.pause {
            paused = true
        } else if value == X6h.resume {
            paused = false
        } else {
            logLine("Stampantina: \(value.hexPreview)")
        }
    }
}
