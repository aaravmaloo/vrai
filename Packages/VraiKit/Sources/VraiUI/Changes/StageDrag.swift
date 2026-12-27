import AppKit
import SwiftUI
import VraiCore
import VraiGit

/// A press on a stage checkbox, and the rows it covers while the mouse stays down.
struct StageDrag: Equatable {
    let start: ChangesPick
    var end: ChangesPick
    let stage: Bool

    init(start: ChangesPick, state: StageState) {
        self.start = start
        end = start
        stage = state != .full
    }

    /// A drag covers every row from start to end. A click covers the highlighted rows when it lands on one of them.
    func picks(in order: [ChangesPick], highlighted: Set<ChangesPick>) -> [ChangesPick] {
        guard let from = order.firstIndex(of: start), let to = order.firstIndex(of: end) else { return [] }
        let covered = start == end && highlighted.contains(start)
            ? FilePicks.ordered(highlighted, in: order)
            : Array(order[min(from, to)...max(from, to)])
        return covered.filter { !$0.conflict }
    }
}

/// The checkboxes on screen, so a drag can tell which row the pointer is level with.
@MainActor
final class StageHandles {
    private let views = NSHashTable<StageHandleView>.weakObjects()

    func add(_ view: StageHandleView) { views.add(view) }

    func nearest(to y: CGFloat, in window: NSWindow?) -> ChangesPick? {
        views.allObjects
            .filter { $0.window != nil && $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
            .min { abs($0.middle - y) < abs($1.middle - y) }?
            .pick
    }
}

/// Sits over a checkbox and takes its mouse events. The native checkbox tracks the mouse itself and would swallow the drag.
struct StageHandle: NSViewRepresentable {
    let pick: ChangesPick
    let handles: StageHandles
    let onPress: () -> Void
    let onMove: (ChangesPick) -> Void
    let onRelease: () -> Void

    func makeNSView(context: Context) -> StageHandleView {
        let view = StageHandleView()
        handles.add(view)
        return view
    }

    func updateNSView(_ view: StageHandleView, context: Context) {
        view.pick = pick
        view.handles = handles
        view.onPress = onPress
        view.onMove = onMove
        view.onRelease = onRelease
    }
}

final class StageHandleView: NSView {
    var pick: ChangesPick?
    weak var handles: StageHandles?
    var onPress: () -> Void = {}
    var onMove: (ChangesPick) -> Void = { _ in }
    var onRelease: () -> Void = {}

    var middle: CGFloat { convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil).y }

    override func mouseDown(with event: NSEvent) { onPress() }

    override func mouseDragged(with event: NSEvent) {
        guard let pick = handles?.nearest(to: event.locationInWindow.y, in: window) else { return }
        onMove(pick)
    }

    override func mouseUp(with event: NSEvent) { onRelease() }
}
