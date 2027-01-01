"""Run deterministic Swift checks without a user library or running the app."""
from pathlib import Path
import tempfile
import subprocess

app = Path(__file__).resolve().parents[1] / "clients/apple/App"
reader = (app / "NovelScrollView.swift").read_text()
discovery = (app / "NextDiscovery.swift").read_text()
feed = (app / "ErokoFeed.swift").read_text()
charts = (app / "ChartPage.swift").read_text()
options = (app.parent / "Sources/ParkCore/SiteBrowseOptions.swift").read_text()


def snippet(name, source=reader):
    start = source.index("struct " + name + " {")
    return source[start:source.index("\n}", start)+2]

swift = (app / "ErokoBudget.swift").read_text() + "\n" + snippet("NovelScrollStep") + "\n" + snippet("NovelScrollAnchorGate")
swift += "\n" + snippet("DiscoveryRefresh", discovery)
swift += "\n" + snippet("DiscoveryShelfMetrics", discovery)
swift += """
struct SiteWork: Equatable { let id: String }
struct SiteWorkPage {
    let cursor: String?
    let hasNext: Bool
    var items = [SiteWork]()
    var receivedCount = 0
}
public enum PluginOptionValue { case number(Decimal), text(String) }
enum SiteReadError: Error { case malformed }
"""
swift += options[options.index("public struct SiteCommonRule:"):options.index("public struct SiteFilterQuery:")]
swift += snippet("FilterNumberDraft", charts) + "\n" + snippet("RankingFeed", charts) + "\n"
swift += snippet("DiscoveryWindow", discovery)
swift += """
import Observation
struct ManualRead {}
struct WorkCardStatus {}
struct ProgressSession {
    func workCardStatuses(source: String, works: [String], includeHistory: Bool) async throws -> [String: WorkCardStatus] {
        Dictionary(uniqueKeysWithValues: works.map { ($0, WorkCardStatus()) })
    }
}
struct HomeFeedStart {
    let needsConfirmation: Bool
    let window: DiscoveryWindow
    let loadedAt: ContinuousClock.Instant?
}
"""
swift += feed[feed.index("@MainActor @Observable final class SiteFeedModel"):feed.index("@MainActor struct SourceResults:")]
swift += """
// Account for both 16 pt margins. Whole cards must fit during resizing as well.
func discoveryColumns(_ viewport: CGFloat, compact: Bool, aspect: CGFloat = 0.7, large: Bool = false) -> Int {
    let available = max(1, viewport - 32)
    let grid = DiscoveryShelfMetrics(available: available, aspect: aspect, compact: compact, accessibility: large)
    precondition(grid.columns >= 1 && grid.width > 0)
    let total = grid.width * CGFloat(grid.columns) + grid.spacing * CGFloat(grid.columns - 1)
    precondition(abs(total - available) < 0.001)
    return grid.columns
}
for mode in [false, true] {
    precondition(discoveryColumns(320, compact: mode) == 2)
    for width: CGFloat in [360, 375, 390, 393, 414] {
        precondition(discoveryColumns(width, compact: mode) == 3)
    }
    for width: CGFloat in [424, 430, 440] {
        precondition(discoveryColumns(width, compact: mode) == (mode ? 4 : 3))
        precondition(discoveryColumns(width, compact: mode, aspect: 1) == (mode ? 4 : 3))
        precondition(discoveryColumns(width, compact: mode, aspect: 1.78) == 2)
        precondition(discoveryColumns(width, compact: mode, large: true) == 2)
    }
    for width in stride(from: 0, through: 1400, by: 7) {
        _ = discoveryColumns(CGFloat(width), compact: mode)
    }
}
precondition(discoveryColumns(768, compact: true) > discoveryColumns(768, compact: false))
var shelf = DiscoveryWindow()
let firstPage = [SiteWork(id: "1"), SiteWork(id: "2")]
shelf.accept(firstPage, page: SiteWorkPage(cursor: "p", hasNext: true), replacing: true, emptyLimit: 3)
shelf.accept([SiteWork(id: "2"), SiteWork(id: "3")], page: SiteWorkPage(cursor: nil, hasNext: false), replacing: false, emptyLimit: 3)
precondition(shelf.firstPage.elementsEqual(firstPage) && shelf.works.count == 3)
let previous = shelf.firstPage
shelf.accept([SiteWork(id: "1")], page: SiteWorkPage(cursor: nil, hasNext: false), replacing: true, emptyLimit: 3)
precondition(!previous.elementsEqual(shelf.firstPage))
precondition(shelf.firstPage.count == 1)
shelf.remove("1")
precondition(shelf.firstPage.isEmpty)
var refresh = DiscoveryRefresh(revision: 3, visible: ["a", "b"])
refresh.catalog(true)
refresh.settle("a", revision: 2, result: .failed)
refresh.settle("b", revision: 3, result: .unchanged)
refresh.settle("b", revision: 3, result: .failed)
precondition(refresh.message == nil)
refresh.settle("a", revision: 3, result: .unchanged)
precondition(refresh.message == "已刷新，暂无变化")
for (first, second, message): (DiscoveryRefresh.Result, DiscoveryRefresh.Result, String) in [
    (.changed, .unchanged, "发现页已刷新"),
    (.failed, .changed, "部分站点未能刷新"),
    (.failed, .failed, "刷新失败，请重试"),
    (.cancelled, .unchanged, "已刷新，暂无变化"),
    (.cancelled, .cancelled, "站点列表已刷新")
] {
    var result = DiscoveryRefresh(revision: 5, visible: ["a", "b"])
    result.settle("a", revision: 5, result: first)
    result.settle("b", revision: 5, result: second)
    precondition(result.message == nil)
    result.catalog(true)
    precondition(result.message == message)
}
var directory = DiscoveryRefresh(revision: 6, visible: [])
directory.catalog(false)
precondition(directory.message == "刷新失败，请重试")
print("Discovery refresh checks passed")
var ranking = RankingFeed()
ranking.receive(SiteWorkPage(cursor: "p1", hasNext: true, items: firstPage, receivedCount: 3), replacing: true)
precondition(ranking.more && !ranking.paused && ranking.offset == 3 && ranking.entries.count == 2)
ranking.receive(SiteWorkPage(cursor: "p2", hasNext: true, items: firstPage, receivedCount: 2), replacing: false)
precondition(ranking.more && ranking.paused && ranking.offset == 5 && ranking.entries.count == 2)
ranking.receive(SiteWorkPage(cursor: "p2", hasNext: true, items: [], receivedCount: 0), replacing: false)
precondition(!ranking.more)
ranking.receive(SiteWorkPage(cursor: "p1", hasNext: true, items: firstPage, receivedCount: 2), replacing: true)
precondition(ranking.more && !ranking.paused && ranking.offset == 2 && ranking.page == 2)
let rule = try JSONDecoder().decode(SiteCommonRule.self, from: Data(#"{"range":true}"#.utf8))
let decimal = FilterNumberDraft.normalized(" ３,５ ", locale: Locale(identifier: "fr_FR"))
precondition(decimal == "3.5")
precondition(FilterNumberDraft.issue("duration", fields: ["min":decimal], rule: rule) == nil)
precondition(FilterNumberDraft.issue("score", fields: ["min":"-2"], rule: rule) == nil)
precondition(FilterNumberDraft.issue("likes", fields: ["min":decimal], rule: rule) == "请输入有效的整数")
precondition(FilterNumberDraft.issue("pages", fields: ["min":"-1"], rule: rule) == "请输入有效的非负数")
precondition(FilterNumberDraft.issue("duration", fields: ["min":"5", "max":"4"], rule: rule) == "最小值不能大于最大值")
precondition(FilterNumberDraft.issue("duration", fields: ["min":"??"], rule: rule) == "请输入有效的数字")
print("Chart pagination and filter checks passed")
@MainActor func checkSiteRefresh() async {
    let model = SiteFeedModel()
    let session = ProgressSession()
    let page = SiteWorkPage(cursor: "continue", hasNext: true)
    precondition(model.start(0))
    await model.commit(page, matches: firstPage, token: 0, session: session, source: "demo", incognito: false)
    model.finish(0)
    precondition(model.page == 2 && model.cursor == "continue" && !model.manualRefresh)
    model.request(.refresh)
    let refresh = model.ticket
    model.request(.refresh)
    model.request(.next)
    precondition(model.ticket == refresh && model.manualRefresh && model.page == 1 && model.cursor == nil)
    precondition(model.window.works == firstPage && model.badges.count == 2)
    let pull = Task { await model.waitForPull() }
    await Task.yield()
    model.problem = "offline"
    model.finish(refresh)
    await pull.value
    precondition(!model.loading && model.window.works == firstPage && model.window.cursor == "continue")
    model.request(.retry)
    precondition(model.manualRefresh && model.page == 1 && model.cursor == nil)
    let retry = model.ticket
    await model.commit(page, matches: [], token: refresh, session: session, source: "demo", incognito: false)
    model.finish(refresh)
    precondition(model.loading && model.window.works == firstPage)
    let replacement = [SiteWork(id: "new")]
    await model.commit(page, matches: replacement, token: retry, session: session, source: "demo", incognito: false)
    model.finish(retry)
    precondition(!model.manualRefresh && model.window.works == replacement && model.badges.count == 1)
    model.request(.next)
    precondition(model.page == 2 && model.cursor == "continue" && !model.manualRefresh)
    model.stop()
    model.request(.refresh)
    let stale = model.ticket
    model.request(.reset)
    await model.commit(page, matches: firstPage, token: stale, session: session, source: "demo", incognito: false)
    precondition(model.window.works.isEmpty && model.page == 1 && !model.manualRefresh)
    let snapshot = HomeFeedStart(needsConfirmation: false, window: shelf, loadedAt: nil)
    _ = await model.adopt(snapshot, token: model.ticket, session: session, source: "demo", incognito: true)
    precondition(!model.manualRefresh && model.page == 1)
    print("Site refresh and retry checks passed")
}
await checkSiteRefresh()
for hz in [30, 60, 120] {
    var clock = NovelScrollStep()
    var position: CGFloat = 0
    var reports = 0
    for i in 0...hz*10 {
        let tick = clock.tick(now: Double(i) / Double(hz), speed: 72)
        position += tick.0
        reports += tick.1 ? 1 : 0
    }
    precondition(abs(position - 720) < 0.01)
    precondition((20...22).contains(reports))
    precondition(clock.tick(now: 300, speed: 72).0 == 0)
    precondition(clock.tick(now: .infinity, speed: 72).0 == 0)
    precondition(clock.tick(now: 301, speed: .nan).0 == 0)
    print("Simulated", hz, "Hz", Int(position.rounded()), "pt", reports, "reports")
}
var gate = NovelScrollAnchorGate()
precondition(gate.shouldSeek(100, reflow: true))
precondition(!gate.report(100))
precondition(gate.report(200) && gate.report(221))
precondition(!gate.shouldSeek(200, reflow: false))
precondition(!gate.shouldSeek(221, reflow: false))
precondition(gate.shouldSeek(150, reflow: false))
precondition(gate.shouldSeek(150, reflow: true))
precondition(ErokoBudget.pixels(size: CGSize(width: 0, height: 0), scale: 3, limit: 640) == 0)
precondition(ErokoBudget.pixels(size: CGSize(width: 100, height: 140), scale: 3, limit: 640) == 440)
precondition(ErokoBudget.pixels(size: CGSize(width: 1024, height: 1024), scale: 3, limit: 640) == 640)
precondition((24 << 20 ... 96 << 20).contains(ErokoBudget.artworkBytes))
print("Anchor and artwork budget checks passed")
"""
novel = (app / "NovelReader.swift").read_text()
preferences = (app.parent / "Sources/ParkCore/ProgressSession.swift").read_text()
swift += "\nimport CoreText\n"
swift += preferences[preferences.index("public struct NovelPreferences:"):preferences.index("public enum NovelStyleChange:")]
# The pagination probe runs on macOS. Keep the app's bidi and layout logic
# while providing a Core Text face in place of the iOS-only UIFont lookup.
swift += reader[reader.index("enum NovelTypography {"):reader.index("@MainActor static func uiFont")]
swift += r"""
  static func ctFont(family: String, size: CGFloat, bold: Bool, cjk: Bool, traditional: Bool) -> CTFont {
    CTFontCreateWithName("Helvetica" as CFString, size, nil)
  }
}
precondition(NovelTypography.baseWritingDirection(for: "123 — العربية") == .rightToLeft)
precondition(NovelTypography.baseWritingDirection(for: "… 42 中文 العربية") == .leftToRight)
precondition(NovelTypography.baseWritingDirection(for: "🙏 42") == .leftToRight)
"""
swift += "private " + snippet("NovelPage", novel) + "\n"
swift += novel[novel.index("private struct NovelSpread {"):novel.index("@MainActor struct ReaderChapterDirectory")]
swift += r"""
@MainActor private func verifyNovelLayout() throws {
    let text = String(repeating: "中文 ABC 🙏🏾 العربية. A test paragraph with a line break.\n", count: 320) as NSString
    let style = try JSONDecoder().decode(NovelPreferences.self, from: Data("{}".utf8))
    let cache = NovelPageCache()
    let box = CGSize(width: 276, height: 530)
    for columns in [1, 2] {
        for font: CGFloat in [12, 24, 42] {
            var cursor = 0
            while cursor < text.length {
                let page = cache.current(text, cursor: cursor, box: box, font: font, style: style, columns: columns)
                precondition(page.start == cursor && page.next > cursor && page.next <= text.length)
                precondition(page.pages.count == columns || page.next == text.length)
                precondition(page.content == text.substring(with: NSRange(location: cursor, length: page.next - cursor)))
                let previous = cache.previous(text, cursor: page.next, box: box, font: font, style: style, columns: columns)
                precondition(previous == cursor)
                cursor = page.next
            }
        }
    }
    print("Novel single and facing pages, UTF-16 offsets and reverse turns passed")
}
try await verifyNovelLayout()
"""
with tempfile.TemporaryDirectory() as directory:
    script = Path(directory) / "models.swift"
    script.write_text(swift)
    subprocess.run(["xcrun", "swift", script], check=True)
