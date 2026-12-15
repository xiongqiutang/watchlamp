import AppKit

/// A small dark bubble beside the lamp under the mouse: the project's name, then each of its sessions with its
/// status. The mouse goes through it. It stands in for tooltips, which come late and which macOS doesn't show at all
/// while another app is in front: for the board, always.
@MainActor
final class HoverCard {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let view = CardView()

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)   // above the board
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = view
    }

    /// `pointed`: the session whose small lamp is under the mouse. `lamp`: the lamp's frame on screen; the card goes
    /// above it if there is room below the menu bar, otherwise below it.
    func show(_ item: LampItem, pointed: Int?, palette: Palette, rtl: Bool, over lamp: NSRect, on screen: NSScreen?) {
        var card = CardView.Card(title: item.label, rtl: rtl)
        if item.dark {
            card = CardView.Card(title: item.status, note: item.detail, rtl: rtl)
        } else {
            card.rows = item.lights.enumerated().map { i, light in
                let lit = palette.lit(light.state), color = palette.color(light.state)
                return CardView.Row(name: light.name, status: light.status, dot: lit ? color : NSColor(white: 0.42, alpha: 1),
                                    ink: lit ? color.mixed(0.45, with: .white) : NSColor(white: 0.7, alpha: 1),
                                    pointed: i == pointed && item.lights.count > 1)
            }
            if item.hidden > 0 { card.note = L("+ %ld hidden", item.hidden) }
        }
        if card != view.card {
            view.card = card
            view.needsDisplay = true
        }
        let size = view.measure()
        let room = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .infinite, whole = screen?.frame ?? room
        var origin = NSPoint(x: lamp.midX - size.width / 2, y: lamp.maxY + 12)
        if origin.y + size.height > room.maxY { origin.y = lamp.minY - 12 - size.height }
        origin.x = max(whole.minX + 4, min(origin.x, whole.maxX - size.width - 4))
        let frame = NSRect(origin: origin, size: size)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        if panel.isVisible { panel.orderOut(nil) }
    }
}

/// The card's picture.
@MainActor
final class CardView: NSView {
    struct Row: Equatable {
        var name, status: String
        var dot, ink: NSColor
        var pointed: Bool
    }
    struct Card: Equatable {
        var title = ""
        var rows: [Row] = []
        var note = ""
        var rtl = false
    }
    var card = Card()

    override var isFlipped: Bool { true }

    private let side: CGFloat = 13, top: CGFloat = 8, bottom: CGFloat = 9
    private let titleLine: CGFloat = 19, rowLine: CGFloat = 20, noteLine: CGFloat = 17
    private let dot: CGFloat = 8, dotGap: CGFloat = 8, statusGap: CGFloat = 16, nameLimit: CGFloat = 230
    private var titleFont: NSFont { Fonts.rounded(13, .bold) }
    private let nameFont = NSFont.systemFont(ofSize: 12)
    private var statusFont: NSFont { Fonts.rounded(11.5, .semibold, monospacedDigits: true) }
    private let noteFont = NSFont.systemFont(ofSize: 11)

    private func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    func measure() -> NSSize {
        let rows = card.rows.map {
            dot + dotGap + min(nameLimit, width($0.name, nameFont)) + statusGap + width($0.status, statusFont)
        }
        let widest = max(min(320, width(card.title, titleFont)), rows.max() ?? 0, width(card.note, noteFont))
        return NSSize(width: widest + side * 2, height: top + titleLine + CGFloat(card.rows.count) * rowLine
                      + (card.note.isEmpty ? 0 : noteLine) + bottom)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor(white: 0.08, alpha: 0.97).setFill()
        shape.fill()
        NSColor(white: 1, alpha: 0.14).setStroke()
        shape.stroke()

        // Laid out left to right, and mirrored for right-to-left languages.
        func place(_ x: CGFloat, _ width: CGFloat, _ y: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: card.rtl ? bounds.width - x - width : x, y: y, width: width, height: height)
        }
        func text(_ text: String, _ font: NSFont, _ color: NSColor, x: CGFloat, limit: CGFloat, y: CGFloat, line: CGFloat) {
            let shown = LampCell.fit(text, font: font, width: limit) as NSString
            let size = shown.size(withAttributes: [.font: font])
            let box = place(x, ceil(size.width), y + (line - size.height) / 2, size.height)
            shown.draw(at: box.origin, withAttributes: [.font: font, .foregroundColor: color])
        }
        let inner = bounds.width - side * 2
        text(card.title, titleFont, NSColor(white: 0.97, alpha: 1), x: side, limit: inner, y: top, line: titleLine)
        var y = top + titleLine
        for row in card.rows {
            if row.pointed {
                NSColor(white: 1, alpha: 0.14).setFill()
                NSBezierPath(roundedRect: place(side - 7, inner + 14, y, rowLine), xRadius: 6, yRadius: 6).fill()
            }
            row.dot.setFill()
            NSBezierPath(ovalIn: place(side, dot, y + (rowLine - dot) / 2, dot)).fill()
            let status = width(row.status, statusFont)
            text(row.name, nameFont, NSColor(white: 0.93, alpha: 1), x: side + dot + dotGap,
                 limit: inner - dot - dotGap - statusGap - status, y: y, line: rowLine)
            text(row.status, statusFont, row.ink, x: side + inner - status, limit: status + 1, y: y, line: rowLine)
            y += rowLine
        }
        text(card.note, noteFont, NSColor(white: 0.62, alpha: 1), x: side, limit: inner, y: y, line: noteLine)
    }
}
