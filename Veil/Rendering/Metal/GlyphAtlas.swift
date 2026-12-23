import Metal
import AppKit
import CoreText

nonisolated(unsafe) var ligaturesEnabled = true

struct ShapedGlyph {
    let text: String
    let colOffset: Int
    let cellCount: Int
}

/// The face of `font` for a bold and/or italic cell. Both traits are requested
/// in one descriptor: `withSymbolicTraits` replaces the traits rather than
/// adding to them, so applying bold and then italic yields a regular italic.
/// A family without a bold italic face (Fira Code, PT Mono) matches no font
/// for both traits; the italic face is tried next and then the bold one, so
/// such text keeps one of its traits instead of losing both.
nonisolated func fontVariant(_ font: NSFont, bold: Bool, italic: Bool) -> NSFont {
    var traits: NSFontDescriptor.SymbolicTraits = []
    if bold { traits.insert(.bold) }
    if italic { traits.insert(.italic) }
    if traits.isEmpty { return font }
    let candidates: [NSFontDescriptor.SymbolicTraits] =
        bold && italic ? [traits, .italic, .bold] : [traits]
    for candidate in candidates {
        let descriptor = font.fontDescriptor.withSymbolicTraits(candidate)
        if let variant = NSFont(descriptor: descriptor, size: font.pointSize) {
            return variant
        }
    }
    return font
}

/// Shape a run of Neovim cells using CoreText to detect font ligatures.
/// Handles both traditional ligatures (glyph merging, fewer glyphs) and
/// contextual alternates (calt, same glyph count but different glyph IDs).
/// Most programming fonts (Fira Code, JetBrains Mono) use calt.
nonisolated func shapeRunText(
    _ cellTexts: [String], font: NSFont, bold: Bool, italic: Bool
) -> [ShapedGlyph] {
    if !ligaturesEnabled || cellTexts.isEmpty { return perCharacterGlyphs(cellTexts) }

    let runText = cellTexts.joined()
    let drawFont = fontVariant(font, bold: bold, italic: italic)

    let attributes: [NSAttributedString.Key: Any] = [.font: drawFont]
    let attrString = NSAttributedString(string: runText, attributes: attributes)
    let line = CTLineCreateWithAttributedString(attrString)
    let ctRuns = CTLineGetGlyphRuns(line) as! [CTRun]

    // Extract shaped glyph IDs from CTLine (with OpenType features applied)
    var shapedIDs = [CGGlyph]()
    for ctRun in ctRuns {
        let count = CTRunGetGlyphCount(ctRun)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        CTRunGetGlyphs(ctRun, CFRange(location: 0, length: count), &glyphs)
        shapedIDs.append(contentsOf: glyphs)
    }

    let utf16 = Array(runText.utf16)

    // When shaped glyph count matches UTF-16 count, check for contextual alternates
    // by comparing shaped glyph IDs against unshaped (cmap-only) glyph IDs
    if shapedIDs.count == utf16.count {
        var unshapedIDs = [CGGlyph](repeating: 0, count: utf16.count)
        let allCovered = CTFontGetGlyphsForCharacters(
            drawFont, utf16, &unshapedIDs, utf16.count)

        if !allCovered || shapedIDs == unshapedIDs {
            return perCharacterGlyphs(cellTexts)
        }

        // Contextual alternates detected: group consecutive changed glyphs
        let utf16ToCol = utf16ColumnMap(for: cellTexts)
        let totalCols = cellTexts.count

        var result = [ShapedGlyph]()
        var i = 0
        while i < utf16.count {
            let col = utf16ToCol[i]
            if shapedIDs[i] == unshapedIDs[i] {
                var end = i + 1
                while end < utf16.count && utf16ToCol[end] == col { end += 1 }
                let startIdx = runText.utf16.index(
                    runText.utf16.startIndex, offsetBy: i)
                let endIdx = runText.utf16.index(
                    runText.utf16.startIndex, offsetBy: end)
                result.append(
                    ShapedGlyph(
                        text: String(runText[startIdx..<endIdx]),
                        colOffset: col, cellCount: 1))
                i = end
            } else {
                var end = i
                while end < utf16.count && shapedIDs[end] != unshapedIDs[end] {
                    end += 1
                }
                if end > i && end < utf16.count {
                    let lastCol = utf16ToCol[end - 1]
                    while end < utf16.count && utf16ToCol[end] == lastCol { end += 1 }
                }
                let endCol = (end < utf16ToCol.count) ? utf16ToCol[end] : totalCols
                let cellCount = max(endCol - col, 1)
                let startIdx = runText.utf16.index(
                    runText.utf16.startIndex, offsetBy: i)
                let endIdx = runText.utf16.index(
                    runText.utf16.startIndex, offsetBy: end)
                result.append(
                    ShapedGlyph(
                        text: String(runText[startIdx..<endIdx]),
                        colOffset: col, cellCount: cellCount))
                i = end
            }
        }
        return result
    }

    // Traditional ligature: fewer glyphs than characters (glyph merging)
    let utf16ToCol = utf16ColumnMap(for: cellTexts)
    let totalCols = cellTexts.count

    var result = [ShapedGlyph]()
    var previousUtf16End = 0
    for ctRun in ctRuns {
        let glyphCount = CTRunGetGlyphCount(ctRun)
        guard glyphCount > 0 else { continue }

        var indices = [CFIndex](repeating: 0, count: glyphCount)
        CTRunGetStringIndices(ctRun, CFRange(location: 0, length: glyphCount), &indices)
        let runRange = CTRunGetStringRange(ctRun)
        let runStringEnd = runRange.location + runRange.length

        for i in 0..<glyphCount {
            let utf16Start = indices[i]
            let utf16End = (i + 1 < glyphCount) ? indices[i + 1] : runStringEnd
            // Scripts that reorder glyphs (a Devanagari vowel sign drawn
            // before its consonant) leave string indices out of order, so a
            // glyph has no contiguous slice of text; draw such a run cell by
            // cell instead.
            guard utf16Start >= previousUtf16End,
                utf16Start <= utf16End,
                utf16End <= utf16.count
            else {
                return perCharacterGlyphs(cellTexts)
            }
            previousUtf16End = utf16End
            // Decomposing scripts (such as Thai U+0E33) emit multiple glyphs
            // sharing one string index; skip the empty leading slice so the
            // full character is emitted once.
            guard utf16Start < utf16End else { continue }

            let startCol = utf16ToCol[utf16Start]
            let endCol = (utf16End < utf16ToCol.count) ? utf16ToCol[utf16End] : totalCols
            let cellCount = max(endCol - startCol, 1)

            let startIdx = runText.utf16.index(
                runText.utf16.startIndex, offsetBy: utf16Start)
            let endIdx = runText.utf16.index(
                runText.utf16.startIndex, offsetBy: utf16End)
            result.append(
                ShapedGlyph(
                    text: String(runText[startIdx..<endIdx]),
                    colOffset: startCol, cellCount: cellCount))
        }
    }

    return result.isEmpty ? perCharacterGlyphs(cellTexts) : result
}

nonisolated private func utf16ColumnMap(for cellTexts: [String]) -> [Int] {
    var utf16ToCol = [Int]()
    utf16ToCol.reserveCapacity(cellTexts.reduce(0) { $0 + $1.utf16.count })
    for (col, cellText) in cellTexts.enumerated() {
        for _ in 0..<cellText.utf16.count { utf16ToCol.append(col) }
    }
    return utf16ToCol
}

nonisolated private func perCharacterGlyphs(_ cellTexts: [String]) -> [ShapedGlyph] {
    cellTexts.enumerated().map { col, text in
        ShapedGlyph(text: text, colOffset: col, cellCount: 1)
    }
}

nonisolated final class GlyphAtlas {
    struct Region {
        let u: Float  // left texel coordinate in atlas
        let v: Float  // top texel coordinate in atlas
        let uMax: Float  // right texel coordinate
        let vMax: Float  // bottom texel coordinate
        let drawWidth: Float  // actual rendered width in points (multiply by scale for pixels)
        /// Width of the entry in the texture, in texels: `drawWidth * scale`
        /// rounded up. A quad drawn at its natural width uses this, so that
        /// with nearest sampling every texel column lands on one pixel.
        var pixelWidth: Float { uMax - u }
    }

    // Color-independent cache key: glyphs are rendered as white alpha masks
    // so the same glyph can be reused regardless of foreground or background color.
    // Colors are applied per-vertex in the fragment shader.
    struct Key: Hashable {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let bold: Bool
        let italic: Bool
        let cellCount: Int
        /// The cells of the glyph this entry holds, for a group stored in
        /// several entries; the whole glyph otherwise.
        var firstCell = 0
        var segmentCells = 0
    }

    /// One atlas entry of a shaped group, covering `cellCount` cells that
    /// start `colOffset` cells into the group.
    struct Segment {
        let colOffset: Int
        let cellCount: Int
        let region: Region
    }

    private struct ShapingKey: Hashable {
        let cells: [String]
        let fontName: String
        let fontSize: CGFloat
        let bold: Bool
        let italic: Bool
    }

    var regionCount: Int { regions.count }

    private let device: MTLDevice
    private(set) var texture: MTLTexture!
    private var regions: [Key: Region] = [:]
    private var nextX: Int = 0
    private var nextY: Int = 0
    private var currentRowHeight: Int = 0
    private let atlasWidth: Int
    private(set) var atlasHeight: Int
    private let maxAtlasHeight = 8192
    /// Bitmaps are rasterized at this scale, so a change discards them all.
    var scale: CGFloat = 2.0 {
        didSet { if scale != oldValue { invalidate() } }
    }
    /// Bumped whenever regions handed out earlier stop being valid (the atlas
    /// was cleared). Callers that keep texture coordinates around compare it
    /// to know when to look them up again.
    private(set) var generation = 0
    private var shapingCache: [ShapingKey: [ShapedGlyph]] = [:]

    init(device: MTLDevice, size: Int = 2048) {
        self.device = device
        self.atlasWidth = size
        self.atlasHeight = size
        self.texture = createTexture(width: size, height: size)
        self.nextX = 1  // Reserve pixel (0,0) as transparent sentinel for empty cells
        FontFallback.probe()
    }

    func region(
        text: String, font: NSFont, bold: Bool, italic: Bool,
        cellSize: CGSize, cellCount: Int = 1
    ) -> Region {
        let key = Key(
            text: text, fontName: font.fontName, fontSize: font.pointSize,
            bold: bold, italic: italic,
            cellCount: cellCount)

        if let existing = regions[key] { return existing }

        let drawFont = variantFont(font, bold: bold, italic: italic, for: text)

        // Measure glyph width. For single-cell glyphs we use ink bounds and
        // take max(allocated, ink) so overflowing shapes (Nerd Font icons,
        // italic Latin descenders) can spill past the cell when followed by
        // a space. For double-width glyphs (CJK) we use the
        // typographic advance instead, so the glyph renders at its natural
        // width rather than being stretched or compressed into the cell grid.
        let allocatedWidth = cellSize.width * CGFloat(cellCount)
        let attributes: [NSAttributedString.Key: Any] = [.font: drawFont]
        let attrString = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attrString)

        // Custom-drawn box-drawing/block characters use exact cell
        // dimensions; skip natural width to avoid bitmap/quad mismatch.
        let isCustomDrawn =
            text.unicodeScalars.count == 1
            && (0x2500...0x259F).contains(text.unicodeScalars.first!.value)

        let renderWidth: CGFloat
        if isCustomDrawn {
            renderWidth = allocatedWidth
        } else if cellCount >= 2 {
            // Typographic bounds give the sum of advances — the correct
            // layout width for CJK and other wide glyphs.
            let advanceBounds = CTLineGetBoundsWithOptions(line, [])
            renderWidth = advanceBounds.origin.x + advanceBounds.size.width
        } else {
            let inkBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let naturalWidth = inkBounds.origin.x + inkBounds.size.width
            renderWidth = max(allocatedWidth, naturalWidth)
        }

        return store(key: key, drawWidth: renderWidth, cellHeight: cellSize.height) {
            width, height, drawWidth in
            renderGlyph(
                text: text, font: drawFont,
                width: width, height: height,
                drawWidth: drawWidth, cellHeight: cellSize.height)
        }
    }

    /// Entries for a shaped group (a ligature or a run of contextual
    /// alternates) laid exactly on its cells: the group is scaled
    /// horizontally to `cellCount` cell widths, the way terminals keep a
    /// ligature on the grid when the font's advance and the rounded cell
    /// width differ. A group wider than the atlas is stored in several
    /// entries, each rasterized from the whole group so contextual forms
    /// stay continuous across the joins.
    func segments(
        text: String, font: NSFont, bold: Bool, italic: Bool,
        cellSize: CGSize, cellCount: Int
    ) -> [Segment] {
        let drawFont = variantFont(font, bold: bold, italic: italic, for: text)
        let cellPixels = max(Int(ceil(cellSize.width * scale)), 1)
        let cellsPerSegment = max(maxEntryWidth / cellPixels, 1)

        var segments: [Segment] = []
        var firstCell = 0
        while firstCell < cellCount {
            let segmentCells = min(cellsPerSegment, cellCount - firstCell)
            let key = Key(
                text: text, fontName: font.fontName, fontSize: font.pointSize,
                bold: bold, italic: italic, cellCount: cellCount,
                firstCell: firstCell, segmentCells: segmentCells)
            let region =
                regions[key]
                ?? store(
                    key: key, drawWidth: cellSize.width * CGFloat(segmentCells),
                    cellHeight: cellSize.height
                ) { [firstCell] width, height, _ in
                    renderGroupSegment(
                        text: text, font: drawFont,
                        width: width, height: height,
                        groupWidth: cellSize.width * CGFloat(cellCount),
                        offset: cellSize.width * CGFloat(firstCell),
                        cellHeight: cellSize.height)
                }
            segments.append(
                Segment(colOffset: firstCell, cellCount: segmentCells, region: region))
            firstCell += segmentCells
        }
        return segments
    }

    func shapeRun(
        _ cellTexts: [String], font: NSFont, bold: Bool, italic: Bool
    ) -> [ShapedGlyph] {
        let key = ShapingKey(
            cells: cellTexts, fontName: font.fontName, fontSize: font.pointSize,
            bold: bold, italic: italic)
        if let cached = shapingCache[key] { return cached }
        let result = shapeRunText(cellTexts, font: font, bold: bold, italic: italic)
        shapingCache[key] = result
        return result
    }

    func invalidate() {
        regions.removeAll()
        shapingCache.removeAll()
        nextX = 1  // Reserve pixel (0,0) as transparent sentinel
        nextY = 0
        currentRowHeight = 0
        // Clear texture
        texture = createTexture(width: atlasWidth, height: atlasHeight)
        generation += 1
    }

    // MARK: - Private

    /// Widest entry the atlas stores. Pixel (0,0) is reserved on the first
    /// row, so one pixel less than the texture keeps every entry inside it.
    private var maxEntryWidth: Int { atlasWidth - 1 }

    private func variantFont(_ font: NSFont, bold: Bool, italic: Bool, for text: String)
        -> NSFont
    {
        FontFallback.resolveFont(fontVariant(font, bold: bold, italic: italic), for: text)
    }

    /// Allocate space for an entry `drawWidth` points wide, rasterize it with
    /// `render(width, height, drawWidth)` and upload it. An entry wider than
    /// the atlas is cut to the atlas width rather than written past the
    /// texture, which Metal drops entirely.
    private func store(
        key: Key, drawWidth: CGFloat, cellHeight: CGFloat,
        render: (Int, Int, CGFloat) -> [UInt8]
    ) -> Region {
        var renderWidth = drawWidth
        var pixelW = max(Int(ceil(renderWidth * scale)), 1)
        if pixelW > maxEntryWidth {
            pixelW = maxEntryWidth
            renderWidth = CGFloat(pixelW) / scale
        }
        let pixelH = max(Int(ceil(cellHeight * scale)), 1)

        // Check if we need to move to next row
        if nextX + pixelW > atlasWidth {
            nextX = 0
            nextY += currentRowHeight
            currentRowHeight = 0
        }

        // Grow atlas vertically if out of space, fall back to full
        // invalidation only at the maximum supported texture size.
        if nextY + pixelH > atlasHeight {
            if atlasHeight < maxAtlasHeight {
                growAtlas()
            } else {
                invalidate()
            }
        }

        // Rasterize as a single-channel coverage mask. The fragment shader
        // multiplies this coverage against the per-vertex foreground color.
        let imageData = render(pixelW, pixelH, renderWidth)

        // Copy to atlas texture (1 byte per pixel, matches .r8Unorm)
        let mtlRegion = MTLRegionMake2D(nextX, nextY, pixelW, pixelH)
        texture.replace(
            region: mtlRegion, mipmapLevel: 0,
            withBytes: imageData, bytesPerRow: pixelW)

        // Pixel coordinates in the atlas texture (sampled with coord::pixel)
        let uvRegion = Region(
            u: Float(nextX),
            v: Float(nextY),
            uMax: Float(nextX + pixelW),
            vMax: Float(nextY + pixelH),
            drawWidth: Float(renderWidth)
        )

        regions[key] = uvRegion
        nextX += pixelW
        currentRowHeight = max(currentRowHeight, pixelH)

        return uvRegion
    }

    /// Double the atlas height and blit existing content to the new texture.
    /// Existing entries stay at the same pixel coordinates, so cached regions
    /// and row vertices remain valid without rescaling or invalidation.
    private func growAtlas() {
        let newHeight = min(atlasHeight * 2, maxAtlasHeight)
        let newTexture = createTexture(width: atlasWidth, height: newHeight)

        // Blit existing atlas content to the new texture
        guard let commandBuffer = device.makeCommandQueue()?.makeCommandBuffer(),
            let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            invalidate()
            return
        }
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: atlasWidth, height: atlasHeight, depth: 1),
            to: newTexture, destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        texture = newTexture
        atlasHeight = newHeight
    }

    private func createTexture(width: Int, height: Int) -> MTLTexture {
        // Single-channel coverage atlas: 1 byte per pixel, 4x less memory
        // than BGRA. The fragment shader samples `.r` to get the glyph's
        // coverage mask and applies the foreground color itself.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width, height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .managed  // CPU-writable, GPU-readable on macOS
        let texture = device.makeTexture(descriptor: descriptor)!
        // Clear the sentinel pixel at (0,0) to guarantee zero coverage.
        // Background and cursor quads sample this pixel; Metal does not
        // guarantee initial texture contents.
        let zero: [UInt8] = [0]
        texture.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0, withBytes: zero, bytesPerRow: 1
        )
        return texture
    }

    /// Render glyph as a single-channel coverage mask in a linearGray +
    /// alpha-only CGBitmapContext. CoreText's text rendering produces
    /// coverage values directly (as opposed to sRGB-premultiplied color),
    /// matching Ghostty's grayscale rasterization path. The fragment shader
    /// multiplies this coverage by the per-vertex fgColor, so the same atlas
    /// entry serves every color combination.
    private func renderGlyph(
        text: String, font: NSFont,
        width: Int, height: Int,
        drawWidth: CGFloat, cellHeight: CGFloat
    ) -> [UInt8] {
        rasterize(width: width, height: height) { ctx in
            let scalar = text.unicodeScalars.first
            if let scalar, text.unicodeScalars.count == 1,
                BoxDrawing.render(
                    scalar.value, ctx: ctx,
                    cellWidth: drawWidth, cellHeight: cellHeight, font: font)
            {
                // Custom drawing handled
            } else {
                drawLine(text, font: font, cellHeight: cellHeight, in: ctx)
            }
        }
    }

    /// Rasterize the part of a shaped group that starts `offset` points into
    /// it, with the whole group scaled horizontally to `groupWidth`.
    private func renderGroupSegment(
        text: String, font: NSFont,
        width: Int, height: Int,
        groupWidth: CGFloat, offset: CGFloat, cellHeight: CGFloat
    ) -> [UInt8] {
        rasterize(width: width, height: height) { ctx in
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: font]))
            let advanceBounds = CTLineGetBoundsWithOptions(line, [])
            let naturalWidth = advanceBounds.origin.x + advanceBounds.size.width
            ctx.translateBy(x: -offset, y: 0)
            if naturalWidth > 0 {
                ctx.scaleBy(x: groupWidth / naturalWidth, y: 1)
            }
            drawLine(text, font: font, cellHeight: cellHeight, in: ctx)
        }
    }

    /// Run `draw` in a linearGray alpha-only bitmap scaled to the atlas
    /// scale and return its coverage bytes.
    private func rasterize(width: Int, height: Int, draw: (CGContext) -> Void) -> [UInt8] {
        let colorSpace = CGColorSpace(name: CGColorSpace.linearGray)!
        guard
            let ctx = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            )
        else { return Array(repeating: 0, count: width * height) }

        // Font smoothing flags — matches Ghostty's coretext path.
        // `shouldSmoothFonts` (thickening) is intentionally off; it is a
        // style choice rather than a correctness fix, and can be exposed
        // through a config option later.
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(false)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)

        ctx.scaleBy(x: scale, y: scale)

        draw(ctx)

        // Extract pixel data (1 byte per pixel)
        guard let data = ctx.data else { return Array(repeating: 0, count: width * height) }
        return Array(
            UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: UInt8.self),
                count: width * height))
    }

    /// Draw `text` on the baseline, centered vertically in the cell.
    private func drawLine(_ text: String, font: NSFont, cellHeight: CGFloat, in ctx: CGContext) {
        // Background is zeroed (no coverage). Glyph is rendered in white;
        // the shader colorizes via per-vertex fgColor.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let attrString = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attrString)

        // Position baseline (centered in the potentially taller cell)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let naturalHeight = CTFontGetAscent(font) + descent + leading
        let extraPadding = (cellHeight - naturalHeight) / 2
        let baselineY = descent + leading + extraPadding

        ctx.textPosition = CGPoint(x: 0, y: baselineY)
        CTLineDraw(line, ctx)
    }
}
