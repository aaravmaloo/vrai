import Foundation
import Testing
import VraiGit
@testable import VraiUI

struct StageDragTests {
    static let order = [
        ChangesPick(path: "conflict.swift", side: .unstaged, conflict: true),
        ChangesPick(path: "staged.swift", side: .staged),
        ChangesPick(path: "a.swift", side: .unstaged),
        ChangesPick(path: "b.swift", side: .unstaged),
        ChangesPick(path: "c.swift", side: .unstaged)
    ]

    static func paths(from start: Int, to end: Int, state: StageState = .none, highlighted: Set<Int> = []) -> [String] {
        var drag = StageDrag(start: order[start], state: state)
        drag.end = order[end]
        return drag.picks(in: order, highlighted: Set(highlighted.map { order[$0] })).map(\.path)
    }

    @Test func coversEveryRowBetweenStartAndPointerInBothDirections() {
        #expect(Self.paths(from: 2, to: 4) == ["a.swift", "b.swift", "c.swift"])
        #expect(Self.paths(from: 4, to: 3) == ["b.swift", "c.swift"])
        #expect(Self.paths(from: 2, to: 2) == ["a.swift"])
    }

    @Test func skipsConflicts() {
        #expect(Self.paths(from: 2, to: 0) == ["staged.swift", "a.swift"])
    }

    @Test func firstBoxDecidesTheDirection() {
        #expect(StageDrag(start: Self.order[2], state: .none).stage)
        #expect(StageDrag(start: Self.order[2], state: .partial).stage)
        #expect(!StageDrag(start: Self.order[1], state: .full).stage)
    }

    @Test func clickOnAHighlightedRowCoversTheHighlight() {
        #expect(Self.paths(from: 2, to: 2, highlighted: [0, 2, 4]) == ["a.swift", "c.swift"])
        #expect(Self.paths(from: 3, to: 3, highlighted: [2, 4]) == ["b.swift"])
        #expect(Self.paths(from: 2, to: 3, highlighted: [2, 4]) == ["a.swift", "b.swift"])
    }

    @Test func coversNothingWhenTheStartedRowIsGone() {
        let drag = StageDrag(start: ChangesPick(path: "gone.swift", side: .unstaged), state: .none)
        #expect(drag.picks(in: Self.order, highlighted: []).isEmpty)
    }
}
