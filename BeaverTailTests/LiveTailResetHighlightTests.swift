//
//  LiveTailResetHighlightTests.swift
//  BeaverTailTests
//
//  Regression coverage for highlight filters going missing/partial while Following
//  a log that is deleted and recreated (a live-tail *reset*). Two distinct bugs:
//
//  Bug A — the `.reset` handler reloaded the recreated file but left the highlight
//  scan cache (`fullyScannedRuleIDsByTab` + per-rule matches/signatures) intact, so
//  `generateHighlightData` matched each rule's unchanged signature against the OLD
//  file's cached matches and skipped the rescan — leaving stale/missing highlights
//  until a manual filter toggle. `handleLiveTailReset` must clear that cache.
//
//  Bug B — a reset-triggered rescan runs concurrently with the restarted Follow
//  stream. The scan's progressive (non-final) emits must not clobber the matches the
//  live-tail append added for the newest lines. See `mergeScanPartialWithLiveTail`.
//

import XCTest
@testable import BeaverTail

@MainActor
final class LiveTailResetHighlightTests: XCTestCase {

    private var defaultsSnapshot: [String: Any?] = [:]
    private var viewModel: LogViewModel!
    private var fileURL: URL!
    private var tabID: UUID!

    override func setUp() {
        super.setUp()
        defaultsSnapshot = PersistedDefaults.clear()
        viewModel = LogViewModel()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("livetail-reset-\(UUID().uuidString).log")
    }

    override func tearDown() {
        viewModel.stopLiveTailing()
        viewModel = nil
        try? FileManager.default.removeItem(at: fileURL)
        PersistedDefaults.restore(defaultsSnapshot)
        super.tearDown()
    }

    private var tab: LogTab { viewModel.openTabs.first { $0.id == tabID }! }

    private func writeFile(_ lines: [String]) {
        let text = lines.joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: fileURL)
    }

    private func renderedMatches(for ruleID: UUID) -> [Int]? {
        let t = tab
        guard let idx = t.activeRuleIDs.firstIndex(of: ruleID), idx < t.highlightMatches.count else {
            return nil
        }
        return t.highlightMatches[idx]
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @escaping () -> Bool
    ) {
        let exp = expectation(description: "condition met")
        func poll() {
            if condition() { exp.fulfill(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
        wait(for: [exp], timeout: timeout)
    }

    // MARK: - Bug A: a reset must rescan the recreated file, not reuse stale cache

    func testResetRescansRecreatedFileInsteadOfReusingStaleHighlightCache() throws {
        // Original file: "alpha" on lines 0,2 and "beta" on lines 1,3.
        writeFile(["alpha 1", "beta 1", "alpha 2", "beta 2"])
        let content = try LogContent.build(from: fileURL)

        var tab = LogTab(name: "reset", fileURL: fileURL, content: content)
        tab.isCurrentlyStreaming = false
        tabID = tab.id
        viewModel.openTabs = [tab]
        viewModel.selectedTabID = tab.id
        viewModel.stopLiveTailing()

        let alpha = HighlightRule(pattern: "alpha", foregroundColorHex: "#FF0000",
                                  backgroundColorHex: "#FFFFFF", isEnabled: true)
        let beta = HighlightRule(pattern: "beta", foregroundColorHex: "#00FF00",
                                 backgroundColorHex: "#FFFFFF", isEnabled: true)
        viewModel.highlightRules = [alpha, beta]

        // Initial full scan populates and caches both rules.
        waitUntil {
            self.renderedMatches(for: alpha.id) == [0, 2]
                && self.renderedMatches(for: beta.id) == [1, 3]
        }
        XCTAssertEqual(viewModel.fullyScannedRuleIDsByTab[tabID], Set([alpha.id, beta.id]))

        // The followed file is deleted and recreated with DIFFERENT, shorter content:
        // "beta" now on line 0, "alpha" on line 1.
        writeFile(["beta X", "alpha Y"])
        viewModel.handleLiveTailReset(tabID: tabID)

        // After the reload the recreated file must be rescanned afresh — NOT left with
        // the previous file's cached indices (which would include non-existent lines).
        waitUntil {
            self.renderedMatches(for: alpha.id) == [1]
                && self.renderedMatches(for: beta.id) == [0]
        }
        XCTAssertEqual(renderedMatches(for: alpha.id), [1],
                       "alpha must be rescanned against the recreated file")
        XCTAssertEqual(renderedMatches(for: beta.id), [0],
                       "beta must be rescanned against the recreated file")
    }

    // MARK: - Bug B: progressive scan must not clobber concurrent live-tail appends

    func testMergeKeepsLiveTailAppendsDuringNonFinalEmit() {
        // existing = indexed matches [0,2] plus a live-tail append at index 5
        // (baseline = 4). A non-final emit covering indexed lines [0,2] must keep 5.
        let merged = LogViewModel.mergeScanPartialWithLiveTail(
            partial: [0, 2], existing: [0, 2, 5], liveTailBaseline: 4, isFinal: false
        )
        XCTAssertEqual(merged, [0, 2, 5])
    }

    func testMergeKeepsAppendsWhenPartialGrows() {
        // A later non-final emit scanned more indexed lines ([0,2,3]); the live-tail
        // append (5) must still be preserved and the result stays sorted.
        let merged = LogViewModel.mergeScanPartialWithLiveTail(
            partial: [0, 2, 3], existing: [0, 5], liveTailBaseline: 4, isFinal: false
        )
        XCTAssertEqual(merged, [0, 2, 3, 5])
    }

    func testMergeReturnsPartialVerbatimOnFinalEmit() {
        // The final emit already re-includes appended lines, so no tail preservation
        // (which would double-count them).
        let merged = LogViewModel.mergeScanPartialWithLiveTail(
            partial: [0, 2, 5], existing: [0, 2, 5], liveTailBaseline: 4, isFinal: true
        )
        XCTAssertEqual(merged, [0, 2, 5])
    }

    func testMergeIsNoOpWhenNoLiveTailAppends() {
        let merged = LogViewModel.mergeScanPartialWithLiveTail(
            partial: [0, 2], existing: [0, 2], liveTailBaseline: 4, isFinal: false
        )
        XCTAssertEqual(merged, [0, 2])
    }
}
