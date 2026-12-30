"""Run deterministic Swift checks without a user library or running the app."""
from pathlib import Path
import tempfile
import subprocess

app = Path(__file__).resolve().parents[1] / "clients/apple/App"
reader = (app / "NovelScrollView.swift").read_text()
discovery = (app / "NextDiscovery.swift").read_text()
feed = (app / "ErokoFeed.swift").read_text()


def snippet(name, source=reader):
    start = source.index("struct " + name + " {")
    return source[start:source.index("\n}", start)+2]

swift = (app / "ErokoBudget.swift").read_text() + "\n" + snippet("NovelScrollStep") + "\n" + snippet("NovelScrollAnchorGate")
swift += "\n" + snippet("DiscoveryRefresh", discovery)
swift += """
struct SiteWork: Equatable { let id: String }
struct SiteWorkPage { let cursor: String?; let hasNext: Bool }
"""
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
with tempfile.TemporaryDirectory() as directory:
    script = Path(directory) / "models.swift"
    script.write_text(swift)
    subprocess.run(["xcrun", "swift", script], check=True)
