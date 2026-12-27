import AgentWatchCore
import SwiftUI

struct TaskView: View {
    @Bindable var model: WatchModel
    let task: WorkTask
    let agent: Agent?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let agent { agentHeader(agent) }
                else { taskHeader }
            }
            .padding(.horizontal, 23).padding(.top, 21).padding(.bottom, 19)
            Divider().padding(.horizontal, 23)
            Feed(model: model, task: task, agent: agent)
        }
    }

    private var taskHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                TaskSymbol(task: task, size: 24)
                Text(task.title).font(.system(size: 25, weight: .bold))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .help(task.title)
                HStack(spacing: 6) {
                    if task.isLive {
                        Circle().fill(task.activeCount > 0 ? Palette.green : Palette.amber)
                            .frame(width: 10, height: 10)
                    }
                    Text(task.statusLine).font(.system(size: 15)).foregroundStyle(Palette.subdued)
                }.fixedSize()
                Spacer(minLength: 0)
            }
        }
    }

    private func agentHeader(_ agent: Agent) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Button(model.project?.name ?? "All tasks") { model.selectAll() }.lineLimit(1)
                Image(systemName: "chevron.right").font(.caption)
                Button(task.title) { model.selectTask(task) }.lineLimit(1).truncationMode(.middle).help(task.title)
                Image(systemName: "chevron.right").font(.caption)
                Text(agent.person.name).fontWeight(.semibold).lineLimit(1)
            }
            .buttonStyle(.plain).foregroundStyle(Palette.accent).font(.system(size: 13))
            HStack(spacing: 12) {
                Monogram(person: agent.person, size: 36)
                Text(agent.person.name).font(.system(size: 24, weight: .bold)).lineLimit(1)
                    .help(agent.person.path)
                StateMark(state: agent.state, label: true)
                Spacer(minLength: 5)
                Stamp(date: agent.lastActive)
            }
            if agent.focus != agent.summary && agent.focus != agent.state.rawValue {
                Text(agent.focus).font(.system(size: 19, weight: .semibold))
                    .lineLimit(1).help(agent.focus)
            }
            Text(agent.summary).font(.system(size: 16)).foregroundStyle(Palette.subdued)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Feed: View {
    @Bindable var model: WatchModel
    let task: WorkTask
    let agent: Agent?

    var body: some View {
        let feed = model.feed
        let selectedID = model.inspector?.id
        let scrollRevision = model.scrollRevision
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Text(agent.map { $0.person.name + " activity" } ?? "Task activity")
                    .font(.system(size: 21, weight: .bold)).lineLimit(1)
                Spacer(minLength: 0)
                if feed.hasNew {
                    Button("New ↑") { model.catchUp() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .help("Show new activity")
                }
                ReadingMode(originals: $model.showOriginals)
            }
            .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 9)
            MessageFilters(model: model, emptyCount: feed.emptyCount)
                .padding(.horizontal, 23).padding(.bottom, 12)
            Divider().padding(.horizontal, 23)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if feed.groups.isEmpty {
                        let filtering = model.isFiltering
                        if model.hideEmptyMessages && feed.emptyCount > 0 {
                            EmptyPanel(title: "Only contacts without text", icon: "lock",
                                       description: "Uncheck “Hide empty messages” to see who contacted whom and when.")
                                .frame(maxWidth: .infinity).padding(.top, 25)
                        } else {
                            EmptyPanel(
                                title: filtering ? "No matching activity" : "No activity recorded yet",
                                icon: filtering ? "magnifyingglass" : "bubble.left.and.bubble.right",
                                description: filtering ? "Try a different term or activity type." :
                                    "Public updates, board posts and recorded contacts will appear here."
                            ).frame(maxWidth: .infinity).padding(.top, 25)
                        }
                    } else {
                        ForEach(feed.groups) { group in
                            ActivityRow(model: model, task: task, group: group, originals: model.showOriginals,
                                        selected: selectedID == group.id)
                                .padding(.vertical, 3)
                            Divider().padding(.horizontal, 10)
                        }
                    }
                    if task.hasEarlier {
                        Button(model.moreInProgress ? "Loading…" : "Load earlier activity") {
                            model.earlier()
                        }
                        .disabled(model.moreInProgress)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                }
                .padding(.horizontal, 12)
            }
            .id(scrollRevision)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 12
            } action: { _, away in
                guard scrollRevision == model.scrollRevision, model.scope.task == task.id,
                      model.scope.agent == agent?.id else { return }
                model.setAwayFromTop(away)
            }
        }
    }
}

private struct MessageFilters: View {
    @Bindable var model: WatchModel
    let emptyCount: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                types(compact: false)
                Spacer(minLength: 12)
                // Keep the same layout as the hidden count changes with the selection.
                visibility.frame(width: 260, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 9) {
                ViewThatFits(in: .horizontal) {
                    types(compact: false)
                    types(compact: true)
                }
                visibility
            }
        }
        .font(.system(size: 13))
    }

    private var visibility: some View {
        HStack(spacing: 8) {
            Toggle("Hide empty messages", isOn: $model.hideEmptyMessages)
                .toggleStyle(.checkbox).fixedSize()
                .help("Hide contacts with no readable message body. This does not remove them from Codex.")
                .accessibilityIdentifier("hide-empty-messages")
            if model.hideEmptyMessages && emptyCount > 0 {
                Text("\(emptyCount) hidden").foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(1)
            }
        }
    }

    private func types(compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 5) {
            option(nil, title: "All", compact: compact)
            ForEach(EventKind.allCases, id: \.self) { kind in
                let short = kind == .direct ? "DMs" : kind == .board ? "Board" : kind.filterTitle
                option(kind, title: compact ? short : kind.filterTitle, compact: compact)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Message types")
        .accessibilityIdentifier("event-filter")
    }

    private func option(_ kind: EventKind?, title: String, compact: Bool) -> some View {
        let selected = kind.map(model.messageTypes.contains) ?? model.messageTypes.isEmpty
        return Button { model.filterActivity(kind) } label: {
            HStack(spacing: 5) {
                if !compact, let kind, kind != .direct && kind != .assignment {
                    ActivityMark(kind: kind).accessibilityHidden(true)
                }
                Text(title).fontWeight(.medium)
            }
            .foregroundStyle(selected ? Palette.accent : Color.primary)
            .padding(.horizontal, compact ? 7 : 10).frame(height: 28)
            .background(Palette.hover, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Palette.accent : .clear))
        }
        .buttonStyle(RowStyle(selected: selected, radius: 7))
        .accessibilityLabel(kind?.filterTitle ?? "All message types")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(kind?.explanation ?? "Show all message types without clearing search.")
    }
}

private struct ReadingMode: View {
    @Binding var originals: Bool

    var body: some View {
        HStack(spacing: 0) {
            option("Summaries", value: false)
            option("Originals", value: true)
        }
        .background(Palette.hover, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.13)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Message display")
    }

    private func option(_ label: String, value: Bool) -> some View {
        let selected = originals == value
        return Button { originals = value } label: {
            Text(label).font(.system(size: 14, weight: selected ? .semibold : .regular))
                .frame(width: 100, height: 32)
                .foregroundStyle(selected ? .white : .primary)
                .background(selected ? Palette.blue : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(value ? "originals" : "summaries")
    }
}

struct ActivityRow: View {
    let model: WatchModel
    let task: WorkTask
    let group: ActivityGroup
    let originals: Bool
    let selected: Bool
    var body: some View {
        let event = group.first
        HStack(alignment: .top, spacing: 12) {
            // Only the participant buttons intercept a click. All other
            // content passes it to the full-width details button underneath.
            Group {
                if event.isPrivate {
                    Image(systemName: "lock").font(.system(size: 17))
                        .foregroundStyle(Palette.subdued).frame(width: 31, height: 22)
                } else {
                    Monogram(person: event.author, size: 33)
                }
            }.allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ParticipantRoute(model: model, task: task, event: event,
                                     bidirectional: group.isBidirectional, compact: true)
                        .font(.system(size: 16, weight: .semibold))
                    Group {
                        if event.isPrivate {
                            Text(group.label)
                                .font(.system(size: 13)).foregroundStyle(Palette.subdued).lineLimit(1)
                        } else {
                            ActivityMark(kind: event.kind)
                        }
                        Spacer(minLength: 0)
                        Stamp(date: event.date)
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.subdued)
                    }.allowsHitTesting(false)
                }
                if event.isPrivate {
                    Text("Text unavailable").font(.system(size: 13)).foregroundStyle(Palette.subdued)
                        .allowsHitTesting(false)
                } else {
                    Text(verbatim: originals ? event.text ?? event.summary : event.summary)
                        .font(.system(size: 17)).lineSpacing(4)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 705, alignment: .leading)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 11).padding(.vertical, event.isPrivate ? 13 : 17)
        .background {
            // Keep the row keyboard-accessible without nesting the participant
            // buttons inside a button.
            Button {
                model.inspector = selected ? nil : group
            } label: {
                Color.clear
            }
            .buttonStyle(RowStyle(selected: selected))
            .accessibilityLabel("Show details: \(group.route), \(group.label)")
            .accessibilityIdentifier("event-\(group.id)")
        }
    }
}

private struct ActivityMark: View {
    let kind: EventKind

    private var symbol: String {
        switch kind {
        case .result: "arrowshape.turn.up.left.fill"
        case .progress: "waveform.path.ecg"
        case .board: "pin.fill"
        case .direct, .assignment: "lock"
        }
    }

    private var color: Color {
        switch kind {
        case .result: Palette.accent
        case .progress: Color(light: Color(red: 0.0, green: 0.46, blue: 0.42), dark: .mint)
        case .board: Color(light: Color(red: 0.65, green: 0.33, blue: 0.0), dark: .orange)
        case .direct, .assignment: Palette.subdued
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(color).fixedSize()
            .accessibilityLabel(kind.rawValue)
            .help(kind.explanation)
    }
}
