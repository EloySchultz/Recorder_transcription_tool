import Foundation

/// The DAT (Doel, Agenda, Tijd) Me opens the main part of the meeting with: Claude drafts it from the notes
/// and the opening, then follows which point the conversation is on and how much time each point has left.
struct MeetingAgenda {
    struct Item: Identifiable {
        let id = UUID()
        var title: String
        var minutes: Double
        /// "must", "should" or "could", judged by Claude from the notes.
        var priority: String
        /// Time spent on it before the current stretch.
        var spent: TimeInterval = 0
    }

    /// A suggestion to move on, link, park or extend, when the current point runs out of time.
    struct Banner {
        struct Option: Identifiable {
            let id = UUID()
            let label: String
            let say: String
        }
        let title: String
        let options: [Option]
    }

    var goal: String
    /// What Me needs from this meeting at least (for Me, not to say).
    var minimum: String
    var totalMinutes: Double
    var items: [Item]
    var current = 0
    /// Uptimes (ProcessInfo.systemUptime) of the DAT and of the move to the current point.
    let startedAt: TimeInterval
    var currentSince: TimeInterval
    var banner: Banner?

    func spent(on index: Int, now: TimeInterval) -> TimeInterval {
        items[index].spent + (index == current ? now - currentSince : 0)
    }

    /// Negative when the current point is over its time.
    func leftOnCurrent(now: TimeInterval) -> TimeInterval {
        items[current].minutes * 60 - spent(on: current, now: now)
    }

    func leftInTotal(now: TimeInterval) -> TimeInterval {
        totalMinutes * 60 - (now - startedAt)
    }

    /// Open must-points (the current one included) that no longer fit in the time left.
    func mustPointsAtRisk(now: TimeInterval) -> Int {
        let open = items.indices.filter { $0 >= current && items[$0].priority == "must" }
        let needed = open.reduce(0) { $0 + max(60, items[$1].minutes * 60 - spent(on: $1, now: now)) }
        return needed > leftInTotal(now: now) ? open.count : 0
    }

    mutating func move(to index: Int, now: TimeInterval) {
        guard items.indices.contains(index), index != current else { return }
        items[current].spent += now - currentSince
        current = index
        currentSince = now
        banner = nil
    }

    /// The agenda and the clock, for Claude.
    func summary(now: TimeInterval) -> String {
        let points = items.indices.map { index in
            let item = items[index]
            let state: String
            if index == current {
                let left = leftOnCurrent(now: now)
                state = left >= 0 ? "CURRENT, \(Self.minutes(left)) left on this point"
                                  : "CURRENT, \(Self.minutes(-left)) over its time"
            } else {
                state = index < current ? "discussed" : "open"
            }
            return "\(index + 1). \(item.title) [\(item.priority), \(Int(item.minutes)) min] – \(state)"
        }
        return """
            Agenda (DAT) Me opened the main part with \(Self.minutes(now - startedAt)) ago:
            Goal: \(goal)
            Minimum result Me needs from this meeting (for Me only, never to say as such): \(minimum)
            Time: \(Self.minutes(max(0, leftInTotal(now: now)))) left of \(Int(totalMinutes)) min.
            \(points.joined(separator: "\n"))
            """
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int((seconds / 60).rounded())) min"
    }

    /// "4:10", "-1:20".
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(abs(seconds).rounded())
        return (seconds < 0 ? "-" : "") + String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Builds the agenda from Claude's JSON draft.
    init?(draft: [String: Any], now: TimeInterval) {
        let items = (draft["items"] as? [[String: Any]] ?? []).compactMap(Self.item)
        guard !items.isEmpty else { return nil }
        goal = draft["goal"] as? String ?? ""
        minimum = draft["minimum"] as? String ?? ""
        let total = (draft["total_minutes"] as? NSNumber)?.doubleValue ?? 0
        totalMinutes = total > 0 ? total : items.reduce(0) { $0 + $1.minutes }
        self.items = items
        startedAt = now
        currentSince = now
    }

    static func item(_ json: [String: Any]) -> Item? {
        guard let title = json["title"] as? String, !title.isEmpty else { return nil }
        let priority = (json["priority"] as? String)?.lowercased() ?? "should"
        return Item(title: title, minutes: max(1, (json["minutes"] as? NSNumber)?.doubleValue ?? 5),
                    priority: ["must", "should", "could"].contains(priority) ? priority : "should")
    }

    static func banner(_ json: Any?) -> Banner? {
        guard let json = json as? [String: Any], let title = json["title"] as? String else { return nil }
        let options = (json["options"] as? [[String: Any]] ?? []).compactMap { option -> Banner.Option? in
            guard let label = option["label"] as? String, let say = option["say"] as? String else { return nil }
            return Banner.Option(label: label, say: say)
        }
        return options.isEmpty ? nil : Banner(title: title, options: options)
    }

    /// The JSON object in a reply, also when Claude wraps it in a code block or adds a word.
    static func json(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    }

    static let draftTask = """
        Me is starting the main part of this meeting and opens it with a DAT: Doel (what the meeting should \
        deliver), Agenda and Tijd. Draft it from the notes and from what has been said so far (subjects someone \
        already asked to discuss belong on it). Reply with only this JSON, in the language of the meeting:
        {"goal": "one sentence Me can say", \
        "minimum": "the minimum result Me needs from this meeting according to the notes, for Me only", \
        "total_minutes": the time left for the meeting as said in the transcript or the notes (else 45), \
        "items": [{"title": "2-4 words", "minutes": 10, "priority": "must"}]}
        3 to 7 items in the order of the storyline in the notes, minutes adding up to total_minutes. \
        Priority "must" for what Me's plan builds up to or what Me can't leave without, "should" for what \
        matters, "could" for the rest.
        """

    static let checkTask = """
        Check where the meeting is on the agenda. Reply with only this JSON:
        {"current": the number of the agenda point being discussed now, \
        "add": [{"title": "2-4 words", "minutes": 5, "priority": "should"}] only for subjects someone explicitly \
        asked to discuss that are not on the agenda (usually empty), \
        "banner": null}
        Give a banner instead of null only when the current point has used most of its time without being \
        wrapped up, or when the time left doesn't fit the open must points: \
        {"title": "short, for example: 10 min left, 2 must points open", \
        "options": [{"label": "2-5 words", "say": "one sentence Me can say"}]} with 2-3 options. Weigh: move on \
        to the next point; link this point to an open one when they depend on each other (so both get \
        discussed); park it with a concrete follow-up appointment; ask for some extra time; summarise and \
        close. Protect the minimum result: never suggest accepting a number, offer or conclusion under time \
        pressure; prefer a follow-up appointment.
        """

    static let suggestionRules = """
        The options are about the current agenda point. Option 1 is the next step of the storyline within \
        this point, or the bridge to the next point when this one is done. In the last 5 minutes option 1 is \
        the close: a short summary per point, what is still open and the follow-up appointment. Under time \
        pressure never suggest accepting a number, offer or conclusion; protect the minimum result.
        """
}
