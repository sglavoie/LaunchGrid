import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

extension ActionRunnerTests {
    #if !APP_STORE

    /// Braces zsh reads as a body's start or end separate commands, so what comes after them is
    /// read as a command: `function f { eval … }` is as refused as `eval …`. So are zsh's
    /// precommands (`coproc`, `-`, `repeat 3`), and code given to tmux, screen, vim and git.
    @Test func bodiesInBracesAndPrecommandsAreRead() {
        let refused = [
            #"function f { eval "echo {query}" }; f"#, #"function { eval "echo {query}" }"#,
            #"function f g { eval "echo {query}" }"#, #"{ true } always { eval "echo {query}" }"#,
            #"function f { trap "echo {query}" EXIT }"#, #"function f { let "x={query}" }"#,
            #"coproc eval "echo {query}""#, #"coproc let "x={query}""#, #"- eval "echo {query}""#,
            #"repeat 1 eval "echo {query}""#, #"repeat 1 { eval "echo {query}" }"#, #"gtimeout 5 eval "echo {query}""#,
            #"while (( n-- )) { eval "echo {query}" }"#, #"if [[ -n x ]] { eval "echo {query}" }"#,
            #"for x (1) { eval "echo {query}" }"#,
            #"tmux new-window "less {query}""#, #"screen -dm sh -c "echo {query}""#, #"vim -c "e {query}""#,
            #"nvim --cmd "echo '{query}'""#, #"vim +{query}"#, #"git -c "alias.x=!{query}" x"#,
        ]
        for template in refused {
            #expect(throws: ActionRunner.Failure.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
        for template in [#"function f { echo {query} }; f"#, #"{ echo {query} } always { echo done }"#,
                         #"repeat 2 echo {query}"#, #"echo { {query} }"#, #"coproc cat {query}"#, #"vim {query}"#,
                         #"vim -c {query}"#, #"tmux new-window {query}"#, #"git log --grep {query}"#] {
            #expect(throws: Never.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
    }

    /// A program named by its path is the same program: `/usr/bin/ssh` hands its command to
    /// the remote shell as `ssh` does. zsh's `zpty NAME …` runs what follows the name as `eval`.
    @Test func programsByPathAndZptyAreReadAsTheirNames() {
        let refused = [
            #"/usr/bin/ssh host "ls {query}""#, #"/usr/bin/ssh host ls {query}"#,
            #"/usr/bin/env -S "find . -name {query}""#, #"sudo /usr/bin/env -S "find . -name {query}""#,
            #"/opt/homebrew/bin/watch "ls {query}""#, #"'/usr/bin/ssh' host "ls {query}""#,
            #"zmodload zsh/zpty; zpty p "echo {query}""#, #"zpty p echo {query}"#,
        ]
        for template in refused {
            #expect(throws: ActionRunner.Failure.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
        // As with `ssh host {query}`, a whole argument may start the command.
        for template in [#"/usr/bin/ssh {query}"#, #"/usr/bin/env ls {query}"#, #"/opt/homebrew/bin/watch -n {query} ls"#,
                         #"zpty -b p {query}"#] {
            #expect(throws: Never.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
    }

    /// A glob qualifier (`*(e:'…':)`) is code zsh runs for each file: `{query}` in one is
    /// refused. Function definitions, arrays and `$(…)` still take it.
    @Test func placeholdersInGlobQualifiersAreRefused() async throws {
        for template in ["print -l *(e:'[[ $REPLY == {query}* ]]':)", "ls *(N.e:'true {query}':)",
                         "echo $(print *(e:\"[[ $REPLY == {query} ]]\":))", "ls x(a|{query})"] {
            #expect(throws: ActionRunner.Failure.placeholderInGlobQualifier, "\(template)") {
                try ActionRunner.plan(shell(template), argument: "x$(touch ran)")
            }
        }
        let argument = "a b$(touch ran)"
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = ActionRunner()
        for template in ["f() { printf '[%s]' \"$1\" }; f {query}", "a=(x {query}); printf '[%s]' \"${a[2]}\"",
                         "printf '[%s]' \"$(printf %s {query})\""] {
            let plan = try ActionRunner.plan(shell("cd \(ActionRunner.shellQuoted(dir.path)); " + template), argument: argument)
            guard case .code(let job) = plan else { Issue.record("not code: \(template)"); continue }
            let result = await runner.runToEnd(job)
            #expect(result.output == "[\(argument)]", "\(template): \(result.errorOutput)")
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path), "\(template) ran it")
        }
    }

    /// zsh builtins that evaluate their arguments as arithmetic, or as variable names with a
    /// subscript, run `$(…)` in what's typed even from a quoted reference: `{query}` there is
    /// refused. Text uses of the same builtins still deliver the argument as it is.
    @Test func placeholdersInEvaluatingBuiltinsAreRefused() async throws {
        let refused = [
            "let {query}", "let x=\"{query}\"", "integer x={query}", "float x=\"{query}\"",
            "repeat {query} true", "shift {query}", "exit {query}", "f() { return \"{query}\" }; f",
            "read -t {query} x", "read {query}", "read -A '{query}'", "unset {query}", "vared {query}",
            "typeset {query}", "declare \"{query}\"", "export {query}", "typeset -i x={query}",
            "print -v {query} hi", "printf -v \"{query}\" hi", "printf '%d' {query}", "printf '%5.2f\\n' {query}",
            "printf '%*s' {query} x", "builtin let {query}", "true && let {query}",
            "let x=$(printf %s {query})", "echo $(let {query})", "LANG=C let \"{query}\"",
            "let x=$(printf %s {query} # note\n)", "let x=\"$(true; printf %s {query})\"",
            "typeset -i n; n={query}", "integer n; n=\"{query}\"", "n={query}; local -i n",
            "typeset -i n; n+={query}", "SECONDS={query}", "HISTSIZE=\"{query}\" true", "export UID={query}",
            // Builtins given a variable's name.
            "[ -v {query} ] && echo set", "test -v {query}", "getopts ab {query}", "set -A {query} x",
            "zmodload zsh/datetime; strftime -s {query} %Y 0", "zmodload zsh/stat; zstat -A {query} /",
            "zmodload zsh/system; sysread {query} < /dev/null",
            "[ -t {query} ] && echo tty", "test -t \"{query}\"",
            // A format holding `{query}` can gain a `%d` that makes the arguments after it numbers.
            "printf 'Found {query}: %s\\n' \"{query}\"",
            "printf -v out '{query}' {query}", "print -f '{query}' {query}", "print -rf {query} {query}",
            // Builtins that exit loops or the shell evaluate their count as arithmetic.
            "for i in 1; do break {query}; done", "while true; do continue \"{query}\"; done", "logout {query}", "bye {query}",
            // Builtins given a variable's name, or a format that names one.
            "getln {query}", "getln -A {query}", "private {query}", "private -i x={query}",
            "zmodload zsh/system; syserror -e {query} 1", "zmodload zsh/system; sysopen -r -u {query} /dev/null",
            "zstyle -s :x s {query}", "zstyle -e :x s {query}", "zmodload zsh/zutil; zformat -f {query} x",
            "zparseopts -D -E -a {query} v", "zparseopts -D v={query}", "zparseopts -D v:={query}",
            "zmodload zsh/zutil; zregexparse {query} p x", "zmodload zsh/zutil; zregexparse p {query} x",
            "zmodload zsh/zselect; zselect -a {query} 0", "zmodload zsh/zselect; zselect -A {query} 0",
            "zmodload zsh/system; zsystem flock -f {query} /dev/null", "zmodload zsh/system; syswrite -c {query} x",
            "zmodload zsh/system; syswrite -o 1 -c '{query}' x",
            "zmodload zsh/pcre; pcre_compile x; pcre_match -v {query} x",
            "zmodload zsh/pcre; pcre_compile x; pcre_match -a \"{query}\" x",
            "zmodload zsh/pcre; pcre_compile x; pcre_match -bv {query} x",
            // Prompt escapes, which run `$(…)` with promptsubst, set in a startup file.
            "print -P {query}", "print -rP -- {query}",
        ]
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("ran")
        for template in refused {
            #expect(throws: ActionRunner.Failure.placeholderInBuiltin, "\(template)") {
                try ActionRunner.plan(shell(template), argument: "PATH[$(touch \(ActionRunner.shellQuoted(marker.path)))]")
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [ActionRunner.Failure.placeholderInBuiltin.message], "\(template)")
        }

        let argument = "PATH[$(touch \(ActionRunner.shellQuoted(marker.path)))]"
        let accepted = [
            "export X={query}; printf '[%s]' \"$X\"",
            "typeset x=\"{query}\"; printf '[%s]' \"$x\"",
            "read -r y <<< {query}; printf '[%s]' \"$y\"",
            "printf '%s' {query} > out.txt 2>&1; printf '[%s]' \"$(cat out.txt)\"",
            "printf '[%s]' {query}",
            "print -rn -- '[{query}]'",
            "x=$(printf %s {query}); printf '[%s]' \"$x\"",
            "let n=1; printf '[%s]' {query}",
            "typeset -i n=1; m={query}; printf '[%s]' \"$m\"",
            "s={query}; printf '[%s]' \"$s\"",
            "[ -n {query} ] && printf '[%s]' {query}", "test -z {query} || printf '[%s]' {query}",
            "set -- {query}; printf '[%s]' \"$1\"", "set -A a {query}; printf '[%s]' \"$a[1]\"",
            "printf '[%s]' {query} {query} | head -c 0; printf '[%s]' {query}",
            "n={query}; [[ $n == x ]]; printf '[%s]' \"$n\"",
            "n={query}; printf '[%s]' \"$n\"; m=1; (( m > 0 ))",
            "n={query}; (( ${#n} > 0 )) && printf '[%s]' \"$n\"",
            "zmodload zsh/system; syswrite -- '['{query}']'",
            "zmodload zsh/pcre; pcre_compile -- '.*'; pcre_match -- {query} && printf '[%s]' \"$MATCH\"",
            "zmodload zsh/pcre; pcre_compile -- '.*'; pcre_match -v m -- {query} && printf '[%s]' \"$m\"",
        ]
        let runner = ActionRunner()
        for template in accepted {
            let command = "cd \(ActionRunner.shellQuoted(dir.path)); " + template
            let plan = try ActionRunner.plan(shell(command), argument: argument)
            guard case .code(let job) = plan, case .shell(let substituted) = job.program else { Issue.record("not code: \(template)"); continue }
            let result = await runner.runToEnd(job)
            #expect(result.ending == .exited(0), "\(template): \(result.errorOutput)")
            #expect(result.output == "[\(argument)]", "\(template)")
            let file = try ActionRunner.writeCommandFile(substituted, directory: dir.path, argument: argument)
            let terminal = try runZsh(file)
            #expect(terminal.output == "[\(argument)]", "\(template) in a terminal")
            #expect(!FileManager.default.fileExists(atPath: marker.path), "\(template) ran it")
        }
    }

    /// zsh reads options from a quoted word too, until `--` or a word that isn't one: `{query}`
    /// where print, set and the like still read options could start `-vname[$(…)]`, which
    /// assigns to that name and runs the subscript. After `--`, or after an argument, it's text.
    @Test func placeholdersWhereBuiltinsReadOptionsAreRefused() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("ran")
        let refused = [
            "print {query}", "print -r {query} | pbcopy", "print -n {query}", "print -l {query} | sort",
            "noglob print {query}", "print {query} > /dev/null", "print -f '%s' {query}", "print -{query}",
            "builtin print \"{query}\"", "set {query}", "set -x {query}", "set +x '{query}'", "printf {query}",
            "zmodload zsh/datetime; strftime {query} 0", "zmodload zsh/stat; zstat {query} /",
            "zmodload zsh/system; syserror {query}", "zstyle {query} s v", "printf \"{query}\\n\" {query}",
            "zmodload zsh/system; syswrite {query}", "zmodload zsh/pcre; pcre_compile x; pcre_match {query} x",
            "zmodload zsh/pcre; pcre_compile x; pcre_match -b {query} x",
        ]
        let payloads = ["-vpath[$(touch \(ActionRunner.shellQuoted(marker.path)))]",
                        "-Apath[$(touch \(ActionRunner.shellQuoted(marker.path)))]"]
        for template in refused {
            for payload in payloads {
                #expect(throws: ActionRunner.Failure.placeholderAsOption, "\(template)") {
                    try ActionRunner.plan(shell(template), argument: payload)
                }
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [ActionRunner.Failure.placeholderAsOption.message], "\(template)")
        }

        let runner = ActionRunner()
        let accepted = [
            "print -r -- {query}", "print -rn - {query}", "print x{query} | cut -c2-", "print -r -- x | read -r _; print -r -- {query}",
            "set -- {query}; print -r -- \"$1\"", "set -A a {query}; print -r -- \"$a[1]\"",
            "printf '%s\\n' {query}", "print -r -- {query} | tail -n 1", "echo -E -- x >/dev/null; printf '%s\\n' {query}",
        ]
        for template in accepted {
            for payload in payloads {
                let plan = try ActionRunner.plan(shell("cd \(ActionRunner.shellQuoted(dir.path)); " + template), argument: payload)
                guard case .code(let job) = plan else { Issue.record("not code: \(template)"); continue }
                let result = await runner.runToEnd(job)
                #expect(result.output.trimmingCharacters(in: .newlines) == payload, "\(template): \(result.errorOutput)")
                #expect(!FileManager.default.fileExists(atPath: marker.path), "\(template) ran it")
            }
        }
    }

    /// Variables zsh runs as code later: functions and aliases by name, and PS4 with
    /// promptsubst. Assigning to them anywhere in a command that holds `{query}` is refused.
    @Test func placeholdersStoredAsCodeAreRefused() throws {
        for template in ["functions[f]={query}; f", "x={query}; functions[f]=$x; f", "aliases[x]={query}; eval x",
                         "galiases[g]=\"{query}\"", "PS4={query}; set -x; true", "echo {query}; PROMPT4=x",
                         "alias x={query}\nx", "alias -g g=\"{query}\"", "x={query}; alias y=$x"] {
            #expect(throws: ActionRunner.Failure.placeholderInCode, "\(template)") {
                try ActionRunner.plan(shell(template), argument: "$(touch /nonexistent/x)")
            }
        }
    }

    /// zsh evaluates a variable's value when arithmetic reads it, by name or expanded, so a
    /// variable holding what's typed is refused there as `{query}` itself is.
    @Test func variablesHoldingThePlaceholderAreRefusedInArithmetic() throws {
        let refused = [
            "n={query}; (( n > 3 )) && echo big", "n={query}; open \"https://x/p/$((n + 1))\"",
            "n={query}; [[ $n -gt 3 ]]", "set -- {query}; echo $(( $1 * 2 ))",
            "n=\"{query}\"; m=$n; (( m ))", "read n <<< {query}; (( n ))", "print -r -- {query} | read n; let n+1",
            "for n in {query}; do echo $[n]; done", "n={query}; echo $a[n]", "n={query}; printf '%d\\n' \"$n\"",
            "f() { return $(( $1 )) }; f {query}", "n={query}; exit $n",
            "n={query}; for i in 1; do break $n; done", "n={query}; while true; do continue \"$n\"; done",
        ]
        for template in refused {
            #expect(throws: ActionRunner.Failure.placeholderInArithmeticVariable, "\(template)") {
                try ActionRunner.plan(shell(template), argument: "path[$(touch /nonexistent/x)]")
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [ActionRunner.Failure.placeholderInArithmeticVariable.message], "\(template)")
        }
    }

    /// The shell joins a backslash-newline before it reads tokens, so an operator or delimiter
    /// split across lines that way is the same operator: `{query}` there is refused just like on
    /// one line, in the background, in a terminal and in the editor. A plain continuation next
    /// to `{query}` still delivers the argument as it is.
    @Test func lineContinuedArithmeticCommandPlaceholdersCannotExecuteArgumentSyntax() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let arguments = ["a[$(printf INJECTED >&2)0]", "a[`printf INJECTED >&2`0]"]
        // Each backslash-n after a backslash in these literals is a real backslash, then a real newline.
        let refused: [(String, ActionRunner.Failure)] = [
            ("a=(0); [[ 1 -e\\\nq {query} ]]", .placeholderInNumericTest),
            ("a=(0); [\\\n[ 1 -eq {query} ]]", .placeholderInNumericTest),
            ("a=(0); echo $(\\\n( \"{query}\" ))", .placeholderInArithmetic),
            ("a=(0); echo \"$(\\\n( {query} ))\"", .placeholderInArithmetic),
            ("a=(0); echo $\\\n[ {query} ]", .placeholderInArithmetic),
            ("a=(0); [[ 1 -l\\\nt {query} ]] && echo less", .placeholderInNumericTest),
            ("a=(0); [[ 1 -\\\ne\\\nq {query} ]]", .placeholderInNumericTest),
            ("a=(0); a\\\n[\"{query}\"]=1", .placeholderInArithmetic),
        ]
        for (template, failure) in refused {
            #expect(template.contains("\\\n"))
            for argument in arguments {
                for mode in [RunMode.background, .terminal] {
                    #expect(throws: failure, "\(template) \(mode)") {
                        try ActionRunner.plan(shell(template, mode: mode), argument: argument)
                    }
                }
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [failure.message], "\(template)")
        }

        // Continuations that join ordinary text: the argument arrives once, as it is.
        let accepted = [
            "exec 2>&1; a=(0); printf '[%s]' \\\n{query}",
            "exec 2>&1; a=(0); printf '[%s]' \"\\\n{query}\"",
            "exec 2>&1; a=(0); [[ -n {query} ]] \\\n&& printf '[%s]' {query}",
        ]
        let runner = ActionRunner()
        for template in accepted {
            for argument in arguments {
                let expected = "[\(argument)]"
                let plan = try ActionRunner.plan(shell(template), argument: argument)
                guard case .code(let job) = plan, case .shell(let command) = job.program else {
                    Issue.record("not a command: \(template)"); continue
                }
                #expect(!command.contains(argument))
                let background = await runner.runToEnd(job)
                #expect(background.ending == .exited(0), "\(template) \(argument): \(background.output)")
                #expect(background.output == expected, "\(template) with \(argument)")
                #expect(!background.output.replacingOccurrences(of: expected, with: "").contains("INJECTED"))
                #expect(!background.errorOutput.contains("INJECTED"))

                let terminalPlan = try ActionRunner.plan(shell(template, mode: .terminal), argument: argument)
                guard case .code(let terminalJob) = terminalPlan, case .shell(let terminalCommand) = terminalJob.program else {
                    Issue.record("not a command: \(template)"); continue
                }
                #expect(terminalCommand == command)
                let file = try ActionRunner.writeCommandFile(terminalCommand, directory: dir.path, argument: argument)
                let terminal = try runZsh(file)
                #expect(terminal.status == 0, "\(template) \(argument) in a terminal")
                #expect(terminal.output == expected, "\(template) with \(argument) in a terminal")
                #expect(!terminal.output.replacingOccurrences(of: expected, with: "").contains("INJECTED"))
            }
        }
        // Inside '…' a backslash-newline is kept as typed.
        #expect(try ActionRunner.substitutingArgument(in: "echo 'a\\\nb' {query}") == "echo 'a\\\nb' \"${LAUNCHGRID_QUERY}\"")
    }

    /// A backslash at the very end, the start of a continuation line still to be typed, is read
    /// without running past the text: the editor checks the command on every keystroke.
    @Test func aTrailingBackslashIsRead() throws {
        for template in ["ls \\", "echo \"a\\", "echo $'a\\", "echo 'a\\", "echo $(ls \\", "echo {query} \\", "\\"] {
            #expect(throws: Never.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
        #expect(try ActionRunner.substitutingArgument(in: "ls \\") == "ls \\")
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.fill("name", "Continued")
        model.fill("kind", "command")
        model.fill("command", "ls \\")
        _ = model.errors
    }

    /// After `<<` the shell reads a here-document body, where a quoted delimiter keeps each
    /// backslash-newline as typed: the command runs as written.
    @Test func backslashNewlinesInHereDocumentsAreKept() async throws {
        for template in ["cat <<'EOF'\nC:\\\nEOF\necho done", "cat <<EOF\nls \\\n  -la\nEOF"] {
            #expect(try ActionRunner.substitutingArgument(in: template) == template)
        }
        let result = try await run("cat <<'EOF'\nC:\\\nEOF\necho done")
        #expect(result.ending == .exited(0))
        #expect(result.output == "C:\\\ndone\n")
        // Before the `<<`, continuations are still joined.
        #expect(try ActionRunner.substitutingArgument(in: "ec\\\nho {query} <<EOF\nx\nEOF") == "echo \"${LAUNCHGRID_QUERY}\" <<EOF\nx\nEOF")
    }

    /// Runs a terminal command file the way the terminal would, through zsh.
    func runZsh(_ file: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", file.path]
        process.environment = ActionRunner.environment(argument: nil).filter { $0.key != "LAUNCHGRID_QUERY" }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    #endif
}
