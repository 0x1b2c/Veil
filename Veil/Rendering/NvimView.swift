import AppKit
import Metal
import QuartzCore

@MainActor
protocol NvimViewDelegate: AnyObject {
    func nvimViewNeedsDisplay(_ view: NvimView)
}

@MainActor
final class NvimView: NSView {
    enum Renderer { case metal, coretext }

    // MARK: - Public properties

    weak var delegate: NvimViewDelegate?
    var preferredRenderer: Renderer = .metal
    var channel: NvimChannel?
    /// True when this view is bound to a remote nvim. Drives font
    /// resolution: remote `guifont` is ignored in favor of `[font]` plus
    /// the system default, since the remote machine's font names rarely
    /// resolve locally.
    var isRemote: Bool = false
    var gridFont: NSFont {
        didSet { updateFont(gridFont) }
    }
    var cellSize: CGSize
    var defaultFg: Int
    var defaultBg: Int
    var flatCharIndices: [[Int]] = []
    var modeInfoList: [ModeInfo] = []
    var currentCursorShape: ModeInfo.CursorShape = .block
    var currentCursorCellPercentage: Int = 100

    // MARK: - Scroll state

    var scrollDeltaY: CGFloat = 0
    var lastScrollLines: Int = 0

    // MARK: - Internal (accessed by keyboard extension)

    let cursorLayer = CALayer()
    var rowLayers: [CALayer] = []
    var markedText: String?
    var markedPosition: Position = .zero
    let markedLayer = CALayer()
    var keyDownDone = true

    // MARK: - Metal

    var metalRenderer: MetalRenderer?
    var metalLayer: CAMetalLayer?
    var glyphAtlas: GlyphAtlas?

    // MARK: - Debug overlay

    var debugOverlayEnabled = false
    var nvimPath: String = ""
    var remoteAddress: String?
    var nvimVersion: String = ""
    private var lastFrameTime: Double = 0
    private var lastDirtyRowCount: Int = 0

    // MARK: - Private

    let glyphCache: GlyphCache
    private let rowRenderer: RowRenderer

    // MARK: - Init

    override init(frame: NSRect) {
        let defaultFont = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        self.gridFont = defaultFont
        let size = NvimView.computeCellSize(for: defaultFont)
        self.cellSize = size
        self.defaultFg = UserDefaults.standard.object(forKey: "VeilDefaultFg") as? Int ?? 0xCCCCCC
        self.defaultBg = UserDefaults.standard.object(forKey: "VeilDefaultBg") as? Int ?? 0x1E1E2E
        self.glyphCache = GlyphCache(font: defaultFont, cellSize: size)
        self.rowRenderer = RowRenderer(cellSize: size, glyphCache: glyphCache)
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        let defaultFont = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        self.gridFont = defaultFont
        let size = NvimView.computeCellSize(for: defaultFont)
        self.cellSize = size
        self.defaultFg = UserDefaults.standard.object(forKey: "VeilDefaultFg") as? Int ?? 0xCCCCCC
        self.defaultBg = UserDefaults.standard.object(forKey: "VeilDefaultBg") as? Int ?? 0x1E1E2E
        self.glyphCache = GlyphCache(font: defaultFont, cellSize: size)
        self.rowRenderer = RowRenderer(cellSize: size, glyphCache: glyphCache)
        super.init(coder: coder)
    }

    func setupLayers() {
        wantsLayer = true
        layer?.backgroundColor = NSColor(rgb: defaultBg).cgColor

        cursorLayer.zPosition = 100
        cursorLayer.backgroundColor = NSColor(rgb: defaultFg).cgColor
        layer?.addSublayer(cursorLayer)

        markedLayer.isHidden = true
        markedLayer.zPosition = 200
        layer?.addSublayer(markedLayer)

        // Metal layer for GPU-accelerated grid rendering
        guard preferredRenderer == .metal else { return }
        do {
            let renderer = try MetalRenderer()
            let atlas = GlyphAtlas(device: renderer.device)
            let metal = CAMetalLayer()
            metal.device = renderer.device
            metal.pixelFormat = .bgra8Unorm
            metal.framebufferOnly = true
            metal.isHidden = true
            layer?.addSublayer(metal)
            self.metalRenderer = renderer
            self.glyphAtlas = atlas
            self.metalLayer = metal
        } catch {
            // Metal not available — fall back to CoreText rendering
        }
    }

    // MARK: - First responder

    override var acceptsFirstResponder: Bool { true }

    /// The drawable, the layer scale and the atlas follow the backing scale
    /// only when a frame is rendered; redraw now so a window moved between a
    /// 1x and a 2x display is not shown scaled until Neovim next flushes.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        delegate?.nvimViewNeedsDisplay(self)
    }

    override func becomeFirstResponder() -> Bool {
        true
    }

    // MARK: - Rendering

    /// Draws the grid's dirty rows. The rows are consumed either way; returns
    /// false when the frame could not be presented and should be retried.
    @discardableResult
    func render(grid: Grid) -> Bool {
        var presented = true
        // Update state
        defaultFg = grid.defaultForeground
        defaultBg = grid.defaultBackground
        // Lazy recomputation: only pay the cost of flatCharIndices when
        // we actually need them (at render time for IME), not on every
        // cell update or scroll during the event loop.
        grid.ensureAllFlatCharIndices()
        flatCharIndices = grid.flatCharIndices

        if let metalRenderer, let metalLayer, let glyphAtlas {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.isHidden = false
            for rl in rowLayers { rl.isHidden = true }
            cursorLayer.isHidden = true

            metalLayer.frame = bounds
            metalLayer.contentsScale = window?.backingScaleFactor ?? 2.0
            metalLayer.drawableSize = CGSize(
                width: bounds.width * metalLayer.contentsScale,
                height: bounds.height * metalLayer.contentsScale
            )
            CATransaction.commit()
            glyphAtlas.scale = metalLayer.contentsScale

            // Build debug overlay text if enabled
            let renderStart = CACurrentMediaTime()
            lastDirtyRowCount = grid.dirtyRows.count
            let debugText: String? =
                debugOverlayEnabled ? debugInfoText(grid: grid) : nil

            presented = metalRenderer.render(
                cells: grid.cells, attributes: grid.attributes,
                rows: grid.size.rows, cols: grid.size.cols,
                dirtyRows: grid.dirtyRows,
                atlas: glyphAtlas, font: gridFont,
                cellSize: cellSize, gridTopPadding: Self.gridTopPadding,
                defaultFg: defaultFg, defaultBg: defaultBg,
                cursorPosition: grid.cursorPosition,
                cursorShape: currentCursorShape,
                cursorCellPercentage: currentCursorCellPercentage,
                debugOverlay: debugText,
                in: metalLayer
            )
            lastFrameTime = (CACurrentMediaTime() - renderStart) * 1000
            updateCursorFrame(grid.cursorPosition)
        } else {
            // Fallback: old CoreText rendering
            let rows = grid.size.rows
            let cols = grid.size.cols
            let screenScale = window?.backingScaleFactor ?? 2.0

            while rowLayers.count < rows {
                let rowLayer = CALayer()
                rowLayer.contentsScale = screenScale
                rowLayer.magnificationFilter = .nearest
                layer?.addSublayer(rowLayer)
                rowLayers.append(rowLayer)
            }
            while rowLayers.count > rows {
                rowLayers.removeLast().removeFromSuperlayer()
            }

            let scaleChanged = glyphCache.scale != screenScale
            if scaleChanged {
                glyphCache.scale = screenScale
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for rowLayer in rowLayers {
                    rowLayer.contentsScale = screenScale
                }
                CATransaction.commit()
            }

            let rowsToRender = scaleChanged ? IndexSet(0..<rows) : grid.dirtyRows
            for rowIdx in rowsToRender {
                guard rowIdx < rows else { continue }
                let rowCells = grid.cells[rowIdx]
                if let image = rowRenderer.render(
                    row: rowCells,
                    attributes: grid.attributes,
                    defaultFg: grid.defaultForeground,
                    defaultBg: grid.defaultBackground,
                    scale: screenScale
                ) {
                    let rowLayer = rowLayers[rowIdx]
                    let y = originY(ofRow: rowIdx)
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    rowLayer.contentsScale = screenScale
                    rowLayer.frame = CGRect(
                        x: 0, y: y,
                        width: cellSize.width * CGFloat(cols),
                        height: cellSize.height
                    )
                    rowLayer.contents = image
                    CATransaction.commit()
                }
            }

            updateCursorPosition(grid.cursorPosition)
        }

        layer?.backgroundColor = NSColor(rgb: defaultBg).cgColor
        return presented
    }

    // MARK: - Cursor

    /// Update cursorLayer frame only (for IME positioning in Metal mode).
    private func updateCursorFrame(_ pos: Position) {
        let (x, y, width, height) = cursorRect(for: pos)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.frame = CGRect(x: x, y: y, width: width, height: height)
        CATransaction.commit()
    }

    /// Update cursorLayer frame and show it (for CoreText fallback mode).
    private func updateCursorPosition(_ pos: Position) {
        updateCursorFrame(pos)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = false
        CATransaction.commit()
    }

    private func cursorRect(for pos: Position) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        let x: CGFloat
        let y = originY(ofRow: pos.row)
        let width: CGFloat
        let height: CGFloat

        switch currentCursorShape {
        case .block:
            x = CGFloat(pos.col) * cellSize.width
            width = cellSize.width
            height = cellSize.height
        case .vertical:
            x = CGFloat(pos.col) * cellSize.width
            width = max(2, cellSize.width * CGFloat(currentCursorCellPercentage) / 100.0)
            height = cellSize.height
        case .horizontal:
            x = CGFloat(pos.col) * cellSize.width
            width = cellSize.width
            height = max(2, cellSize.height * CGFloat(currentCursorCellPercentage) / 100.0)
        }

        return (x, y, width, height)
    }

    // MARK: - Grid sizing

    func gridSizeForViewSize(_ viewSize: CGSize) -> GridSize {
        let cols = max(1, Int(floor(viewSize.width / cellSize.width)))
        let rows = max(1, Int(floor((viewSize.height - Self.gridTopPadding) / cellSize.height)))
        return GridSize(rows: rows, cols: cols)
    }

    // MARK: - Font

    func parseAndSetGuifont(_ guifont: String) {
        let parts = guifont.split(separator: ":")
        guard let fontName = parts.first.map(String.init) else { return }
        var size: CGFloat?
        for part in parts.dropFirst() {
            if part.hasPrefix("h"), let s = Double(part.dropFirst()) {
                size = CGFloat(s)
            }
        }
        let cleanName = fontName.replacingOccurrences(of: "\\ ", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        gridFont = NvimView.effectiveFont(
            nvimFamily: cleanName, nvimSize: size, isRemote: isRemote)
    }

    /// Apply the startup font before nvim has reported its `guifont`. On a
    /// local connection (non-force), `effectiveFont` uses `[font]` as the
    /// initial value and the eventual nvim `guifont` event will replace
    /// it; on a remote connection or with `force = true`, `[font]` is the
    /// authoritative source and stays in place. With nothing relevant
    /// configured we leave the default font alone to avoid a redundant
    /// rebuild.
    func applyConfiguredFont() {
        let config = VeilConfig.current.font
        let bypassNvim = isRemote || (config?.force ?? false)
        guard bypassNvim || config?.family != nil || config?.size != nil else { return }
        gridFont = NvimView.effectiveFont(
            nvimFamily: nil, nvimSize: nil, isRemote: isRemote)
    }

    /// Resolve the font Veil should render with, given nvim's reported
    /// `guifont` fields and the connection mode.
    ///
    /// Decision rules:
    /// - Remote connection, or local with `force = true`: nvim's values
    ///   are ignored and `[font]` is the source, falling back to the
    ///   system monospaced default.
    /// - Local connection (default): Veil reads each field from nvim's
    ///   `guifont`, with `[font]` as fallback for any field nvim has
    ///   not provided.
    ///
    /// Failure handling: if `family` resolves to an uninstalled face,
    /// `[font].family` is tried as a secondary candidate (only when not
    /// bypassing nvim), then the system monospaced font replaces just
    /// that field and a warning is logged.
    static func effectiveFont(
        nvimFamily: String?, nvimSize: CGFloat?, isRemote: Bool
    ) -> NSFont {
        let config = VeilConfig.current.font
        let bypassNvim = isRemote || (config?.force ?? false)

        let size: CGFloat
        let family: String?
        if bypassNvim {
            size = config?.size ?? 16
            family = config?.family
        } else {
            size = nvimSize ?? config?.size ?? 16
            family = nvimFamily ?? config?.family
        }

        guard let family, !family.isEmpty else {
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        if let font = NSFont(name: family, size: size) {
            return font
        }
        // Nvim-supplied family missed; try the configured family as a
        // secondary candidate before giving up on the system default.
        if !bypassNvim, let fallbackFamily = config?.family, fallbackFamily != family,
            let font = NSFont(name: fallbackFamily, size: size)
        {
            NSLog(
                "Veil: font family '%@' not found; using configured fallback '%@'",
                family, fallbackFamily)
            return font
        }
        NSLog(
            "Veil: font family '%@' not found; using system monospaced", family)
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func updateFont(_ newFont: NSFont) {
        let newCellSize = NvimView.computeCellSize(for: newFont)
        cellSize = newCellSize
        glyphCache.updateFont(newFont, cellSize: newCellSize)
        rowRenderer.updateCellSize(newCellSize)
        glyphAtlas?.invalidate()
    }

    private static var lineHeightMultiplier: CGFloat { VeilConfig.current.line_height }
    private static var letterSpacingMultiplier: CGFloat { VeilConfig.current.letter_spacing }
    static let gridTopPadding: CGFloat = 8

    private static func computeCellSize(for font: NSFont) -> CGSize {
        // Take the max advance across printable ASCII and round to the
        // nearest pixel. This matches Ghostty's cell sizing: using ceil
        // overshoots the font's designed grid pitch by up to a pixel per
        // cell, loosening the text density, and letter_spacing<1 was the
        // historical way users compensated. Rounding gives the intended
        // density out of the box, and max-across-ASCII stays robust if a
        // font ships with slightly-wider punctuation or icons.
        let ctFont = font as CTFont
        var maxAdvance: CGFloat = 0
        for codepoint: UInt32 in 32...126 {
            var chars = [UniChar(codepoint)]
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(ctFont, &chars, &glyph, 1), glyph != 0 else {
                continue
            }
            var glyphs = [glyph]
            var advances = [CGSize(width: 0, height: 0)]
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &advances, 1)
            maxAdvance = max(maxAdvance, advances[0].width)
        }
        let rawWidth = maxAdvance > 0 ? maxAdvance : font.pointSize * 0.6
        let width = (rawWidth * letterSpacingMultiplier).rounded()
        let height = ceil(
            (CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
                * lineHeightMultiplier)
        return CGSize(width: width, height: height)
    }

    // MARK: - Colors

    func setDefaultColors(fg: Int, bg: Int) {
        defaultFg = fg
        defaultBg = bg
        layer?.backgroundColor = NSColor(rgb: bg).cgColor
        cursorLayer.backgroundColor = NSColor(rgb: fg).cgColor
    }

    // MARK: - Mode info

    func updateModeInfo(_ list: [ModeInfo]) {
        modeInfoList = list
    }

    func updateCursorMode(_ modeIdx: Int) {
        guard modeIdx >= 0 && modeIdx < modeInfoList.count else { return }
        let info = modeInfoList[modeIdx]
        currentCursorShape = info.cursorShape
        currentCursorCellPercentage = info.cellPercentage > 0 ? info.cellPercentage : 100
    }

    // MARK: - Debug info

    /// Build debug info text. When `grid` is provided (during render), includes
    /// render-time metrics. Without grid, returns static info only.
    func debugInfoText(grid: Grid? = nil) -> String {
        var lines: [String] = []
        if let addr = remoteAddress {
            lines.append("Remote: \(addr)")
        } else if !nvimPath.isEmpty {
            lines.append("Nvim: \(nvimPath)")
        }
        if !nvimVersion.isEmpty { lines.append("Version: \(nvimVersion)") }
        if let metalRenderer {
            lines.append("Renderer: Metal (\(metalRenderer.device.name))")
        } else {
            lines.append("Renderer: CoreText")
        }
        lines.append("Frame: \(String(format: "%.1f", lastFrameTime)) ms")
        if let grid {
            lines.append("Grid: \(grid.size.cols)×\(grid.size.rows)")
        }
        let scale = window?.backingScaleFactor ?? 0
        lines.append("Scale: \(String(format: "%.0f", scale))x")
        lines.append(
            "Cell: \(String(format: "%.1f", cellSize.width))×\(String(format: "%.1f", cellSize.height))"
        )
        if let metalRenderer {
            lines.append("Vertices: \(metalRenderer.lastVertexCount)")
        }
        lines.append("Dirty rows: \(lastDirtyRowCount)")
        if let glyphAtlas {
            lines.append("Atlas: \(glyphAtlas.regionCount)")
        }
        let fontName = gridFont.displayName ?? gridFont.fontName
        lines.append(
            "Font: \(fontName) \(String(format: "%.0f", gridFont.pointSize))pt")
        var configured: [String] = []
        if VeilConfig.current.font?.family != nil { configured.append("family") }
        if VeilConfig.current.font?.size != nil { configured.append("size") }
        if VeilConfig.current.font?.force == true { configured.append("force") }
        if !configured.isEmpty {
            lines.append("Font config: \(configured.joined(separator: ", "))")
        }
        lines.append("Nerd Font: \(FontFallback.nerdFontName ?? "none")")
        return lines.joined(separator: "\n")
    }

    // MARK: - Coordinate conversion

    /// View-space y of the bottom edge of grid row `row`. Rows start below
    /// `gridTopPadding` and stack downward; every view-space placement of a
    /// row and `gridPosition(for:)` share this so drawing and hit-testing
    /// cannot disagree.
    func originY(ofRow row: Int) -> CGFloat {
        bounds.height - Self.gridTopPadding - CGFloat(row + 1) * cellSize.height
    }

    /// Grid cell under a view-space point, clamped to the grid that fits the
    /// view, so points in the padding or past the edge map to the nearest cell.
    func gridPosition(for point: NSPoint) -> Position {
        let size = gridSizeForViewSize(bounds.size)
        let position = unclampedGridPosition(for: point)
        return Position(
            row: min(max(0, position.row), size.rows - 1),
            col: min(max(0, position.col), size.cols - 1))
    }

    /// Grid cell under a view-space point, or nil when the point lies in the
    /// padding or past the edge of the grid that fits the view.
    func cell(at point: NSPoint) -> Position? {
        let size = gridSizeForViewSize(bounds.size)
        let position = unclampedGridPosition(for: point)
        guard (0..<size.rows).contains(position.row), (0..<size.cols).contains(position.col)
        else { return nil }
        return position
    }

    private func unclampedGridPosition(for point: NSPoint) -> Position {
        Position(
            row: Int(floor((bounds.height - Self.gridTopPadding - point.y) / cellSize.height)),
            col: Int(floor(point.x / cellSize.width)))
    }
}
