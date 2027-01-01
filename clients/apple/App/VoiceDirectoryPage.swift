import SwiftUI
import ParkCore
import ImageIO

@MainActor @Observable final class VoiceSequenceState {
  var joined=false
  var rate: Float = 1
  private(set) var durations:[String:Int64]=[:]
  @ObservationIgnored private var pending:(String,Int64)?
  func length(_ id:String,_ seconds:Double) {
    guard let ms = NextEngine.milliseconds(seconds), ms > 0, durations[id] != ms else { return }
    durations[id] = ms
  }
  func request(_ id:String,_ ms:Int64){pending=(id,max(0,ms))}
  func requestedOffset(_ id:String)->Int64?{pending.flatMap{$0.0==id ? $0.1:nil}}
  func acknowledge(_ id:String,ms:Int64){if let p=pending,p.0==id,p.1==ms{pending=nil}}
  func cancel(){pending=nil}
  func clear(){pending=nil;durations=[:];joined=false;rate=1}
}

@MainActor struct VoiceSequencePanel:View {
  @Environment(\.colorScheme) private var scheme
  @Bindable var state:VoiceSequenceState
  let tracks:[VoiceNode]
  let current:String
  let choices:(VoiceNode)->[VoiceNode]
  let read:(VoiceNode) async throws -> [VoiceCue]
  let now:()->Int64
  let select:(String,Int64)->Void
  let tr:(String)->String
  let close:()->Void
  @State private var selected=""
  @State private var subtitle=""
  @State private var cues:[VoiceCue]=[]
  @State private var failed=false
  @State private var wait=false
  @State private var retry=0
  @State private var loaded:CueRequest?
  @State private var highlighted: Int?
  @State private var following = true
  private func nearestCue() -> Int? {
    cues.voiceCueIndex(at: now(), includeExpired: true) ?? cues.indices.first
  }
  private var shown:[VoiceNode]{state.joined ? tracks:tracks.filter{$0.id==current}}
  private var currentSection:VoiceNode?{shown.first{$0.id==selected} ?? shown.first{$0.id==current} ?? shown.first}
  private struct CueRequest:Hashable {let track:String;let node:String;let retry:Int}
  var body:some View {
    let ids=tracks.map(\.id)
    let all=state.joined ? VoiceTimelineGeometry(ids,durations:state.durations):nil
    let span=all ?? VoiceTimelineGeometry([current],durations:state.durations)
    let rows=currentSection.map(choices) ?? []
    let node=rows.first{$0.id==subtitle} ?? rows.first
    let request=CueRequest(track:currentSection?.id ?? "",node:node?.id ?? "",retry:retry)
    ScrollViewReader { proxy in
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          ParkBack(tr("返回"), action: close)
          Text(tr("当前曲目")).font(.headline).accessibilityAddTraits(.isHeader)
          Spacer()
          Button {
            guard let index = nearestCue() else { return }
            following = true
            proxy.scrollTo(index, anchor: .center)
          } label: { TransportIcon(symbol: "scope", active: true) }
            .parkRoundButton().accessibilityLabel(Text(tr("当前曲目") + " · " + tr("字幕")))
            .accessibilityIdentifier("voice-locate-cue")
            .disabled(cues.isEmpty || request.track != current || request != loaded)
        }.parkHeader()
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
              Toggle(tr("合并曲目时间轴与字幕"), isOn: $state.joined)
                .font(.body).toggleStyle(ParkSwitchStyle()).frame(minHeight: 44)
                .onChange(of: state.joined) { selected = current; subtitle = "" }
              if let span {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                  let position = Double(span.position(current, now()) ?? 0) / 1000
                  NextTimeRail(current: position, duration: Double(span.duration) / 1000,
                               title: tr("当前曲目")) { value in
                    guard let ms = Int64(exactly: (value * 1000).rounded()) else { return }
                    let pos = span.target(ms)
                    select(pos.id, pos.ms)
                  }.id(state.joined)
                }
              }
              if let section = currentSection {
                if state.joined {
                  Menu {
                    ForEach(shown) { track in
                      Button(track.name) { selected = track.id; subtitle = "" }
                    }
                  } label: { choice(tr("当前曲目"), name: section.name, icon: "music.note.list") }
                    .buttonStyle(.plain).menuIndicator(.hidden)
                } else {
                  Label(section.name, systemImage: "waveform").font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                if section.id != current {
                  Button { select(section.id, 0) } label: {
                    Label(tr("播放"), systemImage: "play.fill").frame(maxWidth: .infinity)
                  }.parkPrimary()
                }
              }
              if let node {
                Menu {
                  ForEach(rows) { row in Button(row.name) { subtitle = row.id } }
                } label: { choice(tr("字幕"), name: node.name, icon: "captions.bubble") }
                  .buttonStyle(.plain).menuIndicator(.hidden)
              }
            }.padding(16).nextTransportPanel()
            if wait || (node != nil && loaded != request && !failed) { ProgressView().frame(maxWidth: .infinity) }
            else if failed { Button(tr("重试")) { retry += 1 }.parkSecondary() }
            else if loaded == request && !cues.isEmpty {
              ForEach(cues.indices, id: \.self) { index in
                VoiceCueRow(cue: cues[index], seek: {
                  following = true
                  select(request.track, $0)
                }, highlighted: index == highlighted).id(index)
              }
            } else {
              ParkEmptyState(icon: "captions.bubble", title: tr("暂无内容"), detail: tr("字幕"))
            }
          }.padding(ParkGap.page).frame(maxWidth: 680).frame(maxWidth: .infinity)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in following = false })
        .task(id: loaded) {
          guard let loaded, loaded == request, loaded.track == current else { return }
          await followVoiceCues(cues, now: now) { index in
            highlighted = index
            if following, let index { proxy.scrollTo(index, anchor: .center) }
          }
        }
      }
    }.tint(NextTheme.tint(scheme)).nextCanvas().task(id:request){
      highlighted = nil
      following = true
      cues=[];loaded=nil;failed=false;wait=false
      guard let node else{return}
      wait=true
      do{let found=try await read(node);try Task.checkCancellation();cues=found;loaded=request;wait=false}
      catch{if !Task.isCancelled{failed=true;wait=false}}
    }
  }
  private func choice(_ title: String, name: String, icon: String) -> some View {
    HStack {
      Image(systemName: icon).foregroundStyle(.secondary).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.caption).foregroundStyle(.secondary)
        Text(verbatim: name).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
      }.frame(maxWidth: .infinity, alignment: .leading)
      Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
    }.font(.body).frame(minHeight: 44).contentShape(Rectangle())
      .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(name)
  }
}

/// Move only when the active cue changes. A manual scroll stops automatic
/// scrolling without stopping the clock or changing the active line.
@MainActor private func followVoiceCues(_ cues: [VoiceCue], now: () -> Int64, changed: (Int?) -> Void) async {
  guard !cues.isEmpty else { return }
  var last: Int?
  while !Task.isCancelled {
    let index = cues.voiceCueIndex(at: now())
    if index != last { changed(index); last = index }
    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
  }
}

private struct VoiceCueRow: View {
  let cue: VoiceCue
  let seek: ((Int64) -> Void)?
  var highlighted = false
  @Environment(\.colorScheme) private var scheme

  private var label: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(voiceTime(Double(cue.startMs) / 1000)).font(.caption.bold().monospacedDigit())
        .fixedSize().foregroundStyle(NextTheme.tint(scheme))
      Text(verbatim: cue.text).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
      if seek != nil {
        Image(systemName: highlighted ? "waveform" : "play.fill").font(.caption)
          .foregroundStyle(.secondary).accessibilityHidden(true)
      }
    }.frame(minHeight: 44).padding(.horizontal, 14).padding(.vertical, 6)
      .background(highlighted ? NextTheme.tint(scheme).opacity(0.13) : NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 16))
      .contentShape(Rectangle())
  }

  var body: some View {
    if let seek {
      Button { seek(cue.startMs) } label: { label }.buttonStyle(.plain)
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
    else { label.textSelection(.enabled) }
  }
}

struct VoiceWorkInformation {
  let title:String
  var authors:[String]=[]
  var tags:[String]=[]
  var description:String?=nil
  var uploaded:String?=nil
  var artwork: CGImage?
  var masked = false
}

/// Only selects the work already opened; no station request, sibling lookup or playback transition.
@MainActor struct VoiceInformationPage:View {
  @Environment(\.colorScheme) private var scheme
  let info:VoiceWorkInformation
  let key:ChapterKey
  let session:ProgressSession?
  let track:String
  let offline:Bool
  let tr:(String)->String
  let close:()->Void
  @State private var stored:SiteWork?
  private var visible:VoiceWorkInformation {
    VoiceWorkInformation(title:info.title, authors:info.authors.isEmpty ? (stored?.authors ?? []):info.authors,
      tags:info.tags.isEmpty ? (stored?.tags ?? []):info.tags, description:info.description ?? stored?.description,
      uploaded:info.uploaded ?? stored?.uploaded)
  }
  var body:some View {
    let info=visible
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: tr("返回"), title: tr("作品详情"), back: close)
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          HStack(spacing: 16) {
            VoiceArtwork(image: self.info.artwork, masked: self.info.masked, size: 92)
            VStack(alignment: .leading, spacing: 6) {
              Text(verbatim: info.title).font(.title3.bold())
              if !info.authors.isEmpty { Text(info.authors.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary) }
              if let uploaded = info.uploaded, !uploaded.isEmpty { Text(uploaded).font(.caption).foregroundStyle(.secondary) }
            }
          }
          VStack(alignment: .leading, spacing: 6) {
            Label(tr(offline ? "离线播放" : "当前曲目"), systemImage: "waveform").font(.caption.bold()).foregroundStyle(NextTheme.tint(scheme))
            Text(verbatim: track).font(.headline)
          }.padding(16).frame(maxWidth: .infinity, alignment: .leading).nextTransportPanel(20)
          if !info.tags.isEmpty {
            ParkFlowLayout {
              ForEach(info.tags.indices, id: \.self) { i in
                Text(info.tags[i]).font(.footnote.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 7)
                  .background(NextTheme.tint(scheme).opacity(0.10), in: Capsule())
              }
            }
          }
          if let body = info.description, !body.isEmpty { Text(verbatim: body).lineSpacing(6) }
        }.padding(ParkGap.page).frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity).textSelection(.enabled)
      }
    }.nextCanvas().task(id:key) {
      stored=nil
      guard let session else{return}
      let match=try? await session.storedVoiceInfo(key)
      guard !Task.isCancelled,match?.id==key.workId else{return}
      stored=match
    }
  }
}

@MainActor struct VoiceDirectoryPage: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let work: SiteWork
  let folder: VoiceNode?
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void

  var artwork: CGImage?
  var masked = false
  var playSingle = false
  @State private var listing: VoiceFolder?
  @State private var child: VoiceNode?
  @State private var playOnOpen = true
  @State private var sequence:[VoiceNode]=[]
  @State private var voiceTimeline=VoiceSequenceState()
  @State private var mediaFilter="all"
  @State private var languageFilter="all"
  @State private var refreshing=false
  @State private var active: ChapterKey?
  @State private var attachment: VoiceNode?
  @State private var attempt = 0
  @State private var loadedAttempt: Int?
  @State private var loading = false
  @State private var selecting = false
  @State private var problem: String?
  @Environment(DownloadQueue.self) private var queue
  @State private var savingNodes=Set<String>()
  @State private var savedNodes=Set<String>()
  @State private var failedNodes=Set<String>()
  @State private var prompt = SitePrompt()

  private func closeChild() {
    if child != nil {
      child = nil
    } else {
      active = nil
      sequence = []
      voiceTimeline.clear()
      playOnOpen = true
    }
  }

  var body: some View {
    let track = active.flatMap { key in listing?.entries.first(where: { $0.id == key.chapterId }) }
    ParkPush(isPresented: child != nil || track != nil, back: closeChild) {
      directory
      .task(id: attempt) {
        guard loadedAttempt != attempt else { return }
        loading = true
        problem = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
          let current = try await prompt.perform { ticket in
            try await session.voiceFolder(library, site: site, work: work, folder: folder,
              after: refreshing ? nil:listing, confirmation: ticket)
          }
          try Task.checkCancellation()
          listing = current
          refreshing=false
          loadedAttempt = attempt
          // Only the explicit Play entry can skip a one-track, fully resolved list.
          if playSingle, attempt == 0, current.nextPage == nil {
            let tracks = current.entries.filter(\.playable)
            if tracks.count == 1, let node = tracks.first, node.type == "audio" {
              await play(node, in: current, tracks: tracks)
            }
          }
        } catch { if !Task.isCancelled { problem = siteMessage(error) } }
      }
      .siteConfirmation(prompt, tr: tr)
      .sheet(item: $attachment) { node in
        let key=ChapterKey(source:site,workId:work.id,chapterId:node.id)
        if node.type=="subtitle"{
          VoiceCaptionPage(session:session,library:library,key:key,node:node,tr:tr,dismiss:{attachment=nil},seek:nil)
        } else {
          VoiceAttachmentPage(session:session,library:library,key:key,node:node,tr:tr,close:{attachment=nil}).id(node.id)
        }
      }
    } destination: {
      if let child {
        VoiceDirectoryPage(session: session, library: library, site: site, work: work, folder: child,
          incognito: incognito, tr: tr, back: closeChild, artwork: artwork, masked: masked).id(child.id)
      } else if let active, let listing, let track {
        MovieReader(key: active, title: track.name, incognito: incognito, showBack: true, tr: tr,
          back: closeChild, library: library, captions: listing.subtitles(for: track),
          tracks: sequence, playOnOpen: playOnOpen, voiceInfo: VoiceWorkInformation(title: work.title,
            authors: work.authors ?? [], tags: work.tags ?? [], description: work.description, uploaded: work.uploaded,
            artwork: artwork, masked: masked), voiceTimeline: voiceTimeline, voiceCaptions: { listing.subtitles(for: $0) },
          selectTrack: { node, resume in
            playOnOpen = resume
            self.active = ChapterKey(source: active.source, workId: active.workId, chapterId: node.id)
          }).id(active)
      }
    }
  }
  private func play(_ node: VoiceNode, in folder: VoiceFolder, tracks: [VoiceNode]) async {
    guard !selecting else { return }
    selecting = true
    defer { selecting = false }
    do {
      let key = try await session.selectVoiceTrack(work: work, site: site, folder: folder,
        track: node.id, incognito: incognito)
      try Task.checkCancellation()
      sequence = tracks
      active = key
    } catch { if !Task.isCancelled { problem = "保存失败，请重试" } }
  }

  private var directory: some View {
    let visible = listing?.filtered(media: mediaFilter, language: languageFilter, fallback: work.voiceLanguageStatus) ?? []
    let tracks = visible.filter(\.playable)
    return VStack(spacing: 0) {
      HStack {
        ParkBack(tr("返回"), action: back)
        Text(tr(folder?.type == "directory" ? "目录" : "播放列表")).font(.headline).frame(maxWidth: .infinity)
        Button { refreshing = true; attempt += 1 } label: { ParkControlIcon(symbol: "arrow.clockwise") }
          .parkRoundButton().disabled(loading || selecting).accessibilityLabel(Text(tr("刷新")))
      }.parkHeader()
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          HStack(spacing: 16) {
            VoiceArtwork(image: artwork, masked: masked, size: 94)
            VStack(alignment: .leading, spacing: 7) {
              Text(work.title).font(.title3.bold()).lineLimit(3).accessibilityAddTraits(.isHeader)
              if let authors = work.authors, !authors.isEmpty {
                Text(authors.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
              }
              if let folder, folder.type == "directory", folder.name != work.title {
                Label(folder.name, systemImage: "folder.fill").font(.footnote.weight(.medium))
                  .foregroundStyle(NextTheme.tint(scheme)).lineLimit(2)
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(14).nextTransportPanel()
          if let first = tracks.first, let listing {
            Button { Task { await play(first, in: listing, tracks: tracks) } } label: {
              HStack(spacing: 10) {
                if selecting { ProgressView().tint(.white) }
                else { Image(systemName: "play.fill") }
                Text(tr(tracks.count > 1 ? "播放全部" : "播放"))
                if tracks.count > 1 { Text(String(tracks.count)).monospacedDigit().opacity(0.84) }
              }.frame(maxWidth: .infinity, minHeight: 28)

            }.parkPrimary().tint(NextTheme.accent).disabled(selecting || loading)
              .accessibilityLabel(Text(tr(tracks.count > 1 ? "播放全部" : "播放")))
              .accessibilityValue(Text(tracks.count > 1 ? String(tracks.count) : ""))
          }
          ParkAdaptiveActions {
            filter("媒体类型", "slider.horizontal.3", $mediaFilter,
              [("all","全部"),("audio","音频"),("video","视频"),("mixed","混合")])
            filter("语言", "globe", $languageFilter,
              [("all","全部"),("chineseSpoken","中文配音"),("chineseSubtitled","中文字幕"),("foreignOriginal","外语原版")])
          }
          if !visible.isEmpty {
            HStack {
              Text(tr("文件")).font(.title3.bold()).accessibilityAddTraits(.isHeader)
              Text(String(visible.count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.top, 6)
          }
          ForEach(visible) { node in
            HStack(spacing: 8) {
              Button {
                if node.type == "directory" { child = node }
                else if node.playable, let listing { Task { await play(node, in: listing, tracks: tracks) } }
                else { attachment = node }
              } label: {
                MediaFileLabel(name: node.name, kind: node.type, tr: tr)
              }.buttonStyle(.plain)
                .disabled(selecting || loading || !["directory","audio","video","image","script","subtitle"].contains(node.type))
              if ["audio","video","image","script","subtitle","directory","other","file"].contains(node.type) {
                downloadButton(node)
              }
            }.padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 9)
              .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
          }
          if loading { ProgressView().frame(maxWidth: .infinity).padding() }
          if let problem { Label(tr(problem), systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
          if !loading && (listing?.nextPage != nil || loadedAttempt != attempt && problem != nil) {
            Button { attempt += 1 } label: {
              Label(tr(problem == nil ? "加载更多" : "重试"), systemImage: problem == nil ? "plus" : "arrow.clockwise")
                .frame(maxWidth: .infinity)
            }.parkSecondary().controlSize(.large)
          }
          if listing != nil && visible.isEmpty && !loading && problem == nil {
            ParkEmptyState(icon: "music.note.list", title: tr("没有符合条件的曲目"))
          }
        }.padding(.horizontal, ParkGap.page).padding(.bottom, 24).frame(maxWidth: 700)
          .frame(maxWidth: .infinity)
      }.parkScroll()
    }.nextCanvas()
  }

  @Environment(\.colorScheme) private var scheme

  private func filter(_ title: String, _ symbol: String, _ value: Binding<String>, _ options: [(String,String)]) -> some View {
    let selected = options.first { $0.0 == value.wrappedValue }?.1 ?? "全部"
    return Menu {
      Picker(tr(title), selection: value) {
        ForEach(options, id: \.0) { option in Text(tr(option.1)).tag(option.0) }
      }
    } label: {
      HStack(spacing: 7) {
        Image(systemName: symbol)
        Text(tr(value.wrappedValue == "all" ? title : selected))
          .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        Image(systemName: "chevron.down").font(.caption2.bold())
      }.font(.subheadline.weight(.semibold))
        .foregroundStyle(value.wrappedValue == "all" ? Color.primary : NextTheme.tint(scheme))
        .padding(.horizontal, 12).padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
    }.buttonStyle(.plain).menuIndicator(.hidden).parkFilterPill(active: value.wrappedValue != "all")
      .accessibilityLabel(Text(tr(title))).accessibilityValue(Text(tr(selected)))
  }

  private func downloadButton(_ node: VoiceNode) -> some View {
    VStack(spacing: 2) {
      Button {
        guard !savingNodes.contains(node.id) else{return}
        savingNodes.insert(node.id);failedNodes.remove(node.id)
        Task{
          defer{savingNodes.remove(node.id)}
          do{
            try await session.enqueueVoiceNode(site:site,work:work,node:node,folder:listing)
            savedNodes.insert(node.id);queue.didEnqueue()
          }catch{failedNodes.insert(node.id);savedNodes.remove(node.id)}
        }
      }label:{
        if savingNodes.contains(node.id){ProgressView().frame(width: 44, height: 44)}else{
          Image(systemName:failedNodes.contains(node.id) ? "arrow.clockwise" : savedNodes.contains(node.id) ? "checkmark.circle" : "arrow.down.circle")
            .frame(minWidth:44,minHeight:44)
        }
      }.font(.title3).buttonStyle(.plain).foregroundStyle(savedNodes.contains(node.id) ? ParkTone.Symbol.mint : ParkTone.Symbol.accent)
        .disabled(savingNodes.contains(node.id))
        .accessibilityLabel(Text(tr(failedNodes.contains(node.id) ? "重试" : savedNodes.contains(node.id) ? "已加入下载队列" : "下载") + " " + node.name))
      if failedNodes.contains(node.id) { Text(tr("下载失败")).font(.caption2).foregroundStyle(.secondary) }
    }
  }
}

struct VoiceArtwork: View {
  let image: CGImage?
  let masked: Bool
  let size: CGFloat
  @Environment(\.blurCovers) private var blurCovers

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: min(30, size * 0.16), style: .continuous)
    ZStack {
      LinearGradient(colors: [NextTheme.accent, NextTheme.ink, Color(parkRGB: 0x255D68)],
                     startPoint: .topLeading, endPoint: .bottomTrailing)
      if let image {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
          .frame(width: size, height: size).blur(radius: masked || blurCovers ? 20 : 0)
      } else {
        ForEach(0..<9, id: \.self) { ring in
          Circle().strokeBorder(Color.white.opacity(0.08 + Double(ring) * 0.015), lineWidth: 1)
            .padding(CGFloat(ring) * size * 0.036)
        }
        Image(systemName: "headphones").font(.system(size: size * 0.20, weight: .medium))
          .foregroundStyle(.white).frame(width: size * 0.34, height: size * 0.34)
          .background(.white.opacity(0.15), in: Circle())
      }
    }.frame(width: size, height: size).clipShape(shape)
      .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 1))
      .accessibilityHidden(true).allowsHitTesting(false)
  }
}

func mediaDisplayName(_ name: String) -> String {
  let ext = (name as NSString).pathExtension.lowercased()
  guard ["mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "mp4", "m4v", "mkv", "webm", "m3u8",
         "lrc", "vtt", "srt", "jpg", "png", "jpeg", "webp", "txt"].contains(ext) else { return name }
  return (name as NSString).deletingPathExtension
}

struct MediaFileLabel: View {
  @Environment(\.colorScheme) private var scheme
  let name: String
  let kind: String
  let tr: (String) -> String
  var current = false
  private var style: (String, String, Color) {
    switch kind {
    case "directory": return ("folder.fill", "目录", ParkTone.Symbol.tangerine)
    case "audio": return ("waveform", "音频", ParkTone.Symbol.accent)
    case "video": return ("play.rectangle.fill", "视频", ParkTone.Symbol.ocean)
    case "image": return ("photo.fill", "图片", ParkTone.Symbol.rose)
    case "subtitle": return ("captions.bubble.fill", "字幕", ParkTone.Symbol.mint)
    case "script": return ("doc.text.fill", "纯文本", ParkTone.Symbol.slate)
    default: return ("doc.fill", "文件", ParkTone.Symbol.slate)
    }
  }
  var body: some View {
    let ext = (name as NSString).pathExtension
    let display = kind == "directory" ? name : mediaDisplayName(name)
    let format = display != name
    HStack(spacing: 12) {
      Image(systemName: current ? "waveform" : style.0)
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(current ? Color.white : style.2)
        .frame(width: 40, height: 40)
        .background(current ? NextTheme.accent : style.2.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(display)
          .font(.body.weight(current ? .semibold : .medium)).lineLimit(2).truncationMode(.middle)
        Text(tr(current ? "当前曲目" : style.1) + (format ? "  ·  " + ext.uppercased() : ""))
          .font(.caption.weight(.medium)).foregroundStyle(current ? NextTheme.tint(scheme) : Color.secondary)
      }
      Spacer(minLength: 2)
      if current || kind == "directory" {
        Image(systemName: current ? "checkmark.circle.fill" : "chevron.forward").foregroundStyle(style.2)
      }
    }.multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
  }
}

enum VoiceScriptPage {
  static func text(_ data:Data)throws->String {
    guard data.count<=20*1024*1024,let value=String(data:data,encoding:.utf8) else{throw CocoaError(.fileReadCorruptFile)}
    return value
  }
  static func range(_ value:NSString,at offset:Int)->NSRange {
    let start=min(value.length,max(0,offset))
    guard start<value.length else{return NSRange(location:start,length:0)}
    return value.rangeOfComposedCharacterSequences(for:NSRange(location:start,length:min(4096,value.length-start)))
  }
}

@MainActor private struct VoiceAttachmentPage:View {
  let session:ProgressSession
  let library:SourceLibrary
  let key:ChapterKey
  let node:VoiceNode
  let tr:(String)->String
  let close:()->Void
  @State private var image:CGImage?
  @State private var text:String?
  @State private var offsets=[0]
  @State private var retry=0
  @State private var failed=false
  var body:some View {
    VStack(alignment:.leading,spacing:12){
      HStack{ParkBack(tr("返回"),action:close);Text(node.name).font(.headline).lineLimit(2);Spacer()}
      if let image{
        ErokoPicture(pixels: image, title: node.name, open: nil, maximumZoom: 6).id(node.id)
      } else if let text{
        let original=text as NSString
        let range=VoiceScriptPage.range(original,at:offsets.last ?? 0)
        ScrollView{Text(verbatim:original.substring(with:range)).lineSpacing(6).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}.id(range.location)
        HStack{Button {_ = offsets.popLast()} label: { ReaderStep(title: tr("上一页"), next: false) }.disabled(offsets.count<2);Spacer()
          Button {offsets.append(NSMaxRange(range))} label: { ReaderStep(title: tr("下一页"), next: true) }.disabled(NSMaxRange(range)>=original.length)}.buttonStyle(.plain).parkBar()
      } else if failed{
        ParkEmptyState(icon: "doc", title: tr("加载失败"), actionTitle: tr("重试"), action: { retry += 1 })
      } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).nextCanvas().task(id:retry){
      failed=false;image=nil;text=nil;offsets=[0]
      do{
        let bytes=try await session.voiceAttachment(library,key:key,node:node.id)
        try Task.checkCancellation()
        if node.type=="image"{
          let decoded=try await Task.detached{
            guard bytes.count<=20*1024*1024,let source=CGImageSourceCreateWithData(bytes as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
                  let info=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                  let w=info[kCGImagePropertyPixelWidth] as? NSNumber,let h=info[kCGImagePropertyPixelHeight] as? NSNumber,
                  w.doubleValue>0,h.doubleValue>0,w.doubleValue*h.doubleValue<=180_000_000,
                  let result=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:4096] as CFDictionary) else{throw CocoaError(.fileReadCorruptFile)}
            return result
          }.value
          try Task.checkCancellation();image=decoded
        }else{
          let decoded=try await Task.detached{try VoiceScriptPage.text(bytes)}.value
          try Task.checkCancellation();text=decoded
        }
      }catch{if !Task.isCancelled{failed=true}}
    }
  }
}

@MainActor struct VoiceCaptionPage: View {
  let session: ProgressSession
  let library: SourceLibrary?
  let key: ChapterKey
  let node: VoiceNode
  let tr: (String) -> String
  let dismiss: () -> Void
  let seek: ((Int64) -> Void)?
  var now: (() -> Int64)? = nil
  var preloaded: [VoiceCue]? = nil
  var loaded: (([VoiceCue]) -> Void)? = nil
  @State private var attempt = 0
  @State private var cues: [VoiceCue]?
  @State private var failed = false
  @State private var highlighted: Int?
  @State private var following = true

  var body: some View {
    ScrollViewReader { proxy in
      VStack(spacing: 0) {
        HStack {
          ParkBack(tr("返回"), action: dismiss).keyboardShortcut(.cancelAction)
          Text(tr("字幕")).font(.headline).frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
          if let now {
            Button {
              following = true
              if let cues, !cues.isEmpty {
                proxy.scrollTo(cues.voiceCueIndex(at: now(), includeExpired: true) ?? 0, anchor: .center)
              }
            } label: { TransportIcon(symbol: "scope", active: following) }
              .parkRoundButton().accessibilityLabel(Text(tr("当前曲目") + " · " + tr("字幕")))
              .disabled(cues?.isEmpty != false)
          }
        }.parkHeader()
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            Label(node.name, systemImage: "captions.bubble.fill").font(.headline).padding(.vertical, 8)
            if let cues {
              if cues.isEmpty { ParkEmptyState(icon: "captions.bubble", title: tr("暂无内容")) }
              ForEach(cues.indices, id: \.self) { index in
                VoiceCueRow(cue: cues[index], seek: seek.map { action in
                  { value in following = true; action(value) }
                }, highlighted: index == highlighted).id(index)
              }
            } else if failed {
              Button(tr("重试")) { attempt += 1 }.parkSecondary()
            } else { ProgressView().frame(maxWidth: .infinity) }
          }.padding(ParkGap.page).frame(maxWidth: 680).frame(maxWidth: .infinity)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in following = false })
        .task(id: cues != nil) {
          guard let now, let cues else { return }
          await followVoiceCues(cues, now: now) { index in
            highlighted = index
            if following, let index { proxy.scrollTo(index, anchor: .center) }
          }
        }
      }
    }.nextCanvas().task(id: attempt) {
      if let preloaded { cues = preloaded; return }
      do {
        failed = false
        let result = try await session.voiceCues(library, key: key, node: node.id)
        try Task.checkCancellation()
        cues = result
        loaded?(result)
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor struct StoredVoiceReader: View {
  let session: ProgressSession
  let library: SourceLibrary
  let key: ChapterKey
  let title: String
  let workTitle:String
  let incognito: Bool
  let showBack: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var folder: VoiceFolder?
  @State private var selected: VoiceNode?
  @State private var voiceTimeline=VoiceSequenceState()
  @State private var playOnOpen = true
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    Group {
      if let folder, let selected {
        let current = ChapterKey(source: key.source, workId: key.workId, chapterId: selected.id)
        MovieReader(key: current, title: selected.name, incognito: incognito, showBack: showBack, tr: tr,
          back: back, library: library, captions: folder.subtitles(for: selected),
          tracks: folder.entries.filter(\.playable), playOnOpen: playOnOpen, voiceInfo:VoiceWorkInformation(title:workTitle),
          voiceTimeline:voiceTimeline,voiceCaptions:{folder.subtitles(for:$0)},selectTrack: { track, resume in
            playOnOpen = resume
            self.selected = track
          }).id(current)
      } else if failed {
        VStack(spacing: 0) {
          ParkTitleBar(backTitle: tr("返回"), title: tr("音声"), back: back)
            .keyboardShortcut(.cancelAction)
          ScrollView {
            VStack(spacing: 16) {
              ParkEmptyState(icon: "headphones", title: tr("媒体播放失败"))
              Button { attempt += 1 } label: {
                Label(tr("重试"), systemImage: "arrow.clockwise")
              }.parkPrimary().controlSize(.large)
            }.padding(24).frame(maxWidth: 480).nextTransportPanel().padding()
              .frame(maxWidth: .infinity)
          }
        }.parkFoldSafePane().nextCanvas()
      } else { ProgressView() }
    }.task(id: attempt) {
      guard folder == nil else { return }
      failed = false
      do {
        let snapshot = try await session.storedVoiceFolder(key, title: title)
        guard let node = snapshot.entries.first(where: { $0.id == key.chapterId && $0.playable })
        else { throw SiteReadError.malformed }
        try Task.checkCancellation()
        selected = node
        folder = snapshot
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

func voiceTime(_ seconds: Double) -> String {
  guard seconds.isFinite, seconds >= 0, seconds < 315576000 else { return "–:––" }
  let n = Int(seconds)
  if n >= 3600 { return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) }
  return String(format: "%d:%02d", n / 60, n % 60)
}
