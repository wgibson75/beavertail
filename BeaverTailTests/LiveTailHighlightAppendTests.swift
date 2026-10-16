//
//  LiveTailHighlightAppendTests.swift
//  BeaverTailTests
//
//  Reproduction for the reported bug: while Following a log with MORE THAN ONE
//  highlight filter, newly-tailed lines don't get every filter's colour applied
//  until the affected filter is toggled off/on (which forces a full rescan).
//
//  The live-tail incremental path (`appendHighlightsForLiveTail`) appends new
//  matches into `highlightMatches` by the POSITION of each rule in
//  `activeHighlightRules`, while the renderer reads them back by RULE ID via
//  `activeRuleIDs.firstIndex(of:)`. These tests assert the appended matches land
//  in the slot the renderer will actually read for each rule.
//

import XCTest
@testable import BeaverTail

@MainActor
final class LiveTailHighlightAppendTests: XCTestCase {

    private var defaultsSnapshot: [String: Any?] = [:]
    private var viewModel: LogViewModel!
    private var tempURLs: [URL] = []
    private var tabID: UUID!

    // Lines 0,2 contain "alpha"; lines 1,3 contain "beta".
    private let initialLines = ["alpha 1", "beta 1", "alpha 2", "beta 2"]

    override func setUp() {
        super.setUp()
        defaultsSnapshot = PersistedDefaults.clear()
        viewModel = LogViewModel()

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("livetail-hl-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: url.path, contents: Data("seed\n".utf8))
        tempURLs.append(url)

        var tab = LogTab(name: "tail", fileURL: url, content: LogContent.fromLines(initialLines))
        tab.isCurrentlyStreaming = false
        tabID = tab.id
        viewModel.openTabs = [tab]
        viewModel.selectedTabID = tab.id
        viewModel.stopLiveTailing()
    }

    override func tearDown() {
        viewModel.stopLiveTailing()
        viewModel = nil
        for url in tempURLs { try? FileManager.default.removeItem(at: url) }
        tempURLs = []
        PersistedDefaults.restore(defaultsSnapshot)
        super.tearDown()
    }

    private var tab: LogTab { viewModel.openTabs.first { $0.id == tabID }! }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @escaping () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let exp = expectation(description: "condition met")
        func poll() {
            if condition() { exp.fulfill(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
        wait(for: [exp], timeout: timeout)
    }

    /// Resolves the matches the renderer would use for `ruleID`, exactly as the
    /// AppKit row renderer does (`activeRuleIDs.firstIndex(of:)` → highlightMatches).
    private func renderedMatches(for ruleID: UUID) -> [Int]? {
        let t = tab
        guard let idx = t.activeRuleIDs.firstIndex(of: ruleID), idx < t.highlightMatches.count else {
            return nil
        }
        return t.highlightMatches[idx]
    }

    func testLiveTailAppendColoursNewLinesForEveryFilter() {
        let alpha = HighlightRule(pattern: "alpha", foregroundColorHex: "#FF0000",
                                  backgroundColorHex: "#FFFFFF", isEnabled: true)
        let beta = HighlightRule(pattern: "beta", foregroundColorHex: "#00FF00",
                                 backgroundColorHex: "#FFFFFF", isEnabled: true)
        viewModel.highlightRules = [alpha, beta]

        // Wait for the initial full scan to populate both rules.
        waitUntil {
            self.renderedMatches(for: alpha.id) == [0, 2]
                && self.renderedMatches(for: beta.id) == [1, 3]
        }

        // Simulate a live-tail append (Follow) of new lines matching BOTH filters.
        viewModel.handleLiveTailAppend(["alpha 3", "beta 3"], tabID: tabID)

        XCTAssertEqual(renderedMatches(for: alpha.id), [0, 2, 4],
                       "New 'alpha' line (index 4) must be coloured by the alpha filter")
        XCTAssertEqual(renderedMatches(for: beta.id), [1, 3, 5],
                       "New 'beta' line (index 5) must be coloured by the beta filter")
    }

    /// The order-robustness case: the renderer maps by rule ID, so the append must
    /// too. Build a tab whose stored `activeRuleIDs`/`highlightMatches` are in the
    /// OPPOSITE order to `activeHighlightRules` and confirm the append still lands
    /// each rule's new match in the slot the renderer reads.
    func testLiveTailAppendIsRobustToRuleOrderMismatch() {
        let alpha = HighlightRule(pattern: "alpha", foregroundColorHex: "#FF0000",
                                  backgroundColorHex: "#FFFFFF", isEnabled: true)
        let beta = HighlightRule(pattern: "beta", foregroundColorHex: "#00FF00",
                                 backgroundColorHex: "#FFFFFF", isEnabled: true)
        viewModel.highlightRules = [alpha, beta]
        waitUntil {
            self.renderedMatches(for: alpha.id) == [0, 2]
                && self.renderedMatches(for: beta.id) == [1, 3]
        }

        // Force a stored order that is the reverse of activeHighlightRules order,
        // keeping each rule's matches with its own ID (as a cache-reuse path could).
        guard let i = viewModel.openTabs.firstIndex(where: { $0.id == tabID }) else {
            return XCTFail("tab missing")
        }
        viewModel.openTabs[i].activeRuleIDs = [beta.id, alpha.id]
        viewModel.openTabs[i].highlightMatches = [[1, 3], [0, 2]]

        viewModel.appendHighlightsForLiveTail(with: ["alpha 3", "beta 3"], startingAt: 4)

        XCTAssertEqual(renderedMatches(for: alpha.id), [0, 2, 4],
                       "alpha's new match must land in alpha's slot regardless of order")
        XCTAssertEqual(renderedMatches(for: beta.id), [1, 3, 5],
                       "beta's new match must land in beta's slot regardless of order")
    }
}
