import SwiftUI
import AppKit

/// One gesture may either turn a page or scroll the shelves, never both.
struct HomePageGesture {
    enum Response { case pass, consume, turn }
    private var locked = false
    private var scrolling = false
    private var travel: CGFloat = 0
    private var lastTime = -Double.infinity

    mutating func handle(x: CGFloat, y: CGFloat, precise: Bool, phase: NSEvent.Phase,
                         momentum: NSEvent.Phase, time: TimeInterval,
                         browsing: Bool, atTop: Bool) -> Response {
        if !momentum.isEmpty { return locked ? .consume : .pass }
        if phase.contains(.began) || phase.contains(.mayBegin) || (phase.isEmpty && time - lastTime > 0.22) {
            locked = false
            scrolling = false
            travel = 0
        }
        lastTime = time
        if locked { return .consume }
        if scrolling || phase.contains(.cancelled) || phase.contains(.ended) { return .pass }
        if abs(x) > abs(y) {
            if abs(x) >= 2 { scrolling = true }
            return .pass
        }
        guard y != 0 else { return .pass }
        // Keep a scroll that started partway down the feed native, even if it reaches the top.
        if browsing && (!atTop || y < 0) {
            scrolling = true
            return .pass
        }
        travel = max(0, travel + (browsing ? y : -y))
        guard travel >= (precise ? 14 : 1) else { return .consume }
        locked = true
        return .turn
    }
}

/// Only intercept vertical scroll gestures over this view in the current window.
/// A transparent overlay would block buttons and horizontal NSScrollViews.
private struct PageWheel: NSViewRepresentable {
    let browsing: Bool
    let position: ShelfPosition
    var atTop: Bool { position.atTop }
    let turn: () -> Void

    final class Scope: NSView {
        var input: PageWheel?
        private var monitor: Any?
        private var gesture = HomePageGesture()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let input = self.input, let window = self.window,
                      event.window === window, window.attachedSheet == nil,
                      !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                      event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty
                else { return event }
                switch self.gesture.handle(x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                                           precise: event.hasPreciseScrollingDeltas, phase: event.phase,
                                           momentum: event.momentumPhase, time: event.timestamp,
                                           browsing: input.browsing, atTop: input.atTop) {
                case .pass: return event
                case .consume: return nil
                case .turn: input.turn(); return nil
                }
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> Scope { Scope() }
    func updateNSView(_ view: Scope, context: Context) { view.input = self }
    static func dismantleNSView(_ view: Scope, coordinator: ()) {
        view.removeMonitor()
        view.input = nil
    }
}

// Read the native offset at the start of a gesture, including during rubber-banding.
private final class ShelfPosition {
    weak var marker: NSView?

    var atTop: Bool {
        guard let scroll = marker?.enclosingScrollView, let document = scroll.documentView
        else { return false }
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? visible.minY <= document.bounds.minY + 1
                                  : visible.maxY >= document.bounds.maxY - 1
    }
}

private struct ShelfMarker: NSViewRepresentable {
    let position: ShelfPosition

    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { position.marker = view }
}

struct HomePager<Feature: View, Controls: View, Shelves: View>: View {
    let returnToFeature: Bool
    @ViewBuilder let feature: (Bool) -> Feature
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let shelves: () -> Shelves

    @State private var browsing = false
    @State private var position = ShelfPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let edge = GalleryMetrics.featureInset(width: size.width)
            ZStack {
                feature(!browsing)
                    .overlay(alignment: .bottomTrailing) {
                        controls()
                            .padding(.trailing, edge)
                            .frame(height: 80)
                            .padding(.bottom, GalleryMetrics.dockBottom(height: size.height))
                    }
                    .overlay(alignment: .bottom) {
                        pageButton(up: false).padding(.bottom, 12)
                    }
                    .frame(width: size.width, height: size.height)
                    .offset(y: browsing && !reduceMotion ? -size.height * 0.16 : 0)
                    .opacity(browsing ? 0 : 1)
                    .allowsHitTesting(!browsing)
                    .accessibilityHidden(browsing)
                if browsing {
                    ScrollView {
                        shelves()
                            .padding(.horizontal, GalleryStyle.inset)
                            .padding(.bottom, 38)
                            .background(ShelfMarker(position: position))
                    }
                    .padding(.top, GalleryStyle.header)
                    .background(GalleryBackdrop())
                    .overlay(alignment: .topTrailing) {
                        pageButton(up: true).padding(.trailing, GalleryStyle.inset).padding(.top, 17)
                    }
                    .frame(width: size.width, height: size.height)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .zIndex(1)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .background(PageWheel(browsing: browsing, position: position) { showShelves(!browsing) })
        }
        .onChange(of: returnToFeature) { _ in showShelves(false) }
    }

    private func pageButton(up: Bool) -> some View {
        Button { showShelves(!up) } label: {
            HStack(spacing: 8) {
                if up { Text("返回精选").font(.system(size: 13, weight: .medium)) }
                Image(systemName: up ? "chevron.up" : "chevron.down")
                    .font(.system(size: up ? 12 : 15, weight: .semibold))
            }
            .frame(width: up ? 108 : 54, height: up ? 38 : 30)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
            if up { Color.clear.galleryGlass(Capsule()) }
        }
        .foregroundStyle(up ? Color.primary : Color.white.opacity(0.9))
        .accessibilityLabel(up ? "返回精选" : "向下浏览")
        .help(up ? "返回精选" : "向下浏览")
    }

    private func showShelves(_ visible: Bool) {
        guard browsing != visible else { return }
        withAnimation(reduceMotion ? .linear(duration: 0.12) : .timingCurve(0.22, 0.82, 0.24, 1, duration: 0.48)) {
            browsing = visible
        }
    }
}
