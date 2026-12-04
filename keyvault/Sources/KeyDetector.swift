import Foundation

/// Recognises a pasted key by its format, offline, and suggests a name, service and
/// environment. Uses the same patterns as LeakGuard. It never checks whether a key works:
/// that would mean contacting the provider, which KeyVault never does.
enum KeyDetector {
    struct Suggestion: Equatable {
        var kind: String          // "Anthropic API key"
        var name: String          // "Anthropic"
        var service: String       // "api.anthropic.com"
        var environment: KeyEnvironment?
        var certain = true        // false = "Possibly …"
    }

    private static let providers: [String: (name: String, service: String)] = [
        "anthropic": ("Anthropic", "api.anthropic.com"),
        "openai": ("OpenAI", "api.openai.com"),
        "aws-access-key": ("AWS", "aws.amazon.com"),
        "github-token": ("GitHub", "github.com"),
        "github-pat": ("GitHub", "github.com"),
        "gitlab": ("GitLab", "gitlab.com"),
        "slack-token": ("Slack", "slack.com"),
        "slack-webhook": ("Slack webhook", "hooks.slack.com"),
        "stripe": ("Stripe", "stripe.com"),
        "google": ("Google", "console.cloud.google.com"),
        "huggingface": ("Hugging Face", "huggingface.co"),
        "groq": ("Groq", "api.groq.com"),
        "replicate": ("Replicate", "replicate.com"),
        "sendgrid": ("SendGrid", "sendgrid.com"),
        "twilio": ("Twilio", "twilio.com"),
        "npm": ("npm", "npmjs.com"),
        "private-key": ("Private key", ""),
    ]

    static func detect(_ raw: String) -> Suggestion? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 25_000 else { return nil }
        // Stripe test keys aren't secrets worth flagging in LeakGuard, so they aren't in the shared rules.
        if let m = value.range(of: #"^(?:sk|rk|pk)_test_[A-Za-z0-9]{20,250}$"#, options: .regularExpression), m == value.startIndex..<value.endIndex {
            return Suggestion(kind: "Stripe test key", name: "Stripe (test)", service: "stripe.com", environment: .test)
        }
        guard let match = SecretRules.scan(value).first(where: { $0.value == value || ($0.ruleID == "private-key" && value.hasPrefix("-----BEGIN")) }),
              let p = providers[match.ruleID] else { return nil }
        var s = Suggestion(kind: match.ruleName, name: p.name, service: p.service)
        switch match.ruleID {
        case "stripe":
            s.name = "Stripe (live)"; s.environment = .production
        case "openai" where !value.hasPrefix("sk-proj-") && !value.hasPrefix("sk-svcacct-") && !value.hasPrefix("sk-admin-"):
            s.certain = false   // plain "sk-…" is used by other providers too
        default: break
        }
        return s
    }

    /// `OPENAI_API_KEY="sk-…"` or `export X=…` pasted by mistake → the variable name and the bare value.
    static func splitAssignment(_ raw: String) -> (name: String, value: String)? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.contains("\n"), let l = EnvFile.parseLine(line),
              l.name.range(of: #"^[A-Z_][A-Z0-9_]{1,127}$"#, options: .regularExpression) != nil,
              l.value.count >= 8 else { return nil }   // so a key ending in "==" is never split
        return (l.name, l.value)
    }
}

/// Reads `.env` files: `NAME=value`, `export NAME=value`, quotes, comments.
enum EnvFile {
    struct Line: Equatable { var name: String; var value: String }
    static let maxBytes = 1_000_000
    private static let sensitiveWords = ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PWD", "AUTH", "CREDENTIAL", "PRIVATE", "DSN"]

    static func parseLine(_ raw: String) -> Line? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { return nil }
        if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces)
        guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_.\-]{0,127}$"#, options: .regularExpression) != nil else { return nil }
        var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if value.first == "\"" {
            // Double quotes: \" \\ \n \r \t are escapes, as in dotenv. Stop at the first unescaped quote.
            var out = "", escaped = false, closed = false
            for c in value.dropFirst() {
                if escaped {
                    switch c {
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "\"", "\\": out.append(c)
                    default: out.append("\\"); out.append(c)   // unknown escape: keep it as written
                    }
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    closed = true; break
                } else {
                    out.append(c)
                }
            }
            guard closed else { return nil }   // unterminated (multi-line) value: skip rather than guess
            value = out
        } else if value.first == "'" {
            // Single quotes are literal.
            let body = value.dropFirst()
            guard let end = body.firstIndex(of: "'") else { return nil }
            value = String(body[..<end])
        } else if let hash = value.range(of: " #") {
            value = value[..<hash.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        guard !value.isEmpty else { return nil }
        return Line(name: name, value: value)
    }

    static func parse(_ text: String) -> [Line] {
        var out: [Line] = []
        for raw in text.components(separatedBy: .newlines) {
            guard let l = parseLine(raw) else { continue }
            if let i = out.firstIndex(where: { $0.name == l.name }) { out[i] = l; continue }   // last one wins, like dotenv
            out.append(l)
        }
        return out
    }

    /// Ticked by default: values that look like a known key, or names that say they're secret.
    /// Things like `PORT=3000` start unticked.
    static func looksSecret(_ l: Line) -> Bool {
        if KeyDetector.detect(l.value) != nil { return true }
        let upper = l.name.uppercased()
        return sensitiveWords.contains { upper.contains($0) } && l.value.count >= 8
    }

    /// Reads a plain file of at most 1 MB, never following a symlink.
    static func read(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        guard st.st_size <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return text
    }
}
