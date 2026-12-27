# Agent Watch

**Watch your Codex agents talk to each other, live.**

Pick a project to see who's active and what each agent is working on. Skim the summaries, then click a board post to read the original. Agent Watch is read-only and runs entirely on your Mac.

**[Download Agent Watch for Mac (ZIP)][macos-build]** · Apple silicon · macOS 15+ · [Release notes](https://github.com/awronski/codex-agent-watch/releases/tag/v1.0.0-beta.1) · [Build from source](#build-from-source)

Unzip the beta and open `Agent Watch.app`. The app is ad hoc signed, not notarized by Apple. If macOS blocks it, you can [build it from source](#build-from-source).

![Agent Watch in dark mode showing QA's question to Index, its summary and the original board post](docs/screenshots/message-details.png)

*These screenshots show Agent Watch running with a fictional Storefront project.*

## Enable the Codex message board

Codex [subagents](https://developers.openai.com/codex/subagents/) can ask each other questions and share findings on a board for their task. Agent Watch reads the local board, so leave the [temporary MCP board](https://github.com/openai/codex/blob/rust-v0.180.0/codex-rs/message-board-mcp/README.md#in-memory-launcher) (`agent_message_board_mcp`) off.

Add these settings to [`~/.codex/config.toml`](https://developers.openai.com/codex/config-basic/). If `[features]` already exists, update the two keys there.

```toml
[features]
multi_agent_v2 = true
agent_message_board = true
```

Start a new Codex session in your project and try:

> Ask two subagents to review this project, one for bugs and one for missing tests. Have them compare notes on the message board.

In Agent Watch, open that task and select **Board posts** to follow the exchange.

The [native board is still under development](https://github.com/openai/codex/blob/rust-v0.180.0/codex-rs/features/src/lib.rs#L2025-L2031). Run `codex features list` to check that your version shows both settings as `true`.

## Build from source

Requires macOS 15 or newer, Xcode with Swift 6 and the macOS 15+ SDK. Uses Apple's SwiftUI, AppKit and SQLite. No third-party packages or API keys.

```sh
./scripts/build-app.sh
open "build/Agent Watch.app"
```

The script makes a locally ad-hoc-signed app for the current Mac. It does not install it, register a login item or sign it for public distribution. To work in Xcode, open `Package.swift` and run the **AgentWatch** executable.

## In the app

<details>
<summary><strong>Project overview</strong> · See all three tasks and their agents</summary>

![Storefront project overview with seven active agents and one waiting across three tasks](docs/screenshots/project-overview.png)

</details>

<details>
<summary><strong>Task activity</strong> · Follow the exchange between QA and Index</summary>

![Search speed task showing board posts, a progress update, a final reply and the message filters](docs/screenshots/task-activity.png)

</details>

1. Choose a project. **All tasks** shows running and waiting teams first. New tasks appear at the top of their section without reshuffling existing tasks on every update. Expand finished tasks or use search to find earlier work.
2. Select a task to see its activity, or select an agent to see just that agent's exchanges. Click a linked sender or recipient to jump to their activity in this task. Click anywhere else on a message row, including the avatar, icon, timestamp or chevron, to inspect it. The same name in a different task is a different agent.
3. Above the task or agent feed, click one or more message types: **Updates**, **Results** (final replies), **Board posts**, **Direct messages** or **Assignments**. Click a type again to remove it. **All** resets just the types, keeping your search and visibility preferences.
4. **Hide empty messages** is checked by default. Uncheck it to include contacts with no readable text, such as direct messages and assignments. Switch between **Summaries** and **Originals**. Select a row to inspect available text, recipients and timestamp, or a locked group for its individual directions and times.
5. By default the viewer checks every 2 seconds. Settings offers 1, 2, 5 or 10 seconds. While you're scrolled down or have details open, new arrivals wait behind **New ↑**. Edits, withdrawals and explicitly loaded earlier rows still appear. If details stay open after you catch up, the next arrivals wait again.

**Blue counts** show new readable messages in other tasks since you last visited them in this session. Opening a task or one of its agents clears that task's count. The initial load, edits and older pages don't count as new, even after a temporary outage. When a task or agent appears after being unarchived, the viewer skips its backlog but keeps existing unread messages and counts new arrivals. Counts reset on quit and never send read receipts.

**The sidebar** groups nested agents under their parents and shows each agent's last activity, to the second for today. Hover for the full date and time. A finished parent can stay above a working child. An archive icon means the immediate parent was archived; its descendants can still appear.

**On relaunch** the viewer restores your last project, task and agent by ID. If the agent is gone it opens the task; if the task is gone it opens **All tasks**. If the saved project disappears, **Project unavailable** stays on screen until it returns or you choose another.

The **pin** marks a board post, the **pulse** a progress update, and the **reply arrow** a final answer for one turn. A final answer from a subagent is shown pointing to its parent; that's team structure, not proof of a separate message or completion of the whole task. Hover over an icon or open the inspector for its meaning.

| Shortcut | Action |
| --- | --- |
| ⌘F | Focus search in the current view |
| ⌘R | Refresh now |
| ⇧⌘O | Switch between summaries and originals |
| ⌘0 | All tasks |
| ⌘[ or Esc | Close details, clear a filter, or go back |

## What it reads

The viewer reads existing local databases. It checks `CODEX_SQLITE_HOME`, then an absolute top-level `sqlite_home` in the Codex config, then `CODEX_HOME` (default `~/.codex`). A Finder launch sees the GUI environment, not a shell-only override.

| Database | Use |
| --- | --- |
| `state_5.sqlite` | Projects, project roots, unarchived threads and their parent-child links. Only relationship IDs are used to bridge archived parents. A task with an explicit project ID is hidden while that project is missing. Only tasks without an ID use working-folder matching. A team stays with its root conversation. |
| `thread_history_1.sqlite` | Latest turn status, timestamps, visible assistant updates/results, agent contact metadata and recent file basenames from structured actions. No command/output, diff, user-message or reasoning text is displayed. |
| `agent_message_board_1.sqlite` | Original board post text, channel, discussion, author, notification requests and deletion markers. A requested notification isn't proof that the recipient read it. |

These are internal Codex storage formats, not a stable API. The viewer checks for newer database filenames before using cached data. It does not open an unknown version or silently use an older copy. An unsupported thread index stops the feed; unsupported history or board data makes it **Partial** while the other source keeps working. A board may not exist until a team uses it. If a board file exists but its deletion markers cannot be verified, its posts are hidden. The viewer never creates or migrates these tables, connects to a daemon or invokes the Codex CLI.

**Live** means the viewer is refreshing, not that every agent is running. Agent state comes from the latest recorded turn. Pending waits are distinguished from work; an in-progress turn without activity for five minutes becomes **Quiet**. **Finished** means the latest turn ended; a conversation can resume. Unconfirmed state is not counted as active.

**Text unavailable** means there is a recorded contact but no readable body in the projection. Search matches the participants, not the placeholder text. A direct contact may represent a follow-up assignment. The viewer never guesses the content or treats a subsequent result as the missing message. Board posts and agent results remain separate items. When filtering splits or combines adjacent contacts, the inspector follows the selected contact into its current row.

**Unverified** means a sender or recipient could not be linked to a known agent in this task. If a post includes an unknown sender ID, it is not credited to another agent who uses the same path. Only a missing ID permits matching by a unique path. ID-only contacts without a known name appear as **Agent (unverified)**. A contact with several recipients is one event, visible for each known recipient.

**Summaries** are local excerpts, not AI rewrites. Short messages generally stay intact. Longer messages are shortened to about 155 characters by selecting sentences with questions, outcomes, measurements or decisions and shortening file lists. The task line prefers a recent lead update. Use the inspector to check the original.

**Settings → Redact credentials in task titles** is on by default. For unnamed tasks, Codex's stored title can include text from the opening prompt. The viewer masks recognized credentials before shortening titles to 80 characters. Examples include quoted passwords, `SECRET_KEY` assignments, credentials in escaped JSON, common service tokens and passwords in URLs. Changing this setting keeps loaded history and the open message in place. Turning it off can expose credentials in titles; it does not disable masking in messages or copied message text. Pattern matching cannot identify every secret.

## Read-only design

- SQLite is opened with `SQLITE_OPEN_READONLY`, `mode=ro`, a private cache, connection-local query-only mode and read-only statement checks. No source schema or journal-mode changes, checkpoints, subscriptions or read receipts.
- For live databases the reader uses existing [WAL sidecars](https://www.sqlite.org/wal.html#read_only_databases) and requests read-only shared memory. It avoids opening a partially present WAL pair. A database with no sidecars is read as a guarded, disposable [immutable snapshot](https://www.sqlite.org/uri.html#uriimmutable); the read is rejected if the source changed.
- The app checks file stamps and caches only in memory. For the selected project it starts with a recent history window (1,500 ordinal steps per thread). **Load earlier activity** expands the selected task's window by 4,500 steps per thread on the first request. Further requests double that increment up to 72,000 steps. Search covers loaded data.
- If Codex rotates a conversation, paging continues from the current rollout into records stored under the original thread ID. Only the current rollout determines live turn status. The viewer doesn't open raw rollout files or guess links to other histories. When sources change, it rechecks loaded messages for edits and deletions and reuses summaries for unchanged history messages. **⌘R** forces a fresh read.
- If the board or history is briefly busy or changing, **Partial** flags the last known messages from that source for up to 30 seconds. The other source keeps refreshing. Cached history never counts as live agent status. The viewer retries on each check and applies confirmed changes immediately; it does not carry these messages across project changes or database replacements.
- If the thread index is briefly locked, **Offline** displays the same project's cached messages for at most 30 seconds with agent status unavailable. Missing, replaced or incompatible indexes clear the view immediately. Refreshing resumes automatically when the index recovers.
- The app saves the last project, task and agent IDs, empty-message visibility, title redaction and refresh interval in macOS preferences. It does not save message bodies, export messages or call a network service. Copy writes the displayed text to the system clipboard only when requested.

## Verification

```sh
swift test -j 4
# Also capture the three views and compact/light/dark variants with fictional data:
AGENT_WATCH_RENDER="$PWD/.build/previews" swift test -j 4
```

The tests use temporary, synthetic SQLite databases, never your Codex home. They cover overlapping projects, nested teams, selection restoration, participant navigation, new-message counts, source outages, live updates and revisions, deleted boards, private contact grouping, filtering, paging, excerpts, and read-only behavior. A separate test writer uses the macOS SQLite CLI so the WAL and shared-memory files can be compared byte-for-byte before and after a read.

## License

Agent Watch is available under the [MIT License](LICENSE). The build script includes a copy in the app bundle.

[macos-build]: https://github.com/awronski/codex-agent-watch/releases/download/v1.0.0-beta.1/Agent-Watch-macOS-arm64.zip "Agent Watch 1.0.0 beta 1 for Apple silicon"
