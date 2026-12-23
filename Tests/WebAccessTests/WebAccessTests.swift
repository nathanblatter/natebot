import Testing
@testable import WebAccess

@Test(arguments: ["/api/config", "/api/inbox", "/api/chat", "/api/calendar/events", "/api/anything-new", "//", ""])
func everythingButThePageNeedsTheToken(path: String) {
    func allows(_ key: String?, _ bearer: String? = nil, token: String = "s3cret") -> Bool {
        WebAccess.allows(path: path, apiKey: key, authorization: bearer, token: token)
    }
    #expect(!allows(nil))
    #expect(!allows(""))
    #expect(!allows("s3cre"))
    #expect(!allows("s3crets"))
    #expect(!allows("S3cret"))
    #expect(!allows("", token: ""))
    #expect(allows("s3cret"))
    #expect(allows(nil, "Bearer s3cret"))
}

@Test func thePageItselfIsOpen() {
    #expect(WebAccess.allows(path: "/", apiKey: nil, authorization: nil, token: "s3cret"))
}

private let stored: [String: Any] = [
    "trusted_sender": "me", "passphrase": "p", "claude_api_key": "c",
    "kpi": ["api_key": "k", "db_url": "d", "api_url": "u"], "canvas": ["ics_url": "i"],
]

@Test func noSecretLeavesInTheConfig() throws {
    let shown = WebAccess.redacted(stored)
    #expect(shown["passphrase"] as? String == "" && shown["claude_api_key"] as? String == "")
    #expect(shown["kpi"] as? [String: String] == ["api_key": "", "db_url": "", "api_url": "u"])
    #expect(shown["canvas"] as? [String: String] == ["ics_url": ""])
    #expect(shown["trusted_sender"] as? String == "me")
    #expect(shown["chat_token"] == nil)  // was never set: not invented
}

@Test func savingWhatWasShownKeepsTheSecretsAndTypingOneReplacesIt() {
    var edited = WebAccess.redacted(stored)
    edited["trusted_sender"] = "you"
    edited["claude_api_key"] = "new"
    edited["canvas"] = nil
    let saved = WebAccess.restored(edited, from: stored)
    #expect(saved["trusted_sender"] as? String == "you")
    #expect(saved["passphrase"] as? String == "p")
    #expect(saved["claude_api_key"] as? String == "new")
    #expect(saved["kpi"] as? [String: String] == ["api_key": "k", "db_url": "d", "api_url": "u"])
    #expect(saved["canvas"] == nil)
}
