import Foundation
import SwiftUI
import ParkCore
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
import UIKit
#else
import AppKit
#endif

/// Measure the actual translations at the current text size. Keep actions in
/// pairs when they fit, otherwise give each action a full row.
private struct ReverseToolGrid: Layout {
  private let gap: CGFloat = 10

  private func metrics(_ width: CGFloat?, _ views: Subviews) -> (columns: Int, cell: CGSize, size: CGSize) {
    let ideal = max(44, views.map { ceil($0.sizeThatFits(.unspecified).width) }.max() ?? 0)
    let available = max(0, width.flatMap { $0.isFinite ? $0 : nil } ?? (2 * ideal + gap))
    let columns = views.count == 4 && available >= 4 * ideal + 3 * gap ? 4 :
      (available >= 2 * ideal + gap ? 2 : 1)
    let cellWidth = (available - CGFloat(columns - 1) * gap) / CGFloat(columns)
    let proposal = ProposedViewSize(width: cellWidth, height: nil)
    let height = max(44, views.map { ceil($0.sizeThatFits(proposal).height) }.max() ?? 0)
    let rows = CGFloat((views.count + columns - 1) / columns)
    return (columns, CGSize(width: cellWidth, height: height),
            CGSize(width: available, height: max(0, rows * (height + gap) - gap)))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    metrics(proposal.width, subviews).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let grid = metrics(bounds.width, subviews)
    for (index, item) in subviews.enumerated() {
      let x = bounds.minX + CGFloat(index % grid.columns) * (grid.cell.width + gap)
      let y = bounds.minY + CGFloat(index / grid.columns) * (grid.cell.height + gap)
      item.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(grid.cell))
    }
  }
}

private struct ReverseTool: View {
  let title: String
  let icon: String
  var destructive = false
  let action: () -> Void
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let tint = destructive ? Color.red : NextTheme.tint(scheme)
    Button(role: destructive ? .destructive : nil, action: action) {
      HStack(spacing: 7) {
        Image(systemName: icon).accessibilityHidden(true)
        Text(title).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
      }
      .font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
      .padding(.horizontal, 10).padding(.vertical, 8)
      .frame(minWidth: 44, maxWidth: .infinity, minHeight: 46, maxHeight: .infinity)
      .foregroundStyle(tint).parkGlass(radius: 15, interactive: true)
      .contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

/// Shared CTA for the search, crop and in-browser confirmation steps.
struct ReversePrimaryAction: View {
  let title: String
  let icon: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: icon).accessibilityHidden(true)
        Text(title).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
      }
      .multilineTextAlignment(.center)
      #if os(iOS)
      // Large native buttons add their own vertical insets.
      .frame(maxWidth: .infinity, minHeight: 28)
      #else
      .frame(maxWidth: .infinity, minHeight: 44)
      #endif
      .contentShape(Rectangle())
    }.parkPrimary().frame(minHeight: 44).frame(maxWidth: 560).frame(maxWidth: .infinity)
  }
}

private struct ReverseRowAction: View {
  let title: String
  let icon: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label(title, systemImage: icon).font(.body).multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
    }.parkListRow()
  }
}

// Drag coordinates lie inside the fitted image, not the enclosing screen.
enum ReverseCropGeometry {
  static func pixels(_ a: CGPoint, _ b: CGPoint, display: CGSize, width: Int, height: Int) -> CGRect? {
    guard display.width > 0, display.height > 0, width > 0, height > 0 else { return nil }
    let sx = CGFloat(width) / display.width, sy = CGFloat(height) / display.height
    let l = floor(max(0,min(display.width,min(a.x,b.x))) * sx), r = ceil(max(0,min(display.width,max(a.x,b.x))) * sx)
    let t = floor(max(0,min(display.height,min(a.y,b.y))) * sy), d = ceil(max(0,min(display.height,max(a.y,b.y))) * sy)
    guard r-l >= 2, d-t >= 2 else { return nil }
    return CGRect(x:l,y:t,width:r-l,height:d-t)
  }
}

enum ReverseSearchScope {
  static func confirmed(_ ids:[String], selection:Set<String>, enabled:[String])->[String] {
    let request=Set(ids)
    guard !request.isEmpty, request.count==ids.count, request.isSubset(of:selection), request.isSubset(of:Set(enabled)) else {return []}
    var seen=Set<String>()
    return enabled.filter { request.contains($0) && seen.insert($0).inserted }
  }
}

private enum PictureFailure: Error { case invalid }
private struct SearchInputPicture: Sendable {
  let image: CGImage
  let png: Data
  static func decode(_ source: CGImageSource?) throws -> Self {
    guard let source, let p = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
      let w = p[kCGImagePropertyPixelWidth] as? NSNumber, let h = p[kCGImagePropertyPixelHeight] as? NSNumber,
      w.doubleValue > 0, h.doubleValue > 0, w.doubleValue*h.doubleValue <= 100_000_000 else { throw PictureFailure.invalid }
    for side in [2048,1536,1024,768,512] {
      let opts:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:side,kCGImageSourceShouldCacheImmediately:true]
      guard let image=CGImageSourceCreateThumbnailAtIndex(source,0,opts as CFDictionary) else {throw PictureFailure.invalid}
      if let value=try? encode(image) { return value }
    }
    throw PictureFailure.invalid
  }
  static func from(_ data:Data) throws -> Self {
    guard !data.isEmpty, data.count <= 24*1024*1024 else {throw PictureFailure.invalid}
    return try decode(CGImageSourceCreateWithData(data as CFData,nil))
  }
  static func from(_ url:URL) throws -> Self {
    guard url.isFileURL else {throw PictureFailure.invalid}
    let scoped=url.startAccessingSecurityScopedResource()
    defer {if scoped {url.stopAccessingSecurityScopedResource()}}
    var error: NSError?, result: Result<Self,Error>?
    NSFileCoordinator().coordinate(readingItemAt:url,options:[],error:&error) { f in
      result=Result {
        let v=try f.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
        guard v.isRegularFile==true, let size=v.fileSize, size>0, size<=24*1024*1024 else {throw PictureFailure.invalid}
        return try decode(CGImageSourceCreateWithURL(f as CFURL,nil))
      }
    }
    if let error {throw error}
    guard let result else {throw PictureFailure.invalid};return try result.get()
  }
  static func encode(_ image:CGImage) throws -> Self {
    let bytes=NSMutableData()
    guard let dest=CGImageDestinationCreateWithData(bytes as CFMutableData,UTType.png.identifier as CFString,1,nil) else {throw PictureFailure.invalid}
    // The upload contains re-encoded pixels only, not the original file metadata.
    CGImageDestinationAddImage(dest,image,nil)
    guard CGImageDestinationFinalize(dest), bytes.length<=1_800_000 else {throw PictureFailure.invalid}
    return Self(image:image,png:bytes as Data)
  }
}
#if os(iOS)
private struct ReversePhotoPicker: UIViewControllerRepresentable {
  let finish:(Result<SearchInputPicture,Error>?) -> Void
  func makeCoordinator()->Coordinator { Coordinator(finish) }
  func makeUIViewController(context:Context)->PHPickerViewController {
    var config=PHPickerConfiguration();config.selectionLimit=1;config.filter = .images
    let picker=PHPickerViewController(configuration:config);picker.delegate=context.coordinator;return picker
  }
  func updateUIViewController(_ ui:PHPickerViewController,context:Context) {}
  final class Coordinator:NSObject,PHPickerViewControllerDelegate {
    let finish:(Result<SearchInputPicture,Error>?) -> Void
    init(_ finish:@escaping(Result<SearchInputPicture,Error>?) -> Void){self.finish=finish}
    func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]) {
      guard let provider=results.first?.itemProvider else {finish(nil);return}
      provider.loadFileRepresentation(forTypeIdentifier:UTType.image.identifier) { url,_ in
        let result=Result { guard let url else {throw PictureFailure.invalid};return try SearchInputPicture.from(url) }
        DispatchQueue.main.async {self.finish(result)}
      }
    }
  }
}
#endif
private struct ReverseCropView:View {
  let input: SearchInputPicture
  let tr:(String)->String
  let cancel:()->Void
  let apply:(CGImage)->Void
  // Keep the selection in source pixels so it survives a resize or rotation.
  @State private var selection: CGRect?
  var body:some View {
    ErokoSheet(title: tr("裁剪图片"), closeTitle: tr("取消"), close: cancel, actions: {}) {
      VStack(spacing: 12) {
        ScrollView {
          Text(tr("在图片上拖动选择区域；保留需要识别的画面"))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 88)
        GeometryReader { space in
          let size = space.size
          ZStack(alignment: .topLeading) {
            Image(decorative: input.image, scale: 1).resizable()
            if let selection {
              let sx = size.width / CGFloat(input.image.width)
              let sy = size.height / CGFloat(input.image.height)
              Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(selection.applying(CGAffineTransform(scaleX: sx, y: sy)))
              }.fill(Color.black.opacity(0.52), style: FillStyle(eoFill: true))
              Rectangle().strokeBorder(.black, lineWidth: 4)
                .overlay(Rectangle().strokeBorder(.white, lineWidth: 2))
                .frame(width: selection.width * sx, height: selection.height * sy)
                .offset(x: selection.minX * sx, y: selection.minY * sy)
            }
          }
          .clipped().contentShape(Rectangle())
          .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            selection = ReverseCropGeometry.pixels(drag.startLocation, drag.location, display: size,
                                                    width: input.image.width, height: input.image.height)
          })
        }.aspectRatio(CGFloat(input.image.width) / CGFloat(input.image.height), contentMode: .fit)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        ReversePrimaryAction(title: tr("应用裁剪"), icon: "crop") {
          if let selection, let piece = input.image.cropping(to: selection) { apply(piece) }
        }.disabled(selection == nil)
      }.padding(.horizontal, ParkGap.page).padding(.vertical, 10)
    }.parkFoldSafePane()
  }
}

private actor PictureDecoder {
  static let shared = PictureDecoder()
  func decode(_ job: @Sendable () throws -> SearchInputPicture) throws -> SearchInputPicture {
    try Task.checkCancellation()
    return try job()
  }
}

@MainActor struct ReverseImagePage:View {
  let session:ProgressSession
  let library:SourceLibrary
  let locale:String
  let incognito:Bool
  let tr:(String)->String
  let back:()->Void
  @Environment(\.openURL) private var openURL
  @State private var engines:[InstalledSite]=[]
  @State private var selected=Set<String>()
  @State private var input:SearchInputPicture?
  @State private var model = ErokoReverseModel()
  @State private var imageJob: Task<Void, Never>?
  @State private var imageEpoch = UUID()
  @State private var lens: LensRequest?
  private struct LensRequest: Identifiable {
    let id = UUID()
    let plan: AppleLensPlan
    let batch: AppleReverseBatch
    let image: Data
  }
  private var rows: [String: [AppleReverseResult]] { model.rows }
  private var failures: [String: String] { model.failures }
  private var note: String? {
    get { model.note }
    nonmutating set { model.note = newValue }
  }
  @State private var choosing=false
  @State private var cropping=false
  @State private var showHistory=false
  @State private var targets:[String]=[]
  @State private var history:[AppleReverseHistoryEntry]=[]
  @State private var erase:[String]=[]
  @State private var historyProblem=false
  @State private var initializationFailed=false
  @State private var keyword:String?
  @State private var detail:DisplayedMatch?
  @State private var picture:DisplayedPicture?
  @State private var attempt=0
  struct DisplayedMatch:Identifiable { let id=UUID();let row:AppleReverseResult }
  struct DisplayedPicture:Identifiable {let id=UUID();let url:String}
  private var querying: Bool { model.running || imageJob != nil }

  private func closeSearch() {
    keyword = nil
  }

  var body: some View {
    ParkPush(isPresented: keyword != nil, back: closeSearch) {
      reverseSearch
    } destination: {
      if let keyword {
        AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr,
                            back: closeSearch, initialKeyword: keyword)
      }
    }
    .task(id:attempt){
      guard engines.isEmpty || initializationFailed else { return }
      do {let es=try await session.reverseEngines(library);try Task.checkCancellation();engines=es;selected.formIntersection(Set(es.map(\.key)));initializationFailed=false}
      catch{if !Task.isCancelled {initializationFailed=true}}
    }
    #if os(iOS)
    .sheet(isPresented:$choosing) { ReversePhotoPicker { result in
      choosing=false;guard let result else{return}
      switch result {case .success(let p): replace(p);case .failure:note="图片无法处理"}
    }}
    #else
    .fileImporter(isPresented:$choosing,allowedContentTypes:[.image]) {r in
      guard case .success(let url)=r else{return}
      prepare { try SearchInputPicture.from(url) }
    }
    #endif
    .sheet(isPresented:$cropping) {if let input {ReverseCropView(input:input,tr:tr,cancel:{cropping=false}){img in
      cropping = false; prepare { try SearchInputPicture.encode(img) }
    }}}
    .alert(tr("图片反搜上传"),isPresented:Binding(get:{!targets.isEmpty},set:{if !$0 {targets=[]}}),presenting:targets){ ids in
      Button(tr("取消"),role:.cancel){}
      Button(tr("开始反搜")) { submit(ids) }.accessibilityIdentifier("reverse-confirm")
    } message: { ids in Text(uploadNotice(ids)) }
    .sheet(item: $lens) { request in
      ErokoLens(plan: request.plan, batch: request.batch, session: session, image: request.image, tr: tr,
                 close: { lens = nil }) { result in
        guard lens?.id == request.id, selected.contains(result.source) else { return }
        lens = nil
        model.receivedLens(result, image: request.image, session: session,
                           rememberedServices: incognito ? nil : engines.map(\.key).filter(selected.contains))
      }
    }
    .sheet(isPresented:$showHistory){historyView}
    .sheet(item:$detail){item in matchView(item.row)}
    .onChange(of: incognito) {
      cancelAll()
      model.reset()
      targets = []; history = []; erase = []
      detail = nil; picture = nil; keyword = nil
      showHistory = false; cropping = false; choosing = false
      input = nil
    }
    .onDisappear { if keyword == nil { cancelAll() } }
  }

  private var reverseSearch: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        ParkBack(tr("返回"), action: back)
        Text(tr("图片反搜")).font(.headline)
        Spacer()
        Button { showHistory = true } label: { ParkControlIcon(symbol: "clock.arrow.circlepath") }
          .parkRoundButton().accessibilityLabel(tr("反搜历史")).disabled(querying)
      }.parkHeader()
      List {
        Section {
          if let input {
            ErokoInlinePicture(pixels: input.image, title: tr("待反搜图片"), tr: tr)
              .frame(maxWidth: .infinity, maxHeight: 200).accessibilityLabel(tr("待反搜图片"))
          }
          ParkGlassGroup {
            ReverseToolGrid {
              ReverseTool(title: tr("选择图片"), icon: "photo.on.rectangle") { choosing = true }
                .accessibilityIdentifier("reverse-pick")
              ReverseTool(title: tr("粘贴图片"), icon: "doc.on.clipboard", action: paste)
                .accessibilityIdentifier("reverse-paste")
              if input != nil {
                ReverseTool(title: tr("裁剪图片"), icon: "crop") { cropping = true }
                  .accessibilityIdentifier("reverse-crop")
                ReverseTool(title: tr("移除图片"), icon: "trash", destructive: true) { replace(nil) }
                  .accessibilityIdentifier("reverse-remove")
              }
            }
          }.disabled(querying).opacity(querying ? 0.55 : 1)
            .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
        }
        Section {
          if initializationFailed {
            ReverseRowAction(title: tr("重试"), icon: "arrow.clockwise") { attempt += 1 }
          } else if engines.isEmpty { Text(tr("没有启用的反搜服务")) }
          ForEach(engines) { engine in
            Toggle(isOn: Binding(get: { selected.contains(engine.key) }, set: { enabled in
              model.reset()
              if enabled { selected.insert(engine.key) } else { selected.remove(engine.key) }
            })) {
              Label { Text(engine.name ?? engine.key).lineLimit(nil).fixedSize(horizontal: false, vertical: true) } icon: {
                ParkSiteAvatar(key: engine.key, name: engine.name ?? engine.key, brandColor: engine.brandColor, size: 28)
              }
            }.toggleStyle(.switch).parkListRow(.regular).disabled(querying)
          }
        } header: { Text(tr("选择服务（可多选）")) } footer: {
          Text(tr("点击搜索后，图片会上传至所选服务；请勿上传私人或敏感图片"))
        }
        if model.pendingLens != nil {
          VStack(alignment: .leading, spacing: 4) {
            Label("Google Lens", systemImage: "safari").font(.headline)
            Text(tr("此反搜服务需要在应用内打开浏览器")).font(.callout).foregroundStyle(.secondary)
          }
        }
        if let note { Text(tr(note)).font(.callout).foregroundStyle(.secondary) }
        if !rows.isEmpty || !failures.isEmpty { resultList }
      }.parkInsetList()
      reverseActions
    }.nextCanvas()
  }

  private func uploadNotice(_ ids: [String]) -> String {
    let names = ids.compactMap { key in
      engines.first(where: { $0.key == key }).map { $0.name ?? key }
    }
    return tr("点击搜索后，图片会上传至所选服务；请勿上传私人或敏感图片") + "\n" + names.joined(separator: "、")
  }

  private var reverseActions: some View {
    Group {
      if querying {
        HStack(spacing: 14) {
          if model.running {
            VStack(alignment: .leading, spacing: 5) {
              Text("\(model.total - model.remaining) / \(model.total)").font(.footnote.monospacedDigit())
              ProgressView(value: Double(model.total - model.remaining), total: Double(max(1, model.total)))
                .accessibilityLabel(tr("识别结果"))
            }.frame(minWidth: 64, maxWidth: .infinity)
          } else { ProgressView(); Spacer(minLength: 0) }
          Button { cancelAll(); note = "已取消" } label: {
            ViewThatFits(in: .horizontal) {
              Label(tr("取消"), systemImage: "stop.fill").fixedSize()
              Image(systemName: "stop.fill")
            }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityLabel(tr("取消"))
        }.padding(.horizontal, 16).padding(.vertical, 4).parkGlass().frame(maxWidth: 560)
      } else if let pending = model.pendingLens, let plan = pending.lensPlan, let input {
        ReversePrimaryAction(title: tr("在浏览器中打开"), icon: "safari") {
          lens = LensRequest(plan: plan, batch: pending, image: input.png)
        }.accessibilityLabel("Google Lens · " + tr("在浏览器中打开"))
          .accessibilityIdentifier("reverse-lens-open")
      } else {
        ReversePrimaryAction(title: tr("开始反搜"), icon: "viewfinder") {
          targets = engines.map(\.key).filter(selected.contains)
        }.disabled(input == nil || selected.isEmpty).accessibilityIdentifier("reverse-start")
      }
    }.padding(.horizontal, ParkGap.page).padding(.vertical, 8)
  }

  private func cancelAll() {
    lens = nil
    imageEpoch = UUID()
    imageJob?.cancel()
    imageJob = nil
    model.cancel()
  }

  private func replace(_ new: SearchInputPicture?) {
    model.reset()
    input = new
  }

  private func prepare(_ operation: @escaping @Sendable () throws -> SearchInputPicture) {
    cancelAll()
    let token = imageEpoch
    imageJob = Task {
      defer { if imageEpoch == token { imageJob = nil } }
      do {
        let next = try await PictureDecoder.shared.decode(operation)
        try Task.checkCancellation()
        guard imageEpoch == token else { return }
        replace(next)
      } catch { if !Task.isCancelled && imageEpoch == token { note = "图片无法处理" } }
    }
  }

  private func paste(){
    #if os(iOS)
    let board=UIPasteboard.general
    let bytes=[UTType.png.identifier,UTType.jpeg.identifier,UTType.gif.identifier,UTType.tiff.identifier].lazy.compactMap{board.data(forPasteboardType:$0)}.first
    #else
    let board=NSPasteboard.general
    let bytes=board.data(forType:.png) ?? board.data(forType:.tiff)
    #endif
    guard let bytes else { note = "图片无法处理"; return }
    prepare { try SearchInputPicture.from(bytes) }
  }
  private func submit(_ keys:[String]){
    guard let input,!keys.isEmpty,!querying else{return}
    let ids=ReverseSearchScope.confirmed(keys,selection:selected,enabled:engines.map(\.key))
    guard !ids.isEmpty else{return}
    model.upload(ids, image: input.png, session: session, library: library,
                 fresh: Set(ids) == selected, remember: !incognito)
  }
  @ViewBuilder private var resultList:some View {
    Section(header:Text(tr("识别结果"))){
      if !failures.isEmpty {
        ForEach(failures.keys.sorted(),id:\.self) {key in Text((engines.first{$0.key==key}?.name ?? key)+" · "+tr(failures[key] ?? "加载失败"))}
        ReverseRowAction(title: tr("重试"), icon: "arrow.clockwise") {
          targets = engines.map(\.key).filter { failures[$0] != nil }
        }.disabled(querying)
      }
      if !rows.isEmpty {
        Picker(tr("识别结果"),selection:Binding(get:{model.active ?? ""},set:{model.active=$0})){
          ForEach(engines.filter{rows[$0.key] != nil}) {e in Text(e.name ?? e.key).tag(e.key)}
        }
        if let key=model.active,let matches=rows[key]{
          if matches.isEmpty {Text(tr("服务未返回候选结果"))}
          ForEach(Array(matches.enumerated()), id: \.offset) { _, row in
            Button { detail = .init(row: row) } label: {
              HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                  Text(row.title).font(.headline).multilineTextAlignment(.leading)
                  if let rank = row.similarity {
                    Text(tr("相似度 {score}%").replacingOccurrences(of: "{score}", with: String(rank)))
                      .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                  }
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
              }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).parkListRow(row.similarity == nil ? .compact : .large)
          }
          if model.batches[key]?.hasMore == true {
            ReverseRowAction(title: tr("查看全部结果"), icon: "plus.circle") {
              model.expand(key, session: session)
            }.disabled(querying)
          }
        }
      }
    }
  }
  private func matchView(_ row:AppleReverseResult)->some View {
    ErokoSheet(title: tr("识别结果"), closeTitle: tr("关闭"), close: { detail = nil }, actions: {}) {
      List {
      Text(row.title).font(.title2.bold()).textSelection(.enabled)
      if let d=row.description {Text(d)}
      if row.uncertain==true {Text(tr("服务标记为低可信候选，请核对"))}
      if let rank=row.similarity {Text(tr("相似度 {score}%").replacingOccurrences(of:"{score}",with:String(rank)))}
      if let episode=row.episode {Text(tr("第 {episode} 集").replacingOccurrences(of:"{episode}",with:episode))}
      if let start=row.from {Text(verbatim: row.to.map { String(format:"%.1f s – %.1f s",start,$0) } ?? String(format:"%.1f s",start))}
      ForEach(row.details.keys.sorted(),id:\.self) {key in
        if let value=row.details[key] {VStack(alignment:.leading){Text(key).font(.caption);Text(value).textSelection(.enabled)}}
      }
      if let target=row.url.flatMap(URL.init(string:)),["http","https"].contains(target.scheme?.lowercased() ?? ""),target.host != nil,target.user==nil,target.password==nil {
        ReverseRowAction(title: tr("打开原站"), icon: "safari") {
          openURL(target) { if !$0 { note = "无法打开原站" } }
        }
      }
      if let word = row.keyword, !word.isEmpty {
        ReverseRowAction(title: tr("搜索资源"), icon: "magnifyingglass") { detail = nil; keyword = word }
      }
      ForEach(Array(row.images.enumerated()), id: \.offset) { _, image in
        ReverseRowAction(title: image.label ?? tr("查看图片"), icon: "photo") { picture = .init(url: image.url) }
      }
      }.parkInsetList()
    }.sheet(item:$picture){item in ReversePreview(address:item.url,tr:tr,close:{picture=nil})}
  }
  private var historyView:some View {
    ErokoSheet(title: tr("反搜历史"), closeTitle: tr("关闭"), close: { showHistory = false }) {
      Button(role: .destructive) { erase = history.map(\.id) } label: {
        Label(tr("清空反搜历史"), systemImage: "trash")
      }.labelStyle(.iconOnly).accessibilityLabel(tr("清空反搜历史")).disabled(history.isEmpty)
    } content: {
      List{
        if historyProblem { ReverseRowAction(title: tr("重试"), icon: "arrow.clockwise") { Task { await readHistory() } } }
        else if history.isEmpty {Text(tr("暂无反搜历史"))}
        ForEach(history,id:\.id){entry in
          HStack(spacing: 12) {
            Button { Task { await restore(entry) } } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(entry.time).font(.headline)
                Text(entry.sources.joined(separator: "、")).font(.subheadline).foregroundStyle(.secondary)
              }
              .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
            }
            Button(role: .destructive) { erase = [entry.id] } label: {
              ParkControlIcon(symbol: "trash").foregroundStyle(.red)
            }.accessibilityLabel(tr("删除") + " · " + entry.time)
          }.buttonStyle(.plain).parkListRow(.large)
        }
      }.parkInsetList()
    }.task{await readHistory()}
    .alert(tr("删除"),isPresented:Binding(get:{!erase.isEmpty},set:{if !$0 {erase=[]}}),presenting:erase){ids in
      Button(tr("取消"),role:.cancel){}
      Button(tr("删除"),role:.destructive){Task{do{try await session.removeReverseHistory(ids);await readHistory()}catch{historyProblem=true}}}
    } message: { ids in
      Text(tr("将删除所选的 {count} 条反搜记录和本机保存的反搜图片，原图不受影响。")
        .replacingOccurrences(of: "{count}", with: String(ids.count)))
    }
  }
  private func restore(_ entry: AppleReverseHistoryEntry) async {
    do {
      let data = try await session.reverseHistoryPicture(entry.id)
      let restored = try await PictureDecoder.shared.decode { try SearchInputPicture.from(data) }
      guard showHistory else { return }
      replace(restored)
      selected = Set(entry.sources).intersection(Set(engines.map(\.key)))
      showHistory = false
    } catch { historyProblem = true }
  }
  private func readHistory() async {
    do{history=try await session.reverseHistoryEntries();historyProblem=false}catch{historyProblem=true}
  }
}

// No authenticated site session or direct URLSession request for a third-party result image.
private struct ReversePreview:View {
  let address:String
  let tr:(String)->String
  let close:()->Void
  @Environment(\.openURL) private var openURL
  @State private var image: CGImage?
  @State private var failed=false
  @State private var attempt=0
  var body:some View {
    ErokoSheet(title: tr("预览图"), closeTitle: tr("关闭"), close: close, actions: {}) {
      if let image {
        ErokoPicture(pixels: image, title: tr("预览图"), open: nil, maximumZoom: 6)
      } else {
        List {
          if let u = URL(string: address), ["https","http"].contains(u.scheme?.lowercased() ?? ""),
             let host = u.host, !host.isEmpty, u.user == nil, u.password == nil {
            Section(header: Text(host).textCase(nil)) {
              ReverseRowAction(title: tr("在浏览器中打开"), icon: "safari") {
                openURL(u) { if !$0 { failed = true } }
              }
              if failed { Text(tr("无法打开原站")) }
            }
          } else if !address.hasPrefix("data:") {
            Text(tr("无法打开原站"))
          } else if failed {
            ReverseRowAction(title: tr("图片加载失败，点击重试"), icon: "arrow.clockwise") { attempt += 1 }
          } else { ProgressView().frame(maxWidth: .infinity) }
        }.parkInsetList()
      }
    }.task(id:attempt){
      guard address.hasPrefix("data:") else{return}
      do {
        guard address.utf8.count<=524_288,let comma=address.firstIndex(of:","),
          ["data:image/png;base64","data:image/jpeg;base64","data:image/webp;base64","data:image/gif;base64"].contains(address[..<comma].lowercased()),
          let bytes=Data(base64Encoded:String(address[address.index(after:comma)...])) else{throw PictureFailure.invalid}
        image=try SearchInputPicture.from(bytes).image;failed=false
      } catch{failed=true}
    }
  }
}
