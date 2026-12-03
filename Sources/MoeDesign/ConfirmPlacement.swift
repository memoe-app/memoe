import CoreGraphics
import Foundation

/// Where a confirmation card goes on the screen: hanging from the notch, top
/// centre, every time.
///
/// It has been two other places. Centred, it sat squarely over Memoe's chat
/// (the owner, 2026-09-25: "it blocked the chat"). Stepping around Memoe's
/// windows fixed that and made it land somewhere different each time — "it
/// shows up on the side of your machine, on the side of your screen, not in
/// the center. It's just not clear" (the owner, 2026-12-02). So it no longer
/// looks at other windows at all: it is Moe asking, and it opens where Moe
/// is. A person who wants it elsewhere drags it by its header.
public enum ConfirmPlacement {
    /// How far each further card steps down and right from the one before,
    /// so two cards are never on identical pixels.
    public static let step: CGFloat = 26

    /// The card's origin (Cocoa coordinates, bottom-left).
    ///
    /// Centred on the screen, its top edge under the notch — or under the
    /// menu bar on a display without one. `topInset` is the screen's
    /// safe-area top (0 without a notch). `slot` 0 is the notch itself; each
    /// further slot steps down and right. Never partly off screen: the
    /// buttons are at the bottom, and they are the part that would go missing.
    public static func origin(card: CGSize, screen: CGRect, visible: CGRect,
                              topInset: CGFloat, slot: Int = 0) -> CGPoint {
        let top = min(screen.maxY - topInset, visible.maxY)
        let shift = CGFloat(max(0, slot)) * step
        let point = CGPoint(x: screen.midX - card.width / 2 + shift,
                            y: top - card.height - shift)
        return CGPoint(x: min(max(point.x, visible.minX), max(visible.minX, visible.maxX - card.width)),
                       y: max(point.y, visible.minY))
    }

    /// Slots a card may take; past this they share the last.
    public static let slots = 7
}
