import DeskLayouterCore
import SwiftUI

/// A read-only view of configured destinations and Layouts, independent of the
/// Desktop currently visible in macOS.
struct MenuBarDisplayMap: View {
    @ObservedObject var model: EditorModel
    @State private var selectedDesktops: [String: Int] = [:]

    init(model: EditorModel, selectedDestination: DesktopAddress? = nil) {
        self.model = model
        _selectedDesktops = State(initialValue: selectedDestination.map {
            [$0.display.colorSyncUUID.lowercased(): $0.desktopNumber]
        } ?? [:])
    }

    private struct MapDisplay: Identifiable {
        let display: DisplayIdentity
        let displayName: String
        let columns: [DesktopColumn]
        let unavailableDesktops: Set<Int>
        let isUnavailable: Bool
        let isMain: Bool

        var id: String { display.colorSyncUUID.lowercased() }
    }

    private var displays: [MapDisplay] {
        model.displaySections.compactMap { section in
            let columns = section.availableColumns.filter { !$0.cards.isEmpty }
                + section.unavailableDesktops.map { DesktopColumn(number: $0.desktopNumber, cards: $0.cards) }
            guard columns.contains(where: { !$0.cards.isEmpty }) else { return nil }
            return MapDisplay(
                display: section.display, displayName: section.displayName, columns: columns.sorted { $0.number < $1.number },
                unavailableDesktops: Set(section.unavailableDesktops.map(\.desktopNumber)),
                isUnavailable: false, isMain: section.isMain
            )
        } + model.unavailableDisplaySections.map { section in
            let grouped = Dictionary(grouping: section.cards, by: \.desktopNumber)
            return MapDisplay(
                display: section.display, displayName: section.displayName,
                columns: grouped.keys.sorted().map { DesktopColumn(number: $0, cards: grouped[$0, default: []]) },
                unavailableDesktops: [], isUnavailable: true, isMain: false
            )
        }
    }

    var body: some View {
        Group {
            if displays.isEmpty {
                Text("No Display destinations available")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 48)
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(displays) { section in
                            display(section)
                                .frame(width: displayWidth)
                        }
                    }
                    .padding(10)
                }
                .background(Color.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.indigo.opacity(0.14)) }
            }
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Configured Display map")
    }

    private var displayWidth: CGFloat {
        let count = max(displays.count, 1)
        let width = MenuBarView.width - 28
        return max(162, (width - 20 - CGFloat(count - 1) * 12) / CGFloat(count))
    }

    private func selection(in section: MapDisplay) -> Int? {
        if let selected = selectedDesktops[section.id], section.columns.contains(where: { $0.number == selected }) {
            return selected
        }
        return section.columns.first(where: { !$0.cards.isEmpty })?.number ?? section.columns.first?.number
    }

    private func display(_ section: MapDisplay) -> some View {
        let selected = selection(in: section)
        let cards = section.columns.first(where: { $0.number == selected })?.cards ?? []
        let unavailableDesktop = selected.map { section.unavailableDesktops.contains($0) } ?? false
        let aspect = aspectRatio(for: section)
        return VStack(spacing: 6) {
            Text(section.displayName)
                .fontWeight(.semibold)
                .lineLimit(2)
                .frame(height: 28)
                .help(section.displayName + (section.isMain ? " · Main Display" : ""))

            VStack(spacing: 0) {
                desktopPreview(cards: cards)
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxHeight: 122)
                    .padding(3)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.indigo.opacity(0.65), lineWidth: 3) }
                if model.menuBarDisplaySection(for: section.display)?.isBuiltIn == true {
                    Capsule()
                        .fill(Color.indigo.opacity(0.5))
                        .frame(width: min(displayWidth, 122 * aspect + 12), height: 3)
                        .padding(.top, 2)
                } else {
                    Rectangle()
                        .fill(Color.indigo.opacity(0.5))
                        .frame(width: 14, height: 5)
                    Capsule()
                        .fill(Color.indigo.opacity(0.5))
                        .frame(width: 48, height: 3)
                }
            }
            .frame(height: 136, alignment: .bottom)

            if section.isUnavailable {
                Label("Unavailable Display", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("Saved Assignments and Layouts for \(section.displayName). This Display is unavailable.")
            }

            MenuBarPillRows(alignment: .center, spacing: 4) {
                ForEach(section.columns) { column in
                    MenuBarPill(title: "Desktop \(column.number)", isSelected: selected == column.number) {
                        selectedDesktops[section.id] = column.number
                    }
                    .accessibilityLabel(desktopTitle(column.number, in: section))
                    .help("Preview \(desktopTitle(column.number, in: section)) on \(section.displayName)")
                }
            }
            .frame(maxWidth: .infinity)

            if unavailableDesktop, let selected {
                Label("Unavailable Desktop \(selected)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            let unpositioned = cards.filter { $0.layout?.isValid != true }
            if !unpositioned.isEmpty {
                HStack(spacing: 4) {
                    Text("No Layout").foregroundStyle(.secondary)
                    iconStrip(unpositioned, context: "No Layout")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.displayName + (section.isUnavailable ? ", Unavailable Display" : ""))
    }

    private func aspectRatio(for section: MapDisplay) -> CGFloat {
        guard !section.isUnavailable,
              let bounds = model.menuBarDisplaySection(for: section.display)?.bounds,
              bounds.width > 0, bounds.height > 0 else { return 1.6 }
        return CGFloat(bounds.width / bounds.height)
    }

    private func desktopTitle(_ number: Int, in section: MapDisplay) -> String {
        section.unavailableDesktops.contains(number)
            ? "Unavailable Desktop \(number)"
            : "Desktop \(number)" + (section.isUnavailable ? ", Unavailable Display" : "")
    }

    private struct PreviewWindow {
        let card: BoardCard
        let layoutFrame: CGRect
        let frame: CGRect
        let titleHeight: CGFloat
        let iconInTitle: Bool
    }

    private func previewWindows(_ cards: [BoardCard], in bounds: CGRect) -> [PreviewWindow] {
        let positioned = cards.compactMap { card -> (card: BoardCard, frame: CGRect)? in
            guard let layout = card.layout, layout.isValid else { return nil }
            let target = layout.targetFrame(in: bounds)
            return (card, CGRect(x: target.minX, y: bounds.maxY - target.maxY, width: target.width, height: target.height))
        }.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
        var windows: [PreviewWindow] = []
        for (card, target) in positioned {
            let overlapCount = positioned.count { $0.card.id != card.id && !target.intersection($0.frame).isEmpty }
            let frame = target.insetBy(dx: min(2, target.width / 8), dy: min(2, target.height / 8))
            let titleHeight = overlapCount == 0 ? min(5, frame.height) : min(20, frame.height / CGFloat(overlapCount + 1))
            var top = frame.minY
            // Reveal each app inside its assigned Layout; the outline retains the actual footprint.
            for previous in windows where previous.frame.minX < frame.maxX && previous.frame.maxX > frame.minX {
                if previous.frame.minY < top + titleHeight && previous.frame.minY + previous.titleHeight > top {
                    top = previous.frame.minY + previous.titleHeight
                }
            }
            top = min(top, max(frame.minY, frame.maxY - titleHeight))
            let inset: CGFloat = top > frame.minY ? min(4, frame.width / 8) : 0
            let preview = CGRect(x: frame.minX + inset, y: top, width: frame.width - inset * 2, height: frame.maxY - top)
            windows.append(PreviewWindow(card: card, layoutFrame: frame, frame: preview, titleHeight: titleHeight, iconInTitle: overlapCount > 0))
        }
        return windows
    }

    private func desktopPreview(cards: [BoardCard]) -> some View {
        GeometryReader { geometry in
            let windows = previewWindows(cards, in: CGRect(origin: .zero, size: geometry.size))
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.indigo.opacity(0.14))
                if windows.isEmpty {
                    Text(cards.isEmpty ? "No Assignments" : "No Layouts")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(windows.indices, id: \.self) { index in
                    let window = windows[index]
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.indigo.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .frame(width: window.layoutFrame.width, height: window.layoutFrame.height)
                        .position(x: window.layoutFrame.midX, y: window.layoutFrame.midY)
                        .accessibilityHidden(true)
                }
                ForEach(windows.indices, id: \.self) { index in
                    let window = windows[index]
                    miniWindow(window)
                        .frame(width: window.frame.width, height: window.frame.height, alignment: .top)
                        .position(x: window.frame.midX, y: window.frame.midY)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .help("Configured Layouts, not live windows. Overlapping windows use inset, stacked previews within their Layout outlines.")
    }

    private func miniWindow(_ window: PreviewWindow) -> some View {
        let card = window.card
        let iconHeight = window.iconInTitle ? window.titleHeight : window.frame.height
        let iconSize = min(window.iconInTitle ? 14 : 22, iconHeight * 0.8, window.frame.width * 0.8)
        return ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor)
            Rectangle()
                .fill(Color.indigo.opacity(0.13))
                .frame(height: window.titleHeight)
            appIcon(card, size: iconSize, context: "Configured Layout")
                .frame(maxWidth: .infinity, maxHeight: window.iconInTitle ? window.titleHeight : .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(Color.indigo.opacity(0.48)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(card.presentedName), Desktop \(card.desktopNumber), Configured Layout\(card.isApplicationAvailable ? "" : ", application unavailable")")
        .help("\(card.presentedName) · Desktop \(card.desktopNumber) · Configured Layout\(card.isApplicationAvailable ? "" : " · Application unavailable")")
    }

    private func iconStrip(_ cards: [BoardCard], context: String) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(cards) { card in
                    appIcon(card, size: 18, context: context)
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(height: 20)
    }

    private func appIcon(_ card: BoardCard, size: CGFloat, context: String) -> some View {
        Group {
            if let icon = model.icon(forBundleIdentifier: card.bundleIdentifier) {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.fill").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .opacity(card.isApplicationAvailable ? 1 : 0.5)
        .accessibilityLabel("\(card.presentedName), Desktop \(card.desktopNumber), \(context)\(card.isApplicationAvailable ? "" : ", application unavailable")")
        .help("\(card.presentedName) · Desktop \(card.desktopNumber) · \(context)\(card.isApplicationAvailable ? "" : " · Application unavailable")")
    }
}
