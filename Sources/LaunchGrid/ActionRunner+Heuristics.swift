import AppKit
import LaunchGridCore

extension ActionRunner {
    /// Whether a printf format in `word` converts an argument as a number (`%d`, `%5.2f`, `%x`,
    /// a `*` width), which zsh evaluates as arithmetic.
    nonisolated static func hasNumericConversion(_ word: String) -> Bool {
        word.range(of: #"%[-+ 0#]*(\*|[0-9]*)(\.(\*|[0-9]*))?[diouxXeEfgG]"#, options: .regularExpression) != nil
            || word.range(of: #"%[-+ 0#]*[0-9]*\.?\*"#, options: .regularExpression) != nil
    }

    /// Whether a program reads the word after `word` as code: `sh -c`, `bash -lc`, `osascript -e`,
    /// `perl -E`, `perl -pe`, `python3 -c`, `node --eval`, `php -r`, `sed -nE`. Some depend on the
    /// program: `node -p`, `php -R`, `pwsh -Command` (any abbreviation), `deno eval`.
    nonisolated static func runsNextWordAsCode(_ word: String, program: String? = nil) -> Bool {
        if ["--command", "--eval", "--expression", "--source", "--exec"].contains(word) { return true }
        switch program {
        case "node", "nodejs", "bun": if word == "-p" || word == "--print" { return true }
        case "php": if word == "-R" || word == "-B" { return true }
        case "pwsh", "powershell":
            let lower = word.lowercased()
            if lower.hasPrefix("-c") || lower.hasPrefix("-e") || lower.hasPrefix("/c") { return true }
        case "deno": if word == "eval" { return true }
        default: break
        }
        guard word.hasPrefix("-"), !word.hasPrefix("--"), let last = word.last else { return false }
        // A known interpreter's cluster of single-letter options: code follows `-c` (or `-e`)
        // wherever it is in the cluster (`bash -cx`, `perl -wlane`).
        let flags = word.dropFirst()
        if let program, isInterpreter(program), !["pwsh", "powershell"].contains(program),
           !flags.isEmpty, flags.allSatisfy({ $0.isASCII && $0.isLetter }) {
            let takesC = isShell(program) || program == "python" || program == "su"
            return (takesC && flags.contains("c")) || "ceEr".contains(last)
        }
        guard word.count <= 5 else { return false }
        return "ceEr".contains(last)
    }

    /// The code glued to an option that takes it: `print(1)` in `-c"print(1)"` or
    /// `--eval="print(1)"`, as written, quotes and all. Nil when `word` isn't such an option, or
    /// gives its code in the next word (`-c`, `-wle`, `--eval`).
    nonisolated static func attachedCode(_ word: String, program: String?) -> String? {
        if word.hasPrefix("--") {
            guard let equals = word.firstIndex(of: "="),
                  runsNextWordAsCode(String(word[..<equals]), program: program) else { return nil }
            return String(word[word.index(after: equals)...])
        }
        guard word.hasPrefix("-") else { return nil }
        // The shortest run of option letters that takes code (`-c`, `-wle`); what follows is it.
        var option = "-"
        for c in word.dropFirst() {
            guard c.isASCII, c.isLetter else { break }
            option.append(c)
            if runsNextWordAsCode(option, program: program) {
                let rest = String(word.dropFirst(option.count))
                return rest.isEmpty ? nil : rest
            }
        }
        return nil
    }

    /// Whether `command` runs `word` as a command of its own, or as an editor's or git's: any
    /// argument of `tmux` and `screen` (`tmux new-window 'less …'`), after `vim -c`, `--cmd` or
    /// in a `+…`, and git's `-c alias.x='!…'`.
    nonisolated static func runsAsCommand(_ word: String, after previous: String?, in command: String) -> Bool {
        switch programName(command) {
        case "tmux", "screen": return true
        case "vim", "nvim", "vi", "ex", "view", "gvim", "mvim", "vimdiff", "rvim", "gview":
            return word.hasPrefix("+") || ["-c", "--cmd"].contains(previous ?? "")
        case "git": return ["-c", "--config-env"].contains(previous ?? "")
        default: return false
        }
    }

    /// Programs that run a command given after their own options: `env sh`, `sudo -u me sh`.
    nonisolated static let wrappers: Set<String> = ["env", "sudo", "nice", "timeout", "gtimeout", "caffeinate", "arch",
                                                    "xargs", "exec", "command", "stdbuf", "nohup", "doas", "repeat"]

    /// Whether a `{` after these words starts a body whose first word is a command: after
    /// `function` and its names, `always`, `repeat 3` and the heads of zsh's short loops
    /// (`if [[ … ]] {`, `for x (…) {`, `while (( … )) {`).
    nonisolated static func opensBody(after words: Words) -> Bool {
        guard let command = words.command else { return true }
        return ["function", "always", "repeat", "if", "elif", "while", "until", "for", "foreach", "select"]
            .contains(command)
    }

    /// `word` with the quotes and backslashes zsh removes from it: `\sh` and `"bash"` run `sh`
    /// and `bash`.
    nonisolated static func unquoted(_ word: String) -> String {
        guard word.contains(where: { "\\\"'".contains($0) }) else { return word }
        var result = ""
        var escaped = false
        for c in word {
            if escaped { result.append(c); escaped = false } else if c == "\\" { escaped = true } else if c != "\"" && c != "'" { result.append(c) }
        }
        return result
    }

    /// Whether `word` names its program through an expansion (`$SHELL`, `${SHELL}`, `$(which sh)`),
    /// so it may be any program.
    nonisolated static func isUnknownProgram(_ word: String) -> Bool {
        let name = unquoted(word)
        return name.hasPrefix("$") || name.hasPrefix("`")
    }

    /// Whether `word` names the standard input as a file: `-`, `/dev/stdin`, `/dev/fd/0`.
    nonisolated static func namesInput(_ word: String) -> Bool {
        ["-", "/dev/stdin", "/dev/fd/0"].contains(unquoted(word))
    }

    /// Whether `word` is `{query}` alone, bare or in one pair of quotes: a whole argument, not
    /// part of one. `'"{query}"'` isn't: its double quotes are part of the code it's given to.
    nonisolated static func isAlone(_ word: String) -> Bool {
        let p = ActionKind.argumentPlaceholder
        return [p, "\"\(p)\"", "'\(p)'", "$'\(p)'", "$\"\(p)\""].contains(word)
    }

    /// The blanks zsh splits words at. A no-break space, say, stays part of the word.
    nonisolated static func isBlank(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n"
    }

    nonisolated static func isShell(_ program: String) -> Bool {
        ["sh", "bash", "zsh", "dash", "ksh", "mksh", "fish", "csh", "tcsh"].contains(program)
    }

    /// Whether `command` reads its program from its input when not given one: a shell or a
    /// scripting language (`echo … | sh`, `osascript <<< …`), `m4`, or `at` and `batch`. Not sed
    /// or awk, whose input is text.
    nonisolated static func readsProgramFromInput(_ command: String) -> Bool {
        let name = programName(command)
        return isUnknownProgram(command) || isShell(name) || ["osascript", "perl", "python", "ruby", "node", "nodejs", "bun", "php", "lua",
                                 "tclsh", "wish", "expect", "pwsh", "powershell", "at", "batch"].contains(name)
            // Named whole: version digits are trimmed from the others' names.
            || ["m4", "gm4"].contains(unquoted(command).split(separator: "/").last.map(String.init) ?? "")
    }

    /// Whether `command` is sqlite3, whose arguments after the database, and input, are SQL
    /// and its dot-commands (`.shell`, `.system`).
    nonisolated static func readsSQL(_ command: String) -> Bool {
        ["sqlite", "sqlcipher"].contains(programName(command))
    }

    /// Whether `word` names a program whose first argument, without `-e`, is its program:
    /// `sed 's/…/…/'`, `awk '{…}'`, which can run commands (`s/…/…/e`, `system(…)`).
    nonisolated static func takesProgramAsArgument(_ word: String) -> Bool {
        ["sed", "gsed", "awk", "gawk", "mawk", "nawk"].contains(programName(word))
    }

    /// Whether `text`, a command with `{query}` already swapped for `"${LAUNCHGRID_QUERY}"`, reads
    /// a variable holding what's typed as a number, where zsh evaluates its value as arithmetic
    /// and runs a `$(…)` in a subscript of it. A variable holds it when assigned from one that
    /// does (`n={query}`, `m=$n`), read (`read n`) or looped over (`for n in {query}`); the
    /// positional parameters (`set -- {query}`, a function's arguments) always might.
    /// Approximate on purpose: a name that only looks read as a number is refused too.
    nonisolated static func feedsArithmetic(_ text: String) -> Bool {
        func matches(_ pattern: String, in text: String) -> [[String]] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            let ns = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
                (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            }
        }
        /// The names an expression reads: bare (`n`, as arithmetic reads them) or expanded
        /// (`$n`, `${n}`, `$1`, `$@`), but not a length (`${#n}`), which is a number anyway.
        func names(in expression: String, bare: Bool) -> Set<String> {
            let lengthless = expression.replacingOccurrences(of: #"\$\{?#[A-Za-z_0-9@*]+\}?"#, with: " ", options: .regularExpression)
            var found = Set(matches(#"\$\{?[=~^+]*([A-Za-z_][A-Za-z_0-9]*|[0-9]+|[@*])"#, in: lengthless).map { $0[1] })
            if bare { found.formUnion(matches(#"[A-Za-z_][A-Za-z_0-9]*"#, in: lengthless).map { $0[0] }) }
            return found
        }
        var held: Set<String> = ["LAUNCHGRID_QUERY", "argv", "@", "*"]
        held.formUnion((0...9).map(String.init))
        // `read n`, `read -A a`, `sysread n`: what's piped in.
        for m in matches(#"(?:^|[\s;&|({])(?:read|sysread|vared)((?:[ \t]+[^\s;&|)]+)*)"#, in: text) {
            for word in m[1].split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let name = word.split(separator: "?").first.map(String.init) ?? ""
                if name.range(of: #"^[A-Za-z_][A-Za-z_0-9]*$"#, options: .regularExpression) != nil { held.insert(name) }
            }
        }
        let assignments = matches(#"(?:^|[\s;&|({])([A-Za-z_][A-Za-z_0-9]*)(?:\[[^\]]*\])?\+?=(\([^)]*\)|"(?:[^"\\]|\\.)*"|'[^']*'|[^\s;&|)]*)"#, in: text)
            .map { ($0[1], $0[2]) }
            + matches(#"\bfor[ \t]+([A-Za-z_][A-Za-z_0-9]*)(?:[ \t]+in\b([^;\n]*)|[ \t]*\(([^)]*)\))"#, in: text)
            .map { ($0[1], $0[2] + " " + $0[3]) }
        var grew = true
        while grew {
            grew = false
            for (name, value) in assignments where !held.contains(name) && !names(in: value, bare: false).isDisjoint(with: held) {
                held.insert(name)
                grew = true
            }
        }
        var read: Set<String> = []
        // `((…))`, `$((…))`, `$[…]` and subscripts read names as numbers.
        for m in matches(#"\(\(([\s\S]*?)\)\)"#, in: text) + matches(#"\$\[([^\]]*)\]"#, in: text)
            + matches(#"[A-Za-z_0-9}@*]\[([^\]]*)\]"#, in: text) {
            read.formUnion(names(in: m[1], bare: true))
        }
        // `[[ … ]]` comparing numbers.
        for m in matches(#"\[\[([\s\S]*?)\]\]"#, in: text)
        where m[1].range(of: #"(^|\s)-(eq|ne|lt|le|gt|ge|t|v)(\s|$)"#, options: .regularExpression) != nil {
            read.formUnion(names(in: m[1], bare: true))
        }
        // Builtins that evaluate their arguments, and printf with a number format.
        for m in matches(#"(?:^|[\s;&|({])(let|integer|float|repeat|shift|exit|return|break|continue|logout|bye|printf)\b([^;&|\n]*)"#, in: text) {
            if m[1] == "printf" {
                guard hasNumericConversion(m[2]) else { continue }
                let arguments = m[2].replacingOccurrences(of: #"\\.|%[-+ 0#.*0-9]*[A-Za-z]"#, with: " ", options: .regularExpression)
                read.formUnion(names(in: arguments, bare: true))
            } else if ["let", "integer", "float"].contains(m[1]) {
                read.formUnion(names(in: m[2], bare: true))
            } else {
                // `repeat 2 echo …`: only the count.
                let count = m[2].split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
                read.formUnion(names(in: count, bare: true))
            }
        }
        return !read.isDisjoint(with: held)
    }

    /// The commands that declare variables, with options that make them numbers.
    nonisolated static let declares: Set<String> = ["typeset", "declare", "local", "export", "readonly", "private", "integer", "float"]

    /// Builtins with an option that names a variable, which `{query}` could give itself.
    nonisolated static let optionsNameVariables: Set<String> = [
        "print", "printf", "set", "strftime", "zstat", "stat", "syserror", "sysopen", "zstyle", "zformat",
        "syswrite", "pcre_match",
    ]

    /// zsh's variables that hold code it runs later: functions and aliases by name, and the
    /// prompts `set -x` prints (with `promptsubst`, which a startup file may set), and the
    /// `alias` builtin's definitions (`alias x=…`, `alias -g x=…`), which a terminal's
    /// later lines expand.
    nonisolated static func storesCode(_ text: String) -> Bool {
        text.range(of: #"(^|[\s;&|({])(functions|dis_functions|aliases|dis_aliases|galiases|dis_galiases|saliases|dis_saliases|PS4|PROMPT4)(\[[^\]]*\])?\+?="#,
                   options: .regularExpression) != nil
            || text.range(of: #"(^|[\s;&|({])alias[ \t]+[^;&|\n]*="#, options: .regularExpression) != nil
    }

    /// zsh's own variables that hold numbers, whose values it evaluates as arithmetic.
    nonisolated static let numericVariables: Set<String> = [
        "SECONDS", "RANDOM", "LINES", "COLUMNS", "HISTSIZE", "SAVEHIST", "SHLVL", "OPTIND", "ERRNO",
        "KEYTIMEOUT", "LISTMAX", "MAILCHECK", "TMOUT", "PERIOD", "DIRSTACKSIZE", "FUNCNEST", "HISTCMD",
        "UID", "GID", "EUID", "EGID", "ZLE_RPROMPT_INDENT", "TRY_BLOCK_ERROR", "TRY_BLOCK_INTERRUPT",
    ]

    /// The variable an assignment (`n=…`, `n+=…`) gives a value to.
    nonisolated static func assignedName(_ word: String) -> String? {
        guard let equals = word.firstIndex(of: "="), equals > word.startIndex else { return nil }
        var name = word[..<equals]
        if name.hasSuffix("+") { name = name.dropLast() }
        guard !name.isEmpty, name.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else { return nil }
        return String(name)
    }

    nonisolated static func programName(_ word: String) -> String {
        let word = unquoted(word)
        return (word.split(separator: "/").last.map(String.init) ?? word)
            .trimmingCharacters(in: CharacterSet(charactersIn: "0123456789."))
    }

    /// Whether `word` names a program that runs code given after `-c` or `-e`: a shell,
    /// `osascript`, `sed` or a scripting language, by path too (`/usr/bin/python3.12`).
    nonisolated static func isInterpreter(_ word: String) -> Bool {
        let name = programName(word)
        return ["sh", "bash", "zsh", "dash", "ksh", "mksh", "fish", "csh", "tcsh", "osascript", "perl",
                "python", "ruby", "node", "nodejs", "deno", "bun", "php", "lua", "tclsh", "wish", "expect", "pwsh", "powershell", "su",
                "sed", "gsed", "awk", "gawk", "mawk", "nawk"].contains(name)
    }

    /// Words that come before the command itself: `if`, `then`, `!`, `{`, `exec`, `command`,
    /// `noglob` and the like, and assignments (`LANG=C`).
    nonisolated static func precedesCommand(_ word: String) -> Bool {
        let prefixes: Set<String> = ["{", "!", "if", "then", "else", "elif", "while", "until", "do", "time",
                                     "builtin", "noglob", "nocorrect", "coproc", "-"]
        if prefixes.contains(word) { return true }
        return assignedName(word) != nil
    }

    /// `text` as a single-quoted shell word: `it's` becomes `'it'\''s'`.
    nonisolated static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Only unreserved characters stay as they are, so an argument can't end the query value
    /// it goes in (`&`, `#`, `+`) or reach into the path.
    nonisolated static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    nonisolated static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// A URL with a scheme, as typed: nothing is encoded for the person, so a space or another
    /// character a link can't hold means it isn't one.
    nonisolated static func link(_ text: String) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed, encodingInvalidCharacters: false),
              let scheme = url.scheme, !scheme.isEmpty else { throw Failure.invalidLink }
        return url
    }
}
