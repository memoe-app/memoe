import AppKit
import MoeDesign
import SwiftUI

/// The Map section of the Memory page (MemoryMap.swift is the data). Drag
/// to move around, pinch or scroll to zoom, point at a dot to see what it
/// joins, click one to read it. Labels for you, the parts of memory and the
/// people are always drawn; a line's or a meeting's when it is pointed at,
/// chosen, joined to the one chosen, or the map is zoomed in.
struct MemoryMapView: View {
    let graph: MemoryGraph
    /// Discuss, for a chosen line: Chat with a draft (MemoryPane.talk).
    var discuss: (MemoryItem) -> Void = { _ in }
    /// A node drawn as chosen without a click (the snapshot).
    var chosen: String? = nil

    @State private var points: [String: CGPoint] = [:]
    @State private var laidOut: MemoryGraph?
    @State private var scale: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panStart: CGSize = .zero
    @State private var zoomStart: CGFloat = 1
    @State private var hovered: String?
    @State private var selected: String?

    private var focus: String? { selected ?? chosen ?? hovered }

    /// The names labelled before any zoom: the ten that come up most.
    private var named: Set<String> {
        let d = graph.degree()
        return Set(graph.nodes.filter { $0.kind == .topic }
            .sorted { (d[$0.id] ?? 0) > (d[$1.id] ?? 0) }.prefix(10).map(\.id))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                canvas(geo.size)
                if let id = selected ?? chosen, let node = graph.nodes.first(where: { $0.id == id }) {
                    card(node).padding(Theme.Space.generous)
                }
                legend.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(Theme.Space.generous)
            }
        }
        .background(Theme.paper)
        .task(id: graph) { await layOut() }
    }

    // MARK: Drawing

    private func canvas(_ size: CGSize) -> some View {
        let fit = fitting(size)
        let near = focus.map { graph.neighbours(of: $0).union([$0]) } ?? []
        let degree = graph.degree()
        return Canvas { ctx, _ in
            guard !points.isEmpty else { return }
            func at(_ id: String) -> CGPoint? {
                points[id].map { CGPoint(x: $0.x * fit.k * scale + fit.dx + pan.width,
                                         y: $0.y * fit.k * scale + fit.dy + pan.height) }
            }
            for e in graph.edges {
                guard let a = at(e.a), let b = at(e.b) else { continue }
                var path = Path()
                path.move(to: a); path.addLine(to: b)
                let lit = focus != nil && (e.a == focus || e.b == focus)
                ctx.stroke(path, with: .color(lit ? Theme.accent.opacity(0.8)
                                              : Theme.ruleStrong.opacity(focus == nil ? 0.9 : 0.35)),
                           lineWidth: lit ? 1.4 : 0.8)
            }
            var taken: [CGRect] = []
            // Labels of the busiest first, so a crowded spot names what matters.
            let order = graph.nodes.sorted { a, b in
                (a.id == focus ? 1 : 0, a.kind == .you ? 1 : 0, degree[a.id] ?? 0)
                    > (b.id == focus ? 1 : 0, b.kind == .you ? 1 : 0, degree[b.id] ?? 0)
            }
            for node in graph.nodes {
                guard let c = at(node.id) else { continue }
                let r = radius(node, degree[node.id] ?? 0)
                let dim = focus != nil && !near.contains(node.id)
                let rect = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
                ctx.fill(Path(ellipseIn: rect), with: .color(colour(node).opacity(dim ? 0.25 : 1)))
                if node.id == focus {
                    ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -3, dy: -3)), with: .color(Theme.accent), lineWidth: 1.5)
                }
            }
            for node in order {
                guard let c = at(node.id), showsLabel(node, near: near) else { continue }
                let r = radius(node, degree[node.id] ?? 0)
                let dim = focus != nil && !near.contains(node.id)
                let text = Text(node.label)
                    .font(node.kind == .you ? Theme.Typo.ui(14).weight(.semibold)
                          : node.kind == .hub ? Theme.Typo.ui(12).weight(.medium) : Theme.Typo.ui(11))
                    .foregroundColor(dim ? Theme.ink3.opacity(0.5) : node.kind == .line || node.kind == .meeting ? Theme.ink2 : Theme.ink)
                let resolved = ctx.resolve(text)
                let size = resolved.measure(in: CGSize(width: 240, height: 40))
                let box = CGRect(x: c.x - size.width / 2, y: c.y + r + 2, width: size.width, height: size.height)
                guard !taken.contains(where: { $0.insetBy(dx: -3, dy: -1).intersects(box) }) else { continue }
                taken.append(box)
                ctx.draw(resolved, at: CGPoint(x: c.x, y: c.y + r + 2), anchor: .top)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 2)
            .onChanged { v in pan = CGSize(width: panStart.width + v.translation.width,
                                           height: panStart.height + v.translation.height) }
            .onEnded { _ in panStart = pan })
        .simultaneousGesture(MagnifyGesture()
            .onChanged { v in scale = min(6, max(0.3, zoomStart * v.magnification)) }
            .onEnded { _ in zoomStart = scale })
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hovered = hit(p, size)
            case .ended: hovered = nil
            }
        }
        .onTapGesture(coordinateSpace: .local) { p in
            let id = hit(p, size)
            selected = id == selected ? nil : id
        }
        .background(ScrollZoom { delta in
            scale = min(6, max(0.3, scale * (1 + delta / 300)))
            zoomStart = scale
        })
    }

    private func showsLabel(_ node: MapNode, near: Set<String>) -> Bool {
        switch node.kind {
        case .you, .hub, .person: return true
        case .topic: return near.contains(node.id) || scale > 1.4 || named.contains(node.id)
        case .line, .meeting: return near.contains(node.id) || scale > 2.4
        }
    }

    private func radius(_ node: MapNode, _ degree: Int) -> CGFloat {
        switch node.kind {
        case .you: return 13
        case .hub: return 8
        case .person, .topic: return 4 + min(7, CGFloat(degree).squareRoot() * 1.2)
        case .line, .meeting: return 3.2
        }
    }

    private func colour(_ node: MapNode) -> Color {
        switch node.kind {
        case .you: return Theme.accent
        case .hub: return Theme.ink2
        case .person: return Theme.you
        case .topic: return Theme.warn
        case .line: return Theme.ink3
        case .meeting: return Theme.them
        }
    }

    private var legend: some View {
        HStack(spacing: Theme.Space.base) {
            key(Theme.you, "People")
            key(Theme.warn, "Names that come up")
            key(Theme.ink3, "What Moe knows")
            key(Theme.them, "Meetings")
        }
        .font(Theme.Typo.ui(12))
        .foregroundStyle(Theme.ink3)
    }

    private func key(_ c: Color, _ title: String) -> some View {
        HStack(spacing: 5) { Circle().fill(c).frame(width: 7, height: 7); Text(title) }
    }

    private func card(_ node: MapNode) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.small) {
            Text(node.kind == .you ? "You, at the centre of everything Moe knows." : node.detail)
                .font(Theme.Typo.prose(15))
                .foregroundStyle(Theme.ink)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.base) {
                if !node.source.isEmpty {
                    Text(node.source).font(Theme.Typo.ui(12)).foregroundStyle(Theme.ink3)
                }
                let joined = graph.neighbours(of: node.id).count
                Text(joined == 1 ? "1 connection" : "\(joined) connections")
                    .font(Theme.Typo.ui(12)).foregroundStyle(Theme.ink3)
                Spacer(minLength: 0)
                if let item = node.item {
                    QuietLink(title: "Discuss", help: "Opens Chat with a draft about this memory") { discuss(item) }
                }
            }
        }
        .padding(Theme.Space.base)
        .frame(maxWidth: 460, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.rule))
    }

    // MARK: Geometry

    /// Scale and offset that fit the laid-out map in `size`, before zoom and pan.
    /// You at the middle of the view, everything else within it.
    private func fitting(_ size: CGSize) -> (k: CGFloat, dx: CGFloat, dy: CGFloat) {
        let reach = points.values.reduce(CGFloat(0)) { max($0, abs($1.x) / size.width, abs($1.y) / size.height) }
        guard reach > 0 else { return (1, size.width / 2, size.height / 2) }
        let k = 0.44 / reach
        return (k, size.width / 2, size.height / 2)
    }

    private func hit(_ p: CGPoint, _ size: CGSize) -> String? {
        let fit = fitting(size)
        let degree = graph.degree()
        var best: (String, CGFloat)?
        for node in graph.nodes {
            guard let q = points[node.id] else { continue }
            let c = CGPoint(x: q.x * fit.k * scale + fit.dx + pan.width, y: q.y * fit.k * scale + fit.dy + pan.height)
            let d = hypot(c.x - p.x, c.y - p.y)
            if d <= radius(node, degree[node.id] ?? 0) + 6, d < (best?.1 ?? .infinity) { best = (node.id, d) }
        }
        return best?.0
    }

    private func layOut() async {
        guard laidOut != graph else { return }
        let g = graph
        let p = await Task.detached(priority: .userInitiated) { MapLayout.positions(g) }.value
        points = p
        laidOut = g
    }
}

extension MemoryReader {
    /// "Show the database": Finder, with the file chosen — or Moe's home
    /// when recall has not built one yet.
    static func revealDatabase(_ file: URL = database) {
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(Paths.home)
        }
    }
}

/// The scroll wheel and the trackpad's two-finger scroll, as zoom.
private struct ScrollZoom: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = Catcher()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ v: NSView, context: Context) { (v as? Catcher)?.onScroll = onScroll }

    final class Catcher: NSView {
        var onScroll: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, let w = self.window, e.window === w else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.contains(p) else { return e }
                self.onScroll?(e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 8))
                return nil
            }
        }

        override func removeFromSuperview() {
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            super.removeFromSuperview()
        }
    }
}
