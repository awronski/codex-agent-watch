import XCTest
@testable import AgentWatchCore

final class SummaryTests: XCTestCase {
    func testSecretKeysAndEscapedJSONPreserveSurroundingText() throws {
        for input in [
            #"SECRET_KEY=fictional"#,
            #"service_secret_key='fictional text'"#,
            #"\"password\":\"fictional with spaces\""#,
            #"\"api_key\": \"fictional \\\"quoted\\\" phrase\""#,
            #"\"secret_key\":\"two, words; and \\n a newline\""#
        ] {
            XCTAssertEqual(DisplayText.safe("Start " + input + " after"), "Start [redacted] after")
        }
        XCTAssertEqual(DisplayText.safe(#"\"password\":\"unfinished value"#), "[redacted]")
        for value in ["end\\", "a\\\"b", "a\"b\"c", "line\nbreak", ""] {
            let json = String(decoding: try JSONEncoder().encode(["access_token": value]), as: UTF8.self)
            let escaped = String(decoding: try JSONEncoder().encode(json), as: UTF8.self)
            XCTAssertEqual(DisplayText.safe(escaped), #""{[redacted]}""#)
        }
        let ordinary = #"List SECRET_KEY names, {\"mode\":\"ok\",\"passwordHint\":\"none\"}"#
        XCTAssertEqual(DisplayText.safe(ordinary), ordinary)
    }

    func testQuotedCredentialsAreMaskedInFullBeforeSummariesAndTitleClipping() throws {
        for input in [
            #"password="fictional first last" after"#,
            #"password='fictional, first; last' after"#,
            #"secret='fictional \'quoted\' last' after"#,
            #"api_key="fictional \"quoted\" last" after"#,
            "password=\"fictional\nnext line\" after",
            #"AWS_SECRET_ACCESS_KEY=fictional after"#,
            #"AWS_SECRET_ACCESS_KEY="fictional first last" after"#
        ] {
            let body = try XCTUnwrap(DisplayText.publicBody(input))
            XCTAssertEqual(body, "[redacted] after")
            XCTAssertEqual(Summary.brief(body), "[redacted] after")
            XCTAssertEqual(Summary.title(name: input, fallback: "").text, "[redacted] after")
        }
        let json = #"{"password":"fictional phrase","mode":"test"}"#
        XCTAssertFalse(DisplayText.safe(json).contains("phrase"))
        XCTAssertTrue(DisplayText.safe(json).contains(#""mode":"test""#))
        let long = "password=\"" + String(repeating: "demo ", count: 40) + "end\" verified"
        XCTAssertEqual(Summary.title(name: long, fallback: "").text, "[redacted] verified")
        XCTAssertTrue(Summary.title(name: long, fallback: "", redact: false).text.contains("demo"))
        XCTAssertEqual(DisplayText.safe("password=\"unfinished phrase"), "[redacted]")
        XCTAssertEqual(DisplayText.safe("password=\"unfinished phrase\\"), "[redacted]")
    }

    func testServiceTokensAndURLCredentialsAreMaskedWithoutHidingOrdinaryText() throws {
        let sample = String(repeating: "z", count: 24)
        for prefix in ["sk_live_", "sk_test_", "xoxb-", "xoxp-"] {
            let text = "Check " + prefix + sample + " now."
            XCTAssertEqual(DisplayText.publicBody(text), "Check [redacted] now.")
            XCTAssertEqual(Summary.title(name: text, fallback: "").text, "Check [redacted] now.")
        }
        let url = "https://example:fictional%20pass@localhost:8080/docs"
        XCTAssertEqual(DisplayText.safe(url), "https://[redacted]@localhost:8080/docs")
        let ordinary = "Reset password, use https://example.org:443/a and ssh://git@localhost/repo"
        XCTAssertEqual(DisplayText.safe(ordinary), ordinary)
    }

    func testRecursiveAndSingleStarGlobsSurviveMarkdownAndPathShortening() {
        let message = "Check src/**/*.ts and **/*.swift before shipping."
        XCTAssertEqual(Summary.brief(message), message)
        XCTAssertEqual(Summary.brief("**Fixed** `src/**/*.ts`"),
                       "Fixed src/**/*.ts")
        let many = "Use src/**/*.ts, packages/**/Tests/*.swift and app/*.js."
        XCTAssertEqual(Summary.brief(many), many)
        let long = "Verified src/**/*.ts and /tmp/example/**/*.swift. " + String(repeating: "Other details ", count: 30)
        XCTAssertTrue(Summary.brief(long).contains("src/**/*.ts"))
        XCTAssertTrue(Summary.brief(long).contains("/tmp/example/**/*.swift"))
        let nested = "Verified src/**/tmp/file.ts, **/root/views/*.js and **/Users/example/*.swift."
        XCTAssertEqual(Summary.brief(nested), nested)
        XCTAssertEqual(Summary.brief("**Two** results, **both passed**."), "Two results, both passed.")
    }

    func testTitleMaskingUsesExistingPatternsAndLeavesOrdinaryTextAlone() {
        for example in ["Fix the password reset flow", "The password is DEMO_ONLY", "Check the onboarding page"] {
            XCTAssertEqual(Summary.title(name: example, fallback: "").text, example)
        }
        let longTitle = "Test checkout with token=" + String(repeating: "z", count: 128)
        XCTAssertEqual(Summary.title(name: longTitle, fallback: "", redact: false).text, longTitle.clipped(80))
        XCTAssertEqual(Summary.title(name: "", fallback: "Review password=DEMO_ONLY").text, "Review [redacted]")
        XCTAssertEqual(Summary.title(name: "# AGENTS.md", fallback: "", redact: false).text, "Untitled task")
    }

    func testTrailingQuestionSurvivesFileList() {
        let body = "QA: planning tests in " + String(repeating: "src/mobile/checkout/retry.ts, ", count: 12) + "and cart. Can we skip the second lookup?"
        let summary = Summary.brief(body)
        XCTAssertTrue(summary.contains("planning tests"))
        XCTAssertTrue(summary.contains("Can we skip the second lookup?"))
        XCTAssertLessThanOrEqual(summary.count, 155)
    }

    func testScopeAndTrailingQuestionStayTogether() {
        let body = "Updating the retry guard in src/shop/checkout/cart.swift to track the first attempt during an offline checkout, " +
            "using the existing request ID so that the new mobile client and the web client agree. Any overlap?"
        let result = Summary.brief(body)
        XCTAssertTrue(result.hasPrefix("Updating the retry guard"), result)
        XCTAssertTrue(result.hasSuffix("Any overlap?"), result)
        XCTAssertLessThanOrEqual(result.count, 155)
    }

    func testFileListsDoNotLeavePartialNamesOrReplaceTheSubject() {
        let body = "Cart: fixing the duplicate request in src/shop/{retry/sender,state/order,views/checkout}.swift and " +
            "tests/shop/{mobile/cart,orders/confirm}.swift with the existing request key. No other edits. Please advise conflicts."
        let result = Summary.brief(body)
        XCTAssertTrue(result.contains("fixing the duplicate request"), result)
        XCTAssertFalse(result.contains("}"), result)
        XCTAssertTrue(result.contains("sender.swift"), result)
        XCTAssertFalse(result.contains("No other edits."), result)
    }

    func testMeasurementsAndCauseBeforeFiller() {
        let text = "I ran the same search on desktop and mobile. Desktop took 310 ms. Mobile took 1.2 seconds. " +
            "The mobile trace shows two lookups for the same product IDs. Desktop only does one. " +
            "Can we skip the second lookup on mobile? I can rerun the test once that changes."
        let result = Summary.brief(text)
        XCTAssertTrue(result.contains("two lookups") || result.contains("1.2 seconds"), result)
        XCTAssertTrue(result.contains("Can we skip the second lookup on mobile?"), result)
    }

    func testCompactMessagesRemainIntact() {
        let original = "Do not start new tests until the retry fix is ready."
        XCTAssertEqual(Summary.brief(original), original)
    }

    func testReadableOutcomeIsNotCutInHalfToAppendVerificationBoilerplate() {
        let outcome = "The retry fix passed on mobile: pressing the payment button twice now creates only a single order."
        let detail = "Verified with a clean account, the release build and a simulated slow network."
        XCTAssertEqual(Summary.brief(outcome + " " + detail), outcome)
    }

    func testOpaqueBodiesAndSecretsNeverBecomePreviews() {
        XCTAssertNil(DisplayText.publicBody("gAAAA" + String(repeating: "x", count: 210)))
        XCTAssertEqual(DisplayText.publicBody("Authorization: Bearer abcdefghijklmn"), "Authorization: [redacted]")
        XCTAssertEqual(DisplayText.publicBody("status: api_key=xyz12345"), "status: [redacted]")
    }
}
