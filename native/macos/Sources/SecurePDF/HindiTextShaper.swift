import AppKit
import CoreText

struct ShapedTextWord: Codable, Sendable {
    let text: String
    let x: Double
    let width: Double
}
struct ShapedTextPlan: Codable, Sendable {
    let version: Int
    let fontName: String
    let advance: Double
    let left: Double
    let right: Double
    let bottom: Double
    let top: Double
    let words: [ShapedTextWord]
}
// Native shaping creates visible PDF glyph operators and an embedded subset.
// The worker imports only verified glyphs/font resources, never page artwork.
enum HindiTextShaper {
    static func create(_ text: String, fontName: String, size: Double, directory: URL,
                       cancellation: WorkCancellation) throws -> ShapedTextPlan {
        try cancellation.check()
        guard let font = NSFont(name: fontName, size: size), text.count <= 512,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw DocumentError.preservation("Choose an installed font and enter one line of text.")
        }
        let ct = CTFontCreateWithName(font.fontName as CFString, size, nil)
        if let table = CTFontCopyTable(ct, CTFontTableTag(0x4f532f32), []) as Data?, table.count >= 10 {
            let flags = UInt16(table[8]) << 8 | UInt16(table[9])
            guard flags & 0x0302 == 0 else { throw DocumentError.preservation("This font restricts embedding or subsetting. Choose another licensed installed font.") }
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let runs = CTLineGetGlyphRuns(line) as! [CTRun]
        for run in runs {
            try cancellation.check()
            let actual = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            guard CTFontCopyPostScriptName(actual) as String == font.fontName else {
                throw DocumentError.preservation("The chosen font does not cover every character. Choose another font; automatic substitution is disabled.")
            }
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            guard !glyphs.contains(0), !CTRunGetStatus(run).contains(.rightToLeft) else {
                throw DocumentError.preservation("Missing glyphs or unsupported text direction in this font.")
            }
        }
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        guard advance > 0, advance <= 10000, ink.minX >= -2, ink.maxX <= advance + 2 else {
            throw DocumentError.preservation("The shaped line exceeds supported geometry. Shorten it.")
        }
        let plain = text as NSString
        let expression = try NSRegularExpression(pattern: "\\s+|\\S+")
        let words = expression.matches(in: text, range: NSRange(location: 0, length: plain.length)).map { match -> ShapedTextWord in
            let start = CTLineGetOffsetForStringIndex(line, match.range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(match.range), nil)
            return ShapedTextWord(text: plain.substring(with: match.range), x: Double(start), width: Double(end - start))
        }
        guard words.allSatisfy({ $0.width > 0 }) else { throw DocumentError.preservation("This text needs unsupported bidirectional positioning.") }
        let url = directory.appendingPathComponent("shaped.pdf")
        var media = CGRect(x: 0, y: 0, width: max(100, advance + 40), height: max(100, size * 4))
        guard let consumer = CGDataConsumer(url: url as CFURL), let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
            throw DocumentError.io("Creating the local shaped-text candidate")
        }
        context.beginPDFPage(nil); context.textMatrix = .identity
        context.textPosition = CGPoint(x: 10, y: 30)
        CTLineDraw(line, context)
        context.endPDFPage(); context.closePDF()
        try cancellation.check()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return ShapedTextPlan(version: 1, fontName: font.fontName, advance: advance,
                              left: Double(ink.minX), right: Double(ink.maxX),
                              bottom: Double(ink.minY), top: Double(ink.maxY), words: words)
    }
}
