import ParkCore
import SwiftUI

/// Common interaction geometry for the library, offline queue and timeline.
struct CollectionCommand: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var iconHeight: CGFloat = 25
    let title: String
    let icon: String
    var tint: Color? = nil
    var inline = false

    var body: some View {
        let horizontal = inline || typeSize.isAccessibilitySize
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 5))
        layout {
            Image(systemName: icon)
                .font(horizontal ? .body.weight(.semibold) : .title3.weight(.medium))
                .foregroundStyle(tint ?? NextTheme.tint(scheme))
                .frame(minWidth: typeSize.isAccessibilitySize ? iconHeight : 22, minHeight: iconHeight)
                .accessibilityHidden(true)
            Text(title).font(horizontal ? .subheadline.weight(.semibold) : .footnote.weight(.medium))
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .center).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, horizontal ? 8 : 4)
        .padding(.vertical, horizontal ? 7 : 10)
        .frame(maxWidth: .infinity, minHeight: horizontal ? 54 : 68,
               alignment: typeSize.isAccessibilitySize ? .leading : (inline ? .center : .top))
        .contentShape(Rectangle())
    }
}

struct CollectionCommands<Content: View>: View {
    @Environment(\.sizeCategory) private var size
    @Environment(\.colorScheme) private var scheme
    var columns = 4
    @ViewBuilder let content: () -> Content

    var body: some View {
        let count = size.isAccessibilityCategory ? 1 : (size >= .extraExtraLarge ? min(2, columns) : columns)
        let column = GridItem(.flexible(minimum: 44), spacing: 0, alignment: columns == 2 ? .center : .top)
        LazyVGrid(columns: Array(repeating: column, count: count), spacing: 0) {
            content()
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .padding(.horizontal, 4)
        .overlay {
            if columns == 2 && count == 2 {
                HStack { Divider() }.padding(.vertical, 15).allowsHitTesting(false)
            }
        }
        .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct CollectionFilter: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let icon: String
    var active = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(NextTheme.tint(scheme))
            Text(title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
        }.font(.subheadline.weight(.semibold))
            .foregroundStyle(active ? NextTheme.tint(scheme) : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
    }
}

struct CollectionScope: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            Text(name).font(.subheadline.weight(chosen ? .bold : .medium))
                .foregroundStyle(chosen ? Color.primary : .secondary)
                .padding(.horizontal, 3).padding(.vertical, 10)
                .frame(minWidth: 44, minHeight: 44)
                .overlay(alignment: .bottom) {
                    Capsule().fill(chosen ? NextTheme.tint(scheme) : Color.clear).frame(height: 3)
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

extension View {
    func collectionScopeBar() -> some View {
        padding(.bottom, 6)
            .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    }

    func collectionSelectionBar() -> some View {
        buttonStyle(.plain)
            .padding(.horizontal, ParkGap.page).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .parkGlass()
            .padding(.horizontal, ParkGap.page).padding(.vertical, 6)
            .frame(maxWidth: 1060)
    }
}

/// Keep the count between the two actions. Long translations and larger
/// Dynamic Type sizes get a separate line rather than squeezing the buttons.
struct CollectionSelectionHeader<Leading: View, Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let count: String
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        let title = Text(count).font(.subheadline.bold().monospacedDigit()).foregroundStyle(Color.primary)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                leading().fixedSize().frame(maxWidth: .infinity, alignment: .leading)
                title.fixedSize()
                trailing().fixedSize().frame(maxWidth: .infinity, alignment: .trailing)
            }
            VStack(spacing: 4) {
                title.multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    leading()
                    Spacer(minLength: 0)
                    trailing()
                }
            }.fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(NextTheme.tint(scheme))
    }
}

/// A narrow grid cell should move metadata such as a timestamp or file size
/// onto its own line instead of truncating either half of the row.
struct CollectionMetadata<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                leading().fixedSize()
                Spacer(minLength: 0)
                trailing().fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                leading()
                trailing()
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CollectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 23, weight: .medium))
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? Color.white : Color.primary, NextTheme.accent)
            .frame(width: 32, height: 32).parkGlass(in: Circle())
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct CollectionLayoutButton: View {
    let grid: Bool
    let tr: (String) -> String
    let change: () -> Void

    var body: some View {
        Button(action: change) {
            ParkControlIcon(symbol: grid ? "list.bullet" : "square.grid.2x2")
        }.parkRoundButton().accessibilityLabel(Text(tr(grid ? "切换为列表" : "切换为网格")))
    }
}

/// Preference restoration and user edits share a generation. An initial read
/// must never roll back a layout the user just changed on a slow device.
@MainActor @Observable private final class DownloadLayout {
    private(set) var grid = false
    private(set) var saving = false
    private(set) var failed = false
    @ObservationIgnored private var revision = 0

    func restore(_ session: ProgressSession) async {
        guard !saving else { return }
        revision &+= 1
        let stamp = revision
        do {
            let value = try await session.downloadDisplayMode()
            try Task.checkCancellation()
            guard stamp == revision else { return }
            grid = value == "grid"
            failed = false
        } catch { if !Task.isCancelled && stamp == revision { failed = true } }
    }

    func toggle(_ session: ProgressSession) {
        guard !saving else { return }
        revision &+= 1
        saving = true
        failed = false
        grid.toggle()
        let choice = grid
        Task {
            defer { saving = false }
            do { try await session.setDownloadDisplayMode(choice ? "grid" : "list") }
            catch { grid = !choice; failed = true }
        }
    }
}

@MainActor struct NextDownloads: View {
    let selection: DownloadSelection
    let works: [LibraryWork]
    let index: NextLibraryIndex
    let session: ProgressSession
    let allowRemote: Bool
    let tr: (String) -> String
    let showRecordings: () -> Void
    let showExports: () -> Void
    let manageCategories: () -> Void
    let retry: () -> Void
    let details: (LibraryWork) -> Void
    let open: (LibraryWork, String) -> Void

    @Environment(DownloadQueue.self) private var queue
    @Environment(\.sizeCategory) private var textSize
    @State private var layout = DownloadLayout()
    @State private var restoreAttempt = 0

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: textSize >= .extraExtraLarge ? 232 : 151), spacing: 14, alignment: .top)]
    }

    var body: some View {
        let visible = selection.filtered(index.downloads)
        let damaged = selection.status == nil || selection.status == 4 ? index.damaged : []
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                DownloadControls(selection: selection, allWorks: index.downloads,
                    session: session, tr: tr, showExports: showExports,
                    manageCategories: manageCategories, showRecordings: showRecordings)
                heading(count: visible.count)
                if layout.failed || queue.failed {
                    Button {
                        if layout.failed { restoreAttempt += 1 }
                        if queue.failed { queue.refresh(); retry() }
                    } label: {
                        Label(tr("操作失败，请重试"), systemImage: "arrow.clockwise")
                    }.parkSecondary().controlSize(.large)
                }
                ForEach(damaged, id: \.libraryID) { work in
                    InvalidDownloadRow(work: work, session: session, tr: tr)
                }
                // Direct game downloads are managed by a different store and
                // must never take part in chapter or photo batch operations.
                GameQueueRows(session: session, media: selection.kind, status: selection.status,
                              showEmpty: visible.isEmpty && damaged.isEmpty, tr: tr)
                if layout.grid {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                        cards(visible)
                    }
                } else { cards(visible) }
            }
            .padding(.horizontal, ParkGap.page)
            .padding(.top, 8).padding(.bottom, 28)
            .frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }.parkScroll().nextCanvas()
        .task(id: RestoreRequest(session: session.artworkID, attempt: restoreAttempt)) {
            await layout.restore(session)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selection.selecting {
                DownloadBatchBar(selection: selection, works: visible, session: session, tr: tr)
            }
        }
    }

    private struct RestoreRequest: Equatable {
        let session: UUID
        let attempt: Int
    }

    private func heading(count: Int) -> some View {
        HStack(spacing: 10) {
            Text(tr("下载任务")).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if count > 0 {
                Text(String(count)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            CollectionLayoutButton(grid: layout.grid, tr: tr, change: { layout.toggle(session) })
                .disabled(layout.saving).accessibilityIdentifier("download-layout")
            if !selection.selecting {
                Button { selection.selecting = true } label: {
                    ParkControlIcon(symbol: "checkmark.circle")
                }.parkRoundButton().disabled(count == 0)
                    .accessibilityLabel(Text(tr("批量选择"))).accessibilityIdentifier("download-select")
            }
        }
    }

    private func cards(_ rows: [LibraryWork]) -> some View {
        ForEach(rows, id: \.libraryID) { work in
            DownloadTaskCard(session: session, work: work, grid: layout.grid,
                allowRemote: allowRemote, selection: selection, tr: tr,
                follow: { action in
                    guard !selection.selecting else { return }
                    switch action {
                    case .resume(let chapter): open(work, chapter)
                    case .details: details(work)
                    case .unavailable: break
                    }
                }, read: { open(work, $0) })
        }
    }
}
