import AgentWatchCore
import SwiftUI

struct Overview: View {
    @Bindable var model: WatchModel
    private var current: [WorkTask] { model.live.filter { $0.matches(model.query) } }
    private var waiting: [WorkTask] { model.dormant.filter { $0.matches(model.query) } }
    private var done: [WorkTask] { model.finished.filter { $0.matches(model.query) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform.path.ecg").foregroundStyle(Palette.accent)
                        Text("Project overview").accessibilityAddTraits(.isHeader)
                    }
                    .font(.system(size: 27, weight: .bold))
                    Text(counts).font(.system(size: 17)).foregroundStyle(Palette.subdued)
                }
                Spacer()
                TaskFilterMenu(model: model)
            }
            .padding(.top, 25).padding(.bottom, 25)
            Divider()
            if model.tasks.isEmpty {
                EmptyPanel(title: "No tasks yet", icon: "tray",
                           description: "Local Codex conversations for this project will appear here.")
            } else if current.isEmpty && (model.activeOnly || (waiting.isEmpty && done.isEmpty)) {
                ContentUnavailableView {
                    Label("No matching tasks", systemImage: "magnifyingglass")
                } actions: {
                    Button("Clear filters") { model.clearFilters() }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(current) { task in row(task) }
                        if !model.activeOnly {
                            if !waiting.isEmpty {
                                section("Unconfirmed", count: waiting.count)
                                ForEach(waiting) { task in row(task) }
                            }
                            if !done.isEmpty && (model.showFinishedTasks || !model.query.isEmpty || current.isEmpty) {
                                section("Finished tasks", count: done.count)
                                ForEach(done) { task in row(task) }
                            } else if !done.isEmpty {
                                Button {
                                    model.showFinishedTasks = true
                                } label: {
                                    Label("Show \(done.count) finished \(done.count == 1 ? "task" : "tasks")",
                                          systemImage: "chevron.right")
                                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                        .padding(.vertical, 16)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 25)
    }

    private var counts: String {
        guard model.snapshot.historyIsCurrent else { return "Agent status unavailable" }
        let current = model.live
        let active = current.reduce(0) { $0 + $1.activeCount }
        let awaiting = current.reduce(0) { $0 + $1.waitingCount }
        let lead = current.count == 1 ? "1 task" : "\(current.count) tasks"
        let people = active == 1 ? "1 active agent" : "\(active) active agents"
        return [current.isEmpty ? "No running tasks" : lead, people, "\(awaiting) waiting"].joined(separator: "   ·   ")
    }

    private func section(_ title: String, count: Int) -> some View {
        Text("\(title)  \(count)").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.subdued)
            .padding(.top, 17).accessibilityAddTraits(.isHeader)
    }

    private func row(_ task: WorkTask) -> some View {
        VStack(spacing: 0) {
            Button {
                let query = model.query
                model.selectTask(task)
                if !query.isEmpty, task.activities.contains(where: { $0.matches(query) }) { model.search = query }
            } label: {
                HStack(alignment: .top, spacing: 14) {
                    TaskSymbol(task: task)
                    VStack(alignment: .leading, spacing: 11) {
                        HStack(alignment: .firstTextBaseline, spacing: 11) {
                            Text(task.title).font(.system(size: 23, weight: .semibold))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            UnseenBadge(count: model.unseen[task.id] ?? 0).frame(width: 34)
                            Stamp(date: task.updated)
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Palette.subdued)
                        }
                        Text(task.summary).font(.system(size: 16)).foregroundStyle(Palette.subdued)
                            .lineSpacing(2).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        if let activity = secondaryEvent(task) {
                            HStack(alignment: .center, spacing: 10) {
                                if activity.isPrivate {
                                    Image(systemName: "lock").font(.system(size: 14))
                                        .foregroundStyle(.secondary).frame(width: 26)
                                } else {
                                    Monogram(person: activity.author, size: 29)
                                }
                                Text(activity.route).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
                                Text(activity.isPrivate ? activity.kind.rawValue : activity.summary)
                                    .foregroundStyle(activity.isPrivate ? .secondary : .primary).lineLimit(2)
                            }.font(.system(size: 15)).padding(.top, 5)
                        } else {
                            Text(task.statusLine).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 3).padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
            }
            .buttonStyle(RowStyle())
            .accessibilityIdentifier("overview-\(task.id)")
            Divider()
        }
    }

    private func secondaryEvent(_ task: WorkTask) -> Activity? {
        // Don't print the same update twice. Prefer a recent conversation over
        // opaque activity, without presenting an old post as a fresh one.
        let recent = task.activities.prefix { task.updated.timeIntervalSince($0.date) <= 3_600 }
        if !model.query.isEmpty, let match = task.activities.first(where: {
            (!model.hideEmptyMessages || $0.text != nil) && $0.matches(model.query)
        }) {
            return match
        }
        return recent.first { !$0.isPrivate && !task.summary.contains($0.summary) && !$0.targets.isEmpty }
            ?? (model.hideEmptyMessages ? nil : recent.first { $0.isPrivate })
    }
}
