// Run on macOS after building park-engine for the host architecture.
// See docs/NEXT.md for the exact commands. No application data is opened.
import ParkEngineC
import Foundation

func checkLibrary() {
    var items = Array(repeating: ParkEngineRow(), count: 5)
    for index in items.indices {
        items[index].visited_ms = Int64(index * 20)
        items[index].has_history = 1
        items[index].has_chapter = 1
        items[index].medium = UInt8(PARK_MEDIA_COMIC)
    }
    items[0].favorite = 1
    items[0].live = 1
    items[1].hidden = 1
    items[2].downloaded = 1
    items[2].status = 3
    items[3].visited_ms = items[4].visited_ms
    items[4].damaged = 1
    var flags = Array(repeating: ParkEngineMatch(), count: items.count)
    var history = Array(repeating: 0, count: items.count)
    let result = park_engine_index(items, items.count, &flags, &history)
    precondition(result.history == 4 && result.resumable == 3)
    precondition(result.downloads == 1 && result.damaged == 1 && result.complete == 1)
    precondition(result.favorites == 1 && flags[0].favorite == 1 && flags[0].resumable == 0)
    precondition(Array(history.prefix(result.history)) == [3, 4, 2, 0])
}

func checkMedia() {
    var ends: [Int64] = [1280, 3200, 1600]
    precondition(park_engine_clock(&ends, 3) == 6080)
    for seek in 0...6080 {
        let position = park_engine_target(ends, 3, Int64(seek))
        precondition(park_engine_position(ends, 3, position.track, position.milliseconds) == seek)
    }
    precondition(park_engine_target(ends, 3, 1280).track == 1)
    precondition(park_engine_milliseconds(1.225) == 1225)
    precondition(park_engine_seconds(.infinity, 80) == -1)
    precondition(park_engine_resume_ms(123, 123, -1) == 0)
    precondition(park_engine_resume_ms(123, 50, 1234) == 1234)
    precondition(park_engine_progress(4, 8) == 0.5)
}

func checkReader() {
    let sizes = [0.75, 0.8, 0.77, 1.42]
    var rows = Array(repeating: ParkEngineSpread(), count: 8)
    precondition(park_engine_spreads(sizes, 4, 1, 1, 0, 0, &rows, 8) == 3)
    precondition(rows[0].second == -1 && rows[1].first == 1 && rows[1].second == 2)
    precondition(park_engine_spreads(sizes, 4, 0, 0, 1, 1, &rows, 8) == 5)
    precondition(rows[3].half == 2 && rows[4].half == 1)
    let n = 10_000
    var tree = Array(repeating: 510.0, count: n)
    precondition(park_engine_strip_build(&tree, n) == 1)
    let start = DispatchTime.now().uptimeNanoseconds
    for i in 0..<n {
        let h = Double(510 + i % 3)
        precondition(park_engine_strip_replace(&tree, n, i, h) == 1)
        let y = park_engine_strip_prefix(tree, n, i)
        precondition(park_engine_strip_visible(tree, n, 10, y, 320) == i)
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    precondition(park_engine_strip_prefix(tree, n, n) == 5_109_999)
    print("10,000 page changes, offsets and lookups in \(Double(elapsed) / 1e6) ms")
}

checkLibrary()
checkMedia()
checkReader()
print("Swift ↔ Rust ABI checks passed")
