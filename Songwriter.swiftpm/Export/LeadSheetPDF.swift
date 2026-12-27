import UIKit

/// Renders the chart (lead sheet) to an A4 PDF.
enum LeadSheetPDF {
    static func render(song: Song) -> Data {
        let page = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let margin: CGFloat = 48
        let renderer = UIGraphicsPDFRenderer(bounds: page)

        let ink = UIColor(hex: 0x17202E)
        let ink2 = UIColor(hex: 0x4F5B6D)
        let red = UIColor(hex: 0xC2362B)
        let lineColor = UIColor(hex: 0xB8C3D3)
        func font(_ names: [String], _ size: CGFloat, bold: Bool = false) -> UIFont {
            for n in names { if let f = UIFont(name: n, size: size) { return f } }
            return bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size)
        }
        let titleFont = font(["Spectral-MediumItalic"], 26)
        let subFont = font(["Spectral-Italic"], 12)
        let chordFont = font(["BarlowCondensed-Bold"], 15, bold: true)
        let chordSmall = font(["BarlowCondensed-Bold"], 9.5, bold: true)
        let lyricFont = font(["Spectral-Regular"], 11)
        let labelFont = font(["Barlow-SemiBold"], 11, bold: true)
        let nameFont = font(["Spectral-Italic"], 13)

        let lines = ChartLayout.lines(for: song)
        let contentWidth = page.width - margin * 2
        let barWidth = contentWidth / 4.0
        let bottom = page.height - margin
        let lyricWidth = contentWidth - 8
        let lyricLineHeight = max(16, (lyricFont.lineHeight + 2).rounded(.up))
        let titleLineHeight = (titleFont.lineHeight + 2).rounded(.up)

        let data = renderer.pdfData { ctx in
            var y: CGFloat = margin
            func newPage() {
                ctx.beginPage()
                y = margin
            }
            newPage()
            let titleLines = LeadSheetPDF.wrap(song.title, font: titleFont, width: contentWidth)
            for t in titleLines {
                (t as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [.font: titleFont, .foregroundColor: ink])
                y += titleLineHeight
            }
            y += max(0, 36 - titleLineHeight)
            let sub = "Key of \(song.key.displayName)   \u{2022}   \(Int(song.tempo.rounded())) bpm   \u{2022}   \(song.timeSignature.label)"
            (sub as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [.font: subFont, .foregroundColor: ink2])
            y += 28

            // Draws wrapped lyric lines, starting a new page whenever one would run past the bottom margin.
            func drawLyric(_ wrapped: [String]) {
                for text in wrapped {
                    if y + lyricLineHeight > bottom { newPage() }
                    (text as NSString).draw(at: CGPoint(x: margin + 4, y: y), withAttributes: [.font: lyricFont, .foregroundColor: ink2])
                    y += lyricLineHeight
                }
            }

            for line in lines {
                let hasBars = !line.bars.isEmpty
                let wrapped = line.lyric.isEmpty ? [] : LeadSheetPDF.wrap(line.lyric, font: lyricFont, width: lyricWidth)
                // Keep a section header, its bar row and the lyric under it together when they fit on one page.
                var needed: CGFloat = hasBars ? 38 : lyricLineHeight
                if line.showSectionHeader { needed += 28 }
                if hasBars { needed += CGFloat(wrapped.count) * lyricLineHeight }
                needed = min(needed, bottom - margin)
                if y + needed > bottom { newPage() }

                if line.showSectionHeader {
                    let s = song.sections[line.sectionIndex]
                    let box = CGRect(x: margin, y: y, width: 20, height: 20)
                    let path = UIBezierPath(roundedRect: box, cornerRadius: 3)
                    red.setStroke()
                    path.lineWidth = 1.2
                    path.stroke()
                    let letter = s.letter as NSString
                    let ls = letter.size(withAttributes: [.font: labelFont])
                    letter.draw(at: CGPoint(x: box.midX - ls.width / 2, y: box.midY - ls.height / 2),
                                withAttributes: [.font: labelFont, .foregroundColor: red])
                    (s.name as NSString).draw(at: CGPoint(x: margin + 28, y: y + 1), withAttributes: [.font: nameFont, .foregroundColor: ink])
                    y += 28
                }
                if hasBars {
                    let rowTop = y
                    let rowHeight: CGFloat = 28
                    for (i, bar) in line.bars.enumerated() {
                        let x0 = margin + CGFloat(i) * barWidth
                        // bar lines
                        lineColor.setStroke()
                        let l = UIBezierPath()
                        l.move(to: CGPoint(x: x0, y: rowTop))
                        l.addLine(to: CGPoint(x: x0, y: rowTop + rowHeight))
                        l.lineWidth = 0.8
                        l.stroke()
                        let beatsPerBar = song.beatsPerBar
                        for c in bar.chords {
                            let cx = x0 + 6 + CGFloat(c.beatInBar / beatsPerBar) * (barWidth - 8)
                            let p = c.chord.displayParts
                            let main = (p.root + p.main) as NSString
                            main.draw(at: CGPoint(x: cx, y: rowTop + 6), withAttributes: [.font: chordFont, .foregroundColor: ink])
                            var advance = main.size(withAttributes: [.font: chordFont]).width
                            if !p.ext.isEmpty {
                                (p.ext as NSString).draw(at: CGPoint(x: cx + advance, y: rowTop + 3), withAttributes: [.font: chordSmall, .foregroundColor: ink])
                                advance += (p.ext as NSString).size(withAttributes: [.font: chordSmall]).width
                            }
                            if let b = p.bass {
                                ("/" + b as NSString).draw(at: CGPoint(x: cx + advance, y: rowTop + 8), withAttributes: [.font: chordSmall, .foregroundColor: ink])
                            }
                        }
                    }
                    let endX = margin + CGFloat(line.bars.count) * barWidth
                    let l = UIBezierPath()
                    l.move(to: CGPoint(x: endX, y: rowTop))
                    l.addLine(to: CGPoint(x: endX, y: rowTop + rowHeight))
                    l.lineWidth = 0.8
                    lineColor.setStroke()
                    l.stroke()
                    y += rowHeight + 2
                    drawLyric(wrapped)
                    y += 8
                } else {
                    drawLyric(wrapped)
                }
            }
        }
        return data
    }

    /// Splits text into lines that fit `width` (word wrap; a word wider than the line is broken by characters).
    static func wrap(_ text: String, font: UIFont, width: CGFloat) -> [String] {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        func measure(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: attrs).width }
        var out: [String] = []
        for paragraph in text.components(separatedBy: "\n") {
            var current = ""
            for word in paragraph.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
                let candidate = current.isEmpty ? word : current + " " + word
                if measure(candidate) <= width {
                    current = candidate
                    continue
                }
                if !current.isEmpty {
                    out.append(current)
                    current = ""
                }
                if measure(word) <= width {
                    current = word
                    continue
                }
                var piece = ""
                for ch in word {
                    if !piece.isEmpty && measure(piece + String(ch)) > width {
                        out.append(piece)
                        piece = ""
                    }
                    piece.append(ch)
                }
                current = piece
            }
            out.append(current)
        }
        return out
    }
}
