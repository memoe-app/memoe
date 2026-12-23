import CoreGraphics
import CoreText
import Foundation

// A shared meeting's notes as a PDF (the owner, 2026-12-22: the email carries
// the notes and a file of them). Drawn from the same `ShareDocument` the
// email and the page are written from, so the three can never say different
// things. CoreText only — no AppKit — so it runs in tests and off the main
// thread.

public enum ShareDocumentPDF {
    /// US Letter, in points.
    static let page = CGRect(x: 0, y: 0, width: 612, height: 792)
    static let margin: CGFloat = 60

    /// `<title>.pdf`, as the edge names the attachment (`meeting_shares.pdf_name`).
    public static func fileName(_ title: String) -> String {
        let kept = title.unicodeScalars.map { c -> Character in
            CharacterSet.alphanumerics.contains(c) || " .,'()&-_".unicodeScalars.contains(c) ? Character(c) : " "
        }
        let safe = String(kept).split(separator: " ").joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return String((safe.isEmpty ? "Meeting notes" : safe).prefix(80)) + ".pdf"
    }

    /// The PDF, or nil when it could not be drawn.
    public static func render(_ doc: ShareDocument) -> Data? {
        let text = attributed(doc)
        let data = NSMutableData()
        var box = page
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, [
                  kCGPDFContextTitle as String: doc.title,
                  kCGPDFContextCreator as String: "Memoe",
              ] as CFDictionary) else { return nil }
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let frameRect = page.insetBy(dx: margin, dy: margin)
        var start = 0
        let length = CFAttributedStringGetLength(text)
        repeat {
            ctx.beginPDFPage(nil)
            let path = CGPath(rect: frameRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: start, length: 0), path, nil)
            CTFrameDraw(frame, ctx)
            let shown = CTFrameGetVisibleStringRange(frame)
            ctx.endPDFPage()
            // A frame that shows nothing would loop for ever.
            guard shown.length > 0 else { break }
            start += shown.length
        } while start < length
        ctx.closePDF()
        return data as Data
    }

    static func attributed(_ doc: ShareDocument) -> CFAttributedString {
        let out = NSMutableAttributedString()
        func font(_ size: CGFloat, bold: Bool = false) -> CTFont {
            CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        }
        func style(spacingBefore: CGFloat, after: CGFloat, indent: CGFloat = 0) -> CTParagraphStyle {
            var before = spacingBefore, afterSpace = after, head = indent, first: CGFloat = 0
            if indent > 0 { first = indent - 12 }
            let settings: [CTParagraphStyleSetting] = [
                CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: MemoryLayout<CGFloat>.size, value: &before),
                CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: &afterSpace),
                CTParagraphStyleSetting(spec: .headIndent, valueSize: MemoryLayout<CGFloat>.size, value: &head),
                CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: &first),
            ]
            return CTParagraphStyleCreate(settings, settings.count)
        }
        let ink = CGColor(gray: 0.1, alpha: 1), grey = CGColor(gray: 0.42, alpha: 1)
        func add(_ s: String, _ f: CTFont, _ color: CGColor, _ p: CTParagraphStyle) {
            out.append(NSAttributedString(string: s + "\n", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): f,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): p,
            ]))
        }
        add(doc.title, font(22, bold: true), ink, style(spacingBefore: 0, after: 6))
        if !doc.when.isEmpty { add(doc.when, font(11), grey, style(spacingBefore: 0, after: 2)) }
        if !doc.from.isEmpty { add("Shared by \(doc.from)", font(11), grey, style(spacingBefore: 0, after: 2)) }
        for section in doc.sections {
            if !section.heading.isEmpty {
                add(section.heading.uppercased(), font(10, bold: true), grey, style(spacingBefore: 18, after: 6))
            }
            for line in section.lines {
                if section.list {
                    add("•\t" + line, font(12), ink, style(spacingBefore: 0, after: 4, indent: 16))
                } else {
                    add(line, font(12), ink, style(spacingBefore: 0, after: 8))
                }
            }
        }
        add("Shared with Memoe.", font(9), grey, style(spacingBefore: 24, after: 0))
        return out
    }
}
