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

    private var assignedDisplays: [DisplayBoardSection] {
        model.displaySections.filter { !choices(for: $0).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if assignedDisplays.isEmpty && model.unavailableDisplaySections.isEmpty {
                Text("No Display destinations available")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 48)
            } else {
                if !assignedDisplays.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(assignedDisplays) { section in
                                display(section)
                                    .frame(width: displayWidth)
                            }
                        }
                        .padding(10)
                    }
                    .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                ForEach(model.unavailableDisplaySections) { section in
                    VStack(alignment: .leading, spacing: 5) {
                        Label("\(section.displayName) · Unavailable Display", systemImage: "display.trianglebadge.exclamationmark")
                            .foregroundStyle(.secondary)
                        let cardsByDesktop = Dictionary(grouping: section.cards, by: \.desktopNumber)
                        ForEach(cardsByDesktop.keys.sorted(), id: \.self) { number in
                            HStack(spacing: 5) {
                                Text("Desktop \(number)")
                                iconStrip(cardsByDesktop[number, default: []], context: "Unavailable Display")
                            }
                        }
                    }
                }
            }
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Configured Display map")
    }

    private var displayWidth: CGFloat {
        let count = max(assignedDisplays.count, 1)
        let width = MenuBarView.width - 28
        return max(146, (width - 20 - CGFloat(count - 1) * 12) / CGFloat(count))
    }

    private func choices(for section: DisplayBoardSection) -> [DesktopColumn] {
        section.availableColumns.filter { !$0.cards.isEmpty }
            + section.unavailableDesktops.map { DesktopColumn(number: $0.desktopNumber, cards: $0.cards) }
    }

    private func selection(in section: DisplayBoardSection) -> Int? {
        let columns = choices(for: section)
        if let selected = selectedDesktops[section.id], columns.contains(where: { $0.number == selected }) {
            return selected
        }
        return columns.first?.number
    }

    private func display(_ section: DisplayBoardSection) -> some View {
        let columns = choices(for: section)
        let selected = selection(in: section)
        let cards = columns.first(where: { $0.number == selected })?.cards ?? []
        let unavailable = section.unavailableDesktops.contains { $0.desktopNumber == selected }
        return VStack(spacing: 6) {
            Text(section.displayName)
                .fontWeight(.semibold)
                .lineLimit(2)
                .frame(height: 28)
                .help(section.displayName + (section.isMain ? " · Main Display" : ""))

            VStack(spacing: 0) {
                desktopPreview(cards: cards, unavailable: unavailable)
                    .aspectRatio(aspectRatio(for: section), contentMode: .fit)
                    .frame(maxHeight: 104)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.6), lineWidth: 3) }
                Rectangle()
                    .fill(Color.primary.opacity(0.4))
                    .frame(width: 14, height: 5)
                Capsule()
                    .fill(Color.primary.opacity(0.4))
                    .frame(width: 48, height: 3)
            }
            .frame(height: 112, alignment: .bottom)

            if columns.count <= 2 {
                HStack(spacing: 3) {
                    ForEach(columns) { column in
                        Button {
                            selectedDesktops[section.id] = column.number
                        } label: {
                            Text("Desktop \(column.number)")
                                .padding(.horizontal, 4)
                                .frame(minHeight: 23)
                                .background(selected == column.number ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(selected == column.number ? Color.accentColor : Color.primary.opacity(0.12))
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(desktopTitle(column.number, in: section))
                        .accessibilityAddTraits(selected == column.number ? [.isSelected] : [])
                        .help("Preview \(desktopTitle(column.number, in: section)) on \(section.displayName)")
                    }
                }
            } else {
                Picker("Desktop on \(section.displayName)", selection: Binding(
                    get: { selection(in: section) ?? columns[0].number },
                    set: { selectedDesktops[section.id] = $0 }
                )) {
                    ForEach(columns) { column in
                        Text(desktopTitle(column.number, in: section)).tag(column.number)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
            }

            if unavailable, let selected {
                Text(desktopTitle(selected, in: section))
                    .foregroundStyle(unavailable ? Color.orange : Color.secondary)
                    .lineLimit(1)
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
        .accessibilityLabel(section.displayName)
    }

    private func aspectRatio(for section: DisplayBoardSection) -> CGFloat {
        guard let bounds = model.menuBarDisplayBounds(for: section.display),
              bounds.width > 0, bounds.height > 0 else { return 1.6 }
        return CGFloat(bounds.width / bounds.height)
    }

    private func desktopTitle(_ number: Int, in section: DisplayBoardSection) -> String {
        section.unavailableDesktops.contains(where: { $0.desktopNumber == number })
            ? "Unavailable Desktop \(number)"
            : "Desktop \(number)"
    }

    private func desktopPreview(cards: [BoardCard], unavailable: Bool) -> some View {
        let groups = layoutGroups(cards)
        return GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let windows = groups.compactMap { group in
                group.first?.layout.map { (frame: $0.targetFrame(in: bounds), cards: group) }
            }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.indigo.opacity(0.13))
                if groups.isEmpty {
                    Text(cards.isEmpty ? "No Assignments" : "No Layouts")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(windows.indices, id: \.self) { index in
                    let frame = windows[index].frame
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.9))
                        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(Color.indigo.opacity(0.45)) }
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: bounds.height - frame.midY)
                }
                ForEach(windows.indices, id: \.self) { index in
                    let window = windows[index]
                    layoutIcons(window.cards)
                        .frame(width: window.frame.width, height: window.frame.height)
                        .position(x: window.frame.midX, y: bounds.height - window.frame.midY)
                }
                if unavailable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(4)
                        .accessibilityLabel("Unavailable Desktop")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .help("Configured Layouts, not live windows. Overlapping Layouts remain overlapping.")
    }

    private func layoutGroups(_ cards: [BoardCard]) -> [[BoardCard]] {
        var groups: [[BoardCard]] = []
        for card in cards where card.layout?.isValid == true {
            if let index = groups.firstIndex(where: { $0.first?.layout == card.layout }) {
                groups[index].append(card)
            } else {
                groups.append([card])
            }
        }
        return groups
    }

    private func layoutIcons(_ cards: [BoardCard]) -> some View {
        GeometryReader { geometry in
            let size = max(3, min(22, geometry.size.height - 4, (geometry.size.width - 4) / CGFloat(cards.count)))
            HStack(spacing: 0) {
                ForEach(cards) { card in
                    appIcon(card, size: size, context: "Configured Layout")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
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
