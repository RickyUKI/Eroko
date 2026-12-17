"""Run deterministic Swift checks without a user library or running the app."""
from pathlib import Path
import tempfile
import subprocess

app = Path(__file__).resolve().parents[1] / "clients/apple/App"
reader = (app / "NovelScrollView.swift").read_text()
def snippet(name):
    start = reader.index("struct " + name + " {")
    return reader[start:reader.index("\n}", start)+2]

swift = (app / "ErokoBudget.swift").read_text() + "\n" + snippet("NovelScrollStep") + "\n" + snippet("NovelScrollAnchorGate")
swift += """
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
