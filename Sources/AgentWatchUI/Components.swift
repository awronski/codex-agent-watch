import AgentWatchCore
import SwiftUI

extension AgentState {
    var tint: Color {
        switch self {
        case .active: Palette.green
        case .waiting: Palette.amber
        case .quiet, .unknown: .secondary
        case .finished: Palette.subdued
        case .interrupted: .orange
        case .failed: .red
        }
    }
}

struct StateMark: View {
    let state: AgentState
    var label = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                switch state {
                case .finished: Image(systemName: "checkmark.circle")
                case .failed: Image(systemName: "exclamationmark.circle.fill")
                case .interrupted: Image(systemName: "pause.circle")
                case .quiet, .unknown: Image(systemName: "circle.dashed")
                case .active, .waiting:
                    Circle().frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(.white.opacity(0.55), lineWidth: 0.6))
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(state.tint)
            .frame(width: 12, height: 12)
            if label { Text(state.rawValue).font(.system(size: 14)).foregroundStyle(Palette.subdued) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.rawValue)
        .help(state.explanation)
    }
}

struct UnseenBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            let label = count == 1 ? "1 new message" : "\(count) new messages"
            Text(count > 99 ? "99+" : String(count))
                .font(.system(size: 11, weight: .bold)).monospacedDigit()
                .lineLimit(1).foregroundStyle(.white).padding(.horizontal, 5)
                .frame(minWidth: 19, minHeight: 19)
                .background(Palette.blue, in: Capsule())
                .fixedSize().accessibilityLabel(label).help(label)
        }
    }
}

/// Only actual agents in this task are actionable. Never turn a name,
/// unverified path, or message-provided URL into a navigation target.
struct ParticipantRoute: View {
    let model: WatchModel
    let task: WorkTask
    let event: Activity
    var bidirectional = false
    var compact = false

    private var arrow: String { bidirectional ? "↔" : "→" }

    var body: some View {
        if compact {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                name(event.author)
                if let first = event.targets.first {
                    Text(arrow).allowsHitTesting(false)
                    name(first)
                    if event.targets.count > 1 {
                        Text("+\(event.targets.count - 1)").allowsHitTesting(false).help(event.targetNames)
                    }
                } else if let channel = event.channel {
                    Text("→ #" + channel).allowsHitTesting(false)
                }
            }.lineLimit(1)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    name(event.author)
                    ForEach(event.targets.indices, id: \.self) { index in
                        Text(index == 0 ? arrow : "·").foregroundStyle(.secondary)
                        name(event.targets[index])
                    }
                }.fixedSize()
                VStack(alignment: .leading, spacing: 6) {
                    name(event.author)
                    ForEach(event.targets.indices, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(arrow).foregroundStyle(.secondary)
                            name(event.targets[index])
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func name(_ person: Participant) -> some View {
        if task.agents.contains(where: { $0.id == person.id }) {
            Button { model.follow(person, in: task.id) } label: {
                Text(verbatim: person.name).multilineTextAlignment(.leading)
            }
            .buttonStyle(ParticipantStyle(compact: compact))
            .accessibilityLabel("Show \(person.name) activity")
            .accessibilityIdentifier("participant-\(event.id)-\(person.id)")
            .help("Show \(person.name) activity · \(person.path)")
        } else {
            Text(verbatim: person.name).allowsHitTesting(!compact)
        }
    }
}

private struct ParticipantStyle: ButtonStyle {
    let compact: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(compact && !hovering ? Color.primary : Palette.accent)
            .underline(hovering)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

struct Monogram: View {
    let person: Participant
    var size: CGFloat = 31
    private var color: Color {
        if person.path == "/root" { return Color(red: 0.88, green: 0.53, blue: 0.06) }
        let choices: [Color] = [
            .blue, .indigo, Color(red: 0.05, green: 0.49, blue: 0.48),
            .purple, Color(red: 0.16, green: 0.45, blue: 0.68),
            Color(red: 0.17, green: 0.50, blue: 0.33), Color(red: 0.68, green: 0.29, blue: 0.42),
            Color(red: 0.59, green: 0.36, blue: 0.21), Color(red: 0.26, green: 0.38, blue: 0.70),
            Color(red: 0.45, green: 0.40, blue: 0.61), Color(red: 0.59, green: 0.32, blue: 0.52)
        ]
        let index = person.name.utf8.reduce(0) { ($0 * 31 + Int($1)) % choices.count }
        return choices[index]
    }

    var body: some View {
        Text(String(person.name.prefix(1)).uppercased())
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct TaskSymbol: View {
    let task: WorkTask
    var size: CGFloat = 23

    private var icon: String {
        let words = Set(task.title.lowercased().split { !$0.isLetter }.map(String.init))
        if !words.isDisjoint(with: ["search", "find", "research", "wyszukiwanie"]) { return "magnifyingglass" }
        if !words.isDisjoint(with: ["pdf", "invoice", "report", "document", "raport"]) { return "doc.text" }
        if !words.isDisjoint(with: ["orders", "cart", "store", "checkout", "zakupy"]) { return "cart" }
        if !words.isDisjoint(with: ["test", "testing", "tests", "review", "audit"]) { return "checklist" }
        if !words.isDisjoint(with: ["fix", "bug", "debug", "napraw"]) { return "wrench.and.screwdriver" }
        return task.agents.count > 1 ? "person.2" : "bubble.left"
    }

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(icon == "doc.text" ? Color.orange : Palette.accent)
            .frame(width: size * 1.25, height: size * 1.3)
            .accessibilityHidden(true)
    }
}

struct Stamp: View {
    let date: Date
    var body: some View {
        Text(display)
            .font(.system(size: 13)).monospacedDigit()
            .foregroundStyle(Palette.subdued)
            .lineLimit(1).fixedSize()
            .help(date.formatted(date: .complete, time: .standard))
    }
    private var display: String {
        if Calendar.current.isDateInToday(date) { return date.formatted(.dateTime.hour().minute()) }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct RowStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 8
    var sidebar = false

    func makeBody(configuration: Configuration) -> some View {
        RowContent(configuration: configuration, style: self)
    }

    private struct RowContent: View {
        let configuration: ButtonStyle.Configuration
        let style: RowStyle
        @State private var hover = false
        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: style.radius, style: .continuous)
                        .fill(style.selected ? (style.sidebar ? Palette.selected : Palette.selection) :
                              configuration.isPressed ? Color.primary.opacity(0.09) : hover ? Palette.hover : Color.clear)
                }
                .onHover { hover = $0 }
        }
    }
}

struct TaskFilterMenu: View {
    @Bindable var model: WatchModel
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Path { path in
                path.move(to: CGPoint(x: 1, y: 2))
                path.addLine(to: CGPoint(x: 17, y: 2))
                path.addLine(to: CGPoint(x: 11, y: 9))
                path.addLine(to: CGPoint(x: 11, y: 17))
                path.addLine(to: CGPoint(x: 7, y: 15))
                path.addLine(to: CGPoint(x: 7, y: 9))
                path.closeSubpath()
            }
            .stroke(style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
            .frame(width: 18, height: 18)
            .foregroundStyle(model.activeOnly ? Palette.accent : Palette.subdued)
            .frame(width: 31, height: 30)
        }
        .buttonStyle(RowStyle(selected: model.activeOnly))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                option("All tasks", !model.activeOnly) { model.activeOnly = false }
                option("Running and waiting", model.activeOnly) { model.activeOnly = true }
                if model.isFiltering {
                    Divider().padding(.vertical, 3)
                    option("Clear filters", false) { model.clearFilters() }
                }
            }.padding(7).frame(width: 204)
        }
        .help("Filter tasks")
        .accessibilityLabel("Filter tasks")
        .accessibilityIdentifier("task-filter")
    }

    private func option(_ title: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            isPresented = false
            action()
        } label: {
            HStack {
                Image(systemName: "checkmark").foregroundStyle(Palette.accent).opacity(selected ? 1 : 0)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 7).frame(height: 30)
        }
        .buttonStyle(RowStyle())
    }
}

struct EmptyPanel: View {
    let title: String
    let icon: String
    let description: String
    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(description).frame(maxWidth: 380)
        }
    }
}
