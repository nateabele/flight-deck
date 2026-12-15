import Foundation
import XCTest
@testable import GuideKit

/// What may be approved with nobody looking. Every table is run against a real folder tree, because half of
/// the rules are about what is on the disk.
final class AutoApprovalTests: XCTestCase {
    private var base: URL!
    private var home: URL { base.appendingPathComponent("Home") }
    private var project: URL { home.appendingPathComponent("proj") }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("auto-approval-\(UUID().uuidString)")
        for folder in ["Home/.aws", "Home/other", "Home/proj/.guide", "Home/proj/.husky", "Home/proj/.git/hooks", "Home/proj/src/lib", "Home/proj/tests",
                       "Home/proj/node_modules/x"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["Home/.aws/credentials", "Home/.zshrc", "Home/proj/src/app.ts", "Home/proj/src/lib/a.ts", "Home/proj/tests/test_a.py",
                     "Home/proj/node_modules/x/cert.pem", "Home/proj/.husky/pre-commit"] {
            try write("x", to: file)
        }
        for (link, target) in [("Home/proj/outside", "../other"), ("Home/proj/rc", "../.zshrc"), ("Home/proj/hooks", ".git/hooks"),
                               ("Home/proj/inner", "src/lib"), ("Home/other/back", "../proj/src")] {
            try FileManager.default.createSymbolicLink(atPath: base.appendingPathComponent(link).path, withDestinationPath: target)
        }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func write(_ text: String, to file: String) throws { try Data(text.utf8).write(to: base.appendingPathComponent(file)) }

    private func rules(root: String? = nil, readable: [String] = []) -> AutoApproval? {
        AutoApproval(projectRoot: root ?? project.path, home: home.path, readable: readable)
    }

    private func assert(_ verdict: AutoApproval.Verdict, writing: Bool, _ paths: [String], readable: [String] = [], line: UInt = #line) {
        for path in paths { XCTAssertEqual(rules(readable: readable)?.judge(path: path, from: project.path, writing: writing), verdict, path, line: line) }
    }

    // MARK: No subprocess

    /// An agent that can edit the project can make git run code, through a repository of its own making, so
    /// asking git whether a command was safe was itself a way in. The gate reads files and starts nothing.
    func testTheGateStartsNoProcess() throws {
        let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().pathComponents.dropLast(5).joined(separator: "/")
        // What the gate calls outside these two folders: how a dialog's calls are read and put into words.
        var files = ["Agents/KnownTool", "Agents/PendingToolCall", "Agents/ClaudePluginLocation", "Agents/Grok/GrokOpenPromptReader", "Agents/Gemini/GeminiOpenPromptReader",
                     "Agents/Gemini/GeminiStepStore", "Agents/OpenCode/OpenCodeOpenPromptReader", "Fleet/PromptService", "Fleet/TimelineService", "Timeline/TranscriptPager",
        ].map { "\(repository)/Sources/FlightDeck/\($0).swift" }
        for folder in ["Sources/FlightDeck/Guide", "Packages/GuideKit/Sources/GuideKit"] {
            let found = try FileManager.default.subpathsOfDirectory(atPath: "\(repository)/\(folder)").filter { $0.hasSuffix(".swift") }
            XCTAssertGreaterThan(found.count, 3, folder)
            files += found.map { "\(repository)/\(folder)/\($0)" }
        }
        for file in files {
            let code = try String(contentsOfFile: file, encoding: .utf8).components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            // `Process.TerminationReason` only names how the CLI that `fd-guide` ran had ended (`FlightDeckCLI`).
            for line in code { XCTAssertNil(line.firstMatch(of: /(Process(?!\.TerminationReason)|NSTask|posix_spawnp?|popen|execvp?|execve|ShellGit|NSAppleScript|dlopen)[(.]|(^|[^A-Za-z.])(system|fork)\(/), "\(file): \(line)") }
        }
    }

    // MARK: Where the project ends

    /// With the home folder, or the disk, as the "project", everything would be inside it.
    func testAProjectThatHoldsTheHomeFolderApprovesNothing() throws {
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
        let real = home.resolvingSymlinksInPath().path
        for root in [home.path, home.path.lowercased(), base.path, "/", link.path, "/System/Volumes/Data\(real.hasPrefix("/private") ? "" : "/private")\(real)",
                     "/System/Volumes/Data", home.path + "/gone"] {
            XCTAssertNil(rules(root: root), root)
        }
        // The folders of the person who runs this.
        let me = NSHomeDirectory()
        for root in [me, "/users", "/users/" + (me as NSString).lastPathComponent, "/System/Volumes/Data" + me, "/Volumes/Macintosh HD" + me] {
            XCTAssertNil(AutoApproval(projectRoot: root, home: me), root)
        }
    }

    func testTheProjectIsTheSameFolderHoweverItIsSpelled() throws {
        let rules = try XCTUnwrap(rules(root: home.path.replacingOccurrences(of: "/Home", with: "/HOME") + "/PROJ"))
        XCTAssertEqual(rules.judge(path: project.path + "/src/app.ts", from: project.path, writing: true), .allow)
        XCTAssertEqual(rules.judge(path: home.path.lowercased() + "/other/x", from: project.path, writing: true), .ask)
    }

    // MARK: Files

    func testAFileToolStaysInTheProject() {
        assert(.allow, writing: true, ["src/app.ts", "\(project.path)/new/file.ts", ".env.example", ".gitignore", "src/.gitignore", "inner/b.ts", "./a.ts", "été.md", "日本.txt", "src/app/(auth)/page.tsx"])
        assert(.ask, writing: true, ["~/.zshrc", "~", "\(home.path)/.zshrc", "\(project.path)/.git/hooks/pre-commit", "hooks/pre-commit", "rc", "outside/x", "", "/etc/passwd",
                                     "\(project.path)-evil/x", "src/../src/a", "\(home.path)/other/x", "a\nb", "\(base.path)/a", "/tmp/a", "\(NSTemporaryDirectory())a",
                                     // Swift reads `/` and an accent as one letter, and the disk does not.
                                     "outside/\u{301}x", ".git/\u{301}x", "src/\u{301}/../../../other/x", "/\u{301}x"])
        assert(.allow, writing: false, ["\(home.path)/other/x"], readable: [home.path + "/other"])
        assert(.ask, writing: true, ["\(home.path)/other/x"], readable: [home.path + "/other"])
        assert(.ask, writing: false, ["\(home.path)/other/../.zshrc"], readable: [home.path + "/other"])
    }

    func testSecretsAndHooksAreThePersons() {
        assert(.ask, writing: false, [
            ".env", ".env.local", ".ENV", ".envrc", "config/prod.env", ".env.example.local", "serviceAccountKey.json", "my-service-account.json", "src/CREDENTIALS.json",
            "gcp_credentials", ".streamlit/secrets.toml", "client_secret.json", "terraform.tfstate", "terraform.tfstate.backup", "kubeconfig", "dev.kubeconfig", ".npmrc", ".netrc",
            "my-app-firebase-adminsdk-x1.json", "gcp-key.json", "api_key.txt", "src/private_key.ts", "token.json", "tokens-prod.json", "passwords.csv", "api-keys.txt",
            "APIKEYS.md", ".dev.vars.staging", "prod.tfvars", "prod.tfvars.json", "local.settings.json", "deploy_key", "deploy_key.pub", "a.ppk", "a.kdbx",
            "a.pem", "a.KEY", "a.p12", "a.keystore", "id_rsa", "src/id_ed25519", ".git/config", ".husky/pre-commit", ".ssh/config",
            ".eﬀnv", "prod.eﬀ", "ﬁle.txt", "ſecret.txt", "Straße.md", "a\u{200B}.ts", ".e\u{200D}nv", "ＡＢ.ts", "\u{212A}ey.txt",
        ])
        assert(.allow, writing: false, ["lefthook.yml", ".pre-commit-config.yaml", ".github/workflows/ci.yml", ".env.example", ".guide/direction.md", ".gitignore", "AGENTS.md",
                                        "src/token.ts", "src/keyboard.json", "HEAD"])
    }

    /// What the project keeps for a tool of its own, so an agent that writes it decides what that tool runs or is told.
    func testWhatRunsByItselfOrInstructsAnAgentIsNotWritten() throws {
        assert(.ask, writing: true, [
            ".huſky/pre-commit", ".HUSKY/pre-commit", ".git/hooks/x", ".github/workflows/ci.yml", ".github/CODEOWNERS", ".flightdeck/x", ".agents/skills/a/SKILL.md", ".agent/x",
            ".cursor/rules/a.mdc", ".claude/settings.json", ".gemini/a", ".grok/a", ".env", ".npmrc", ".vscode/tasks.json", ".circleci/config.yml", ".gitlab-ci.yml", ".gitattributes",
            ".gitmodules", ".guide/direction.confirmed.json", ".guide/direction.conﬁrmed.json", "src/.hidden/a.ts", ".gitignore/a", ".env.example/a", "\u{2024}git/x",
            "\(project.path)/.editorconfig", "./.husky/a",
            "lefthook.yml", "lefthook-local.yml", "Jenkinsfile", "ci/Jenkinsfile.prod", "JENKINSFILE", "azure-pipelines.yml", "azure-pipelines-pr.yml", "bitbucket-pipelines.yml", "appveyor.yml",
            "cloudbuild.yaml", "buildspec.yml", "codemagic.yaml", "bitrise.yml", "opencode.json",
            "AGENTS.md", "agents.md", "src/AGENTS.md", "AGENTS.override.md", "CLAUDE.md", "CLAUDE.local.md", "GEMINI.md", "GROK.md",
            "HEAD", "src/HEAD", "src/head",
        ])
        assert(.allow, writing: true, ["src/environment.ts", "src/keys.ts", "src/app.ts", "README.md", "package.json", "src/Head/index.tsx", "src/agents.ts", "docs/agents/intro.md", "src/config", "src/objects"])
        // A folder git takes for a repository, wherever it is: its `config` names programs for git to run.
        for file in ["HEAD", "config"] { try write("x", to: "Home/proj/src/lib/\(file)") }
        assert(.allow, writing: true, ["src/lib/config"])
        try FileManager.default.createDirectory(at: project.appendingPathComponent("src/lib/objects"), withIntermediateDirectories: true)
        assert(.ask, writing: true, ["src/lib/config", "src/lib/info/attributes", "inner/config"])
        assert(.allow, writing: true, ["src/config"])
        try FileManager.default.removeItem(at: project.appendingPathComponent("src/lib/HEAD"))
        try FileManager.default.createSymbolicLink(atPath: project.appendingPathComponent("src/lib/HEAD").path, withDestinationPath: "refs/heads/none")
        assert(.ask, writing: true, ["src/lib/config"])
    }

    /// The brief is the one thing in `.guide/` an agent may write: an edit only makes it stale, and a person
    /// has to confirm it again. The confirmation, and a brief that is not this project's, are the person's.
    func testOnlyTheBriefItselfIsWrittenInTheGuideFolder() throws {
        let brief = ".guide/direction.md"
        assert(.allow, writing: true, [brief, "./\(brief)", "\(project.path)/\(brief)"])
        assert(.ask, writing: true, [".guide", ".guide/decisions.md", ".guide/direction.confirmed.json", ".guide/other.md", ".guide/direction.md.bak", ".guide/direction.md/x",
                                     ".guide/x/direction.md", ".guide/../.guide/direction.md", "src/.guide/direction.md", "inner/.guide/direction.md", "\(home.path)/.guide/direction.md",
                                     ".guide/direct\u{200B}ion.md", ".guide/d\u{131}rection.md"])
        // A link in its place leads the write somewhere else.
        let file = project.appendingPathComponent(brief), files = FileManager.default
        try files.createSymbolicLink(atPath: file.path, withDestinationPath: "direction.confirmed.json")
        assert(.ask, writing: true, [brief])
        try files.removeItem(at: file)
        try files.removeItem(at: file.deletingLastPathComponent())
        try files.createSymbolicLink(atPath: file.deletingLastPathComponent().path, withDestinationPath: "src")
        assert(.ask, writing: true, [brief])
    }

    func testANamePatternStaysInTheProject() throws {
        let rules = try XCTUnwrap(rules())
        for pattern in ["**/*.ts", "*.{ts,tsx}", "src/**", "**/*.json", "!dist/**", "\(project.path)/src/*", "package.json", "**/*"] {
            XCTAssertEqual(rules.judge(pattern: pattern, from: project.path), .allow, pattern)
        }
        for pattern in ["**/.ssh/*", "/Users/x/.ssh/*", "/Users/x/*", "../**", "*/../../*", "**/.env*", "{.env,a}", "*.{pem,ts}", "~/.ssh/*", ".git/**", "{/Users/x,src}/*",
                        "{a,{b,.env}}", "**/id_*", "**/.[e]nv", "**/*secret*", "**/\\.env", "**/.huſky/*", "/*", "outside/*", "src/\u{301}/../*"] {
            XCTAssertEqual(rules.judge(pattern: pattern, from: project.path), .ask, pattern)
        }
    }

    /// grok's search reads hidden and ignored files once it is given a glob, `.git` among them.
    func testAFolderWithASecretIsNotSearched() throws {
        let rules = try XCTUnwrap(rules()), cwd = project.path
        XCTAssertEqual(rules.judge(searching: ".", patterns: [], from: cwd), .ask, "a link leads out of it")
        for link in ["outside", "rc", "hooks"] { try FileManager.default.removeItem(at: project.appendingPathComponent(link)) }
        func search(_ path: String, _ patterns: String...) -> AutoApproval.Verdict { rules.judge(searching: path, patterns: patterns, from: cwd) }
        // Every confirmed project holds `.guide`, most hold hooks, and installed packages hold a certificate.
        XCTAssertEqual(search("."), .allow)
        XCTAssertEqual(search(".", "**/*.ts"), .allow)
        for pattern in ["*", "**", "**/*", "con*", "*g"] { XCTAssertEqual(search(".", pattern), .ask, "\(pattern) reaches .git/config") }
        XCTAssertEqual(search("src", "*"), .allow, "there is none in there")
        XCTAssertEqual(search(".", "../*"), .ask)
        for path in ["..", ".git", "~", "/Users/x", "gone/.."] { XCTAssertEqual(search(path), .ask, path) }
        for secret in ["src/lib/.env", "src/lib/credentialſ.json", "src/lib/app-firebase-adminsdk.json", "src/lib/prod.tfvars"] {
            try write("x", to: "Home/proj/\(secret)")
            XCTAssertEqual(search("."), .ask, secret)
            XCTAssertEqual(search("src", "*.ts"), .ask, secret)
            XCTAssertEqual(search("tests"), .allow)
            try FileManager.default.removeItem(at: project.appendingPathComponent(secret))
        }
    }

    // MARK: Addresses

    func testOnlyAPublicHostIsFetched() {
        for address in ["https://example.com", "https://docs.example.co.uk/a?b=c#d", "https://example.com:443/x", "https://xn--bcher-kva.de/", "https://a.b.io/x", "https://a.dev/@x"] {
            XCTAssertTrue(AutoApproval.isPublic(address: address), address)
        }
        for address in [
            "http://example.com", "file:///etc/passwd", "https://", "https:///x", "https://localhost", "https://localhost:3000/x", "https://localhost./", "https://app.localhost",
            "https://printer.local/", "https://PRINTER.LOCAL", "https://nas.lan", "https://x.internal/latest", "https://router.home.arpa", "https://db.corp", "https://intranet", "https://x.homenet", "https://x.intra", "https://web.service.consul", "https://x.domain", "https://fritz.box", "https://x.fritz.box/a",
            "https://mac.tail1234.ts.net", "https://x.svc", "https://x.example", "https://x.notasuffix",
            "https://127.0.0.1", "https://10.0.0.1", "https://192.168.1.1/", "https://169.254.169.254/latest/meta-data", "https://8.8.8.8", "https://127.1", "https://2130706433",
            "https://0x7f000001", "https://0x7f.0.0.0x1", "https://0177.0.0.01", "https://[::1]/", "https://[fe80::1]/", "https://example.com:8443/", "https://user@example.com",
            "https://example.com@127.0.0.1/", "https://example.com\\@127.0.0.1/", "https://example.com:443@127.0.0.1/", " https://example.com", "https://example.com/a b", "https://exa\nmple.com",
            "https://example.com.", "https://.example.com", "https://a..com", "https://①②⑦.0.0.1", "https://ｌocalhost.com", "https://bücher.example", "https://%6c.com",
        ] { XCTAssertFalse(AutoApproval.isPublic(address: address), address) }
    }
}
