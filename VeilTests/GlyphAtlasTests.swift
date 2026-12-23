import AppKit
import Metal
import Testing
@testable import Veil

@MainActor
final class GlyphAtlasTests {

    let atlas: GlyphAtlas
    let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    let cellSize = CGSize(width: 8, height: 16)

    /// Cells of a group too wide for one row of a 256-pixel atlas at 2x.
    let wideGroupCells = 40

    init() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        atlas = GlyphAtlas(device: device, size: 256)
        atlas.scale = 2
    }

    private var wideGroup: String { String(repeating: "-", count: wideGroupCells) }

    @Test func aRegionNeverExtendsPastTheTexture() {
        let region = atlas.region(
            text: wideGroup, font: font, bold: false, italic: false,
            cellSize: cellSize, cellCount: wideGroupCells)
        #expect(region.u >= 0)
        #expect(region.uMax <= Float(atlas.texture.width))
    }

    @Test func aGroupWiderThanTheAtlasIsStoredInSegmentsCoveringEveryCell() {
        let segments = atlas.segments(
            text: wideGroup, font: font, bold: false, italic: false,
            cellSize: cellSize, cellCount: wideGroupCells)

        #expect(segments.count > 1)
        var nextCell = 0
        for segment in segments {
            #expect(segment.colOffset == nextCell)
            #expect(segment.region.uMax <= Float(atlas.texture.width))
            #expect(segment.region.drawWidth == Float(cellSize.width) * Float(segment.cellCount))
            nextCell += segment.cellCount
        }
        #expect(nextCell == wideGroupCells)
    }

    @Test func aGroupIsFittedToTheWidthOfItsCells() {
        // Natural advance of the system monospace font at 14pt is wider than
        // the 8-point cell, as a rounded grid often is.
        let segments = atlas.segments(
            text: "->", font: font, bold: false, italic: false,
            cellSize: cellSize, cellCount: 2)
        #expect(segments.count == 1)
        #expect(segments.first?.region.drawWidth == Float(cellSize.width) * 2)
    }

    /// Devanagari word for "Hindi": its pre-base vowel sign is reordered
    /// ahead of its consonant and its conjunct merges glyphs, so the glyphs'
    /// string indices do not ascend.
    let reorderedCells = ["\u{0939}\u{093F}", "\u{0928}\u{094D}", "\u{0926}\u{0940}"]

    @Test("A run whose glyphs come out of string order is shaped without crashing")
    func reorderedRunIsShapedCellByCell() throws {
        let fonts = [font, NSFont(name: "Menlo", size: 14)].compactMap { $0 }
        for font in fonts {
            let glyphs = shapeRunText(reorderedCells, font: font, bold: false, italic: false)
            #expect(glyphs.map(\.text) == reorderedCells, "\(font.fontName)")
            #expect(
                glyphs.allSatisfy { $0.colOffset + $0.cellCount <= reorderedCells.count },
                "\(font.fontName)")
        }
    }

    @Test("Shaping preserves explicit Neovim cell columns across Indic Virama conjuncts")
    func shapingPreservesNeovimCellBoundariesForIndicConjunct() {
        // Swift merges the Virama conjunct "\u{0928}\u{094D}\u{0926}\u{0940}"
        // into one Character, so the joined String has count 3 while Neovim
        // places it across 4 cells.
        let cells = ["\u{0939}\u{093F}", "\u{0928}\u{094D}", "\u{0926}\u{0940}", "."]
        #expect(cells.joined().count < cells.count)

        let fonts = [font, NSFont(name: "Menlo", size: 14)].compactMap { $0 }
        for font in fonts {
            let glyphs = shapeRunText(cells, font: font, bold: false, italic: false)
            #expect(glyphs.map(\.text) == cells, "\(font.fontName)")
            #expect(glyphs.map(\.colOffset) == [0, 1, 2, 3], "\(font.fontName)")
            #expect(glyphs.map(\.cellCount) == [1, 1, 1, 1], "\(font.fontName)")
        }
    }

    @Test("Decomposing scripts such as Thai SARA AM do not emit empty glyph slices")
    func decomposingThaiRunHasNoEmptySlices() {
        let cells = ["\u{0E04}", "\u{0E33}", "."]
        let glyphs = shapeRunText(cells, font: font, bold: false, italic: false)
        #expect(glyphs.allSatisfy { !$0.text.isEmpty })
        #expect(glyphs.map(\.text).joined() == cells.joined())
    }

    @Test("Zero-advance glyphs are stored with at least a 1x1 atlas region")
    func zeroAdvanceGlyphStoresNonEmptyRegion() {
        let region = atlas.region(
            text: "\u{200B}", font: font, bold: false, italic: false,
            cellSize: CGSize(width: 0, height: 0), cellCount: 2)
        #expect(region.uMax - region.u >= 1)
        #expect(region.vMax - region.v >= 1)
    }
}
