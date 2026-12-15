import AppKit

/// Layout numbers. Rects use bottom-left-origin layer coordinates.
///
/// Every length is a fixed multiple of one of two units, so the board keeps the same proportions at every
/// lamp size: d, the lamp diameter, for what surrounds the lamp (its glow), and u, the text unit, for what
/// surrounds the text. u is the status text size of the horizontal layout; like all text it has a floor
/// so it stays readable next to small lamps.
struct Metrics {
    let d: CGFloat
    let vertical: Bool
    let showDetail: Bool
    var rtl = false
    var lampsOnly = false                             // just the lamps, on a capsule: no text at all
    var maxWidth = CGFloat.greatestFiniteMagnitude   // the screen's width: rows wrap rather than run off it

    var u: CGFloat { max(11, d * 0.135) }
    var sideMargin: CGFloat { u * 1.25 }     // board edge to the text column
    var bottomMargin: CGFloat { u * 1.35 }   // below the last line of text
    var glowRoom: CGFloat { d * 0.2 }        // added where a lamp's glow meets the board edge
    var topPad: CGFloat { lampsOnly ? lampRim : sideMargin + glowRoom }
    var lampRim: CGFloat { max(4, d * 0.09) }      // lamps only: a thin dark ring around each lamp, and no more
    var bottomPad: CGFloat { vertical || lampsOnly ? topPad : bottomMargin }
    var leftPad: CGFloat { (vertical && !rtl) || lampsOnly ? topPad : sideMargin }
    var rightPad: CGFloat { (vertical && rtl) || lampsOnly ? topPad : sideMargin }
    var bezel: CGFloat { max(2, d * 0.075) }
    var lampGap: CGFloat { d * 0.07 + u * 0.5 }   // clears the glow below the lamp, and the text
    var lineGap: CGFloat { u / 3 }
    var nameSize: CGFloat { max(13, d * (vertical ? 0.22 : 0.18)) }
    var statusSize: CGFloat { max(11, d * (vertical ? 0.16 : 0.135)) }
    var detailSize: CGFloat { max(10, d * (vertical ? 0.125 : 0.11)) }
    var nameLine: CGFloat { ceil(nameSize * 1.3) }
    var pillHeight: CGFloat { ceil(statusSize * 1.85) }
    var pillPadding: CGFloat { statusSize * 0.75 }
    var detailLine: CGFloat { ceil(detailSize * 1.4) }
    var textHeight: CGFloat { lampsOnly ? 0 : nameLine + lineGap + pillHeight + (showDetail ? lineGap + detailLine : 0) }
    // Horizontal: fits the longest status ("Wartet auf dich 03:42", 9.7 em) in every language; the detail line
    // truncates. Vertical: as wide as the text needs (see BoardView.textFit), up to a limit.
    var textFit: CGFloat?
    var textWidth: CGFloat { lampsOnly ? 0 : vertical ? min(textFit ?? .greatestFiniteMagnitude, u * 15.5) : u * 10.75 }
    var cellWidth: CGFloat { lampsOnly ? d : vertical ? d + lampGap * 1.4 + textWidth : textWidth }
    var cellHeight: CGFloat { lampsOnly ? d : vertical ? max(d, textHeight) : d + lampGap + textHeight }
    // Lamps only: neighbours stand a rim and a half apart; the corners are round enough to make the board a capsule
    // whose ends follow the end lamps.
    var columnSpacing: CGFloat { lampsOnly ? lampRim * 1.5 : u * 0.9 }
    var rowSpacing: CGFloat { lampsOnly ? lampRim * 1.5 : u * 1.48 }
    var cornerRadius: CGFloat { lampsOnly ? topPad + d / 2 : u * 1.33 }

    /// A row holds at most four lamps (eight without their text), and only as many as fit on the screen; more
    /// projects wrap onto new rows.
    func columns(_ count: Int) -> Int {
        guard !vertical else { return 1 }
        let fitting = Int((maxWidth - leftPad - rightPad + columnSpacing) / (cellWidth + columnSpacing))
        return min(max(1, count), lampsOnly ? 8 : 4, max(1, fitting))
    }
    func rows(_ count: Int) -> Int { (max(1, count) + columns(count) - 1) / columns(count) }

    func boardSize(count: Int) -> NSSize {
        let c = CGFloat(columns(count)), r = CGFloat(rows(count))
        return NSSize(width: leftPad + rightPad + c * cellWidth + (c - 1) * columnSpacing,
                      height: topPad + bottomPad + r * cellHeight + (r - 1) * rowSpacing)
    }

    func cellRect(_ index: Int, count: Int, board: NSSize) -> CGRect {
        let c = columns(count)
        let column = CGFloat(rtl ? c - 1 - index % c : index % c), row = CGFloat(index / c)
        let top = topPad + row * (cellHeight + rowSpacing)
        return CGRect(x: leftPad + column * (cellWidth + columnSpacing), y: board.height - top - cellHeight,
                      width: cellWidth, height: cellHeight)
    }
}

/// One lamp and its labels: a project. With one session it is a single lens; with several, a dark dish holding a small
/// lens for each, while the light around the lamp follows the session that needs you most.
@MainActor
final class LampCell {
    // Soft light around the lamp: breathes while Claude works, blinks when it needs you.
    private let glow = CALayer()
    private let bloom = CAGradientLayer()
    private let halo = CALayer()
    // The lamp itself: metal bezel, dish, and the lenses.
    private let lamp = CALayer()
    private let bezel = CAGradientLayer()
    private let dish = CAGradientLayer()
    private let more = CATextLayer()   // how many sessions did not fit, in the middle
    private var lenses: [(id: String, lens: Lens)] = []
    private var arrangement = ""
    private var project = ""
    // A comet circling the bezel while Claude works.
    private let spinner = CAGradientLayer()
    private let spinnerRing = CAShapeLayer()
    private let name = CATextLayer()
    private let pill = CALayer()
    private let status = CATextLayer()
    private let detail = CATextLayer()

    private var metrics = Metrics(d: 110, vertical: false, showDetail: true)
    private var textLeft: CGFloat = 0
    private var pillY: CGFloat = 0
    private var styleKey = ""
    private var textKeys = ["", "", ""]
    private var nameFitKey = ""
    private var nameFont = NSFont.systemFont(ofSize: 13, weight: .bold)
    private var statusFitKey = ""
    private var statusFont = NSFont.systemFont(ofSize: 12)

    init(parent: CALayer) {
        bloom.type = .radial
        bloom.startPoint = CGPoint(x: 0.5, y: 0.5)
        bloom.endPoint = CGPoint(x: 1, y: 1)
        bloom.locations = [0, 0.48, 0.74, 1]
        halo.shadowOffset = .zero
        glow.addSublayer(bloom)
        glow.addSublayer(halo)

        bezel.colors = [NSColor(white: 0.32, alpha: 1).cgColor, NSColor(white: 0.1, alpha: 1).cgColor]
        bezel.startPoint = CGPoint(x: 0.5, y: 1)
        bezel.endPoint = CGPoint(x: 0.5, y: 0)
        dish.type = .radial
        dish.startPoint = CGPoint(x: 0.5, y: 0.76)
        dish.endPoint = CGPoint(x: 1.2, y: 1.46)
        dish.colors = [NSColor(white: 0.035, alpha: 1).cgColor, NSColor(white: 0.1, alpha: 1).cgColor, NSColor(white: 0.16, alpha: 1).cgColor]
        dish.locations = [0, 0.75, 1]
        more.alignmentMode = .center
        more.zPosition = 1
        for sub in [bezel, dish, more] as [CALayer] { lamp.addSublayer(sub) }
        // Static between state changes: cache as bitmaps so the pulses are cheap fades.
        glow.shouldRasterize = true

        spinner.type = .conic
        spinner.startPoint = CGPoint(x: 0.5, y: 0.5)
        spinner.endPoint = CGPoint(x: 1, y: 0.5)
        spinner.locations = [0, 0.4, 1]
        spinnerRing.fillColor = nil
        spinnerRing.strokeColor = NSColor.black.cgColor
        spinner.mask = spinnerRing
        spinner.isHidden = true

        for text in [name, status, detail] {
            text.isWrapped = false
            text.truncationMode = .none   // we truncate ourselves; CATextLayer drops lines that don't fit
        }
        name.shadowColor = NSColor.black.cgColor
        name.shadowOpacity = 0.6
        name.shadowRadius = 2
        name.shadowOffset = CGSize(width: 0, height: -1)
        for layer in [glow, lamp, spinner, name, pill, status, detail] as [CALayer] { parent.addSublayer(layer) }
    }

    func remove() {
        for layer in [glow, lamp, spinner, name, pill, status, detail] as [CALayer] { layer.removeFromSuperlayer() }
    }

    func layout(in cell: CGRect, metrics m: Metrics) {
        metrics = m
        let d = m.d
        let frame = m.vertical
            ? CGRect(x: m.rtl ? cell.maxX - d : cell.minX, y: cell.midY - d / 2, width: d, height: d)
            : CGRect(x: cell.midX - d / 2, y: cell.maxY - d, width: d, height: d)
        let bounds = CGRect(x: 0, y: 0, width: d, height: d)
        let lens = bounds.insetBy(dx: m.bezel, dy: m.bezel)

        glow.frame = frame
        bloom.frame = bounds.insetBy(dx: -d * 0.42, dy: -d * 0.42)
        halo.frame = lens
        halo.cornerRadius = lens.width / 2
        halo.shadowPath = CGPath(ellipseIn: CGRect(origin: .zero, size: lens.size), transform: nil)

        lamp.frame = frame
        bezel.frame = bounds
        bezel.cornerRadius = d / 2
        dish.frame = lens
        dish.cornerRadius = lens.width / 2

        spinner.frame = frame
        spinnerRing.frame = bounds
        spinnerRing.lineWidth = m.bezel * 0.9
        spinnerRing.path = CGPath(ellipseIn: bounds.insetBy(dx: m.bezel / 2, dy: m.bezel / 2), transform: nil)

        textLeft = m.vertical && !m.rtl ? cell.minX + d + m.lampGap * 1.4 : cell.minX
        var top = m.vertical ? (cell.height - m.textHeight) / 2 : d + m.lampGap
        name.frame = CGRect(x: textLeft, y: cell.maxY - top - m.nameLine, width: m.textWidth, height: m.nameLine)
        top += m.nameLine + m.lineGap
        pillY = cell.maxY - top - m.pillHeight
        top += m.pillHeight + m.lineGap
        detail.frame = CGRect(x: textLeft, y: cell.maxY - top - m.detailLine, width: m.textWidth, height: m.detailLine)
        detail.isHidden = !m.showDetail || m.lampsOnly
        for text in [name, pill, status] as [CALayer] { text.isHidden = m.lampsOnly }
        let side: CATextLayerAlignmentMode = m.rtl ? .right : .left
        name.alignmentMode = m.vertical ? side : .center
        detail.alignmentMode = m.vertical ? side : .center
        status.alignmentMode = .center
        pill.cornerRadius = m.pillHeight / 2
        styleKey = ""
        textKeys = ["", "", ""]
    }

    /// The lamp itself, in the board's coordinates.
    var frame: CGRect { lamp.frame }

    /// The session whose small lamp is at this point of the board, as an index into the item's lights; in a lamp with
    /// one session it is that one everywhere.
    func light(at point: CGPoint, of item: LampItem) -> Int? {
        if item.lights.count == 1 { return 0 }
        let p = CGPoint(x: point.x - lamp.frame.minX, y: point.y - lamp.frame.minY)
        let hit = lenses.first { hypot(p.x - $0.lens.frame.midX, p.y - $0.lens.frame.midY) <= $0.lens.frame.width / 2 + 1 }
        return hit.flatMap { hit in item.lights.firstIndex { $0.id == hit.id } }
    }

    /// Puts a lens in place for each session. When one starts or ends the others glide to their new places.
    private func arrange(_ item: LampItem, scale: CGFloat) {
        var lights = item.lights
        if lights.count > 7 {   // the six that need you most, and the number of the rest in the middle
            func rank(_ light: Light) -> Int { light.state == .waiting ? 0 : light.state == .working ? 1 : 2 }
            let first = Set(lights.sorted { (rank($0), $0.record.started) < (rank($1), $1.record.started) }.prefix(6).map(\.id))
            lights.removeAll { !first.contains($0.id) }
        }
        let rest = item.lights.count - lights.count, ids = item.dark ? ["none"] : lights.map(\.id)
        let key = ids.joined(separator: "|") + "+\(rest)"
        guard key != arrangement else { return }
        let d = metrics.d, font = Fonts.rounded(d * 0.17, .bold)
        let animated = !arrangement.isEmpty && project == item.id && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        arrangement = key
        project = item.id
        styleKey = ""
        var old = Dictionary(uniqueKeysWithValues: lenses.map { ($0.id, $0.lens) })
        let places = Lens.places(ids.count, bezel: metrics.bezel / d)
        lenses = zip(ids, places).map { id, place in
            let lens = old.removeValue(forKey: id) ?? Lens()
            if lens.layer.superlayer == nil { lamp.addSublayer(lens.layer) }
            lens.place(CGRect(x: place.minX * d, y: place.minY * d, width: place.width * d, height: place.height * d),
                       whole: ids.count == 1, lampSize: d, animated: animated)
            return (id, lens)
        }
        old.values.forEach { $0.layer.removeFromSuperlayer() }
        dish.isHidden = ids.count == 1
        more.isHidden = rest == 0
        more.contentsScale = scale
        more.string = NSAttributedString(string: "+\(rest)", attributes: [.font: font, .foregroundColor: NSColor(white: 0.93, alpha: 1)])
        let line = ceil(d * 0.17 * 1.3)
        more.frame = CGRect(x: 0, y: (d - line) / 2, width: d, height: line)
    }

    func show(_ item: LampItem, palette: Palette, scale: CGFloat) {
        let m = metrics
        let lit = palette.lit(item.state) && !item.dark
        let color = palette.color(item.state)
        arrange(item, scale: scale)
        for (id, lens) in lenses { lens.show(item.lights.first { $0.id == id }, palette: palette, scale: scale) }
        let key = "\(item.state.rawValue)|\(palette.id)|\(lit)|\(scale)"
        if key != styleKey {
            styleKey = key
            applyStyle(item, lit: lit, color: color, scale: scale)
        }
        guard !m.lampsOnly else { return }

        // Shrink long project names (down to two thirds) before truncating them.
        let fitKey = "\(item.label)|\(m.nameSize)|\(m.textWidth)"
        if fitKey != nameFitKey {
            nameFitKey = fitKey
            nameFont = Fonts.rounded(m.nameSize, .bold)
            while nameFont.pointSize > m.nameSize * 0.66,
                  (item.label as NSString).size(withAttributes: [.font: nameFont]).width > m.textWidth - 6 {
                nameFont = Fonts.rounded(nameFont.pointSize - 0.5, .bold)
            }
        }
        setText(0, name, item.label, nameFont, NSColor(white: 0.97, alpha: 1), "name", scale, width: m.textWidth - 4)

        // Status in a tinted pill, centred under the lamp (or beside it in the vertical layout).
        // Long translations shrink a little first, so the timer stays visible.
        let room = m.textWidth - m.pillPadding * 2
        let shape = "\(item.status.map { $0.isNumber ? "0" : $0 })|\(m.statusSize)|\(room)"   // digits are fixed-width
        if shape != statusFitKey {
            statusFitKey = shape
            statusFont = Fonts.rounded(m.statusSize, .semibold, monospacedDigits: true)
            while statusFont.pointSize > m.statusSize * 0.8,
                  (item.status as NSString).size(withAttributes: [.font: statusFont]).width > room {
                statusFont = Fonts.rounded(statusFont.pointSize - 0.5, .semibold, monospacedDigits: true)
            }
        }
        let font = statusFont
        let shown = Self.fit(item.status, font: font, width: room)
        let textWidth = ceil((shown as NSString).size(withAttributes: [.font: font]).width) + 2
        let pillWidth = textWidth + m.pillPadding * 2
        let pillX = !m.vertical ? textLeft + (m.textWidth - pillWidth) / 2 : m.rtl ? textLeft + m.textWidth - pillWidth : textLeft
        pill.frame = CGRect(x: pillX, y: pillY, width: pillWidth, height: m.pillHeight)
        let lineHeight = ceil(m.statusSize * 1.32)
        status.frame = CGRect(x: pillX + m.pillPadding - 1, y: pillY + (m.pillHeight - lineHeight) / 2,
                              width: textWidth + 2, height: lineHeight)
        let statusColor = lit ? color.mixed(0.3, with: .white) : NSColor(white: 0.66, alpha: 1)
        setText(1, status, shown, font, statusColor, key, scale, width: .greatestFiniteMagnitude)
        setText(2, detail, item.detail, .systemFont(ofSize: m.detailSize, weight: .regular),
                NSColor(white: 0.6, alpha: 1), "detail", scale, width: m.textWidth - 4)
    }

    private func applyStyle(_ item: LampItem, lit: Bool, color: NSColor, scale: CGFloat) {
        let d = metrics.d
        let whole = lenses.count == 1
        glow.rasterizationScale = scale
        lamp.rasterizationScale = scale
        lamp.shouldRasterize = whole   // several lenses change one by one, and are cached one by one
        bloom.isHidden = !lit
        halo.isHidden = !lit
        if lit {
            bloom.colors = [0.55, 0.32, 0.1, 0].map { color.withAlphaComponent($0).cgColor }
            halo.backgroundColor = color.cgColor
            halo.shadowColor = color.cgColor
            halo.shadowRadius = d * 0.16
            halo.shadowOpacity = 0.95
        }
        pill.backgroundColor = (lit ? color.withAlphaComponent(0.2) : NSColor(white: 1, alpha: 0.08)).cgColor

        Anim.stop(glow)
        Anim.stop(lamp)
        let spinning = lit && item.state == .working
        spinner.isHidden = !spinning
        if spinning {
            let head = color.mixed(0.75, with: .white)
            spinner.colors = [head.cgColor, head.withAlphaComponent(0).cgColor, head.withAlphaComponent(0).cgColor]
            Anim.spin(spinner, seconds: 1.6)
            Anim.fade(glow, to: 0.35, duration: 1.4, ease: .easeInEaseOut)
        } else {
            Anim.stop(spinner)
        }
        if lit && item.state == .waiting {
            Anim.fade(glow, to: 0, duration: 0.42, ease: .easeIn)
            if whole { Anim.fade(lamp, to: 0.12, duration: 0.42, ease: .easeIn) }
        }
    }

    private func setText(_ index: Int, _ layer: CATextLayer, _ text: String, _ font: NSFont, _ color: NSColor,
                         _ colorKey: String, _ scale: CGFloat, width: CGFloat) {
        let key = "\(text)|\(font.pointSize)|\(colorKey)|\(scale)|\(width)"
        guard key != textKeys[index] else { return }
        textKeys[index] = key
        layer.contentsScale = scale
        layer.string = NSAttributedString(string: Self.fit(text, font: font, width: width),
                                          attributes: [.font: font, .foregroundColor: color])
    }

    /// CATextLayer draws nothing at all for a line that does not fit, so truncate it ourselves.
    static func fit(_ text: String, font: NSFont, width: CGFloat) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func fits(_ s: String) -> Bool { (s as NSString).size(withAttributes: attributes).width <= width }
        if fits(text) { return text }
        let chars = Array(text)
        var low = 0, high = chars.count
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(String(chars[..<mid]) + "…") { low = mid } else { high = mid - 1 }
        }
        return String(chars[..<low]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// The floating board: one lamp per project. Drag to move, click a lamp to jump to its app (a small lamp: to that
/// session's), right-click for the menu.
@MainActor
final class BoardView: NSView {
    var onClick: ((SessionRecord) -> Void)?
    var onMenu: ((NSEvent, NSView, LampItem?, Light?) -> Void)?   // with the project and the session that were right-clicked
    private(set) var preferredSize = NSSize(width: 200, height: 200)

    private let background = CAGradientLayer()
    private var cells: [LampCell] = []
    private var frames: [CGRect] = []
    private var items: [LampItem] = []
    private var structureKey = ""
    private var fitKey = ""
    private var fitWidth: CGFloat = 0
    private var look: Look?
    private var mouse: NSPoint?                  // where the mouse is while it is over the board
    private lazy var hoverCard = HoverCard()
    private var mouseDownEvent: NSEvent?
    private var dragged = false
    private var dragStart = NSPoint.zero        // the mouse and the board's origin when the button went down
    private var originStart = NSPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        layer?.addSublayer(background)
        background.borderWidth = 1
        background.borderColor = NSColor(white: 1, alpha: 0.09).cgColor
        background.colors = [NSColor(white: 0.135, alpha: 1).cgColor, NSColor(white: 0.065, alpha: 1).cgColor]
        background.startPoint = CGPoint(x: 0.5, y: 1)
        background.endPoint = CGPoint(x: 0.5, y: 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(_ newItems: [LampItem], look: Look, scale: CGFloat? = nil) {
        guard let root = layer else { return }
        let screen = window?.screen ?? NSScreen.main
        var m = Metrics(d: CGFloat(look.size), vertical: look.vertical, showDetail: look.showDetail, rtl: look.rtl,
                        lampsOnly: look.lampsOnly, maxWidth: screen?.visibleFrame.width ?? .greatestFiniteMagnitude)
        if m.vertical && !m.lampsOnly {
            // Measuring text is the costly part of a refresh; redo it only when what it measures changes.
            let key = "\(m.d)|\(m.showDetail)|\(Lang.code ?? "")|" + newItems.map {
                "\($0.label)\u{1}\($0.status.count)\u{1}\($0.dark ? $0.detail : "")"
            }.joined(separator: "\u{2}")
            if key != fitKey {
                fitKey = key
                fitWidth = Self.textFit(newItems, m)
            }
            m.textFit = fitWidth
        }
        let size = m.boardSize(count: newItems.count)
        let scale = scale ?? window?.backingScaleFactor ?? screen?.backingScaleFactor ?? 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let key = "\(newItems.count)|\(m.columns(newItems.count))|\(m.d)|\(m.vertical)|\(m.showDetail)|\(m.rtl)|\(m.lampsOnly)|\(m.textWidth)"
        if key != structureKey {
            structureKey = key
            cells.forEach { $0.remove() }
            cells = newItems.map { _ in LampCell(parent: root) }
            frames = newItems.indices.map { m.cellRect($0, count: newItems.count, board: size) }
            for (cell, frame) in zip(cells, frames) { cell.layout(in: frame, metrics: m) }
        }
        background.frame = CGRect(origin: .zero, size: size)
        background.cornerRadius = m.cornerRadius
        root.cornerRadius = m.cornerRadius
        root.masksToBounds = true
        for (cell, item) in zip(cells, newItems) { cell.show(item, palette: look.palette, scale: scale) }
        CATransaction.commit()

        items = newItems
        preferredSize = size
        self.look = look
        showHover()
    }

    /// The vertical layout's text column ends where its text does, so the right margin matches the others.
    /// It fits the lines that stay put: the names, every status, a finished turn's summary, and the hint shown
    /// when there are no sessions. What a session is doing changes with every step; that line truncates
    /// rather than resizing the board.
    private static func textFit(_ items: [LampItem], _ m: Metrics) -> CGFloat {
        func width(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        let statusFont = Fonts.rounded(m.statusSize, .semibold, monospacedDigits: true)
        let statuses = [L("Running %@", Format.clock(0)), L("Waiting for you %@", Format.clock(0)), L("Your turn"), L("Idle"),
                        Format.phrase("@interrupted"), Format.phrase("@failed")] + items.map(\.status)
        let nameFont = Fonts.rounded(m.nameSize, .bold)
        let detailFont = NSFont.systemFont(ofSize: m.detailSize)
        let summary = L("Finished %@", L("%ld min ago", 59)) + " · " + L("Took %@", Format.clock(3599))
        let lines = [summary] + items.filter(\.dark).map(\.detail)
        return max(statuses.map { width($0, statusFont) + 2 + m.pillPadding * 2 }.max() ?? 0,
                   items.map { width($0.label, nameFont) + 6 }.max() ?? 0,
                   m.showDetail ? lines.map { width($0, detailFont) + 4 }.max() ?? 0 : 0)
    }

    /// The lamp at a point of the board, and the session in it.
    private func hit(_ point: NSPoint) -> (index: Int, item: LampItem, light: Int?)? {
        guard let i = frames.firstIndex(where: { $0.contains(point) }), i < items.count, i < cells.count else { return nil }
        return (i, items[i], cells[i].light(at: point, of: items[i]))
    }

    // MARK: Hover: the lamp under the mouse lists its project's sessions at once.

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { hover(at: event) }
    override func mouseEntered(with event: NSEvent) { hover(at: event) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(at event: NSEvent) {
        guard mouseDownEvent == nil else { return }   // not while the board is being dragged
        hover(convert(event.locationInWindow, from: nil))
    }

    private func hover(_ point: NSPoint?) {
        mouse = point
        showHover()
    }

    /// Shows (or follows, as the statuses tick and the board moves) the card for the lamp under the mouse.
    private func showHover() {
        // The stand-in lamp already says it all when the board has text.
        guard let mouse, let look, let window, let (index, item, light) = hit(mouse), !item.dark || look.lampsOnly else {
            hoverCard.hide()
            return
        }
        hoverCard.show(item, pointed: light, palette: look.palette, rtl: look.rtl,
                       over: window.convertToScreen(convert(cells[index].frame, to: nil)), on: window.screen)
    }

    override func mouseDown(with event: NSEvent) {
        hover(nil)
        mouseDownEvent = event
        dragged = false
        dragStart = NSEvent.mouseLocation
        originStart = window?.frame.origin ?? .zero
        window?.orderFrontRegardless()   // when it isn't kept on top, a click brings it forward
    }

    /// The board moves itself rather than through the system's window drag, which stops a window at the Dock: it
    /// can sit anywhere, down beside the Dock's icons included.
    override func mouseDragged(with event: NSEvent) {
        guard mouseDownEvent != nil, let window else { return }
        let p = NSEvent.mouseLocation
        if !dragged && hypot(p.x - dragStart.x, p.y - dragStart.y) <= 3 { return }
        dragged = true
        window.setFrameOrigin(NSPoint(x: originStart.x + p.x - dragStart.x, y: originStart.y + p.y - dragStart.y))
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownEvent = nil }
        guard !dragged else { return }
        guard let (_, item, light) = hit(convert(event.locationInWindow, from: nil)) else { return }
        // Beside the small lamps: the session that needs you most.
        if let record = light.map({ item.lights[$0].record }) ?? item.lead?.record { onClick?(record) }
    }

    override func rightMouseDown(with event: NSEvent) {
        hover(nil)
        let found = hit(convert(event.locationInWindow, from: nil))
        onMenu?(event, self, found?.item, found?.light.map { found!.item.lights[$0] })
    }
}

/// Borderless, non-activating, on every Space and above full-screen apps.
final class LightPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = content
        keepOnTop(true)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Wherever it is put: AppKit would otherwise nudge it back above the Dock or below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// On top: above every window, full-screen apps included. Otherwise an ordinary window that others can cover.
    func keepOnTop(_ onTop: Bool) {
        isFloatingPanel = onTop
        level = onTop ? .statusBar : .normal
    }
}
