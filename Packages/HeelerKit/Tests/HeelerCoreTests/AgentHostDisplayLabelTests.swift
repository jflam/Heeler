import Testing
@testable import HeelerCore

@Suite("Agent host display label")
struct AgentHostDisplayLabelTests {
    @Test("Compacts un-nicknamed Tailscale MagicDNS and Bonjour hostnames")
    func compactsTailscaleAndBonjourFallbacks() {
        #expect(AgentHostDisplayLabel.compact("jflam@johns-mac-mini.taila5abb.ts.net") == "johns-mac-mini")
        #expect(AgentHostDisplayLabel.compact("jflam@home-compute.taila5abb.ts.net") == "home-compute")
        #expect(AgentHostDisplayLabel.compact("johns-mac-mini.taila5abb.ts.net") == "johns-mac-mini")
        #expect(AgentHostDisplayLabel.compact("jflam@macbook.local") == "macbook")
        #expect(AgentHostDisplayLabel.compact("jflam@100.75.32.92") == "100.75.32.92")
    }

    @Test("Preserves custom nicknames and appended server labels")
    func preservesCustomNamesAndServerLabels() {
        #expect(AgentHostDisplayLabel.compact("Studio Mac") == "Studio Mac")
        #expect(AgentHostDisplayLabel.compact("mac-mini") == "mac-mini")
        #expect(
            AgentHostDisplayLabel.compact("jflam@home-compute.taila5abb.ts.net · Herdr Core")
                == "home-compute · Herdr Core")
    }
}
