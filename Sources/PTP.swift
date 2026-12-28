import Foundation

/// Comandi Canon EOS usati per scattare e ricevere le foto.
enum EOS {
    static let propImageFormat: UInt32 = 0xD120
    static let eventPropertyChanged: UInt32 = 0xC189
    static let destinationCard: UInt32 = 2
    static let setProperty: UInt16 = 0x9110
    static let remoteRelease: UInt16 = 0x910F
    static let setRemoteMode: UInt16 = 0x9114
    static let setEventMode: UInt16 = 0x9115
    static let getEvent: UInt16 = 0x9116
    static let transferComplete: UInt16 = 0x9117
    static let hostCapacity: UInt16 = 0x911A
    static let keepDeviceOn: UInt16 = 0x911D
    static let releaseOn: UInt16 = 0x9128
    static let releaseOff: UInt16 = 0x9129
    static let getPartialObject: UInt16 = 0x9107
    static let getLiveView: UInt16 = 0x9153

    static let propLiveOutput: UInt32 = 0xD1B0
    static let propLiveMode: UInt32 = 0xD1B1
    static let propCaptureDestination: UInt32 = 0xD11C
    static let destinationHost: UInt32 = 4

    static let eventObjectAdded: UInt32 = 0xC181
    static let eventTransferRequest: UInt32 = 0xC186
}

enum PTPCode {
    static let getStorageIDs: UInt16 = 0x1004
    static let getObjectHandles: UInt16 = 0x1007
    static let getObjectInfo: UInt16 = 0x1008
    static let getObject: UInt16 = 0x1009
    static let ok: UInt16 = 0x2001
    static let notSupported: UInt16 = 0x2005
    static let busy: UInt16 = 0x2019
    static let liveNotReady: UInt16 = 0xA102
}

struct PTPReply {
    var code: UInt16
    var params: [UInt32]
    var data: Data
}

/// Foto annunciata dalla macchina e pronta da scaricare.
struct EOSObject {
    var handle: UInt32
    var size: UInt32
    var name: String
    /// true se la foto è nella memoria interna e aspetta il trasferimento.
    var inCameraMemory: Bool



    var isRAW: Bool { name.lowercased().hasSuffix(".cr2") }

    var isJPEG: Bool {
        let n = name.lowercased()
        return n.hasSuffix(".jpg") || n.hasSuffix(".jpeg")
    }
}

extension Data {
    func u16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let i = startIndex + offset
        return UInt16(self[i]) | (UInt16(self[i + 1]) << 8)
    }

    func u32(_ offset: Int) -> UInt32 {
        UInt32(u16(offset)) | (UInt32(u16(offset + 2)) << 16)
    }

    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        appendLE(UInt16(value & 0xFFFF))
        appendLE(UInt16(value >> 16))
    }

    func cString(from offset: Int) -> String {
        guard offset < count else { return "" }
        let bytes = dropFirst(offset).prefix(while: { $0 != 0 })
        return String(decoding: bytes, as: UTF8.self)
    }
}

enum PTP {
    static func command(_ code: UInt16, transaction: UInt32, params: [UInt32]) -> Data {
        var d = Data()
        d.appendLE(UInt32(12 + params.count * 4))
        d.appendLE(UInt16(1))
        d.appendLE(code)
        d.appendLE(transaction)
        for p in params { d.appendLE(p) }
        return d
    }

    /// iPadOS restituisce due blocchi: dati e risposta. Li riconosce dal contenuto,
    /// così non importa in quale ordine arrivano.
    static func reply(_ first: Data, _ second: Data) -> PTPReply? {
        func isResponse(_ d: Data) -> Bool {
            d.count >= 12 && d.count <= 32 && Int(d.u32(0)) == d.count && d.u16(4) == 3
        }
        let response: Data
        var payload: Data
        if isResponse(second) {
            response = second; payload = first
        } else if isResponse(first) {
            response = first; payload = second
        } else {
            return nil
        }
        if payload.count >= 12, Int(payload.u32(0)) == payload.count, payload.u16(4) == 2 {
            payload = Data(payload.dropFirst(12))
        }
        var params: [UInt32] = []
        var o = 12
        while o + 4 <= response.count {
            params.append(response.u32(o))
            o += 4
        }
        return PTPReply(code: response.u16(6), params: params, data: payload)
    }

    /// Scompone la risposta della Canon nei singoli eventi.
    static func events(_ data: Data) -> [(type: UInt32, record: Data)] {
        var found: [(type: UInt32, record: Data)] = []
        var o = 0
        while o + 8 <= data.count {
            let size = Int(data.u32(o))
            let type = data.u32(o + 4)
            guard size >= 8, o + size <= data.count, type != 0 else { break }
            found.append((type, Data(data.dropFirst(o).prefix(size))))
            o += size
        }
        return found
    }

    /// Il JPEG dentro un pacchetto della live view.
    static func liveJPEG(_ data: Data) -> Data? {
        for (type, record) in events(data) where type == 1 || type == 9 || type == 11 {
            return Data(record.dropFirst(8))
        }
        return nil
    }

    /// Elenco di numeri a 32 bit preceduto dalla quantità.
    static func array32(_ data: Data) -> [UInt32] {
        let n = min(Int(data.u32(0)), max(0, (data.count - 4) / 4))
        return (0..<n).map { data.u32(4 + $0 * 4) }
    }

    /// Nome, dimensione e tipo di un file sulla scheda.
    static func objectInfo(_ data: Data, handle: UInt32) -> EOSObject? {
        guard data.count > 53, data.u16(4) != 0x3001 else { return nil }
        let length = Int(data[data.startIndex + 52])
        let units = (0..<length).map { data.u16(53 + $0 * 2) }.prefix(while: { $0 != 0 })
        return EOSObject(handle: handle, size: data.u32(8),
                         name: String(decoding: units, as: UTF16.self), inCameraMemory: false)
    }

    static func objects(in events: [(type: UInt32, record: Data)]) -> [EOSObject] {
        var found: [EOSObject] = []
        for (type, record) in events {
            let size = record.count
            if type == EOS.eventTransferRequest, size > 0x1C {
                found.append(EOSObject(handle: record.u32(0x08), size: record.u32(0x14),
                                       name: record.cString(from: 0x1C), inCameraMemory: true))
            } else if type == EOS.eventObjectAdded, size > 0x28, record.u16(0x10) != 0x3001 {
                found.append(EOSObject(handle: record.u32(0x08), size: record.u32(0x1C),
                                       name: record.cString(from: 0x28), inCameraMemory: false))
            }
        }
        return found
    }
}
