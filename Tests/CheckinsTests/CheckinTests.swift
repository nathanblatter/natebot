import Testing
@testable import Checkins

@Test func recognisesItsOwnPromptsAndThoseSentBeforeSwipeReplies() {
    for checkin in Checkin.allCases { #expect(Checkin(sentText: checkin.prompt) == checkin) }
    #expect(Checkin(sentText: "Quick check-in:\nEnergy on waking (1-10): __\nReply with just a number, e.g. \"7\"") == .morningEnergy)
    #expect(Checkin(sentText: "End of day check-in:\nMeaningful convos today: __\n\nReply: 2, 1, 3, 7") == .nightlyMetrics)
    #expect(Checkin(sentText: "No LC problems logged today — streak at risk.") == nil)
}

@Test(arguments: [("7", 7), (" 10 ", 10), ("7/10", 7), ("7 / 10", 7)])
func energy(answer: String, n: Int) {
    #expect(Checkin.morningEnergy.fields(from: answer) == ["energy_am": n])
}

@Test(arguments: ["0", "11", "what's due today?", "7 things to do", ""])
func notAnEnergy(answer: String) {
    #expect(Checkin.morningEnergy.fields(from: answer) == nil)
}

@Test func nightly() {
    #expect(Checkin.nightlyMetrics.fields(from: "2, 1,3 , 7")
        == ["meaningful_convos": 2, "new_people": 1, "ideas_count": 3, "life_sat": 7])
    for bad in ["2, 1, 3", "2, 1, 3, 11", "2, 1, x, 7", "remind me at 5, please", "2,,3,7"] {
        #expect(Checkin.nightlyMetrics.fields(from: bad) == nil)
    }
}
