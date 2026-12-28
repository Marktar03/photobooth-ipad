import UIKit

/// Impaginazione della striscia e conversione in punti bianchi e neri.
enum StripRenderer {
    static let width = CGFloat(X6h.width)

    private static func canvas(height: CGFloat, draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            draw(context.cgContext)
        }
    }

    /// Quattro foto quasi quadrate in verticale. Se sono meno di quattro, le ripete.
    static func strip(_ photos: [UIImage]) -> UIImage {
        let margin: CGFloat = 12, gap: CGFloat = 14, photoHeight: CGFloat = 330
        let height = margin * 2 + photoHeight * 4 + gap * 3
        return canvas(height: height) { context in
            guard !photos.isEmpty else { return }
            for i in 0..<4 {
                let frame = CGRect(x: margin, y: margin + CGFloat(i) * (photoHeight + gap),
                                   width: width - margin * 2, height: photoHeight)
                let photo = photos[i % photos.count]
                let scale = max(frame.width / photo.size.width, frame.height / photo.size.height)
                let size = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
                context.saveGState()
                context.clip(to: frame)
                photo.draw(in: CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                                      width: size.width, height: size.height))
                context.restoreGState()
            }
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
