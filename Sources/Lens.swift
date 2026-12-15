import AppKit

/// One session's glass lens with its highlight and state glyph: it fills the lamp when the session is the project's
/// only one, and is one of several small lamps inside it otherwise.
@MainActor
final class Lens {
    let layer = CALayer()
    private(set) var frame = CGRect.zero
    private let halo = CALayer()
    private let glass = CAGradientLayer()
    private let shine = CAGradientLayer()
    private let rim = CAShapeLayer()
    private let glyph = CALayer()
    private var whole = true
    private var styleKey = ""

    init() {
        glass.type = .radial
        glass.startPoint = CGPoint(x: 0.5, y: 0.62)
        glass.endPoint = CGPoint(x: 1.12, y: 1.24)
        glass.locations = [0, 0.55, 1]
        glass.masksToBounds = true
        shine.type = .radial
        shine.startPoint = CGPoint(x: 0.4, y: 0.8)
        shine.endPoint = CGPoint(x: 0.9, y: 1.3)
        shine.colors = [NSColor(white: 1, alpha: 0.45).cgColor, NSColor(white: 1, alpha: 0).cgColor]
        shine.masksToBounds = true
        rim.fillColor = nil
        rim.strokeColor = NSColor(white: 0, alpha: 0.45).cgColor
        glyph.contentsGravity = .resizeAspect
        halo.shadowOffset = .zero
        for sub in [halo, glass, shine, rim, glyph] as [CALayer] { layer.addSublayer(sub) }
    }

    /// Where the sessions' lenses go in a lamp of diameter 1 (origin bottom left): one fills it; two stand side by
    /// side, up to six in a ring starting at the top; a seventh sits in the middle.
    static func places(_ count: Int, bezel: CGFloat) -> [CGRect] {
        let room = 0.5 - bezel
        guard count > 1 else { return [CGRect(x: bezel, y: bezel, width: room * 2, height: room * 2)] }
        let ring = min(count, 6), k = sin(.pi / CGFloat(ring))
        // The largest circles that touch neither each other (8% apart) nor the bezel.
        let radius = 0.96 * room * k / (1.08 + k), orbit = 0.96 * room - radius
        let start: CGFloat = ring == 2 ? .pi : ring == 4 ? .pi * 0.75 : .pi / 2
        var centers = (0..<ring).map { i -> CGPoint in
            let angle = start - CGFloat(i) * 2 * .pi / CGFloat(ring)   // clockwise
            return CGPoint(x: 0.5 + orbit * cos(angle), y: 0.5 + orbit * sin(angle))
        }
        if count == 7 { centers.append(CGPoint(x: 0.5, y: 0.5)) }
        return centers.map { CGRect(x: $0.x - radius, y: $0.y - radius, width: radius * 2, height: radius * 2) }
    }

    /// `animated`: glides there from where it was, growing or shrinking on the way; a new lens swells up in place.
    func place(_ new: CGRect, whole: Bool, lampSize d: CGFloat, animated: Bool) {
        let old = frame
        frame = new
        self.whole = whole
        styleKey = ""
        layer.frame = new
        let bounds = CGRect(origin: .zero, size: new.size), circle = CGPath(ellipseIn: bounds, transform: nil)
        halo.frame = bounds
        halo.shadowPath = circle
        halo.shadowRadius = d * 0.035
        for part in [glass, shine] {
            part.frame = bounds
            part.cornerRadius = new.width / 2
        }
        rim.frame = bounds
        rim.lineWidth = max(1, d * 0.012)
        rim.path = CGPath(ellipseIn: bounds.insetBy(dx: rim.lineWidth / 2, dy: rim.lineWidth / 2), transform: nil)
        guard animated else { return }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = old.width > 0 ? old.width / new.width : 0.2
        scale.toValue = 1
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = old.width > 0 ? CGPoint(x: old.midX, y: old.midY) : layer.position
        move.toValue = layer.position
        let group = CAAnimationGroup()
        group.animations = [scale, move]
        group.duration = 0.35
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(group, forKey: "arrange")
    }

    func show(_ light: Light?, palette: Palette, scale: CGFloat) {
        let state = light?.state ?? .idle, lit = light != nil && palette.lit(state)
        let key = "\(state.rawValue)|\(palette.id)|\(lit)|\(light?.glyph ?? "")|\(scale)"
        guard key != styleKey else { return }
        styleKey = key
        let color = palette.color(state)
        // A small lens blinks by itself; a whole one blinks with its lamp (see LampCell), cached as one picture there.
        layer.shouldRasterize = !whole
        layer.rasterizationScale = scale
        if lit {
            glass.colors = [color.mixed(0.55, with: .white).cgColor, color.cgColor, color.mixed(0.32, with: .black).cgColor]
            shine.opacity = 1
        } else {
            glass.colors = [NSColor(white: 0.33, alpha: 1).cgColor, NSColor(white: 0.18, alpha: 1).cgColor,
                            NSColor(white: 0.1, alpha: 1).cgColor]
            shine.opacity = 0.45
        }
        halo.isHidden = whole || !lit
        halo.shadowColor = color.cgColor
        halo.shadowOpacity = 0.8

        // Dark glyph on bright lenses (yellow), white on the rest. Larger in a small lens, and left out of a tiny one.
        let ink = !lit ? NSColor(white: 1, alpha: whole ? 0.3 : 0.45)
            : color.luminance > 0.72 ? NSColor(white: 0, alpha: 0.55) : NSColor(white: 1, alpha: 0.95)
        let size = frame.width * (whole ? 0.353 : 0.46)
        if let name = light?.glyph, frame.width >= 13, let image = Glyphs.image(name, pointSize: size, color: ink, scale: scale) {
            let w = CGFloat(image.width) / scale, h = CGFloat(image.height) / scale
            glyph.contents = image
            glyph.contentsScale = scale
            glyph.frame = CGRect(x: (frame.width - w) / 2, y: (frame.height - h) / 2, width: w, height: h)
            glyph.isHidden = false
        } else {
            glyph.isHidden = true
        }

        Anim.stop(layer)
        if !whole && lit && state == .waiting { Anim.fade(layer, to: 0.2, duration: 0.42, ease: .easeIn) }
    }
}
