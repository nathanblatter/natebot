import Foundation

/// The two daily check-ins. The prompts live here because a swipe reply is matched by the text of
/// the message it points at: that works for any past check-in and needs no memory of what was sent.
public enum Checkin: String, CaseIterable {
    case morningEnergy
    case nightlyMetrics

    public var prompt: String {
        switch self {
        case .morningEnergy:
            return """
            Quick check-in:
            Energy on waking (1-10): __
            Reply with just a number, e.g. "7". Swipe-reply any time, even days later.
            """
        case .nightlyMetrics:
            return """
            End of day check-in:
            Meaningful convos today: __
            New people met: __
            Ideas generated: __
            Life satisfaction (1-10): __

            Reply: 2, 1, 3, 7. Swipe-reply any time, even days later.
            """
        }
    }

    /// The check-in this text is, if it is one. Keep the openings stable: old texts are matched too.
    public init?(sentText: String) {
        let text = sentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("Quick check-in:\nEnergy on waking") {
            self = .morningEnergy
        } else if text.hasPrefix("End of day check-in:") {
            self = .nightlyMetrics
        } else {
            return nil
        }
    }

    /// The fields an answer in the expected format sets, else nil.
    public func fields(from answer: String) -> [String: Int]? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .morningEnergy:
            let number = text.replacingOccurrences(of: #"\s*/\s*10$"#, with: "", options: .regularExpression)
            guard let n = Int(number), (1...10).contains(n) else { return nil }
            return ["energy_am": n]
        case .nightlyMetrics:
            let n = text.split(separator: ",", omittingEmptySubsequences: false)
                .map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard n.count == 4, let convos = n[0], let people = n[1], let ideas = n[2], let sat = n[3],
                  min(convos, people, ideas) >= 0, (1...10).contains(sat) else { return nil }
            return ["meaningful_convos": convos, "new_people": people, "ideas_count": ideas, "life_sat": sat]
        }
    }
}
