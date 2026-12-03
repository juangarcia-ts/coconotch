import CocoNotchCore
import Foundation
import Testing

@Test(
    arguments: [
        (nil, .noSelection), ("  \n", .noSelection), ("Hi", nil),
        (String(repeating: "a", count: rewriteMaxLength + 1), .tooLong),
    ] as [(String?, RewriteFailure?)])
func checksTheSelection(text: String?, expected: RewriteFailure?) {
    #expect(getRewriteSelectionProblem(text, usesOpenRouter: false) == expected)
}

@Test func allowsLongSelectionsWithOpenRouter() {
    let text = String(repeating: "a", count: rewriteMaxLength + 1)
    #expect(getRewriteSelectionProblem(text, usesOpenRouter: true) == nil)
    #expect(getRewriteSelectionProblem(" ", usesOpenRouter: true) == .noSelection)
}

@Test func givesEachPresetItsOwnTask() {
    let instructions = Set(
        RewritePreset.allCases.map {
            makeRewriteInstructions($0, customInstruction: "Make it rhyme.", shouldFixCapitalization: false)
        })
    #expect(instructions.count == RewritePreset.allCases.count)
    #expect(
        makeRewriteInstructions(.custom, customInstruction: " Make it rhyme. ", shouldFixCapitalization: false)
            .contains(
                "Make it rhyme."))
}

@Test func showsCustomPresetOnlyWithAnInstruction() {
    #expect(
        getVisibleRewritePresets(hiddenIDs: [], customInstruction: " ") == [.proofread, .shorter, .formal, .friendly])
    #expect(getVisibleRewritePresets(hiddenIDs: ["shorter"], customInstruction: "Rhyme").last == .custom)
}

@Test func neverHidesEveryPreset() {
    let all = Set(RewritePreset.allCases.map(\.rawValue))
    #expect(getVisibleRewritePresets(hiddenIDs: all, customInstruction: "") == [.proofread])
}

@Test func namesCustomPreset() {
    #expect(getRewritePresetTitle(.custom, customName: " Pirate ") == "Pirate")
    #expect(getRewritePresetTitle(.custom, customName: "") == "Custom")
}

@Test func cyclesPresets() {
    let presets: [RewritePreset] = [.proofread, .formal]
    #expect(getNextRewritePreset(after: .proofread, in: presets) == .formal)
    #expect(getNextRewritePreset(after: .formal, in: presets) == .proofread)
    #expect(getNextRewritePreset(after: .shorter, in: presets) == .proofread)
}

@Test func keepsTheSelectionsSurroundingWhitespace() {
    #expect(getRewriteReplacement(" Fixed.\n", original: "  fixd\n\n") == "  Fixed.\n\n")
}

@Test func rewritesEachLineAndKeepsBlankLines() async throws {
    var seen: [[String]] = []
    let result = try await rewriteEachLine(" we was\n\n  \nthey is") { line, done in
        seen.append(done)
        return line == "they is" ? "" : "\"We were\""
    }
    // An empty answer keeps its line, and each answer keeps the line's own whitespace and loses added quotes.
    #expect(result == " We were\n\n  \nthey is")
    #expect(seen == [[], [" We were", "", "  "]])
}

@Test func dropsTheTextFenceTheModelEchoed() {
    #expect(getRewriteReplacement("<text>\nAre you going?\n</text>", original: "is you going?") == "Are you going?")
    #expect(getRewriteReplacement("<text>\n\"Hi.\"\n</text>", original: "hi") == "Hi.")
    #expect(getRewriteReplacement("<text>", original: "<text>") == "<text>")
}

@Test func dropsQuotesTheModelAdded() {
    #expect(getRewriteReplacement("\"Hello.\"", original: "helo") == "Hello.")
    #expect(getRewriteReplacement("“Hello.”", original: "helo") == "Hello.")
    #expect(getRewriteReplacement("\"Hi,\" she said", original: "\"hi\" she said") == "\"Hi,\" she said")
}

@Test func keepsQuotesThatBelongToTheText() {
    let answer = "\"Hi,\" she said, \"goodbye.\""
    #expect(getRewriteReplacement(answer, original: "“hi” she said “bye”") == answer)
}

@Test func keepsTheSelectionWhenTheAnswerIsEmpty() {
    #expect(getRewriteReplacement("", original: "  is you going?\n") == "  is you going?\n")
    #expect(getRewriteReplacement("<text>\n</text>", original: "hi") == "hi")
}

@Test func diffsWords() {
    let changes = getRewriteChanges(from: "we was planing it", to: "we were planning it")
    #expect(
        changes == [
            RewriteChange(.same, "we "), RewriteChange(.removed, "was"), RewriteChange(.added, "were"),
            RewriteChange(.same, " "),
            RewriteChange(.removed, "planing"), RewriteChange(.added, "planning"), RewriteChange(.same, " it"),
        ])
}

@Test func separatesAWordFromItsReplacement() {
    let changes = separateRewriteReplacements(getRewriteChanges(from: "is you", to: "are you"))
    #expect(changes == [RewriteChange(.removed, "is "), RewriteChange(.added, "are"), RewriteChange(.same, " you")])
    #expect(separateRewriteReplacements([RewriteChange(.removed, "very")]) == [RewriteChange(.removed, "very")])
}

@Test func diffRebuildsBothTexts() {
    let original = "Line one\nline  two"
    let fixed = "Line one.\nLine two"
    let changes = getRewriteChanges(from: original, to: fixed)
    #expect(changes.filter { $0.kind != .added }.map(\.text).joined() == original)
    #expect(changes.filter { $0.kind != .removed }.map(\.text).joined() == fixed)
}

@Test(
    arguments: [
        (.appleIntelligenceOff, true), (.modelNotReady, true), (.deviceNotEligible, false), (.olderSystem, false),
        (.unknown, false),
    ] as [(RewriteUnavailableReason, Bool)])
func offersSettingsOnlyWhenTheyHelp(reason: RewriteUnavailableReason, expected: Bool) {
    #expect(canEnableRewriteInSettings(reason) == expected)
}

@Test func describesOtherFailures() {
    #expect(getRewriteFailureMessage(.other("Boom")).hasSuffix("Boom"))
}

@Test func marksChangesOnlyWhenProofreading() {
    #expect(RewritePreset.allCases.filter(\.shouldShowChanges) == [.proofread])
}

@Test func fencesOffTheText() {
    #expect(makeRewritePrompt("is you going?") == "<text>\nis you going?\n</text>")
}

@Test func usesDefaultModelWhenEmpty() {
    #expect(getOpenRouterModel("  ") == defaultOpenRouterModel)
    #expect(getOpenRouterModel(" openai/gpt-5.6-luna ") == "openai/gpt-5.6-luna")
}

@Test func waitsLongerForLongerText() {
    let short = makeOpenRouterRequest(text: "hi", instructions: "", model: "m", key: "k")
    let long = makeOpenRouterRequest(
        text: String(repeating: "a", count: 20_000), instructions: "", model: "m", key: "k")
    #expect(short.timeoutInterval < 31)
    #expect(long.timeoutInterval == 230)
}

@Test func buildsOpenRouterRequest() throws {
    let request = makeOpenRouterRequest(text: "is you going?", instructions: "Fix it.", model: "m", key: "k")
    #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer k")
    let body = try #require(request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    let messages = try #require(body["messages"] as? [[String: String]])
    #expect(body["model"] as? String == "m")
    #expect(
        messages == [
            ["role": "system", "content": "Fix it."], ["role": "user", "content": makeRewritePrompt("is you going?")],
        ])
}

@Test func readsOpenRouterReply() {
    let data = Data(#"{"choices":[{"message":{"role":"assistant","content":"Are you going?"}}]}"#.utf8)
    #expect(getOpenRouterReply(data, statusCode: 200) == .success("Are you going?"))
}

@Test func treatsAnEmptyReplyAsAFailure() {
    let data = Data(#"{"choices":[{"message":{"role":"assistant","content":"  "}}]}"#.utf8)
    #expect(getOpenRouterReply(data, statusCode: 200) == .failure(.openRouter("No reply.")))
}

@Test(
    arguments: [
        (401, .openRouterKeyRejected), (402, .openRouterOutOfCredits), (400, .openRouter("Bad model")),
        (503, .openRouter("Bad model")),
    ] as [(Int, RewriteFailure)])
func explainsOpenRouterErrors(statusCode: Int, expected: RewriteFailure) {
    let data = Data(#"{"error":{"message":"Bad model","code":400}}"#.utf8)
    #expect(getOpenRouterReply(data, statusCode: statusCode) == .failure(expected))
}

@Test func fallsBackToStatusCodeWithoutErrorBody() {
    #expect(getOpenRouterReply(Data("oops".utf8), statusCode: 500) == .failure(.openRouter("HTTP 500")))
}

@Test func asksToKeepCapitalizationUnlessFixingIt() {
    #expect(
        makeRewriteInstructions(.proofread, customInstruction: "", shouldFixCapitalization: false).contains(
            "Keep every word's capitalization"))
    #expect(
        makeRewriteInstructions(.proofread, customInstruction: "", shouldFixCapitalization: true).contains(
            "Fix capitalization too."))
}

@Test func putsBackCaseOnlyChanges() {
    #expect(keepRewriteCase("Is there still time?", original: "is there still time?") == "is there still time?")
    #expect(
        keepRewriteCase(
            "I wanted to ship on Friday, but there is an issue.",
            original: "i wanted to ship on friday, but their is a issue.")
            == "i wanted to ship on friday, but there is an issue.")
    #expect(keepRewriteCase("Hello world", original: "hello  world") == "hello world")
}

@Test func keepsRealFixesThatAlsoChangeCase() {
    #expect(keepRewriteCase("Are you going?", original: "is you going?") == "Are you going?")
    #expect(keepRewriteCase("Hello.", original: "helo") == "Hello.")
}
