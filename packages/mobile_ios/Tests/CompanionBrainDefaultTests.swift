import XCTest
@testable import VerdeApp

/// Revision R1: a companion always gets a real harness and a concrete model.
final class CompanionBrainDefaultTests: XCTestCase {
    private func choice(_ id: String, _ label: String? = nil, enabled: Bool = true) -> ChatChoice {
        ChatChoice(id: id, label: label ?? id, enabled: enabled)
    }

    func testHarnessPrefersTheNewChatDefaultThenClaude() {
        let harnesses = [choice("codex"), choice("claude"), choice("opencode", enabled: false)]
        XCTAssertEqual(companionDefaultProvider(current: "codex", providers: harnesses), "codex")
        XCTAssertEqual(companionDefaultProvider(current: nil, providers: harnesses), "claude")
        XCTAssertEqual(companionDefaultProvider(current: "", providers: harnesses), "claude")
        XCTAssertEqual(companionDefaultProvider(current: "opencode", providers: harnesses), "claude", "a harness that can't run isn't picked")
        XCTAssertEqual(companionDefaultProvider(current: nil, providers: [choice("codex")]), "codex")
        XCTAssertEqual(companionDefaultProvider(current: nil, providers: []), "")
    }

    func testModelIsConcreteNeverDefault() {
        let models = [choice("default", "Default"), choice("opus", "Opus 5.5"), choice("sonnet", "Sonnet 5")]
        XCTAssertEqual(companionDefaultModel(selection: "sonnet", models: models), "sonnet")
        XCTAssertEqual(companionDefaultModel(selection: "default", models: models, defaultLabel: "Sonnet 5"), "sonnet",
                       "a default choice resolves to the model the composer names")
        XCTAssertEqual(companionDefaultModel(selection: nil, models: models), "opus")
        XCTAssertEqual(companionDefaultModel(selection: "gone", models: models), "opus", "a model the harness no longer offers re-defaults")
        XCTAssertEqual(companionDefaultModel(selection: nil, models: [choice("default")]), "default", "never empty while a catalog exists")
        XCTAssertEqual(companionDefaultModel(selection: nil, models: []), "")
    }

    func testCreateNeedsABrain() {
        XCTAssertEqual(companionErrorText("access_not_saved"), "Couldn't switch to Supervised, so this chat still has Full access.")
        XCTAssertEqual(companionErrorText("missing_brain"), "Pick a harness and a model for your companion.")
        XCTAssertEqual(companionColorChoiceLabel(.auto, matchTheme: true), "Auto · follows theme")
        XCTAssertEqual(companionColorChoiceLabel(.hex("#0a84ff"), matchTheme: true), "Blue")
    }

    func testEffortAndSpeedDefaults() {
        let efforts = [choice("default", "Default"), choice("low"), choice("high")]
        XCTAssertEqual(companionDefaultSetting(selection: "high", choices: efforts), "high")
        XCTAssertEqual(companionDefaultSetting(selection: "default", choices: efforts), "")
        XCTAssertEqual(companionDefaultSetting(selection: "max", choices: efforts), "", "not offered by this model")
        XCTAssertEqual(companionDefaultSetting(selection: nil, choices: [choice("off"), choice("on")]), "off", "no default entry: the first")
        XCTAssertEqual(companionDefaultSetting(selection: nil, choices: []), "")
    }
}
