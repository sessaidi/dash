import Testing
@testable import Dash

/// Signatures keep names and types, never a secret given on the declaration's line.
struct KnowledgeSignatureTests {
    @Test func defaultSecretsAreMasked() {
        #expect(CodeParser.signature("def login(user=\"ada\", password=\"hunter2-prod\"):") == "def login(user=\"ada\", password=\"[REDACTED]\"):")
        #expect(CodeParser.signature("  func open(apiKey: String = \"abcd1234\", retries: Int = 3) {") == "func open(apiKey: String = \"[REDACTED]\", retries: Int = 3) {")
        #expect(CodeParser.signature("func dsn() string { return \"postgres://admin:s3cr3tpw@db/prod\" }") == "func dsn() string { return \"postgres://admin:[REDACTED]@db/prod\" }")
        for kept in ["func login(password: String, token: String) -> Bool {", "case token = \"token\"", "func (c *Client) Token(ctx context.Context) (string, error) {",
                     "def find(kind=\"invoice\", limit=10):", "Token string `json:\"token\"`"] {
            #expect(CodeParser.signature(kept) == kept)
        }
        #expect(CodeParser.parse("def login(password=\"hunter2-prod\"):\n    pass\n", language: "python").symbols.first?.signature == "def login(password=\"[REDACTED]\"):")
    }
}
