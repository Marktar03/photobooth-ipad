import Foundation

/// Comandi Canon EOS usati per scattare e ricevere le foto.
enum EOS {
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

    static let propCaptureDestination: UInt32 = 0xD11C
    static let destinationHost: UInt32 = 4

    static let eventObjectAdded: UInt32 = 0xC181
    static let eventTransferRequest: UInt32 = 0xC186
}

enum PTPCode {
    static let ok: UInt16 = 0x2001
    static let notSupported: UInt16 = 0x2005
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

    static func objects(inEvents data: Data) -> [EOSObject] {
        var found: [EOSObject] = []
        var o = 0
        while o + 8 <= data.count {
            let size = Int(data.u32(o))
            let type = data.u32(o + 4)
            guard size >= 8, o + size <= data.count, type != 0 else { break }
            let record = Data(data.dropFirst(o).prefix(size))
            if type == EOS.eventTransferRequest, size > 0x1C {
                found.append(EOSObject(handle: record.u32(0x08), size: record.u32(0x14),
                                       name: record.cString(from: 0x1C), inCameraMemory: true))
            } else if type == EOS.eventObjectAdded, size > 0x28, record.u16(0x10) != 0x3001 {
                found.append(EOSObject(handle: record.u32(0x08), size: record.u32(0x1C),
                                       name: record.cString(from: 0x28), inCameraMemory: false))
            }
            o += size
        }
        return found
    }
}
