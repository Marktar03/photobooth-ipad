import UIKit

/// Impaginazione della striscia e conversione in punti bianchi e neri.
enum StripRenderer {
    static let width = CGFloat(X6h.width)
    static let photoRatio: CGFloat = 360 / 330

    private static func canvas(height: CGFloat, scale: CGFloat = 1, draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            draw(context.cgContext)
        }
    }

    enum Style {
        case preview, print, color
        var scale: CGFloat {
            switch self {
            case .preview: return 2
            case .print: return 1
            case .color: return 4
            }
        }
    }

    /// Le iniziali per la stampa sono già disegnate punto per punto, in solo nero.
    private static let initialsSize = UIImage(named: "MMPrint")?.size ?? .zero
    static let height: CGFloat = 12 + 330 * 4 + 14 * 3 + 22 + initialsSize.height + 20

    /// In fondo alla striscia: a sinistra "M&M" o l'ora, a destra la data.
    private static func drawFooter(_ style: Style, date: Date, profile: FooterProfile, in context: CGContext) {
        let bottom = height - 20
        let initials: UIImage?
        let dateColor: UIColor
        switch style {
        case .preview:
            initials = UIImage(named: "MMColor")?.withTintColor(.black)
            dateColor = .black
        case .print:
            initials = UIImage(named: "MMPrint")
            dateColor = .black
        case .color:
            initials = UIImage(named: "MMColor")
            dateColor = UIColor(red: 1, green: 0.38, blue: 0.08, alpha: 1)
        }
        if profile == .initials {
            initials?.draw(in: CGRect(x: 16, y: bottom - initialsSize.height,
                                      width: initialsSize.width, height: initialsSize.height))
        }
        context.saveGState()
        context.setShouldAntialias(style != .print)
        if profile == .dateTime {
            FilmDate.drawTime(date, left: 18, bottom: bottom - 2, color: dateColor, in: context)
        }
        FilmDate.draw(date, right: width - 18, bottom: bottom - 2, color: dateColor, in: context)
        context.restoreGState()
    }

    /// Quattro foto quasi quadrate in verticale: lo stesso disegno serve per
    /// l'anteprima, la stampa e la copia a colori. I posti vuoti restano grigi.
    static func strip(_ photos: [UIImage], style: Style, date: Date = Date(),
                      profile: FooterProfile = .selected) -> UIImage {
        let margin: CGFloat = 12, gap: CGFloat = 14, photoHeight: CGFloat = 330
        return canvas(height: height, scale: style.scale) { context in
            drawFooter(style, date: date, profile: profile, in: context)
            for i in 0..<4 {
                let frame = CGRect(x: margin, y: margin + CGFloat(i) * (photoHeight + gap),
                                   width: width - margin * 2, height: photoHeight)
                guard i < photos.count else {
                    UIColor(white: 0.86, alpha: 1).setFill()
                    context.fill(frame)
                    let number = "\(i + 1)" as NSString
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 120, weight: .black),
                        .foregroundColor: UIColor(white: 0.72, alpha: 1)
                    ]
                    let size = number.size(withAttributes: attributes)
                    number.draw(at: CGPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2),
                                withAttributes: attributes)
                    continue
                }
                let photo = photos[i]
                let ratio = max(frame.width / photo.size.width, frame.height / photo.size.height)
                let size = CGSize(width: photo.size.width * ratio, height: photo.size.height * ratio)
                context.saveGState()
                context.clip(to: frame)
                photo.draw(in: CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                                      width: size.width, height: size.height))
                context.restoreGState()
            }
        }
    }

    /// Prepara per la stampa una striscia salvata a colori: riprende le quattro foto
    /// e ridisegna "M&M" e data in nero pieno, perché restino nitidi.
    static func reprint(_ saved: UIImage, date: Date, profile: FooterProfile) -> UIImage {
        let photosEnd: CGFloat = 12 + 330 * 4 + 14 * 3
        return canvas(height: height) { context in
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: 0, width: width, height: photosEnd))
            context.interpolationQuality = .high
            saved.draw(in: CGRect(x: 0, y: 0, width: width,
                                  height: width * saved.size.height / saved.size.width))
            context.restoreGState()
            drawFooter(.print, date: date, profile: profile, in: context)
        }
    }

    /// Il solo fondo della striscia, da mostrare nelle impostazioni.
    static func footerSample(_ profile: FooterProfile) -> UIImage {
        let sampleHeight = initialsSize.height + 40
        return canvas(height: sampleHeight, scale: 2) { context in
            context.translateBy(x: 0, y: sampleHeight - height)
            drawFooter(.color, date: Date(), profile: profile, in: context)
        }
    }

    static func testPage() -> UIImage {
        canvas(height: 260) { context in
            UIColor.black.setStroke()
            context.setLineWidth(4)
            context.stroke(CGRect(x: 6, y: 6, width: width - 12, height: 248))
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let text = "PHOTOBOOTH\nstampa di prova" as NSString
            text.draw(in: CGRect(x: 16, y: 28, width: width - 32, height: 110),
                      withAttributes: [.font: UIFont.boldSystemFont(ofSize: 36), .paragraphStyle: style])
            for i in 0..<8 {
                UIColor(white: CGFloat(i) / 7, alpha: 1).setFill()
                context.fill(CGRect(x: 24 + CGFloat(i) * 42, y: 160, width: 42, height: 70))
            }
        }
    }

    /// Retinatura Floyd–Steinberg, una riga ogni 48 byte.
    static func rows(from image: UIImage, enhance: Bool) -> [[UInt8]] {
        guard let source = image.cgImage else { return [] }
        let w = X6h.width
        let h = source.height * w / source.width
        var gray = [UInt8](repeating: 255, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return [] }

        // La carta termica scurisce: le foto vengono schiarite un po' prima della retinatura.
        let gamma: Float = enhance ? 0.75 : 1
        let curve: [Float] = (0..<256).map { powf(Float($0) / 255, gamma) * 255 }
        var level: [Float] = gray.map { curve[Int($0)] }

        var result: [[UInt8]] = []
        result.reserveCapacity(h)
        for y in 0..<h {
            var row = [UInt8](repeating: 0, count: w / 8)
            for x in 0..<w {
                let i = y * w + x
                let old = level[i]
                let white = old >= 128
                if !white { row[x / 8] |= UInt8(1) << UInt8(x % 8) }
                let error = old - (white ? 255 : 0)
                if x + 1 < w { level[i + 1] += error * 7 / 16 }
                if y + 1 < h {
                    if x > 0 { level[i + w - 1] += error * 3 / 16 }
                    level[i + w] += error * 5 / 16
                    if x + 1 < w { level[i + w + 1] += error / 16 }
                }
            }
            result.append(row)
        }
        return result
    }
}
