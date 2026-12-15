import Foundation

/// The programs `AutoApproval` knows, and the forms of each that do no harm.
///
/// Kept to what a web, Python or mobile project needs every day. A program is left out when it can run
/// another one it is handed (`xargs`, `awk`, `env`), and an option is left out when it runs, loads or
/// writes something its name does not say, deletes, spends, or opens the machine to the network. **Where
/// you are not sure, leave it out**: that costs a click, and the other mistake is made with nobody watching.
enum Programs {
    /// What may stand after a `|`: programs that read text and do nothing else with it.
    static let filters: Set<String> = ["cat", "head", "tail", "grep", "rg", "wc", "sort", "uniq", "cut", "sed", "tee"]

    static func allow(_ name: String, _ call: Call) -> Bool {
        guard let rule = rules[name] else { return false }
        if call.arguments.count == 1, ["--version", "--help"].contains(call.arguments[0].text) { return true }
        if files[name] != nil { return rule(call) }
        // Everything else runs code it finds where it stands: scripts, configuration, git's hooks.
        guard call.bounds.isInProject(".", from: call.directory) else { return false }
        var call = call
        call.isProjectOnly = name != "git" && services[name] == nil
        return rule(call)
    }

    private typealias Rule = @Sendable (Call) -> Bool

    private static let rules: [String: Rule] = files.merging(tools) { $1 }.merging(services) { $1 }

    // MARK: Files

    private static let files: [String: Rule] = [
        "ls": paths("-a -A -l -h -1 -R -t -r -S -F -G -d -s -i -n -o -g -p -c -u -T -k -x -C --color", text: "--color"),
        "cat": paths("-n -b -s -e -t -v -u"),
        "head": paths("-q -v", text: "-n -c --lines --bytes", isNumeric: true),
        "tail": paths("-f -F -r -q -v", text: "-n -c --lines --bytes", isNumeric: true),
        "wc": paths("-l -w -c -m -L"),
        "sort": paths("-r -n -u -h -f -b -V -M -g -s -c", text: "-k -t", files: "-o"),
        "uniq": paths("-c -d -u -i"),
        "cut": paths("-s", text: "-d -f -c -b"),
        "diff": paths("-u -q -w -b -B -i -y -N --brief --unified", text: "-U --unified"),
        "tee": paths("-a", atLeast: 1),
        "mkdir": paths("-p -v", text: "-m", atLeast: 1),
        "touch": paths("-a -c -m", atLeast: 1),
        "cp": { call in
            guard let given = call.sorted(by: Options("-r -R -a -p -f -n -i -v")), given.all.count >= 2, given.all.allSatisfy(call.permits) else { return false }
            return given.all.dropLast().allSatisfy { holdsNoSecrets($0, call, hidden: true, git: true) }
        },
        "mv": { call in
            guard let given = call.sorted(by: Options("-f -n -i -v")), given.all.count >= 2, let target = given.all.last else { return false }
            return call.permits(target) && given.all.dropLast().allSatisfy {
                call.mayRemove($0, recursively: false) && holdsNoSecrets($0, call, hidden: true, git: true)
            }
        },
        "rm": { call in
            guard let given = call.sorted(by: Options("-r -R -f -i -v -d --recursive --force")), !given.all.isEmpty else { return false }
            let isRecursive = given.has("-r", "-R", "--recursive")
            return given.all.allSatisfy { call.mayRemove($0, recursively: isRecursive) }
        },
        "echo": isText,
        "printf": { !$0.arguments.isEmpty && isText($0) },
        "pwd": { $0.arguments.isEmpty },
        "true": { $0.arguments.isEmpty },
        "which": { call in call.arguments.allSatisfy { isName($0) } },
        "test": { call in
            let operators: Set<String> = ["-f", "-d", "-e", "-s", "-r", "-w", "-x", "-n", "-z", "-L", "-h", "-a", "-o", "!", "=", "!=",
                                          "-eq", "-ne", "-gt", "-ge", "-lt", "-le", "-nt", "-ot"]
            return call.arguments.allSatisfy { !$0.isGlob && (operators.contains($0.text) || $0.text.isEmpty || call.permits($0)) }
        },
        "grep": { call in
            guard let given = call.sorted(by: Options(
                "-i -v -n -c -l -L -h -H -o -q -s -w -x -E -F -G -P -r -R -a -I --ignore-case --line-number --recursive --files-with-matches --count "
                    + "--invert-match --word-regexp --line-regexp --extended-regexp --fixed-strings --only-matching --quiet --no-messages --with-filename --no-filename --color",
                text: "-A -B -C -m -e --include --exclude --exclude-dir --context --after-context --before-context --max-count --regexp --color",
                paths: "-f --file", isNumeric: true)),
                let searched = searched(given, patternOptions: "-e", "--regexp", "-f", "--file"), searched.allSatisfy(call.permits) else { return false }
            guard given.has("-r", "-R", "--recursive") else { return true }
            return (searched.isEmpty ? [.init(".")] : searched).allSatisfy { holdsNoSecrets($0, call, hidden: true, git: true) }
        },
        "rg": { call in
            guard let given = call.sorted(by: Options(
                "-i -S -n -N -l -c -v -w -x -o -F -U -q -H -I -s -P --files --json --heading --no-heading --ignore-case --smart-case --line-number "
                    + "--files-with-matches --files-without-match --count --invert-match --word-regexp --fixed-strings --multiline --only-matching --column --stats",
                text: "-A -B -C -m -g -t -T -e -r -d --glob --type --type-not --regexp --replace --max-depth --max-count --context --after-context --before-context --sort --color")),
                let searched = given.has("--files") ? given.all : searched(given, patternOptions: "-e", "--regexp"), searched.allSatisfy(call.permits) else { return false }
            // A glob that fits a hidden file or an ignored one brings it back into the search.
            let globs = given.values.filter { ["-g", "--glob"].contains($0.name) && !$0.text.hasPrefix("!") }.flatMap { AutoApproval.alternatives(in: $0.text) ?? [".."] }
            guard globs.allSatisfy({ call.bounds.permits(pattern: $0, from: call.directory, onDisk: false) }) else { return false }
            if given.has("--files") || (searched.isEmpty && call.isPiped) { return true }
            let hidden = globs.contains { $0.split(separator: "/").last?.allSatisfy { $0 == "*" } ?? true }
            return (searched.isEmpty ? [.init(".")] : searched).allSatisfy { holdsNoSecrets($0, call, hidden: hidden) }
        },
        // Only `-n '5,20p'`. The rest of sed's language can write files and run commands.
        "sed": { call in
            guard call.arguments.count >= 2, call.arguments[0].text == "-n", !call.arguments[1].isGlob,
                  call.arguments[1].text.wholeMatch(of: /[0-9]+(,([0-9]+|\$))?p/) != nil else { return false }
            return call.arguments.dropFirst(2).allSatisfy { !$0.text.hasPrefix("-") && call.permits($0) }
        },
        // Prints names. `-delete`, `-exec`, `-ok` and `-fprint` are not listed, so they are refused.
        "find": { call in
            let alone: Set<String> = ["-print", "-print0", "-empty", "-prune", "-o", "-or", "-a", "-and", "-not", "!", "(", ")", "-ls"]
            let withText: Set<String> = ["-name", "-iname", "-path", "-ipath", "-wholename", "-regex", "-iregex", "-type", "-maxdepth", "-mindepth", "-size", "-mtime", "-mmin", "-perm"]
            let start = call.arguments.firstIndex { alone.contains($0.text) || $0.text.hasPrefix("-") } ?? call.arguments.count
            guard start > 0, call.arguments[..<start].allSatisfy(call.permits) else { return false }
            var rest = call.arguments[start...]
            while let word = rest.popFirst() {
                if word.isGlob { return false }
                if alone.contains(word.text) { continue }
                guard let value = rest.popFirst(), !value.isGlob else { return false }
                guard withText.contains(word.text) || (word.text == "-newer" && call.permits(value)) else { return false }
            }
            return true
        },
    ]

    /// A program that does one thing to the files it is given.
    private static func paths(_ flags: String = "", text: String = "", files: String = "", isNumeric: Bool = false, atLeast count: Int = 0) -> Rule {
        let options = Options(flags, text: text, paths: files, isNumeric: isNumeric)
        return { call in
            guard let given = call.sorted(by: options), given.all.count >= count else { return false }
            return given.all.allSatisfy(call.permits)
        }
    }

    /// Text to print. A bare `*` prints names.
    private static let isText: Rule = { call in call.arguments.allSatisfy { !$0.isGlob || call.permits($0) } }

    /// The files a search was given, after its pattern. Nil when there is no pattern.
    private static func searched(_ given: Call.Sorted, patternOptions: String...) -> [PlainShell.Word]? {
        if given.values.contains(where: { patternOptions.contains($0.name) }) { return given.all }
        guard let pattern = given.all.first, !pattern.isGlob else { return nil }
        return Array(given.all.dropFirst())
    }

    private static func holdsNoSecrets(_ word: PlainShell.Word, _ call: Call, hidden: Bool, git: Bool = false) -> Bool {
        !call.bounds.holdsSecrets(word.isGlob ? ProjectBounds.fixedPart(of: word.pattern) : word.text, from: call.directory, hidden: hidden, git: git)
    }

    private static func isName(_ word: PlainShell.Word) -> Bool { !word.isGlob && word.text.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil }

    // MARK: Tools

    private static let tools: [String: Rule] = [
        "git": git,
        "npm": { packages($0, "npm") }, "pnpm": { packages($0, "pnpm") }, "yarn": { packages($0, "yarn") }, "bun": { packages($0, "bun") },
        "npx": localTool, "bunx": localTool,
        "node": { call in
            guard let given = call.sorted(by: Options("--test --watch --enable-source-maps --trace-warnings --check", paths: "--env-file"), limit: 1) else { return false }
            guard let script = given.operands.first else { return given.has("--test") && given.rest.isEmpty }
            return isScript(script, ["js", "mjs", "cjs", "ts", "mts", "cts"], call) && call.with(given.rest).areLoose
        },
        "python": python, "python3": python,
        "pip": pip, "pip3": pip,
        "uv": { call in
            guard let verb = call.arguments.first, !verb.isGlob else { return false }
            let rest = call.with(call.arguments.dropFirst())
            let sync = "--frozen --locked --no-sync --all-extras --all-groups --dev --no-dev --quiet -q"
            switch verb.text {
            case "run":
                guard let given = rest.sorted(by: Options(sync, text: "--extra --group"), limit: 1), let name = given.all.first, !name.isGlob else { return false }
                let program = rest.with(given.all.dropFirst())
                if isScript(name, ["py"], call) { return program.areLoose }
                return ["python", "python3", "pytest", "ruff", "mypy", "black"].contains(name.text) && allow(name.text, program)
            case "sync", "lock", "tree": return rest.sorted(by: Options(sync, text: "--extra --group")).map { $0.all.isEmpty } ?? false
            case "add", "remove":
                guard let given = rest.sorted(by: Options(sync, text: "--group --extra --optional")) else { return false }
                return !given.all.isEmpty && given.all.allSatisfy(isPythonPackage)
            case "venv", "init": return rest.sorted(by: Options("--quiet -q", text: "--python --name")).map { $0.all.allSatisfy(call.permits) } ?? false
            case "pip": return pip(rest)
            default: return false
            }
        },
        "pytest": { call in
            guard let given = call.sorted(by: Options(
                "-q -qq -v -vv -vvv -x -s -l --lf --ff --sw --last-failed --failed-first --stepwise --collect-only --co --no-header --exitfirst --verbose --quiet --cov --no-cov --showlocals",
                text: "-k -m -n -r --tb --maxfail --durations --cov-report --color", paths: "--cov --rootdir --junitxml")) else { return false }
            // `tests/test_a.py::test_b`
            return given.all.allSatisfy { $0.isGlob ? call.permits($0) : call.permits($0.text.components(separatedBy: "::")[0]) }
        },
        "ruff": { call in
            guard ["check", "format"].contains(call.arguments.first?.text) else { return false }
            return paths("--fix --check --diff --quiet -q --no-cache --unsafe-fixes --show-fixes", text: "--select --ignore --output-format --line-length")(call.with(call.arguments.dropFirst()))
        },
        "mypy": paths("--strict --ignore-missing-imports --pretty --show-error-codes", files: "--config-file"),
        "black": paths("--check --diff --quiet -q", text: "-l --line-length"),
        "tsc": { call in
            // `tsc @file` reads more arguments from the file.
            call.arguments.allSatisfy { !$0.text.hasPrefix("@") } && paths(
                "--noEmit --watch -w --build -b --pretty --strict --skipLibCheck --init --incremental --listFiles --declaration --emitDeclarationOnly --sourceMap --traceResolution --showConfig",
                text: "--target --module --jsx --moduleResolution --lib", files: "-p --project --outDir --rootDir")(call)
        },
        "eslint": paths("--fix --fix-dry-run --quiet --cache --no-error-on-unmatched-pattern --report-unused-disable-directives",
                        text: "--ext --max-warnings --ignore-pattern", files: "-c --config --ignore-path -o --output-file"),
        "prettier": paths("--write -w --check -c --list-different -l --ignore-unknown -u --no-error-on-unmatched-pattern", text: "--log-level", files: "--config --ignore-path"),
        "vitest": { call in
            let verb = call.arguments.first.map { ["run", "watch", "dev", "related"].contains($0.text) } ?? false
            return paths("--run --coverage --watch --silent --passWithNoTests --update -u --no-watch", text: "-t --testNamePattern --bail", files: "-c --config --dir")(
                call.with(call.arguments.dropFirst(verb ? 1 : 0)))
        },
        "jest": paths("--watch --watchAll --coverage --ci --silent --verbose --runInBand -i --updateSnapshot -u --passWithNoTests --bail -b --findRelatedTests --onlyChanged -o",
                      text: "-t --testNamePattern --testPathPattern --maxWorkers -w"),
        "vite": verbs(["", "dev", "build", "preview", "serve"], "", text: "--port --mode -m", files: "-c --config"),
        "next": verbs(["dev", "build", "start", "lint", "info"], "--turbo --turbopack --no-lint --debug -d --fix", text: "-p --port"),
        "astro": verbs(["dev", "build", "check", "sync", "preview"], "--silent --verbose", text: "--port", files: "--config"),
        "expo": { call in
            guard let verb = call.arguments.first?.text else { return false }
            let rest = call.with(call.arguments.dropFirst())
            switch verb {
            case "start": return paths("--ios --android --web -i -a -w --clear -c --dev-client -d --go -g --localhost --offline --no-dev --minify", text: "--port -p")(rest)
            case "run:ios", "run:android": return paths("--no-bundler --no-install", text: "--port -p --device -d --configuration --variant")(rest)
            case "export": return paths("--dev --clear -c --source-maps", text: "--platform -p")(rest)
            case "install": return rest.sorted(by: Options("--check --fix")).map { $0.all.allSatisfy(isNodePackage) } ?? false
            case "lint", "config", "whoami": return rest.arguments.isEmpty
            default: return false
            }
        },
    ]

    /// A program whose first word says what to do, and whose others are files.
    private static func verbs(_ verbs: Set<String>, _ flags: String, text: String = "", files: String = "") -> Rule {
        let rule = paths(flags, text: text, files: files)
        return { call in
            let verb = call.arguments.first.flatMap { $0.text.hasPrefix("-") ? nil : $0.text } ?? ""
            return verbs.contains(verb) && rule(call.with(call.arguments.dropFirst(verb.isEmpty ? 0 : 1)))
        }
    }

    /// A file of the project's, by a name an interpreter takes for a program. Not one from a temp folder,
    /// where others write too, and not `-` or `inspect`, which are not files.
    private static func isScript(_ word: PlainShell.Word, _ extensions: Set<String>, _ call: Call) -> Bool {
        !word.isGlob && !word.text.hasPrefix("-") && extensions.contains((word.text as NSString).pathExtension) && call.bounds.isInProject(word.text, from: call.directory)
    }

    private static let python: Rule = { call in
        // `-m` ends python's own options, so what follows it belongs to the module.
        if let flag = call.arguments.firstIndex(where: { $0.text == "-m" }), call.arguments[..<flag].allSatisfy({ ["-u", "-B"].contains($0.text) }) {
            guard flag + 1 < call.arguments.count else { return false }
            let rest = call.with(call.arguments[(flag + 2)...])
            switch call.arguments[flag + 1].text {
            case "pytest": return allow("pytest", rest)
            case "ruff": return allow("ruff", rest)
            case "mypy": return allow("mypy", rest)
            case "black": return allow("black", rest)
            case "pip": return pip(rest)
            case "venv": return rest.arguments.count == 1 && !rest.arguments[0].text.hasPrefix("-") && call.permits(rest.arguments[0])
            case "unittest": return rest.areLoose
            default: return false
            }
        }
        guard let given = call.sorted(by: Options("-u -B"), limit: 1), !given.hasSeparator, let script = given.operands.first else { return false }
        return isScript(script, ["py"], call) && call.with(given.rest).areLoose
    }

    private static let pip: Rule = { call in
        guard let verb = call.arguments.first?.text else { return false }
        let rest = call.with(call.arguments.dropFirst())
        switch verb {
        case "install":
            guard let given = rest.sorted(by: Options("-U --upgrade -q --quiet", paths: "-r --requirement -c --constraint -e --editable")) else { return false }
            // `-e git+https://…` is an address, and reads like a file of that name.
            guard given.values.allSatisfy({ !$0.text.contains(":") && !$0.text.contains("+") }) else { return false }
            return (!given.all.isEmpty || !given.values.isEmpty) && given.all.allSatisfy(isPythonPackage)
        case "list", "freeze", "check": return rest.arguments.isEmpty
        case "show": return rest.arguments.allSatisfy(isPythonPackage)
        default: return false
        }
    }

    /// A name in the public registry, and not an address, a folder or a repository.
    private static func isPythonPackage(_ word: PlainShell.Word) -> Bool {
        !word.isGlob && word.text.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9,_-]+\])?([=<>!~]=?[A-Za-z0-9.*,<>=!~]+)?/) != nil
    }

    private static func isNodePackage(_ word: PlainShell.Word) -> Bool {
        !word.isGlob && word.text.wholeMatch(of: /(@[a-z0-9][a-z0-9._-]*\/)?[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9^~*<>=.+|_-]+)?/) != nil
    }

    // MARK: Package managers

    private static func packages(_ call: Call, _ tool: String) -> Bool {
        let quiet = "-s --silent --if-present --workspaces -r --recursive"
        guard let given = call.sorted(by: Options(quiet, text: "-w --workspace --filter -F", paths: tool == "npm" ? "--prefix" : "-C --dir --cwd"), limit: 1),
              !given.hasSeparator else { return false }
        var call = call
        if let folder = given.values.last(where: { ["--prefix", "-C", "--dir", "--cwd"].contains($0.name) }) {
            guard let directory = call.bounds.directory(folder.text, from: call.directory), call.bounds.isInProject(".", from: directory) else { return false }
            call.directory = directory
        }
        guard let verb = given.operands.first?.text else { return tool == "yarn" && call.arguments.isEmpty }
        let rest = call.with(given.rest)
        switch verb {
        case "install", "i", "ci", "add", "uninstall", "remove":
            guard let given = rest.sorted(by: Options(
                quiet + " -D -E -O -P -S --save --save-dev --save-exact --save-optional --save-peer --dev --exact --production --prod --no-audit --no-fund "
                    + "--legacy-peer-deps --prefer-offline --ignore-scripts --frozen-lockfile --no-frozen-lockfile --immutable --no-save",
                text: "-w --workspace --filter -F --omit --include")) else { return false }
            return given.all.allSatisfy(isNodePackage)
        case "run", "run-script":
            if tool == "bun", let file = rest.arguments.first, isScript(file, ["js", "mjs", "ts", "tsx", "jsx"], rest) { return rest.with(rest.arguments.dropFirst()).areLoose }
            guard let given = rest.sorted(by: Options(quiet, text: "-w --workspace --filter -F"), limit: 1), let name = given.operands.first else { return false }
            return script(name.text, rest.with(given.rest), tool)
        case "test", "t", "start": return script(verb, rest, tool)
        case "dev", "build", "lint", "format", "typecheck", "check": return ["pnpm", "yarn"].contains(tool) && script(verb, rest, tool)
        case "exec": return tool != "bun" && localTool(rest)
        case "x": return tool == "bun" && localTool(rest)
        case "ls", "list", "outdated", "view", "info", "why":
            return tool != "bun" && (rest.sorted(by: Options("--json --all -a --long --prod --dev", text: "--depth")).map { $0.all.allSatisfy(isNodePackage) } ?? false)
        case "audit": return rest.sorted(by: Options("--json --production --prod", text: "--audit-level --omit")).map { $0.all.isEmpty } ?? false
        case "init": return rest.arguments.allSatisfy { ["-y", "--yes"].contains($0.text) }
        default: return false
        }
    }

    /// A script of the project's. What it does is the project's business, unless its name says that it
    /// sends something out or throws something away.
    private static func script(_ name: String, _ call: Call, _ tool: String) -> Bool {
        let loud = ["deploy", "publish", "release", "destroy", "eject", "reset", "drop", "wipe", "purge", "prune", "delete", "submit"]
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9:._-]*/) != nil, !loud.contains(where: name.lowercased().contains), call.areLoose else { return false }
        // Up to `--`, npm takes options for itself, and `--script-shell` is one.
        return tool != "npm" || call.arguments.prefix { $0.text != "--" }.allSatisfy { !$0.text.hasPrefix("-") || ["--silent", "-s", "--if-present"].contains($0.text) }
    }

    private static let nodeTools: Set<String> = ["tsc", "eslint", "prettier", "vitest", "jest", "vite", "next", "astro", "expo", "vercel", "supabase", "wrangler", "eas"]

    /// `npx tool`, for a tool that is installed in the project. One that is not is fetched from the
    /// registry and run, whoever wrote it: `npx tsc` without TypeScript is somebody else's `tsc`.
    private static let localTool: Rule = { call in
        let words = call.arguments.drop { ["--no-install", "--no", "-y", "--yes", "--"].contains($0.text) }
        guard let name = words.first, !name.isGlob, nodeTools.contains(name.text) else { return false }
        var folder = call.directory
        while !call.bounds.exists("node_modules/.bin/\(name.text)", from: folder) {
            let parent = (folder as NSString).deletingLastPathComponent
            guard parent != folder, call.bounds.isInProject(parent, from: "/") else { return false }
            folder = parent
        }
        return allow(name.text, call.with(words.dropFirst()))
    }

    // MARK: git

    /// No option before the subcommand but `--no-pager`: `-c` sets any configuration, and some of it is
    /// commands to run.
    private static let git: Rule = { call in
        let words = call.arguments.drop { $0.text == "--no-pager" }
        guard let verb = words.first, !verb.isGlob else { return false }
        let call = call.with(words.dropFirst())
        let look = "--stat --shortstat --numstat --name-only --name-status --oneline --graph --all --decorate -p --patch --no-patch -s --follow --merges --no-merges --reverse --color --no-color "
            + "--cached --staged -w -b --check --quiet -q --exit-code --abbrev-commit --no-renames --word-diff --summary"
        func given(_ flags: String = "", text: String = "", paths: String = "", isNumeric: Bool = false) -> Call.Sorted? {
            call.sorted(by: Options(flags, text: text, paths: paths, isNumeric: isNumeric))
        }
        /// Looks at commits and files. `HEAD:.env` names a file too.
        func reads(_ flags: String = "", text: String = "", isNumeric: Bool = false) -> Bool {
            given(flags, text: text, isNumeric: isNumeric)?.all.allSatisfy { isRevisionOrFile($0, call) } ?? false
        }
        switch verb.text {
        case "status": return reads("-s -b -u --short --branch --porcelain --ignored --untracked-files", text: "--untracked-files --porcelain")
        case "diff", "show": return reads(look, text: "-U --unified --format --pretty --diff-filter --stat --color --date")
        case "log": return reads(look, text: "-n -S -G --max-count --format --pretty --since --until --after --before --author --grep --date --diff-filter --decorate --color", isNumeric: true)
        case "blame": return reads("-w -s -e", text: "-L")
        case "ls-files": return reads("-o -m -d -c --others --modified --deleted --cached --exclude-standard")
        case "rev-parse":
            return reads("--abbrev-ref --show-toplevel --short --verify --is-inside-work-tree --git-dir --show-prefix --symbolic-full-name", text: "--short --abbrev-ref")
        case "describe": return reads("--tags --always --dirty --long", text: "--abbrev")
        case "grep":
            guard let given = given("-n -i -l -w -E -F -c", text: "-e"), let files = searched(given, patternOptions: "-e") else { return false }
            return files.allSatisfy { isRevisionOrFile($0, call) }
        case "add":
            guard let given = given("-A -u -v -n -N --all --update --verbose --dry-run --intent-to-add") else { return false }
            return given.all.allSatisfy { isRevisionOrFile($0, call) }
        case "commit":
            guard let given = given("-a -q -v -s --all --quiet --verbose --signoff --amend --no-edit --allow-empty", text: "-m --message", paths: "-F --file") else { return false }
            // Without a message git opens an editor, and the agent hangs there.
            return given.has("-m", "--message", "-F", "--file", "--no-edit") && given.all.allSatisfy { isRevisionOrFile($0, call) }
        case "push":
            guard let given = given("-u -q -v -n --set-upstream --quiet --verbose --dry-run --porcelain --tags --follow-tags") else { return false }
            return given.all.allSatisfy { isBranch($0, call) }
        case "pull", "fetch":
            let own = verb.text == "pull" ? "--ff-only --no-rebase --rebase --no-edit" : "--all --dry-run"
            return given(own + " -p -q -v --prune --tags --quiet --verbose")?.all.allSatisfy { isBranch($0, call) } ?? false
        case "merge": return given("--no-ff --ff-only --no-edit --squash -q", text: "-m").map { !$0.all.isEmpty && $0.all.allSatisfy { isBranch($0, call) } } ?? false
        case "branch":
            return given("-a -r -v -vv --all --remotes --verbose --list --show-current --merged --no-merged", text: "--contains --sort --format -u --set-upstream-to")?.all
                .allSatisfy { isBranch($0, call) } ?? false
        case "switch": return given("-q -t --track", text: "-c --create")?.all.allSatisfy { isBranch($0, call) } ?? false
        case "checkout":
            // `git checkout name` throws away changes when `name` is a file, and switches when it is not.
            guard let given = given("-q -t --track", text: "-b"), !given.hasSeparator, given.all.allSatisfy({ isBranch($0, call) }) else { return false }
            if given.has("-b") { return given.all.count <= 1 }
            return given.all.count == 1 && !call.bounds.exists(given.all[0].text, from: call.directory)
        case "restore": return given("-S --staged").map { $0.has("-S", "--staged") && !$0.all.isEmpty && $0.all.allSatisfy { isRevisionOrFile($0, call) } } ?? false
        case "reset": return given("-q --quiet").map { ($0.operands.first?.text ?? "HEAD") == "HEAD" && $0.all.allSatisfy { isRevisionOrFile($0, call) } } ?? false
        case "stash":
            let verbs = ["push", "pop", "list", "show", "apply"]
            guard let given = given("-u -p -q --include-untracked --patch --stat", text: "-m --message") else { return false }
            return given.operands.first.map { verbs.contains($0.text) } ?? given.rest.isEmpty && given.all.allSatisfy { isRevisionOrFile($0, call) }
        case "tag": return given("-l -a --list", text: "-m --sort -n")?.all.allSatisfy { isBranch($0, call) } ?? false
        case "remote": return given("-v --verbose").map { $0.all.isEmpty || (["show", "get-url"].contains($0.all[0].text) && $0.all.count == 2 && isBranch($0.all[1], call)) } ?? false
        case "rm":
            guard let given = given("-r -q --cached"), !given.all.isEmpty else { return false }
            return given.all.allSatisfy { call.mayRemove($0, recursively: given.has("-r")) }
        case "mv": return given("-v").map { $0.all.count >= 2 && $0.all.allSatisfy { call.mayRemove($0, recursively: false) } } ?? false
        case "init": return given("-q", text: "-b --initial-branch")?.all.allSatisfy(call.permits) ?? false
        case "worktree": return call.arguments.map(\.text) == ["list"]
        case "config":
            let names = call.arguments.map(\.text).filter { $0 != "--get" }
            return names.count == 1 && ["user.name", "user.email", "init.defaultbranch", "remote.origin.url", "core.hookspath"].contains(names[0].lowercased())
        default: return false
        }
    }

    /// Each part of `HEAD:src/a.ts` has to be a file that may be read. A leading `:` starts git's own
    /// pattern language, where `:/` is the top of the repository.
    private static func isRevisionOrFile(_ word: PlainShell.Word, _ call: Call) -> Bool {
        if word.isGlob { return call.permits(word) }
        return !word.text.hasPrefix(":") && word.text.split(separator: ":").allSatisfy { call.bounds.permits(String($0), from: call.directory) } && !word.text.isEmpty
    }

    /// A plain name. `+main` forces, `:main` deletes, `a:b` writes to another branch, and `ext::…` is a
    /// command to run.
    private static func isBranch(_ word: PlainShell.Word, _ call: Call) -> Bool {
        !word.isGlob && word.text.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\/@-]*/) != nil && call.bounds.permits(word.text, from: call.directory)
    }

    // MARK: Services

    /// Reading, running locally, and the two things a person expects to see appear: a pull request and an
    /// issue. Nothing that deletes, deploys, spends or prints a credential.
    private static let services: [String: Rule] = [
        "gh": { call in
            let words = call.arguments
            guard words.count >= 2, !words[0].isGlob, !words[1].isGlob else { return false }
            let call = call.with(words.dropFirst(2))
            let options: Options
            switch "\(words[0].text) \(words[1].text)" {
            case "pr create", "issue create":
                options = Options("-d --draft -f --fill", text: "-t --title -b --body -B --base -H --head -l --label -a --assignee -r --reviewer -m --milestone", paths: "-F --body-file")
            case "pr view", "pr list", "pr status", "pr diff", "pr checks", "issue view", "issue list", "issue status", "repo view",
                 "workflow list", "workflow view", "release list", "release view", "label list":
                options = Options("-c --comments --watch --name-only", text: "--json -q --jq -L --limit -s --state -A --author -l --label -S --search -R --repo -B --base -H --head")
            case "run list", "run view", "run watch":
                options = Options("--log --log-failed --exit-status --verbose -v", text: "--json -q --jq -L --limit -s --status -b --branch -w --workflow -j --job -R --repo -i --interval")
            case "auth status": options = Options()
            default: return false
            }
            guard let given = call.sorted(by: options) else { return false }
            // `--jq env` prints the environment, and tokens are kept there.
            guard !given.values.contains(where: { ["-q", "--jq"].contains($0.name) && $0.text.lowercased().contains("env") }) else { return false }
            return call.with(given.all).areLoose
        },
        "vercel": service(["whoami", "ls", "list", "inspect", "logs", "dev", "build"], "--prod"),
        "supabase": service(["start", "stop", "status", "migration new", "migration list", "db diff", "db lint", "gen types", "functions serve", "functions list", "functions new", "projects list"],
                            "--local --linked", text: "--schema -s --lang --project-id", files: "-f --file"),
        "wrangler": service(["dev", "whoami", "types", "tail", "deployments list", "d1 list", "kv namespace list", "r2 bucket list", "pages dev"],
                            "--local", text: "--port --env -e", files: "-c --config"),
        "eas": service(["whoami", "build:list", "build:view", "update:list", "project:info"], "--json --non-interactive", text: "--platform -p --limit --status"),
    ]

    /// `verbs` are whole commands, so `kv namespace list` does not let `kv namespace delete` in. The
    /// longest one wins.
    private static func service(_ verbs: [String], _ flags: String = "", text: String = "", files: String = "") -> Rule {
        let options = Options(flags, text: text, paths: files)
        return { call in
            for count in [3, 2, 1] where call.arguments.count >= count {
                guard verbs.contains(call.arguments.prefix(count).map(\.text).joined(separator: " ")) else { continue }
                let rest = call.with(call.arguments.dropFirst(count))
                return rest.sorted(by: options).map { rest.with($0.all).areLoose } ?? false
            }
            return false
        }
    }
}
