import AVFoundation
import CoreText
import ParkCore
import SwiftUI
import UIKit

private struct ChapterMatch: Identifiable, Sendable {
  let id: Int
  let excerpt: String

  nonisolated static func find(_ query: String, in body: NSString) -> [ChapterMatch] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return [] }
    var offset = 0
    var found: [ChapterMatch] = []
    while offset < body.length && found.count < 500 && !Task.isCancelled {
      let range = body.range(of: term, options: [.literal, .caseInsensitive],
                             range: NSRange(location: offset, length: body.length - offset))
      guard range.location != NSNotFound, range.length > 0 else { break }
      let start = max(0, range.location - 20)
      let end = min(body.length, NSMaxRange(range) + 28)
      let excerpt = body.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end-start))
      found.append(ChapterMatch(id: range.location, excerpt: body.substring(with: excerpt)))
      offset = NSMaxRange(range)
    }
    return found
  }
}

/// 断行和绘制使用相同的字体、宽度及 Core Text 行；字号或窗口改变时从原文锚点重新排版。
private struct NovelPage {
  let lines: [CTLine]
  let ys:[CGFloat]
  let indents:[CGFloat]
  let next: Int
  let content: String
  let lineHeight: CGFloat
  let ascent: CGFloat
  let baseRTL: Bool

  @MainActor init(text: NSString, cursor: Int, box: CGSize, fontSize: CGFloat, style: NovelPreferences?,
                  cjk: Bool = false, traditional: Bool = false,
                  writingDirection: NovelTypography.ScriptDirection = .leftToRight, backwards: Bool = false) {
    let font = NovelTypography.ctFont(family: style?.novelFont ?? "serif", size: fontSize,
                                      bold: style?.novelBold == true, cjk: cjk, traditional: traditional)
    baseRTL = writingDirection == .rightToLeft
    ascent = CTFontGetAscent(font)
    lineHeight = max(fontSize * CGFloat(min(2.8,max(1.2,style?.novelLineHeight ?? 1.5))), ascent + CTFontGetDescent(font) + CTFontGetLeading(font))
    let width = max(1, box.width)
    let height=max(lineHeight,box.height)
    let gap=CGFloat(min(36,max(0,style?.novelParagraphGap ?? 12)))
    var start = backwards ? max(0, cursor - 16000) : cursor
    var end = backwards ? cursor : min(text.length, cursor + 16000)
    func isLow(_ index: Int) -> Bool {
      index < text.length && (0xdc00...0xdfff).contains(text.character(at: index))
    }
    if isLow(start) { start = max(0, start - 1) }
    if isLow(end) { end -= 1 }
    let section = text.substring(with: NSRange(location: start, length: end - start))
    var dir: CTWritingDirection = baseRTL ? .rightToLeft : .leftToRight
    let paragraphStyle = withUnsafeBytes(of: &dir) { ptr in
      var setting = CTParagraphStyleSetting(
        spec: .baseWritingDirection,
        valueSize: MemoryLayout<CTWritingDirection>.size,
        value: ptr.baseAddress!
      )
      return CTParagraphStyleCreate(&setting, 1)
    }
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
      NSAttributedString.Key(kCTKernAttributeName as String): min(4,max(0,style?.novelLetterSpacing ?? 0)),
      NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
    ]
    let setter = CTTypesetterCreateWithAttributedString(
      NSAttributedString(string: section, attributes: attributes) as CFAttributedString)
    var drawn: [CTLine] = []
    var starts: [Int] = []
    var positions:[CGFloat]=[], shifts:[CGFloat]=[], newParagraph:[Bool]=[]
    var used:CGFloat=0
    var index = 0
    while index < end - start {
      let absolute=start+index
      let paragraph=absolute==0 || [10,13,0x2028,0x2029].contains(Int(text.character(at:absolute-1)))
      let indent:CGFloat=paragraph && (style?.novelIndent ?? true) ? min(width/3,fontSize*2):0
      let usable=max(1,width-indent)
      let y=used+(paragraph && !starts.isEmpty ? gap:0)
      if !backwards && !starts.isEmpty && y+lineHeight>height{break}
      let count = CTTypesetterSuggestLineBreak(setter, index, Double(usable))
      let length = count > 0 ? count : (isLow(start + index + 1) ? 2 : 1)
      starts.append(start + index)
      newParagraph.append(paragraph)
      used=y+lineHeight
      if !backwards {
        positions.append(y);shifts.append(indent)
        let line = CTTypesetterCreateLine(setter, CFRange(location: index, length: length))
        let stop = start + index + length
        let midParagraph = stop < text.length && text.character(at: stop-1) != 10 && text.character(at: stop) != 10
        drawn.append(style?.novelJustify == true && midParagraph
          ? CTLineCreateJustifiedLine(line, 1, Double(usable)) ?? line : line)
      }
      index += length
    }
    var first=max(0,starts.count-1),taken=lineHeight
    if backwards {while first>0 {
      let more=lineHeight+(newParagraph[first] ? gap:0)
      guard taken+more<=height else{break};taken+=more;first-=1
    }}
    next = backwards ? (starts.isEmpty ? start:starts[first]) : start+index
    content = backwards ? "" : text.substring(with: NSRange(location: start, length: index))
    lines = drawn
    ys=positions;indents=shifts
  }
}

@MainActor @Observable
private final class NovelSpeech: NSObject, PlaybackOwner,
  AVSpeechSynthesizerDelegate
{
  @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
  @ObservationIgnored private var current: AVSpeechUtterance?
  @ObservationIgnored private var source: NSString?
  @ObservationIgnored private var base = 0
  @ObservationIgnored private var end = 0
  @ObservationIgnored private var rate: Float = 0.5
  @ObservationIgnored private var follow: ((Int32) -> Void)?
  @ObservationIgnored private var lastFollow = Date.distantPast
  private(set) var active = false
  private(set) var paused = false

  func togglePause() {
    guard active else { return }
    if paused {
      if synthesizer.continueSpeaking() { paused = false }
    } else if synthesizer.pauseSpeaking(at: .immediate) {
      paused = true
    }
  }

  override init() {
    super.init()
    synthesizer.delegate = self
      synthesizer.usesApplicationAudioSession = true
  }
  func speak(_ text: NSString, from: Int, speed: Double, follow: @escaping (Int32) -> Void) throws {
    stop()
    guard from >= 0, from < text.length else { return }
    try PlaybackFocus.shared.claim(self, spoken: true)
    active = true
    source=text;end=from;rate=Float(min(0.8,max(0.2,speed)));self.follow=follow;lastFollow = .distantPast
    next()
  }
  private func next() {
    guard let source,end < source.length else { interrupt();return }
    let range=source.rangeOfComposedCharacterSequences(for:NSRange(location:end,length:min(1800,source.length-end)))
    base=range.location;end=NSMaxRange(range)
    let utterance = AVSpeechUtterance(string: source.substring(with:range))
    utterance.rate=rate
    current = utterance
    synthesizer.speak(utterance)
  }
  func stop() { interrupt() }
  func interrupt() {
    if active { active = false }
    if paused { paused = false }
    current = nil
    source=nil;follow=nil
    synthesizer.stopSpeaking(at: .immediate)
    PlaybackFocus.shared.release(self)
  }
  nonisolated func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
  ) {
    let token = ObjectIdentifier(utterance)
    Task { @MainActor [weak self] in
      guard let self,self.current.map(ObjectIdentifier.init) == token else{return}
      self.follow?(Int32(clamping:self.end));self.next()
    }
  }
  nonisolated func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance
  ) {
    let token = ObjectIdentifier(utterance)
    Task { @MainActor [weak self] in
      guard let self, self.current.map(ObjectIdentifier.init) == token else { return }
      self.interrupt()
    }
  }
  nonisolated func speechSynthesizer(_ synthesizer:AVSpeechSynthesizer,willSpeakRangeOfSpeechString range:NSRange,utterance:AVSpeechUtterance) {
    let token = ObjectIdentifier(utterance)
    Task{@MainActor [weak self] in
      guard let self,self.current.map(ObjectIdentifier.init) == token,range.location != NSNotFound,range.location >= 0,
            range.location <= self.end-self.base,Date().timeIntervalSince(self.lastFollow)>=0.65 else{return}
      self.lastFollow=Date();self.follow?(Int32(clamping:self.base+range.location))
    }
  }
}

private enum NovelFailure {
  case load
  case mode(NovelTextMode)
  case font(Double)
  case style(NovelStyleChange)
  case page(Int32, Int32?)
  case speech

  var message: String {
    switch self {
    case .load, .mode: return "加载失败"
    case .font, .style, .page: return "保存失败，请重试"
    case .speech: return "媒体播放失败"
    }
  }
}

struct NovelReaderAnchor {
  let key: ChapterKey
  let offset: Int32
}

enum NovelRatioAnchor {
  static func offset(percent:Double, original:NSString)->Int32 {
    guard percent.isFinite,original.length>0 else{return 0}
    let clipped=min(100,max(0,percent))
    var index=min(original.length,Int((Double(original.length)*clipped/100).rounded()))
    if index>0 && index<original.length && (0xdc00...0xdfff).contains(original.character(at:index)){index-=1}
    return Int32(clamping:index)
  }
}

private enum NovelNotePanel: String, Identifiable {
  case list, bookmark, selection
  var id: Self { self }
}

@MainActor private struct ChapterSearch: View {
  let text: String
  let tr: (String) -> String
  let close: () -> Void
  let select: (Int) -> Void
  @State private var query = ""
  @State private var results: [ChapterMatch] = []
  @FocusState private var searchFocused: Bool
  @State private var completed: Request?
  private struct Request: Equatable {
    let query: String
    let text: String
  }

  var body: some View {
    let request = Request(query: query, text: text)
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: tr("取消"), title: tr("本章搜索"), back: close)
        .keyboardShortcut(.cancelAction)
      ParkSearchField(title: tr("搜索正文"), text: $query, clearTitle: tr("清除"), submit: {})
        .focused($searchFocused).onAppear { searchFocused = true }
        .padding(.horizontal, ParkGap.page)
      if !query.isEmpty && completed == request && results.isEmpty {
        ParkEmptyState(icon: "magnifyingglass", title: tr("没有结果"))
      }
      List(completed == request ? results : []) { hit in
        Button {
          select(hit.id)
        } label: {
          HStack(spacing: 12) {
            Text(hit.excerpt).lineSpacing(4).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
          }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).parkListRow(.regular)
      }.parkInsetList()
    }.nextCanvas()
    .task(id: request) {
      guard !request.query.isEmpty else {
        completed = nil
        results = []
        return
      }
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      let search = Task.detached(priority: .userInitiated) {
        ChapterMatch.find(request.query, in: request.text as NSString)
      }
      let hits = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
      guard !Task.isCancelled else { return }
      results = hits
      completed = request
    }
  }
}

private struct NovelSpread {
  let start: Int
  let pages: [NovelPage]
  var next: Int { pages.last?.next ?? start }
  var content: String { pages.map(\.content).joined() }
}

// Keep one visible spread on the main actor. A replacement presentation installs
// a new immutable NSString. Control visibility and speech ticks reuse CTLines.
@MainActor private final class NovelPageCache {
  private struct Layout: Equatable {
    let columns: Int
    let box: CGSize
    let fontSize: CGFloat
    let face: String?
    let bold, indent, justify: Bool?
    let spacing, lineHeight, paragraphGap: Double?
    let cjk, traditional: Bool
    let fontRevision: Int
    let writingDirection: NovelTypography.ScriptDirection
  }
  private var last: (text: NSString, layout: Layout, cursor: Int, spread: NovelSpread)?
  // Paragraph gaps and line breaks are not symmetric when measured backwards.
  // Keep only offsets for recent turns so Previous returns to the exact page.
  private var starts = [(start: Int, end: Int)]()

  func current(_ text: NSString, cursor: Int, box: CGSize, font: CGFloat,
               style: NovelPreferences?, columns: Int = 1,
               cjk: Bool = false, traditional: Bool = false, fontRevision: Int = 0,
               writingDirection: NovelTypography.ScriptDirection = .leftToRight) -> NovelSpread {
    let layout = Layout(columns: columns, box: box, fontSize: font, face: style?.novelFont,
                        bold: style?.novelBold, indent: style?.novelIndent, justify: style?.novelJustify,
                        spacing: style?.novelLetterSpacing, lineHeight: style?.novelLineHeight,
                        paragraphGap: style?.novelParagraphGap, cjk: cjk, traditional: traditional,
                        fontRevision: fontRevision, writingDirection: writingDirection)
    if let last, last.text === text, last.layout == layout {
      if last.cursor == cursor { return last.spread }
    } else {
      starts.removeAll(keepingCapacity: true)
    }
    let start = cursor == text.length
      ? previous(text, cursor: cursor, box: box, font: font, style: style, columns: columns,
                 cjk: cjk, traditional: traditional, writingDirection: writingDirection)
      : cursor
    var pages = [NovelPage(text: text, cursor: start, box: box, fontSize: font, style: style,
                           cjk: cjk, traditional: traditional, writingDirection: writingDirection)]
    if columns == 2, pages[0].next < text.length {
      pages.append(NovelPage(text: text, cursor: pages[0].next, box: box, fontSize: font, style: style,
                             cjk: cjk, traditional: traditional, writingDirection: writingDirection))
    }
    let spread = NovelSpread(start: start, pages: pages)
    if spread.next > start {
      starts.append((start, spread.next))
      if starts.count > 64 { starts.removeFirst() }
    }
    last = (text, layout, cursor, spread)
    return spread
  }

  func previous(_ text: NSString, cursor: Int, box: CGSize, font: CGFloat,
                style: NovelPreferences?, columns: Int,
                cjk: Bool = false, traditional: Bool = false,
                writingDirection: NovelTypography.ScriptDirection = .leftToRight) -> Int {
    if let hit = starts.last(where: { $0.end == cursor }) { return hit.start }
    var position = cursor
    for _ in 0..<columns where position > 0 {
      position = NovelPage(text: text, cursor: position, box: box, fontSize: font,
                           style: style, cjk: cjk, traditional: traditional,
                           writingDirection: writingDirection, backwards: true).next
    }
    return position
  }
}

@MainActor struct ReaderChapterDirectory: View {
  let chapters: [OfflineChapter]
  let currentID: String
  let tr: (String) -> String
  let close: () -> Void
  let goToChapter: (String) -> Void
  @Environment(\.colorScheme) private var colors
  @State private var chapterFilter = ""
  @State private var descending = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ParkTitleBar(backTitle: tr("取消"), title: tr("章节目录"), back: close)
        .keyboardShortcut(.cancelAction)
      HStack(spacing: 10) {
        ParkSearchField(title: tr("搜索章节"), text: $chapterFilter, clearTitle: tr("清除"), submit: {})
        Button { descending.toggle() } label: {
          ParkControlIcon(symbol: descending ? "arrow.down" : "arrow.up")
        }.parkRoundButton().accessibilityLabel(Text(tr("倒序"))).accessibilityAddTraits(descending ? .isSelected : [])
      }.padding(.horizontal, ParkGap.page)
      let matches = chapters.filter { chapterFilter.isEmpty || $0.title.localizedCaseInsensitiveContains(chapterFilter) }
      if matches.isEmpty { ParkEmptyState(icon: "magnifyingglass", title: tr("没有结果")) }
      ScrollViewReader { proxy in
        List(descending ? Array(matches.reversed()) : matches, id: \.id) { chapter in
          let current = chapter.id == currentID
          Button { goToChapter(chapter.id) } label: {
            HStack(spacing: 12) {
              Image(systemName: current ? "book.fill" : "doc.text").frame(width: 24)
                .foregroundStyle(current ? NextTheme.tint(colors) : Color.secondary)
              Text(chapter.title).font(.body.weight(current ? .bold : .regular))
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
              if current { Image(systemName: "checkmark.circle.fill").foregroundStyle(NextTheme.tint(colors)) }
            }.frame(minHeight: 44).contentShape(Rectangle())
          }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(current ? .isSelected : []).id(chapter.id)
        }.parkInsetList().onAppear { proxy.scrollTo(currentID, anchor: .center) }
      }
    }.nextCanvas()
  }
}

/// Updating preferences writes to disk. Commit one value per drag.
private struct NovelLightSlider: View {
  let title: String
  let value: Double
  let limit: Double
  let save: (Double) -> Void
  @State private var preview: Double?

  var body: some View {
    VStack(spacing: 4) {
      LabeledContent(title, value: (preview ?? value).formatted(.percent.precision(.fractionLength(0))))
      Slider(value: Binding(get: { preview ?? value }, set: { preview = $0 }), in: 0...limit, step: 0.05) {
        Text(title)
      } onEditingChanged: { dragging in
        if !dragging, let preview { save(min(limit, preview)); self.preview = nil }
      }.labelsHidden()
       .accessibilityValue(Text(preview ?? value, format: .percent.precision(.fractionLength(0))))
       .accessibilityAdjustableAction { direction in
         switch direction {
         case .increment: save(min(limit, value + 0.05))
         case .decrement: save(max(0, value - 0.05))
         @unknown default: break
         }
       }
    }
  }
}

@MainActor struct NovelReader: View {
  let session: ProgressSession
  let key: ChapterKey
  let work: LibraryWork
  let incognito: Bool
  let locale: String
  let showBack: Bool
  let tr: (String) -> String
  let back: () -> Void
  var library: SourceLibrary? = nil
  var changeChapter: ((ChapterKey) -> Void)?
  @Binding var navigationAnchor: NovelReaderAnchor?
  @State private var showingDirectory = false
  @State private var showingAppearance = false
  @State private var selectedText: NSRange?
  @State private var scrollCommands = NovelScrollCommands()
  @State private var document: NovelDocument?
  @State private var view: NovelPresentation?
  @State private var text: NSString = ""
  @State private var sourcePosition: Int32 = 0
  @State private var cursor: Int32 = 0
  @State private var updated: Int64 = 0
  @State private var mode: NovelTextMode = .original
  @State private var fontSize = 22.0
  @State private var style: NovelPreferences?
  @State private var viewport: CGSize = .zero
  @State private var pageColumns = 1
  @ScaledMetric(relativeTo: .body) private var fontScale: CGFloat = 1
  @State private var searchingChapter = false
  @State private var controls = true
  @State private var autoScroll = false
  @State private var pendingScroll:Int32?
  @State private var orientationDenied=false
  @State private var brightnessScreen: UIScreen?
  @State private var textHasCJK = false
  @State private var textDirection: NovelTypography.ScriptDirection = .leftToRight
  @Environment(\.layoutDirection) private var direction
  @State private var seeking = false
  @State private var percent = 0.0
  @State private var pageCache = NovelPageCache()
  @State private var notePanel: NovelNotePanel?
  @State private var error: NovelFailure?
  @State private var retry = 0
  @State private var pending: Task<Void, Never>?
  @State private var speech = NovelSpeech()
  @State private var display = ReaderDisplayActivity()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colors
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured

  private var title: String {
    work.chapters.first(where: { $0.id == key.chapterId })?.title ?? work.title
  }
  private var chapterIndex: Int? { work.chapters.firstIndex { $0.id == key.chapterId } }
  private var readingPalette: (CGColor, CGColor) { palette(for: style?.novelTheme ?? "paper") }

  private func palette(for theme: String) -> (CGColor, CGColor) {
    func rgb(_ code:Int)->CGColor {CGColor(srgbRed:CGFloat((code>>16)&255)/255,green:CGFloat((code>>8)&255)/255,blue:CGFloat(code&255)/255,alpha:1)}
    switch theme {
    case "white":return(rgb(0xffffff),rgb(0x252525))
    case "green":return(rgb(0xcce2cb),rgb(0x243429))
    case "dark":return(rgb(0x191919),rgb(0xbcb7ad))
    case "system":return(CGColor(gray:colors == .dark ? 0:1,alpha:1),CGColor(gray:colors == .dark ? 1:0,alpha:1))
    default:return(rgb(0xf2e8d3),rgb(0x3e352b))
    }
  }

  private func goToChapter(_ id: String) {
    showingDirectory = false
    guard id != key.chapterId, pending == nil else { return }
    changeChapter?(ChapterKey(source: key.source, workId: key.workId, chapterId: id))
  }

  private var holdingDisplay: Bool { style?.novelKeepScreenOn != false && view != nil && phase == .active && !obscured }
  private var modes: [(NovelTextMode, String)] {
    [(.original, "显示原文"), (.translated, "显示译文"), (.bilingual, "双语对照")]
  }

  var body: some View {
    readerLifecycle
      .sheet(isPresented:$seeking){ progressSheet }
      .sheet(isPresented: $showingDirectory) {
        ReaderChapterDirectory(chapters: work.chapters, currentID: key.chapterId, tr: tr,
                               close: { showingDirectory = false }, goToChapter: goToChapter)
      }
      .sheet(isPresented: $showingAppearance) { appearanceSheet }
      .sheet(isPresented:$searchingChapter){ searchSheet }
      .sheet(item: $notePanel, onDismiss: { selectedText = nil }) { panel in notesSheet(panel) }
  }
  private var scrolling: Bool { (style?.novelMode ?? "scroll") == "scroll" }
  private var modalVisible: Bool {
    notePanel != nil || showingDirectory || searchingChapter || seeking || showingAppearance
  }

  // Neither the controls nor a transient error participates in pagination.
  // All coordinates here are local to the safe reading area.
  private var readerContent: some View {
    GeometryReader { proxy in
      let layout = ComicViewport(size: proxy.size, fold: DisplayFold.read(in: proxy))
      let pane = layout.singlePane ?? CGRect(origin: .zero, size: proxy.size)
      let columns = scrolling ? nil : layout.bookColumns(in: proxy.size)
      let toolbar = layout.lowerPane ?? pane
      let margin = CGFloat(min(48, max(8, style?.novelMargin ?? 16)))
      let paper = columns.map { $0[0].union($0[1]) } ?? pane
      let width = max(1, (columns?.first?.width ?? pane.width) - 2 * margin)
      let height = max(1, paper.height - 12)
      let box = CGSize(width: width, height: height)
      ZStack {
        if let view {
          let font = CGFloat(fontSize) * fontScale
          Group {
            if scrolling {
              scrolledPages(view, font: font, width: width)
            } else {
              pagedPages(font: font, box: box, columns: columns?.count ?? 1, totalWidth: paper.width - 2 * margin)
            }
          }
          .frame(width: max(1, paper.width - 2 * margin), height: height)
          .position(x: paper.midX, y: paper.midY)
          .onChange(of: box, initial: true) { _, value in viewport = value }
          .onChange(of: columns?.count ?? 1, initial: true) { _, value in pageColumns = value }
          .background { readerKeyboard }
          if layout.lowerPane != nil {
            Color.clear.frame(width: toolbar.width, height: toolbar.height)
              .contentShape(Rectangle()).onTapGesture { controls.toggle() }
              .gesture(turnGesture).accessibilityHidden(true)
              .position(x: toolbar.midX, y: toolbar.midY)
          }
          readerFooter(tabletop: layout.lowerPane != nil)
            .frame(width: toolbar.width, height: toolbar.height, alignment: .bottom)
            .position(x: toolbar.midX, y: toolbar.midY)
        } else if error == nil {
          ProgressView().position(x: pane.midX, y: pane.midY)
        }
        VStack(spacing: 6) {
          readerHeader
          if controls && orientationDenied {
            Text(tr("当前窗口的方向由系统管理")).font(.caption).padding(8).parkGlass()
          }
          readerFailure
        }
        .padding(.horizontal, 10).padding(.top, 6)
        .frame(width: pane.width, height: pane.height, alignment: .top)
        .position(x: pane.midX, y: pane.midY)
      }
    }
  }

  @ViewBuilder private func readerFooter(tabletop: Bool) -> some View {
    VStack(spacing: 6) {
      if speech.active || autoScroll {
        HStack(spacing: 10) {
          if speech.active {
            Button(action: speech.togglePause) {
              ParkControlIcon(symbol: speech.paused ? "play.fill" : "pause.fill")
            }.accessibilityLabel(tr(speech.paused ? "继续" : "暂停"))
          }
          Button {
            autoScroll = false
            speech.stop()
          } label: {
            Label(tr(autoScroll ? "停止自动滚动" : "停止朗读"), systemImage: "stop.fill")
              .font(.subheadline).frame(minHeight: 44)
          }
        }.buttonStyle(.plain).padding(.horizontal, 12).parkGlass()
      }
      if controls && (!scrolling || tabletop) { pageButtons }
      readerProgress
    }
    .padding(.horizontal, 12).padding(.bottom, 6)
  }

  @ViewBuilder private var readerKeyboard: some View {
    if !obscured && phase == .active && !modalVisible {
      // These commands remain available with the chrome hidden. Modal forms,
      // including search and notes, own their own keyboard shortcuts.
      ZStack {
        if !controls { Button(tr("退出全屏")) { controls = true }.keyboardShortcut(.cancelAction) }
        Button(tr("下一页")) { turnPage(true) }.keyboardShortcut(.space, modifiers: [])
        Button(tr("上一页")) { turnPage(false) }.keyboardShortcut(.leftArrow, modifiers: [])
        Button(tr("下一页")) { turnPage(true) }.keyboardShortcut(.rightArrow, modifiers: [])
        if scrolling {
          Button(tr("上一页")) { turnPage(false) }.keyboardShortcut(.upArrow, modifiers: [])
          Button(tr("下一页")) { turnPage(true) }.keyboardShortcut(.downArrow, modifiers: [])
        }
      }
      .frame(width: 0, height: 0).clipped().opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
  }

  private var chapterFind: (() -> Void)? {
    guard !modalVisible, !obscured, phase == .active, view != nil else { return nil }
    return { searchingChapter = true }
  }

  @ViewBuilder private var readerLayout: some View {
    readerContent
    .libraryShortcuts(tr: tr, find: chapterFind)
    .parkEdgeBack(enabled: showBack && !controls && view != nil, back)
    .background {
      if view != nil {
        Color(cgColor: readingPalette.0)
          .overlay(Color.black.opacity(min(0.7, max(0, style?.novelDim ?? 0))))
          .ignoresSafeArea().allowsHitTesting(false)
      }
    }
    .environment(\.colorScheme, view == nil || style?.novelTheme == "system" ? colors :
      (style?.novelTheme == "dark" || (style?.novelDim ?? 0) > 0.45 ? .dark : .light))
    .statusBar(hidden: view != nil && !controls)
    .background(ReaderSceneOrientation(preference:obscured ? "auto":style?.novelOrientation ?? "auto"){orientationDenied=$0})
    .background(NovelScreenBrightness(request:!obscured && phase == .active && view != nil ? style?.novelBrightness : nil){ screen in
      brightnessScreen = screen
    })
  }
  @ViewBuilder private var readerActivity: some View {
    readerLayout
    .task(id: retry) { await load() }
    .onChange(of:pending != nil){ _, busy in
      guard !busy,let value=pendingScroll else{return}
      pendingScroll=nil
      if !obscured,let view,(style?.novelMode ?? "scroll")=="scroll" {jump(view.source(offset:value),display:value)}
    }
    .onDisappear {
      display.set(false)
      autoScroll=false
      pendingScroll=nil
      pending?.cancel()
      if navigationAnchor?.key == key { navigationAnchor = nil }
      speech.stop()
    }
    .onAppear { display.set(holdingDisplay) }
    .onChange(of:holdingDisplay){ _, value in display.set(value)}
    .onChange(of: phase) { _, value in if value != .active { autoScroll=false;speech.stop() } }
    .onChange(of: modalVisible || !scrolling){ _, blocked in if blocked {autoScroll=false}}
  }
  @ViewBuilder private var readerLifecycle: some View {
    readerActivity
    .onChange(of: obscured) { _, value in
      if value {
        notePanel = nil
        autoScroll=false
        speech.stop()
      }
    }
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification))
      { event in
        if (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
          == AVAudioSession.InterruptionType.began.rawValue
        {
          speech.stop()
        }
      }
  }
  @ViewBuilder private var readerHeader: some View {
    if controls || view == nil {
      HStack(spacing: 6) {
        if showBack { ParkBack(tr("返回"), action: back) }
        HStack(spacing: 4) {
          Text(document.flatMap { $0.title.isEmpty ? nil : $0.title } ?? title)
            .font(.headline).lineLimit(2).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
          if let document, view != nil {
            if changeChapter != nil {
              Button { showingDirectory = true } label: {
                TransportIcon(symbol: "list.bullet")
              }.buttonStyle(.plain).accessibilityLabel(Text(tr("章节目录"))).disabled(pending != nil)
            }
            Button { showingAppearance = true } label: { TransportIcon(symbol: "textformat.size") }
              .buttonStyle(.plain).accessibilityLabel(Text(tr("阅读设置"))).disabled(pending != nil)
            Menu {
              navigationMenu(document)
              Divider()
              Menu { notesMenu(document) } label: { Label(tr("书签与标注"), systemImage: "bookmark") }
              speechMenu
              Button(tr("标记本章已读"), systemImage: "checkmark.circle") { jump(Int32(clamping: (document.text as NSString).length)) }
              Button { controls = false } label: { Label(tr("全屏查看"), systemImage: "eye.slash") }
            } label: { TransportIcon(symbol: "ellipsis") }
              .buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(Text(tr("更多"))).disabled(pending != nil)
          }
        }.padding(.leading, 12).padding(.trailing, 4).frame(minHeight: 46).parkGlass()
      }
    }
  }

  private func chapterProgress(_ document: NovelDocument) -> Double {
    min(1, max(0, Double(sourcePosition) / Double(max(1, (document.text as NSString).length))))
  }

  private func showProgress(_ document: NovelDocument) {
    percent = chapterProgress(document) * 100
    seeking = true
  }

  @ViewBuilder private func navigationMenu(_ document:NovelDocument) -> some View {
    if changeChapter != nil, let current = chapterIndex {
      Button(tr("上一章"), systemImage: "chevron.backward") { goToChapter(work.chapters[current - 1].id) }.disabled(current == 0)
      Button(tr("下一章"), systemImage: "chevron.forward") { goToChapter(work.chapters[current + 1].id) }.disabled(current + 1 >= work.chapters.count)
    }
    Button { searchingChapter = true } label: {
      Label(tr("本章搜索"), systemImage: "magnifyingglass")
    }
    if style?.novelShowStatus == false {
      Button { showProgress(document) } label: {
        Label(tr("阅读进度"), systemImage: "slider.horizontal.3")
      }.accessibilityIdentifier("novel-seek-menu")
    }
  }

  private var appearanceSheet: some View {
    ErokoSheet(title: tr("阅读设置"), closeTitle: tr("关闭"), close: { showingAppearance = false }, actions: {}) {
      Form {
        Section {
          Stepper(value: Binding(get: { fontSize }, set: resize), in: 12...42, step: 2) {
            HStack {
              Text(tr("字号"))
              Spacer()
              Text(fontSize, format: .number).monospacedDigit().foregroundStyle(.secondary)
            }
          }
          Picker(tr("字体"), selection: setting(style?.novelFont ?? "serif", NovelStyleChange.family)) {
            Text(tr("系统字体")).tag("system")
            Text(tr("衬线字体")).tag("serif")
            Text(tr("等宽字体")).tag("monospace")
          }.parkSettingPicker()
          Toggle(tr("粗体"), isOn: setting(style?.novelBold ?? false, NovelStyleChange.bold))
          themes
        }
        typography
        displaySettings
        Section(tr("朗读")) {
          numberPicker("朗读速度", value: style?.novelSpeechRate ?? 0.5,
                       choices: [0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8], change: NovelStyleChange.speechRate)
          if scrolling {
            numberPicker("自动滚动速度", value: style?.novelAutoScroll ?? 30,
                         choices: [10,20,30,40,50,60,70,80,90,100], change: NovelStyleChange.autoSpeed)
          }
        }
      }.formStyle(.grouped).parkListSpacing().disabled(pending != nil)
    }.parkCompactSheet()
  }

  private func setting<Value>(_ value: Value, _ change: @escaping (Value) -> NovelStyleChange) -> Binding<Value> {
    Binding(get: { value }, set: { updateStyle(change($0)) })
  }

  private func numberPicker(_ title: String, value: Double, choices: [Double],
                            change: @escaping (Double) -> NovelStyleChange) -> some View {
    Picker(tr(title), selection: setting(value, change)) {
      ForEach(choices.contains(value) ? choices : (choices + [value]).sorted(), id: \.self) { item in
        Text(item, format: .number).tag(item)
      }
    }.parkSettingPicker()
  }

  private var themes: some View {
    let names = ["paper":"纸张", "white":"白色", "green":"护眼绿", "dark":"夜间", "system":"跟随系统"]
    let selected = style?.novelTheme ?? "paper"
    return VStack(alignment: .leading, spacing: 4) {
      LabeledContent(tr("阅读主题"), value: tr(names[selected] ?? "纸张"))
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
        ForEach(["paper","white","green","dark","system"], id: \.self) { name in
          let palette = palette(for: name)
          Button { updateStyle(.theme(name)) } label: {
            Circle().fill(Color(cgColor: palette.0))
              .overlay(Circle().stroke(.secondary.opacity(0.6)))
              .overlay {
                if selected == name || name == "system" {
                  Image(systemName: selected == name ? "checkmark" : "circle.lefthalf.filled")
                    .foregroundStyle(Color(cgColor: palette.1))
                }
              }
              .frame(width: 34, height: 34).frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain).accessibilityLabel(tr(names[name] ?? name))
          .accessibilityAddTraits(selected == name ? .isSelected : [])
        }
      }
    }
  }

  private var typography: some View {
    Section {
      numberPicker("字距", value: style?.novelLetterSpacing ?? 0, choices: [0,1,2,3,4], change: NovelStyleChange.spacing)
      numberPicker("行距", value: style?.novelLineHeight ?? 1.5, choices: [1.2,1.5,1.8,2.0,2.3,2.8], change: NovelStyleChange.leading)
      numberPicker("段间距", value: style?.novelParagraphGap ?? 12, choices: [0,4,8,12,16,24,30,36], change: NovelStyleChange.gap)
      numberPicker("页边距", value: style?.novelMargin ?? 16, choices: [8,12,16,20,24,32,40,48], change: NovelStyleChange.margin)
      Toggle(tr("首行缩进"), isOn: setting(style?.novelIndent ?? true, NovelStyleChange.indent))
      Toggle(tr("两端对齐"), isOn: setting(style?.novelJustify ?? false, NovelStyleChange.justify))
    }
  }

  private var displaySettings: some View {
    Section {
      Picker(tr("阅读模式"), selection: setting(style?.novelMode ?? "scroll", NovelStyleChange.readingMode)) {
        Text(tr("上下滚动")).tag("scroll")
        Text(tr("左右翻页")).tag("paged")
      }.parkSettingPicker()
      Toggle(tr("显示阅读状态"), isOn: setting(style?.novelShowStatus ?? true, NovelStyleChange.showStatus))
      Toggle(tr("点击翻页"), isOn: setting(style?.novelTapToPage ?? true, NovelStyleChange.tapToPage))
      Toggle(tr("翻页动画"), isOn: setting(style?.novelAnimate ?? true, NovelStyleChange.animate))
      Toggle(tr("保持屏幕常亮"), isOn: setting(style?.novelKeepScreenOn ?? true, NovelStyleChange.keepOn))
      NovelLightSlider(title: tr("亮度遮罩"), value: style?.novelDim ?? 0, limit: 0.7) { updateStyle(.dim($0)) }
      Picker(tr("屏幕方向"), selection: setting(style?.novelOrientation ?? "auto", NovelStyleChange.readingOrientation)) {
        Text(tr("自动")).tag("auto")
        Text(tr("竖屏")).tag("portrait")
        Text(tr("横屏")).tag("landscape")
      }.parkSettingPicker()
      if let brightnessScreen {
        Toggle(tr("亮度跟随系统"), isOn: Binding(get: { (style?.novelBrightness ?? -1) < 0 },
          set: { updateStyle(.brightness($0 ? -1 : Double(brightnessScreen.brightness))) }))
        if let brightness = style?.novelBrightness, brightness >= 0 {
          NovelLightSlider(title: tr("亮度"), value: brightness, limit: 1) { updateStyle(.brightness($0)) }
        }
      }
    }
  }
  @ViewBuilder private func notesMenu(_ document:NovelDocument) -> some View {
    Button(tr("添加书签")) { notePanel = .bookmark }
    Button(tr("添加标注")) { notePanel = .selection }
    Button(tr("书签与标注")) { notePanel = .list }
    if !document.translation.isEmpty {
      ForEach(modes.indices, id: \.self) { i in
        Button(tr(modes[i].1)) { switchMode(modes[i].0) }
      }
    }
  }
  @ViewBuilder private var speechMenu: some View {
    if speech.active { Button(tr("停止朗读"), systemImage: "stop") { speech.stop() } }
    else { Button(tr("朗读"), systemImage: "speaker.wave.2", action: speak) }
    if scrolling {
      Button(tr(autoScroll ? "停止自动滚动" : "自动滚动"), systemImage: autoScroll ? "pause" : "arrow.down") {
        speech.stop()
        autoScroll.toggle()
      }
    }
  }
  @ViewBuilder private var readerFailure: some View {
    if let error {
      HStack {
        Text(tr(error.message))
        Button { repeatAction(error) } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary().disabled(pending != nil)
      }.padding(10).parkGlass()
    }
  }
  private var prefersTraditional: Bool { NovelTypography.prefersTraditional(locale: locale) }

  @ViewBuilder private func scrolledPages(_ view:NovelPresentation,font:CGFloat,width:CGFloat) -> some View {
    let appearance=NovelScrollStyle(size:font,family:style?.novelFont ?? "serif",bold:style?.novelBold ?? false,
      justified:style?.novelJustify ?? false,spacing:CGFloat(style?.novelLetterSpacing ?? 0),leading:CGFloat(style?.novelLineHeight ?? 1.5),
      gap:CGFloat(style?.novelParagraphGap ?? 12),indent:style?.novelIndent ?? true,theme:style?.novelTheme ?? "paper",dark:colors == .dark,
      indentLimit: min(width / 3, font * 2), cjk: textHasCJK, traditional: prefersTraditional,
      fontRevision: NovelFontLoader.shared.revision, writingDirection: textDirection)
    NovelScrollingText(commands: scrollCommands, noteTitle: tr("添加标注"), annotate: { range in
          speech.stop()
          autoScroll = false
          selectedText = range
          notePanel = .selection
        }, text:text,anchor:cursor,style:appearance,paper:readingPalette.0,ink:readingPalette.1,
        moved:{display in
          guard !obscured else{return}
          if pending != nil {pendingScroll=display}
          else {jump(view.source(offset:display),display:display)}
        },toggle:{controls.toggle()},tapPages:style?.novelTapToPage ?? true,animate:!reduceMotion && (style?.novelAnimate ?? true),
          autoSpeed:autoScroll && !obscured && phase == .active ? style?.novelAutoScroll ?? 30 : nil,stopAuto:{autoScroll=false})
        .overlay(Color.black.opacity(min(0.7,max(0,style?.novelDim ?? 0))).allowsHitTesting(false))
        .accessibilityAction(named: Text(tr("阅读设置"))) { showingAppearance = true }
        .accessibilityAction(named: Text(tr(controls ? "全屏查看" : "退出全屏"))) { controls.toggle() }
  }

  @ViewBuilder private func pagedPages(font: CGFloat, box: CGSize, columns: Int, totalWidth: CGFloat) -> some View {
    let spread = pageCache.current(text, cursor: Int(cursor), box: box, font: font, style: style, columns: columns,
                                   cjk: textHasCJK, traditional: prefersTraditional,
                                   fontRevision: NovelFontLoader.shared.revision, writingDirection: textDirection)
    HStack(spacing: 0) {
      ForEach(0..<columns, id: \.self) { index in
        if index > 0 { Spacer(minLength: 0) }
        Canvas { context, bounds in
          if spread.pages.indices.contains(index) {
            context.withCGContext { cg in drawPage(spread.pages[index], cg: cg, bounds: bounds) }
          }
        }
        .frame(width: box.width, height: box.height)
        .id(spread.start + index).transition(.opacity)
      }
    }
    .animation(!reduceMotion && (style?.novelAnimate ?? true) ? .easeOut(duration: 0.16) : nil, value: spread.start)
    .overlay(Color.black.opacity(min(0.7, max(0, style?.novelDim ?? 0))).allowsHitTesting(false))
    .contentShape(Rectangle())
    .onTapGesture(coordinateSpace: .local) { point in
      let edge = totalWidth / 4
      if style?.novelTapToPage != false, point.x < edge || point.x > totalWidth - edge {
        turnPage(direction == .rightToLeft ? point.x < edge : point.x >= edge)
      } else { controls.toggle() }
    }
    .simultaneousGesture(turnGesture)
    .accessibilityElement(children: .ignore).accessibilityLabel(Text(spread.content))
    .accessibilityAction(named: Text(tr("上一页"))) { turnPage(false) }
    .accessibilityAction(named: Text(tr("下一页"))) { turnPage(true) }
    .accessibilityAction(named: Text(tr("阅读设置"))) { showingAppearance = true }
    .accessibilityAction(named: Text(tr(controls ? "全屏查看" : "退出全屏"))) { controls.toggle() }
  }

  private func drawPage(_ page:NovelPage, cg:CGContext, bounds:CGSize) {
    cg.setFillColor(readingPalette.0);cg.fill(CGRect(origin:.zero,size:bounds))
    cg.translateBy(x: 0, y: bounds.height)
    cg.scaleBy(x: 1, y: -1)
    cg.textMatrix = .identity
    cg.setFillColor(readingPalette.1)
    // Use the same base direction as UITextView, even for a line that
    // begins with a number or a quoted word in another script.
    let rtl = page.baseRTL
    for (i, line) in page.lines.enumerated() {
      let indent=page.indents[i]
      let offset = CTLineGetPenOffsetForFlush(line, rtl ? 1 : 0, Double(max(1,bounds.width-indent)))
      cg.textPosition = CGPoint(
        x: CGFloat(offset)+(rtl ? 0:indent),
        y: bounds.height-page.ascent-page.ys[i])
      CTLineDraw(line, cg)
    }
  }
  private var turnGesture: some Gesture {
    DragGesture(minimumDistance: 30).onEnded { drag in
      let distance = drag.translation
      guard abs(distance.width) > 1.4 * abs(distance.height) else { return }
      if showBack && direction == .leftToRight && drag.startLocation.x < 24 && distance.width > 0 { return }
      turnPage(direction == .rightToLeft ? distance.width > 0 : distance.width < 0)
    }
  }

  private var visibleSpread: NovelSpread {
    pageCache.current(text, cursor: Int(cursor), box: viewport, font: CGFloat(fontSize) * fontScale,
                      style: style, columns: pageColumns, cjk: textHasCJK, traditional: prefersTraditional,
                      fontRevision: NovelFontLoader.shared.revision, writingDirection: textDirection)
  }

  private func turnPage(_ forward: Bool) {
    guard pending == nil, !obscured, let view, viewport.width > 0, viewport.height > 0 else { return }
    if scrolling {
      autoScroll = false
      scrollCommands.turn?(forward)
      return
    }
    let spread = visibleSpread
    let target: Int
    if forward {
      guard spread.next > Int(cursor), spread.next < text.length else { return }
      target = spread.next
    } else {
      guard spread.start > 0 else { return }
      target = pageCache.previous(text, cursor: spread.start, box: viewport, font: CGFloat(fontSize) * fontScale,
                                  style: style, columns: pageColumns, cjk: textHasCJK, traditional: prefersTraditional,
                                  writingDirection: textDirection)
    }
    let offset = Int32(clamping: target)
    jump(view.source(offset: offset), display: offset)
  }

  private var pageButtons: some View {
    let spread = scrolling || viewport == .zero ? nil : visibleSpread
    return HStack {
      Button { turnPage(false) } label: { ReaderStep(title: tr("上一页"), next: false) }
        .disabled(spread?.start == 0)
      Spacer()
      Button { turnPage(true) } label: { ReaderStep(title: tr("下一页"), next: true) }
        .disabled(spread.map { $0.next >= text.length || $0.next <= Int(cursor) } ?? false)
    }
    .disabled(pending != nil || viewport == .zero)
    .buttonStyle(.plain).padding(.horizontal, 8).parkGlass().fixedSize(horizontal: false, vertical: true)
  }
  @ViewBuilder private var readerProgress: some View {
    if style?.novelShowStatus != false, let document {
      if controls {
        NextReadingProgress(progress: chapterProgress(document), chapter: chapterIndex,
                            total: work.chapters.count, title: tr("阅读进度")) {
          showProgress(document)
        }.disabled(pending != nil).padding(.horizontal, 12).parkGlass()
      } else {
        ProgressView(value: chapterProgress(document)).progressViewStyle(.linear)
          .tint(.secondary).accessibilityLabel(Text(tr("阅读进度")))
      }
    }
  }

  private func progressStep(_ delta: Double) -> some View {
    Button { percent = min(100, max(0, percent + delta)) } label: {
      TransportIcon(symbol: delta < 0 ? "minus" : "plus")
    }.parkRoundButton().disabled(delta < 0 ? percent <= 0 : percent >= 100)
      .accessibilityLabel(Text(tr("阅读进度") + (delta < 0 ? " −1%" : " +1%")))
  }

  private var progressSheet: some View {
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: tr("取消"), title: tr("阅读进度"), back: { seeking = false })
      ScrollView {
        VStack(spacing: 18) {
          Text(title).font(.headline).lineLimit(3).multilineTextAlignment(.center)
          HStack(spacing: 8) {
            progressStep(-1)
            Text(percent / 100, format: .percent.precision(.fractionLength(0)))
              .font(.largeTitle.bold()).monospacedDigit().foregroundStyle(.primary)
              .lineLimit(1).minimumScaleFactor(0.6).frame(maxWidth: .infinity)
            progressStep(1)
          }
          Slider(value: $percent, in: 0...100, step: 1)
            .frame(minHeight: 44).accessibilityLabel(tr("阅读进度"))
            .accessibilityValue(Text(percent / 100, format: .percent.precision(.fractionLength(0))))
          Button {
            guard let document else { return }
            seeking = false
            jump(NovelRatioAnchor.offset(percent: percent, original: document.text as NSString))
          } label: {
            Label(tr("跳转"), systemImage: "arrow.right.circle.fill").frame(maxWidth: .infinity)
          }.parkPrimary().tint(NextTheme.accent).disabled(document == nil || pending != nil)
        }.padding(20).nextTransportPanel().padding(ParkGap.page).frame(maxWidth: 540).frame(maxWidth: .infinity)
      }
    }.tint(NextTheme.tint(colors)).nextCanvas()
  }
  private var searchSheet: some View {
    ChapterSearch(text: document?.text ?? "", tr: tr, close: { searchingChapter = false }) {
      searchingChapter = false
      jump(Int32(clamping: $0))
    }
  }
  @ViewBuilder private func notesSheet(_ panel:NovelNotePanel) -> some View {
    if let view, let document {
      let selected = panel == .selection ? selectedText : nil
      let page = selected.map { text.substring(with: $0) } ?? visibleSpread.content
      let start = selected?.location ?? visibleSpread.start
      NovelNotesView(session: session, key: key, work: work, panel: panel,
                     page: page, directSelection: selected != nil, original: document.text, pageStart: start, anchor: sourcePosition,
                     presentation: view, tr: tr, close: { notePanel = nil }) { note in
        if note.chapterId == key.chapterId {
          notePanel = nil
          jump(Int32(clamping: note.offset))
        } else if let changeChapter {
          let next = ChapterKey(source: key.source, workId: key.workId, chapterId: note.chapterId)
          navigationAnchor = NovelReaderAnchor(key: next, offset: Int32(clamping: note.offset))
          notePanel = nil
          changeChapter(next)
        }
      }
    }
  }


  private func speak() {
    autoScroll=false
    do {
      try speech.speak(text,from:Int(cursor),speed:style?.novelSpeechRate ?? 0.5){ offset in
        guard !obscured,phase == .active,let view else{return}
        jump(view.source(offset:offset),display:offset,followingSpeech:true)
      }
      error = nil
    } catch { self.error = .speech }
  }

  private func repeatAction(_ failed: NovelFailure) {
    error = nil
    switch failed {
    case .load: retry += 1
    case .mode(let mode): switchMode(mode)
    case .font(let value): resize(to: value)
    case .style(let value): updateStyle(value)
    case .page(let position, let display): jump(position, display: display)
    case .speech: speak()
    }
  }

  private func load() async {
    do {
      let settings = try await session.novelSettings()
      let engine = settings.translateEngine ?? "google"
      let body: NovelDocument
      if let library {
        body = try await session.sourceNovel(library, key: key, locale: locale, engine: engine)
      } else {
        body = try await session.offlineNovel(key, locale: locale, engine: engine)
      }
      let saved = try await session.read(key)
      try Task.checkCancellation()
      fontSize = min(42, max(12, settings.novelFontSize ?? 22))
      style = settings
      sourcePosition = Int32(
        clamping: saved?.pageIndex ?? (work.historyChapter == key.chapterId ? work.historyPage : 0))
      if let requested = navigationAnchor, requested.key == key { sourcePosition = requested.offset }
      let length = (body.text as NSString).length
      sourcePosition = Int32(clamping: min(length, max(0, Int(sourcePosition))))
      updated = saved?.pageUpdatedMs ?? 0
      if !incognito && length > 0 {
        let stamp = max(updated + 1, Int64(Date().timeIntervalSince1970 * 1000))
        let visit = PageTurn(key: key, historyChapterId: key.chapterId, chapterTitle: title,
          pageIndex: Int64(sourcePosition), pageCount: Int64(length) + 1, updatedMs: stamp)
        updated = try await session.turnPage(visit).pageUpdatedMs ?? stamp
        try Task.checkCancellation()
      }
      document = body
      try render(body, mode)
      if navigationAnchor?.key == key { navigationAnchor = nil }
    } catch { if !Task.isCancelled { self.error = .load } }
  }

  private func render(_ body: NovelDocument, _ mode: NovelTextMode) throws {
    let next = try NovelPresentation(original: body.text, translation: body.translation, mode: mode)
    let at = next.displayed(offset: sourcePosition)
    let displayed = next.text() as NSString
    text = displayed
    textHasCJK = NovelTypography.containsCJK(displayed)
    textDirection = NovelTypography.baseWritingDirection(for: displayed)
    view = next
    self.mode = mode
    cursor = at
  }

  private func switchMode(_ next: NovelTextMode) {
    guard let document else { return }
    speech.stop()
    do {
      try render(document, next)
      error = nil
    } catch { self.error = .mode(next) }
  }

  private func resize(to value: Double) {
    guard pending == nil, value != fontSize else { return }
    pending = Task {
      defer { pending = nil }
      do {
        try await session.setNovelFontSize(value)
        fontSize = value
        error = nil
      } catch { if !Task.isCancelled { self.error = .font(value) } }
    }
  }

  private func updateStyle(_ change: NovelStyleChange) {
    guard pending == nil else { return }
    pending = Task {
      defer { pending = nil }
      do {
        style = try await session.setNovelStyle(change)
        error = nil
      } catch { if !Task.isCancelled { self.error = .style(change) } }
    }
  }

  private func jump(_ position: Int32, display: Int32? = nil, followingSpeech: Bool = false) {
    guard pending == nil, let view, let document else { return }
    let original = document.text as NSString
    var anchor = min(original.length, max(0, Int(position)))
    if anchor < original.length && (0xdc00...0xdfff).contains(original.character(at: anchor)) {
      anchor -= 1
    }
    let next = display ?? view.displayed(offset: Int32(anchor))
    if !followingSpeech {speech.stop()}
    if Int32(anchor) == sourcePosition {
      cursor = next
      error = nil
      return
    }
    pending = Task {
      defer { pending = nil }
      do {
        if !incognito {
          let stamp = max(updated + 1, Int64(Date().timeIntervalSince1970 * 1000))
          let turn = PageTurn(
            key: key, historyChapterId: key.chapterId, chapterTitle: title,
            pageIndex: Int64(anchor),
            pageCount: Int64(original.length) + 1, updatedMs: stamp)
          try Task.checkCancellation()
          if phase == .active && !obscured {
            updated = try await session.turnReaderPage(turn).pageUpdatedMs ?? stamp
          } else {
            updated = try await session.turnPage(turn).pageUpdatedMs ?? stamp
          }
        }
        try Task.checkCancellation()
        sourcePosition = Int32(anchor)
        cursor = next
        error = nil
      } catch { if !Task.isCancelled { self.error = .page(position, display) } }
    }
  }
}

@MainActor private struct NovelNotesView: View {
  let session: ProgressSession
  let key: ChapterKey
  let work: LibraryWork
  let panel: NovelNotePanel
  let page: String
  let directSelection: Bool
  let original: String
  let pageStart: Int
  let anchor: Int32
  let presentation: NovelPresentation
  let tr: (String) -> String
  let close: () -> Void
  let go: (NovelNote) -> Void
  @State private var rows: [NovelNote] = []
  @State private var editing: NovelNote?
  @State private var removing: NovelNote?
  @State private var draft = ""
  @State private var selection = NSRange(location: 0, length: 0)
  @State private var identifier = UUID().uuidString
  @State private var busy = false
  @State private var message: String?

  private var sourceRange: NSRange? {
    let body = original as NSString
    if panel == .bookmark {
      let at = min(max(Int(anchor), 0), body.length)
      return NSRange(location: at, length: min(60, body.length - at))
    }
    let selection = directSelection ? NSRange(location: 0, length: (page as NSString).length) : self.selection
    guard selection.location != NSNotFound, selection.length > 0,
          NSMaxRange(selection) <= (page as NSString).length else { return nil }
    let start = Int(presentation.source(offset: Int32(clamping: pageStart + selection.location)))
    let end = Int(presentation.source(offset: Int32(clamping: pageStart + NSMaxRange(selection))))
    guard start >= 0, end > start, end <= body.length else { return nil }
    return body.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        if panel == .list && editing == nil {
          ParkBack(tr("返回"), action: close).keyboardShortcut(.cancelAction)
        } else {
          ParkGlyph(name: panel == .bookmark ? "bookmark.fill" : "highlighter", tint: NextTheme.accent)
        }
        Text(tr(editing != nil ? "编辑标注" : panel == .list ? "书签与标注" : panel == .selection ? "添加标注" : "添加书签"))
          .font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
      }.parkHeader()
      if let message { Text(tr(message)).foregroundStyle(.secondary).padding(.horizontal, ParkGap.page) }
      if panel == .list && editing == nil {
        List {
          if rows.isEmpty && message == nil {
            ParkEmptyState(icon: "bookmark", title: tr("暂无书签与标注"))
              .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
          }
          ForEach(rows, id: \.id) { row in
          VStack(alignment: .leading, spacing: 6) {
            Button {
              guard work.chapters.contains(where: { $0.id == row.chapterId }) || row.chapterId == key.chapterId else {
                message = "章节不可用"; return
              }
              go(row)
            } label: {
              VStack(alignment: .leading) {
                Text(work.chapters.first(where: { $0.id == row.chapterId })?.title ?? row.chapterId)
                  .font(.caption.bold()).foregroundStyle(.secondary)
                Text(row.quote).font(.body).lineLimit(3).multilineTextAlignment(.leading)
                if !row.note.isEmpty { Text(row.note).font(.subheadline).foregroundStyle(.secondary) }
              }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.parkNeutralRow()
            .accessibilityLabel(row.note.isEmpty ? (row.quote.isEmpty ? row.chapterId : row.quote) : row.note)
            .accessibilityValue(work.chapters.first(where: { $0.id == row.chapterId })?.title ?? row.chapterId)
            HStack {
              Button { editing = row; draft = row.note; message = nil } label: {
                SiteActionLabel(title: tr("编辑标注"), symbol: "square.and.pencil", tint: .primary)
              }.buttonStyle(.plain)
              Spacer()
              Button(role: .destructive) { removing = row } label: {
                ParkControlIcon(symbol: "trash")
              }.parkDestructiveRow().accessibilityLabel(Text(tr("删除")))
            }
          }.buttonStyle(.borderless).padding(.vertical, 6)
          }
        }.parkInsetList()
        if message != nil {
          Button(tr("重试")) { Task { await refresh() } }.parkSecondary().controlSize(.large).erokoColumn()
        }
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if panel == .selection && !directSelection {
              NoteTextSelection(text: page, range: $selection).frame(minHeight: 240)
            } else if let editing {
              Text(verbatim: editing.quote).fixedSize(horizontal: false, vertical: true)
            } else if let range = sourceRange {
              let excerpt = (original as NSString).rangeOfComposedCharacterSequences(for: range)
              Text(verbatim: (original as NSString).substring(with: excerpt)).fixedSize(horizontal: false, vertical: true)
            }
            TextField(tr("备注"), text: $draft, axis: .vertical).lineLimit(2...8).textFieldStyle(.roundedBorder)
            ParkAdaptiveActions {
              Button {
                if editing != nil { editing = nil; draft = ""; message = nil; Task { await refresh() } }
                else { close() }
              } label: { Text(tr("取消")).frame(maxWidth: .infinity) }
                .parkSecondary().controlSize(.large).keyboardShortcut(.cancelAction)
              Button { Task { await save() } } label: {
                Label(tr("保存"), systemImage: "checkmark").frame(maxWidth: .infinity)
              }.parkPrimary().disabled(editing == nil && sourceRange == nil)
            }
          }.erokoColumn()
        }.scrollDismissesKeyboard(.interactively)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).nextCanvas().disabled(busy)
    .task { if panel == .list { await refresh() } }
    .alert(tr("删除"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { note in
      Button(tr("删除"), role: .destructive) { Task { await remove(note) } }
      Button(tr("取消"), role: .cancel) {}
    } message: { note in Text(note.note.isEmpty ? note.quote : note.note) }
  }

  private func refresh() async {
    do { rows = try await session.workNotes(key); message = nil }
    catch { message = "加载失败" }
  }

  private func save() async {
    guard !busy else { return }
    let prior = editing
    let time = Int64(Date().timeIntervalSince1970 * 1000)
    let entry: NovelNote
    if let prior {
      guard prior.time < 8_640_000_000_000_000 else { message = "保存失败，请重试"; return }
      entry = NovelNote(id: prior.id, uid: prior.uid, chapterId: prior.chapterId, offset: prior.offset,
                        quote: prior.quote, note: draft, time: max(time, prior.time + 1))
    } else if let range = sourceRange {
      let body = original as NSString
      let quote = range.length > 0 ? body.substring(with: body.rangeOfComposedCharacterSequences(for: range)) : ""
      entry = NovelNote(id: identifier, uid: key.source + ":" + key.workId, chapterId: key.chapterId,
                        offset: Int64(range.location), quote: quote, note: draft, time: time)
    } else { return }
    busy = true
    defer { busy = false }
    do {
      let target = ChapterKey(source: key.source, workId: key.workId, chapterId: entry.chapterId)
      try await session.changeNote(entry, in: target, previous: prior?.time)
      if prior == nil { close() } else { editing = nil; draft = ""; await refresh() }
    } catch { message = "保存失败，请重试" }
  }

  private func remove(_ note: NovelNote) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      let target = ChapterKey(source: key.source, workId: key.workId, chapterId: note.chapterId)
      try await session.changeNote(note, in: target, previous: note.time, delete: true)
      await refresh()
    } catch { message = "保存失败，请重试" }
  }
}

private struct NoteTextSelection: UIViewRepresentable {
  let text: String
  @Binding var range: NSRange
  final class Coordinator: NSObject, UITextViewDelegate {
    let parent: NoteTextSelection
    init(_ parent: NoteTextSelection) { self.parent = parent }
    func textViewDidChangeSelection(_ textView: UITextView) { parent.range = textView.selectedRange }
  }
  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeUIView(context: Context) -> UITextView {
    let view = UITextView()
    view.text = text; view.isEditable = false; view.isSelectable = true
    view.font = .preferredFont(forTextStyle: .body); view.adjustsFontForContentSizeCategory = true
    view.delegate = context.coordinator
    return view
  }
  func updateUIView(_ view: UITextView, context: Context) {}
}
