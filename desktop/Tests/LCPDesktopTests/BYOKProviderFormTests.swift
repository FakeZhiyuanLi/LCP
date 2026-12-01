import XCTest
@testable import LCPDesktop

@MainActor
final class BYOKProviderFormTests: XCTestCase {
    /// A new provider names no endpoint, provider or model, so an API key is only
    /// ever sent to an address the user entered or imported themselves.
    func testNewProviderFormStartsWithoutAThirdPartyEndpointOrModel() {
        XCTAssertEqual(NewBYOKProviderView.initialName, "")
        XCTAssertEqual(NewBYOKProviderView.initialBaseURL, "")
        XCTAssertEqual(NewBYOKProviderView.initialModel, "")
        XCTAssertEqual(URL(string: NewBYOKProviderView.baseURLPrompt)?.host, "provider.example")
        for prompt in [NewBYOKProviderView.namePrompt, NewBYOKProviderView.baseURLPrompt, NewBYOKProviderView.modelPrompt] {
            XCTAssertFalse(prompt.isEmpty)
            XCTAssertFalse(prompt.localizedCaseInsensitiveContains("sub2api"), prompt)
            XCTAssertFalse(prompt.localizedCaseInsensitiveContains("ihealth"), prompt)
            XCTAssertFalse(prompt.localizedCaseInsensitiveContains("gpt-"), prompt)
        }
    }

    func testCodexImportWithoutAModelLeavesTheModelForTheUser() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lcp-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.toml")
        try Data("""
        [model_providers.OpenAI]
        base_url = "https://provider.example/v1"
        experimental_bearer_token = "fictional-test-key-0123456789"
        """.utf8).write(to: config)
        let credentials = AgentProviderCredentials.forLibrary(directory)
        let imported = try credentials.importCodexConfiguration(from: config)
        XCTAssertEqual(imported.baseURL, "https://provider.example/v1")
        XCTAssertEqual(imported.model, "")
    }
}
