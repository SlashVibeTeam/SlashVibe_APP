import Testing
@testable import SlashVibeInfrastructure

@Suite("Problem report redaction")
struct ProblemReportRedactionTests {
    /// A two-character Chinese account name, and its UTF-8 percent encoding.
    private static let chineseHome = "/Users/\u{5F20}\u{4E09}"
    private static let encodedChineseHome = "/Users/%E5%BC%A0%E4%B8%89"

    @Test(arguments: [
        ("NSFilePath=\(chineseHome)/Library/a.json", "NSFilePath=~/Library/a.json"),
        ("NSURL=file://\(encodedChineseHome)/Library/a.json", "NSURL=file://~/Library/a.json"),
        ("NSURL=file://\(encodedChineseHome.lowercased())/a", "NSURL=file://~/a"),
        (#"path=\/Users\/"# + "\u{5F20}\u{4E09}" + #"\/a.json"#, #"path=~\/a.json"#),
        (#"NSFilePath = "/Users/\U5f20\U4e09/a";"#, #"NSFilePath = "~/a";"#),
        ("query=%2FUsers%2F%E5%BC%A0%E4%B8%89%2Fa", "query=~%2Fa"),
        ("cannot open \(chineseHome).", "cannot open ~."),
    ])
    func homeFolderIsMaskedInEverySpelling(input: String, expected: String) {
        #expect(ProblemReportRedaction(homeDirectory: Self.chineseHome).redact(input) == expected)
    }

    /// A composed accented name with a space; file URLs carry it decomposed.
    @Test(arguments: [
        ("open /Users/Jos\u{E9} Doe/a", "open ~/a"),
        ("open /Users/Jose\u{301} Doe/a", "open ~/a"),
        ("file:///Users/Jose%CC%81%20Doe/a", "file://~/a"),
        ("file:///Users/Jos%C3%A9%20Doe/a", "file://~/a"),
    ])
    func composedAndDecomposedNamesAreMasked(input: String, expected: String) {
        #expect(ProblemReportRedaction(homeDirectory: "/Users/Jos\u{E9} Doe").redact(input) == expected)
    }

    @Test(arguments: [
        ("/Users/sam/a /Users/sammy/b /Users/sam", "~/a /Users/<user>/b ~"),
        ("/Users/sam.old/a", "/Users/<user>/a"),
        ("/Users/sam\u{5F20}/a", "/Users/<user>/a"),
        ("copied /Users/other person/Documents/a", "copied /Users/<user>/Documents/a"),
        ("copied /Users/%E5%BC%A0/a", "copied /Users/<user>/a"),
        ("no home for /Users/somebody here", "no home for /Users/<user> here"),
        ("no home for /Users/sam here", "no home for ~ here"),
        ("no home for /Users/other here\n/next", "no home for /Users/<user> here\n/next"),
        (#"{"p":"/Users/other","q":"/next"}"#, #"{"p":"/Users/<user>","q":"/next"}"#),
        (#"{"p":"/Users/sam","q":"/next"}"#, #"{"p":"~","q":"/next"}"#),
        ("/Users/Shared.old/x", "/Users/<user>/x"),
        ("/Users/shared/x", "/Users/<user>/x"),
        ("/Users/sam%2Fx", "~%2Fx"),
        ("kept /Users/Shared/a", "kept /Users/Shared/a"),
        (#"/Users/\U674e\U56db/a.json"#, "/Users/<user>/a.json"),
        (#"{"p":"/Users/\u674e\u56db/a"}"#, #"{"p":"/Users/<user>/a"}"#),
        (#"/Users/Ren\U00e9/a"#, "/Users/<user>/a"),
        (#"/Users/sam\U00e9/a"#, "/Users/<user>/a"),
    ])
    func anotherFolderWithTheSamePrefixIsNotMistakenForHome(input: String, expected: String) {
        #expect(ProblemReportRedaction(homeDirectory: "/Users/sam").redact(input) == expected)
    }

    @Test(arguments: [
        ("write to some.one+tag@mail.example.co.uk, please", "write to <email>, please"),
        ("mailto=someone%40example.com&x=1", "mailto=<email>&x=1"),
        ("version pkg@1.2.3 and @Sendable stay", "version pkg@1.2.3 and @Sendable stay"),
    ])
    func emailAddressesAreMasked(input: String, expected: String) {
        #expect(ProblemReportRedaction(homeDirectory: "/Users/sam").redact(input) == expected)
    }
}
