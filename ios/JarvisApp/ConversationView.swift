import JarvisClient
import SwiftUI

struct ConversationView: View {
    @Bindable var session: AppSession
    var showsInputBar = true
    var typingChanged: (Bool) -> Void = { _ in }
    @ScaledMetric(relativeTo: .body) var scriptSize = 18
    @ScaledMetric(relativeTo: .subheadline) var controlSize = 15
    @ScaledMetric(relativeTo: .caption) var stampSize = 12
    @State private var followsLatest = true
    @State private var isAtBottom = true
    @State private var detailsChanging = false
    @State private var seekingLatest = false
    @State private var detailsRevision = 0
    @State private var position = ScrollPosition(idType: String.self)
    @State private var scrollPhase: ScrollPhase = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var olderHistoryVisible = false
    @State var expandedDetails: Set<String> = []
    private var theme: JarvisTheme { JarvisTheme() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    if session.hasOlderHistory {
                        VStack(alignment: .leading) {
                            if session.loadingHistory { ProgressView("Loading older history…") }
                            else if session.connection.canSend {
                                Button { Task { await session.loadOlderHistory() } } label: {
                                    Text("Older history").underline()
                                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            } else { Text("Older history") }
                        }
                        .font(.system(size: controlSize))
                        .foregroundStyle(theme.haze).frame(minHeight: 44)
                        .modifier(ScriptColumn())
                        // The stack builds every row up front, so paging waits until the reader reaches the top.
                        .onScrollVisibilityChange(threshold: 0.1) { olderHistoryVisible = $0 }
                        .task(id: OlderHistoryTrigger(visible: olderHistoryVisible, canSend: session.connection.canSend)) {
                            guard olderHistoryVisible else { return }
                            await session.loadOlderHistory()
                        }
                    }
                    if let message = session.historyMessage {
                        Text(message).font(.system(size: controlSize)).foregroundStyle(theme.haze)
                            .modifier(ScriptColumn())
                    }
                    if session.conversation.rows.isEmpty && (session.outbox?.items.isEmpty ?? true) {
                        Text("Ask Jarvis anything.")
                            .font(.system(size: controlSize))
                            .foregroundStyle(theme.haze)
                            .lineSpacing(5)
                            .padding(.top, 24)
                            .modifier(ScriptColumn())
                    }
                    let stampFormat = MessageStampFormat()
                    let playDisabled = !session.voiceOn || !session.connection.canSend
                    ForEach(session.conversation.rows) { row in
                        ScriptRow(row: row, playback: playback(for: row, disabled: playDisabled),
                                  expanded: expandedDetails.contains(row.id), stampFormat: stampFormat,
                                  sizes: .init(script: scriptSize, control: controlSize, stamp: stampSize),
                                  play: { replyID in Task { await session.replay(replyID: replyID) } },
                                  setExpanded: { setDetails(row.id, expanded: $0) })
                            .equatable()
                            .modifier(ScriptColumn()).id(row.id)
                    }
                    ForEach(session.outbox?.items ?? []) { item in
                        queued(item, stampFormat: stampFormat).modifier(ScriptColumn()).id("outbox:\(item.id)")
                    }
                }
                .scrollTargetLayout()
                .foregroundStyle(theme.frost)
                .padding(.vertical, 20)
                .containerRelativeFrame(.horizontal)
            }
            .scrollPosition($position, anchor: .top)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(followsLatest ? .bottom : nil, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { old, new in
                // A reader's drag wins over pinning the script to its end.
                guard old != new, followsLatest, scrollPhase == .idle else { return }
                position.scrollTo(edge: .bottom)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .scrollBounceBehavior(.always, axes: .vertical)
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.distanceFromLatest <= Self.latestTolerance
            } action: { _, atBottom in
                isAtBottom = atBottom
                if atBottom && seekingLatest && scrollPhase == .idle { landOnLatest() }
                // Streamed layout changes cannot reclaim a reader who has scrolled up.
                if !detailsChanging && !seekingLatest && scrollPhase != .idle && scrollPhase != .animating {
                    followsLatest = atBottom
                }
            }
            .onScrollPhaseChange { old, phase, context in
                scrollPhase = phase
                isAtBottom = context.geometry.distanceFromLatest <= Self.latestTolerance
                let touchStarted = (phase == .tracking || phase == .interacting)
                    && old != .tracking && old != .interacting
                // A touch that starts after the tap takes the script back from the button.
                if seekingLatest && touchStarted {
                    seekingLatest = false
                    if !detailsChanging { followsLatest = isAtBottom }
                }
                if seekingLatest {
                    if phase == .idle {
                        // One settling jump, so the request never outlives the scroll even if the end moved.
                        if !isAtBottom { position.scrollTo(edge: .bottom) }
                        landOnLatest()
                    } else if phase == .decelerating && !isAtBottom {
                        position.scrollTo(edge: .bottom)
                    }
                    return
                }
                if phase == .idle && !detailsChanging { followsLatest = isAtBottom }
            }
        }
        .background(theme.void)
        // The conversation ends where the input bar starts and follows the keyboard, so the button rides above both.
        .overlay(alignment: .bottomTrailing) {
            if showsScrollToLatest {
                ScrollToLatestButton(action: scrollToLatest)
                    .padding(.trailing, MessageInputBar.keyTrailingInset)
                    .padding(.bottom, 8)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: showsScrollToLatest)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsInputBar { MessageInputBar(session: session, typingChanged: typingChanged) }
        }
    }

    /// Roughly a line of text: scrolling up further than this counts as leaving the latest text.
    private static let latestTolerance: CGFloat = 32

    /// A held Talk's lock capsule and the composer's notices fill the corner above the pill, so the button steps aside for them.
    private var showsScrollToLatest: Bool {
        !isAtBottom && session.talk.state != .recording && session.talk.state != .paused && !session.hasComposerNotice
    }

    /// A held drag keeps the script until the finger lifts; the phase handler then finishes the scroll.
    private func scrollToLatest() {
        seekingLatest = true
        switch scrollPhase {
        case .interacting, .tracking:
            return
        case .decelerating:
            followsLatest = true
            // The glide's own position updates override an animated request, so a jump halts it first.
            position.scrollTo(edge: .bottom)
            Task { @MainActor in if seekingLatest { animateToLatest() } }
        default:
            followsLatest = true
            animateToLatest()
        }
    }

    private func animateToLatest() {
        withAnimation(.easeInOut(duration: 0.3)) { position.scrollTo(edge: .bottom) }
    }

    /// Details opening mid-scroll leave following to their own completion.
    private func landOnLatest() {
        seekingLatest = false
        if !detailsChanging { followsLatest = true }
    }

    /// A message still on this phone, shown where the User's line will appear once Jarvis hears it.
    private func queued(_ item: OutboxItem, stampFormat: MessageStampFormat) -> some View {
        MessageFrame(speaker: .user, stamp: stampFormat.stamp(item.recordedAt).text, stampSize: stampSize) {
            VStack(alignment: .leading, spacing: 8) {
                switch item.content {
                case .line(let text): Text(verbatim: text).textSelection(.enabled)
                case .talk(_, let seconds):
                    Label("\(Int(seconds.rounded())) s", systemImage: "waveform")
                        .accessibilityLabel("Talk, \(Int(seconds.rounded())) seconds")
                }
                Label(item.message, systemImage: "clock")
                    .foregroundStyle(theme.haze)
                HStack(spacing: 16) {
                    if item.isSettled {
                        Button(item.status == .uncertain ? "Send again" : "Try again") { session.outbox?.retry(item.id) }
                            .buttonStyle(.plain).underline().frame(minHeight: 44)
                    }
                    if item.status != .sending, !item.isSent {
                        Button("Delete") { session.outbox?.delete(item.id) }
                            .buttonStyle(.plain).underline().frame(minHeight: 44)
                    }
                }
                .foregroundStyle(theme.haze)
            }
        }
        .font(mono(controlSize))
        .accessibilityElement(children: .contain)
    }

    /// What a row needs from playback; only the reply being spoken carries its sentences, so other rows compare equal.
    private func playback(for row: ConversationRow, disabled: Bool) -> RowPlayback {
        guard row.id.hasPrefix("reply:") else { return RowPlayback() }
        let replyID = String(row.id.dropFirst(6))
        var result = RowPlayback()
        if session.playback.missedReplies.contains(replyID) && session.playback.replyID != replyID {
            result.replyID = replyID
            result.disabled = disabled
            result.message = session.replayMessages[replyID] ?? session.playback.messages[replyID]
        }
        if session.playback.replyID == replyID, let sentence = session.playback.sentence {
            result.sentence = sentence
            result.completedSentences = session.playback.completedSentences
        }
        return result
    }

    private func setDetails(_ id: String, expanded: Bool) {
        guard expanded != expandedDetails.contains(id) else { return }
        detailsRevision += 1
        let revision = detailsRevision
        detailsChanging = true
        followsLatest = false
        withAnimation(.default, completionCriteria: .removed) {
            if expanded { expandedDetails.insert(id) } else { expandedDetails.remove(id) }
        } completion: {
            guard revision == detailsRevision else { return }
            detailsChanging = false
            if scrollPhase == .idle && !seekingLatest { followsLatest = isAtBottom }
        }
    }
}

private struct RowPlayback: Equatable {
    /// Set while the reply was missed and is not playing, which offers Play.
    var replyID: String?
    var disabled = false
    var message: String?
    var sentence: String?
    var completedSentences: [String] = []
}

private struct ScriptSizes: Equatable {
    let script: CGFloat
    let control: CGFloat
    let stamp: CGFloat
}

/// One message of the script, compared by value so the conversation's scroll state never rebuilds it.
/// The closures are left out of the comparison: they only reach the session and the parent's state by row ID.
private struct ScriptRow: View, Equatable {
    let row: ConversationRow
    let playback: RowPlayback
    let expanded: Bool
    let stampFormat: MessageStampFormat
    let sizes: ScriptSizes
    let play: (String) -> Void
    let setExpanded: (Bool) -> Void
    private let theme = JarvisTheme()

    nonisolated static func == (lhs: ScriptRow, rhs: ScriptRow) -> Bool {
        lhs.row == rhs.row && lhs.playback == rhs.playback && lhs.expanded == rhs.expanded
            && lhs.stampFormat == rhs.stampFormat && lhs.sizes == rhs.sizes
    }

    var body: some View {
        let stamp = row.date.map { stampFormat.stamp($0).text }
        if row.speaker == .user {
            VStack(alignment: .leading, spacing: 12) {
                if !row.text.isEmpty {
                    MessageFrame(speaker: .user, stamp: stamp, stampSize: sizes.stamp) {
                        Text(verbatim: row.text)
                            .font(mono(sizes.control))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                    }
                }
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !row.text.isEmpty || playback.replyID != nil || !row.details.isEmpty {
            MessageFrame(speaker: row.speaker, stamp: stamp, stampSize: sizes.stamp) {
                VStack(alignment: .leading, spacing: 12) {
                    if !row.text.isEmpty {
                        Text(spokenText)
                            .font(mono(sizes.script))
                            .lineSpacing(5)
                            .foregroundStyle(theme.frost)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    controls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if let replyID = playback.replyID {
            Button("Play") { play(replyID) }
                .buttonStyle(.plain)
                .font(mono(sizes.control))
                .foregroundStyle(theme.haze)
                .underline()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .disabled(playback.disabled)
                .accessibilityLabel("Play reply")
            if let message = playback.message {
                Text(message).font(mono(sizes.control)).foregroundStyle(theme.haze)
            }
        }
        if !row.details.isEmpty {
            DisclosureGroup(isExpanded: Binding(get: { expanded }, set: setExpanded)) {
                ForEach(row.details) { detail in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: detail.title).fontWeight(.semibold)
                        Text(verbatim: detail.text).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                }
            } label: { Text("Details").frame(minHeight: 44) }
            .font(mono(sizes.control))
            .foregroundStyle(theme.haze)
            .tint(theme.haze)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var spokenText: AttributedString {
        guard let sentence = playback.sentence else { return AttributedString(row.text) }
        var cursor = row.text.startIndex
        for completed in playback.completedSentences {
            if let range = row.text.range(of: completed, range: cursor..<row.text.endIndex) { cursor = range.upperBound }
        }
        guard let range = row.text.range(of: sentence, range: cursor..<row.text.endIndex) else { return AttributedString(row.text) }
        var marked = AttributedString(row.text[range])
        marked.underlineStyle = .single
        return AttributedString(row.text[..<range.lowerBound]) + marked + AttributedString(row.text[range.upperBound...])
    }
}

/// Messages, stamps, Play and Details use the system monospaced face.
private func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }

/// Places a message's date and time above it, and puts the User's line in its bubble.
private struct MessageFrame<Content: View>: View {
    let speaker: ConversationRow.Speaker
    let stamp: String?
    let stampSize: CGFloat
    @ViewBuilder let content: Content
    private let theme = JarvisTheme()

    var body: some View {
        let user = speaker == .user
        VStack(alignment: user ? .trailing : .leading, spacing: 6) {
            if let stamp {
                Text(verbatim: stamp)
                    .font(mono(stampSize))
                    .foregroundStyle(theme.haze)
            }
            if user {
                content
                    .foregroundStyle(theme.frost)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(theme.deep, in: RoundedRectangle(cornerRadius: 20))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }
}

/// Telegram's scroll-to-bottom button: a round, blurred dark disc with a down chevron, the size of the Talk key at rest.
private struct ScrollToLatestButton: View {
    let action: () -> Void
    private let theme = JarvisTheme()

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.frost)
                .frame(width: TalkKey.diameter, height: TalkKey.diameter)
                .background(.ultraThinMaterial, in: Circle())
                .background(theme.deep.opacity(0.8), in: Circle())
                .overlay { Circle().strokeBorder(theme.rim, lineWidth: 1) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll to latest message")
    }
}

private extension ScrollGeometry {
    /// How far the reader is above the end of the script. The visible rectangle runs under the bottom inset (the input bar, the keyboard), so the inset is added back; without it the distance reads as negative by the inset's height at rest.
    var distanceFromLatest: CGFloat { contentSize.height + contentInsets.bottom - visibleRect.maxY }
}

private struct OlderHistoryTrigger: Equatable {
    let visible: Bool
    let canSend: Bool
}

/// Every scroll target spans the viewport from x = 0, with the column's margins inside it.
/// iOS 26 scrolls sideways to a restored row's leading edge, so a row inset by the margin would shift the script.
private struct ScriptColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
    }
}
