import AppKit

/// Dictum app icon, futuristic variant: a near-black squircle with a teal glow rising from
/// the base, faint scanlines, a neon teal ring inside the black rim, and five white bars
/// with a teal glow.
enum AppIcon {
    @MainActor
    static func install() {
        NSApp.applicationIconImage = image(style: selectedStyle, size: 1024)
    }

    /// Apple-style continuous-corner squircle (superellipse, exponent 5). Squarer than circular-corner rounding.
    static func squircle(in rect: NSRect, exponent n: CGFloat = 5) -> NSBezierPath {
        let path = NSBezierPath()
        let cx = rect.midX, cy = rect.midY
        let a = rect.width / 2, b = rect.height / 2
        let steps = 720
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps) * 2 * CGFloat.pi
            let c = cos(t), sn = sin(t)
            let x = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
            let y = cy + b * (sn < 0 ? -1 : 1) * pow(abs(sn), 2 / n)
            if i == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
        }
        path.close()
        return path
    }

    static func make(size s: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            // Neutral silver accent instead of teal, so the icon stays black and white.
            let teal = NSColor(white: 0.9, alpha: 1)
            let inset = s * 0.117
            let bodyRect = rect.insetBy(dx: inset, dy: inset)
            let body = squircle(in: bodyRect)

            // Drop shadow under the body.
            NSGraphicsContext.saveGraphicsState()
            let drop = NSShadow()
            drop.shadowColor = NSColor.black.withAlphaComponent(0.5)
            drop.shadowBlurRadius = s * 0.03
            drop.shadowOffset = NSSize(width: 0, height: -s * 0.01)
            drop.set()
            NSColor.black.setFill()
            body.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Near-black body, with a teal glow rising from the base and faint scanlines.
            NSGradient(colors: [NSColor(white: 0.06, alpha: 1), NSColor(white: 0.01, alpha: 1)])?
                .draw(in: body, angle: -90)
            NSGraphicsContext.saveGraphicsState()
            body.addClip()
            let glowCenter = NSPoint(x: rect.midX, y: bodyRect.minY)
            NSGradient(colors: [teal.withAlphaComponent(0.10), teal.withAlphaComponent(0)])?
                .draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: bodyRect.width * 0.75, options: [])
            NSColor(white: 1, alpha: 0.035).setStroke()
            var y = bodyRect.minY
            while y < bodyRect.maxY {
                let line = NSBezierPath()
                line.move(to: NSPoint(x: bodyRect.minX, y: y))
                line.line(to: NSPoint(x: bodyRect.maxX, y: y))
                line.lineWidth = s * 0.002
                line.stroke()
                y += s * 0.035
            }
            NSGraphicsContext.restoreGraphicsState()

            // Thick black rim.
            NSColor.black.setStroke()
            body.lineWidth = s * 0.036
            body.stroke()

            // Neon teal ring just inside the rim, with a soft glow.
            NSGraphicsContext.saveGraphicsState()
            let ringGlow = NSShadow()
            ringGlow.shadowColor = teal.withAlphaComponent(0.8)
            ringGlow.shadowBlurRadius = s * 0.012
            ringGlow.shadowOffset = .zero
            ringGlow.set()
            let ring = squircle(in: bodyRect.insetBy(dx: s * 0.024, dy: s * 0.024))
            ring.lineWidth = s * 0.0045
            teal.withAlphaComponent(0.7).setStroke()
            ring.stroke()
            NSGraphicsContext.restoreGraphicsState()

            // Waveform: five white bars, outer bars smaller, each with a teal glow and a white-to-cyan fill.
            // Same mark as the menu-bar logo: thin bars, tight spacing, centre bar tallest.
            let heights: [CGFloat] = [0.35, 0.65, 1.0, 0.65, 0.35]
            let barWidth = bodyRect.width * 0.052
            let gap = bodyRect.width * 0.03
            let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
            var x = rect.midX - total / 2
            let maxHeight = bodyRect.height * 0.56
            for h in heights {
                let barHeight = maxHeight * h
                let frame = NSRect(x: x, y: rect.midY - barHeight / 2, width: barWidth, height: barHeight)
                let bar = NSBezierPath(roundedRect: frame, xRadius: barWidth / 2, yRadius: barWidth / 2)

                NSGraphicsContext.saveGraphicsState()
                let barGlow = NSShadow()
                barGlow.shadowColor = teal.withAlphaComponent(0.35)
                barGlow.shadowBlurRadius = s * 0.025
                barGlow.shadowOffset = .zero
                barGlow.set()
                NSColor.white.setFill()
                bar.fill()
                NSGraphicsContext.restoreGraphicsState()

                NSGraphicsContext.saveGraphicsState()
                bar.addClip()
                NSGradient(colors: [NSColor.white, NSColor(white: 0.86, alpha: 1)])?
                    .draw(in: frame, angle: -90)
                NSGraphicsContext.restoreGraphicsState()

                x += barWidth + gap
            }
            return true
        }
    }
}

// MARK: - Icon styles (chosen in Settings → Vzhled)

extension AppIcon {
    /// The icon variants the user can pick. The futuristic one is the original.
    enum Style: String, CaseIterable, Identifiable {
        case appleTV, waveform, futuristic, emerald
        var id: String { rawValue }

        var title: String {
            switch self {
            case .appleTV: return L10n.t("Tmavá s lesklým pozadím (výchozí)")
            case .waveform: return L10n.t("Vlnka (jako v panelu)")
            case .futuristic: return L10n.t("Futuristická")
            case .emerald: return L10n.t("Emerald")
            }
        }
    }

    /// Style saved in Settings. Unknown or missing values fall back to the dark glossy icon.
    static var selectedStyle: Style {
        Style(rawValue: UserDefaults.standard.string(forKey: "appIconStyle") ?? "") ?? .appleTV
    }

    static func image(style: Style, size: CGFloat) -> NSImage {
        switch style {
        case .appleTV:
            return appleTV(size: size)
        case .futuristic:
            return make(size: size)
        case .waveform:
            return plasticWaveform(size: size,
                                   top: NSColor(white: 0.30, alpha: 1),
                                   bottom: NSColor(white: 0.04, alpha: 1),
                                   symbol: NSColor(white: 0.98, alpha: 1))
        case .emerald:
            return plasticWaveform(size: size,
                                   top: NSColor(srgbRed: 0.20, green: 0.46, blue: 0.39, alpha: 1),
                                   bottom: NSColor(srgbRed: 0.03, green: 0.14, blue: 0.11, alpha: 1),
                                   symbol: NSColor(srgbRed: 0.471, green: 0.980, blue: 0.682, alpha: 1))
        }
    }

    /// Dark glossy squircle with seven light bars, the design chosen for Dictum: grey-black, Apple TV style.
    /// Coordinates follow the 1024 px design; the bars are centred, so they scale with the canvas.
    static func appleTV(size s: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            let body = squircle(in: rect.insetBy(dx: s * 0.1, dy: s * 0.1))

            // Body: dark grey at the top, almost black at the bottom, with a soft shadow.
            NSGraphicsContext.saveGraphicsState()
            let drop = NSShadow()
            drop.shadowColor = NSColor.black.withAlphaComponent(0.45)
            drop.shadowBlurRadius = s * 0.03
            drop.shadowOffset = NSSize(width: 0, height: -s * 0.012)
            drop.set()
            NSColor.black.setFill()
            body.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGradient(colorsAndLocations: (NSColor(white: 0.29, alpha: 1), 0.0),
                       (NSColor(white: 0.12, alpha: 1), 0.55),
                       (NSColor(white: 0.047, alpha: 1), 1.0))?
                .draw(in: body, angle: -90)

            // Gloss: a soft light over the top half of the body.
            NSGraphicsContext.saveGraphicsState()
            body.addClip()
            let top = NSRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
            NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])?
                .draw(in: top, angle: -90)
            NSGraphicsContext.restoreGraphicsState()

            // Thin light rim.
            NSColor.white.withAlphaComponent(0.12).setStroke()
            body.lineWidth = max(1, s * 0.003)
            body.stroke()

            // The waveform glyph is the same SF Symbol the menu bar uses, so the icon matches it everywhere.
            if let symbol = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: s * 0.5, weight: .semibold)) {
                let target = s * 0.62
                let ratio = target / max(symbol.size.width, 1)
                let glyphSize = NSSize(width: target, height: symbol.size.height * ratio)
                let white = NSImage(size: glyphSize, flipped: false) { r in
                    symbol.draw(in: r)
                    NSColor.white.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
                shadow.shadowBlurRadius = s * 0.014
                shadow.shadowOffset = NSSize(width: 0, height: -s * 0.008)
                shadow.set()
                white.draw(in: NSRect(x: (s - glyphSize.width) / 2, y: (s - glyphSize.height) / 2,
                                      width: glyphSize.width, height: glyphSize.height))
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
    }

    /// Flat variant: one squircle colour and five rounded bars, like the menu bar waveform.
    static func simple(size s: CGFloat, background: NSColor, bars: NSColor) -> NSImage {
        NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            let inset = s * 0.117
            background.setFill()
            squircle(in: rect.insetBy(dx: inset, dy: inset)).fill()

            let heights: [CGFloat] = [0.28, 0.5, 0.74, 0.5, 0.28]
            let barWidth = s * 0.07
            let gap = s * 0.045
            let total = barWidth * CGFloat(heights.count) + gap * CGFloat(heights.count - 1)
            var x = rect.midX - total / 2
            bars.setFill()
            for h in heights {
                let height = s * 0.5 * h / 0.74 * 0.74
                let bar = NSRect(x: x, y: rect.midY - height / 2, width: barWidth, height: height)
                NSBezierPath(roundedRect: bar, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
                x += barWidth + gap
            }
            return true
        }
    }
}

extension AppIcon {
    /// The menu bar "waveform" glyph centred on a squircle.
    static func waveformIcon(size s: CGFloat, background: NSColor, symbol: NSColor) -> NSImage {
        NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            let inset = s * 0.117
            background.setFill()
            squircle(in: rect.insetBy(dx: inset, dy: inset)).fill()
            let config = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .semibold)
            guard let glyph = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return true }
            let tinted = NSImage(size: glyph.size, flipped: false) { glyphRect in
                glyph.draw(in: glyphRect)
                symbol.set()
                glyphRect.fill(using: .sourceAtop)
                return true
            }
            let w = tinted.size.width, h = tinted.size.height
            tinted.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
            return true
        }
    }
}

extension AppIcon {
    /// Glossy, slightly 3D version of the waveform icon: vertical gradient body, top gloss,
    /// thin light rim, and a soft shadow under the glyph.
    static func plasticWaveform(size s: CGFloat, top: NSColor, bottom: NSColor, symbol: NSColor) -> NSImage {
        NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            let inset = s * 0.117
            let bodyRect = rect.insetBy(dx: inset, dy: inset)
            let body = squircle(in: bodyRect)

            // Drop shadow under the whole tile.
            NSGraphicsContext.saveGraphicsState()
            let drop = NSShadow()
            drop.shadowColor = NSColor.black.withAlphaComponent(0.45)
            drop.shadowOffset = NSSize(width: 0, height: -s * 0.012)
            drop.shadowBlurRadius = s * 0.025
            drop.set()
            bottom.setFill()
            body.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Body gradient, top light to bottom dark.
            NSGraphicsContext.saveGraphicsState()
            body.addClip()
            NSGradient(starting: top, ending: bottom)?.draw(in: bodyRect, angle: -90)
            // Gloss on the upper half.
            let gloss = NSRect(x: bodyRect.minX, y: bodyRect.midY, width: bodyRect.width, height: bodyRect.height / 2)
            NSGradient(starting: NSColor.white.withAlphaComponent(0.30), ending: NSColor.white.withAlphaComponent(0.0))?
                .draw(in: gloss, angle: -90)
            NSGraphicsContext.restoreGraphicsState()

            // Thin light rim on the top edge, darker line at the bottom.
            let rim = squircle(in: bodyRect.insetBy(dx: s * 0.004, dy: s * 0.004))
            NSColor.white.withAlphaComponent(0.22).setStroke()
            rim.lineWidth = s * 0.008
            rim.stroke()

            // Glyph with its own soft shadow, so it sits above the surface.
            let config = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .semibold)
            guard let glyph = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return true }
            let tinted = NSImage(size: glyph.size, flipped: false) { glyphRect in
                glyph.draw(in: glyphRect)
                symbol.set()
                glyphRect.fill(using: .sourceAtop)
                return true
            }
            NSGraphicsContext.saveGraphicsState()
            let glyphShadow = NSShadow()
            glyphShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
            glyphShadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
            glyphShadow.shadowBlurRadius = s * 0.018
            glyphShadow.set()
            let w = tinted.size.width, h = tinted.size.height
            tinted.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }
}
