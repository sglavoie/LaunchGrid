import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// Commands and user scripts: planning, quoting, running in the background, timeouts and output.
@MainActor
@Suite struct ActionRunnerTests {
}

extension ActionRunnerTests {
    func shell(_ command: String, timeout: Int? = nil, directory: String? = nil,
                       mode: RunMode = .background) -> ActionKind {
        .shell(command: command, runMode: mode, workingDirectory: directory, timeoutSeconds: timeout)
    }

    // MARK: Planning

    @Test func aTimeoutIsKeptWithinAnHour() {
        #expect(CodeJob.timeout(nil) == 60)
        #expect(CodeJob.timeout(0) == 1)
        #expect(CodeJob.timeout(5000) == 3600)
        #expect(CodeJob.timeout(90) == 90)
    }

    @Test func aScriptTakesTheArgumentInItsArgumentsAsTheyAre() throws {
        let plan = try ActionRunner.plan(.userScript(fileName: "tag.sh", arguments: ["--name", "{query}", "x{query}y"], runMode: .background),
                                         argument: "it's; $(x)")
        #expect(plan == .code(CodeJob(program: .script(fileName: "tag.sh", arguments: ["--name", "it's; $(x)", "xit's; $(x)y"]),
                                      argument: "it's; $(x)", workingDirectory: nil, timeout: 60, mode: .background)))
        #expect(throws: ActionRunner.Failure.noScript) {
            try ActionRunner.plan(.userScript(fileName: "", arguments: [], runMode: .background), argument: nil)
        }
    }

    @Test func aScriptOutsideTheFolderIsNotFound() throws {
        let runner = ActionRunner(scriptsDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        for name in ["../x.sh", "/bin/ls", "..", "missing.sh"] {
            #expect(throws: ActionRunner.Failure.scriptNotFound(name)) { try runner.scriptURL(name) }
        }
        #expect(ActionRunner.Failure.scriptNotFound("tag.sh").localizedDescription == "Script not found: tag.sh")
    }

    @Test func theScriptsAreTheFolderRunnableFiles() throws {
        let dir = try temporaryFolder()
        try script(dir, "b.sh", "#!/bin/sh\n")
        try script(dir, "A.sh", "#!/bin/sh\n")
        try Data("not run".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try Data().write(to: dir.appendingPathComponent("Hello.applescript"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try script(dir, ".hidden.sh", "#!/bin/sh\n")
        #expect(ActionRunner.scripts(in: dir) == ["A.sh", "b.sh", "Hello.applescript"])
        #expect(ActionRunner.scripts(in: dir.appendingPathComponent("missing")) == [])
    }

    #if APP_STORE

    @Test func commandsAreUnavailableInTheSandboxedBuild() {
        #expect(throws: ActionRunner.Failure.commandsUnavailable) { try ActionRunner.plan(shell("ls"), argument: nil) }
    }

    #else

    @Test func commandsRunWithTheirArgumentQuoted() throws {
        let plan = try ActionRunner.plan(shell("echo {query}", timeout: 9000, directory: "", mode: .terminal), argument: "a b")
        #expect(plan == .code(CodeJob(program: .shell(#"echo "${LAUNCHGRID_QUERY}""#), argument: "a b", workingDirectory: nil, timeout: 3600, mode: .terminal)))
        #expect(throws: ActionRunner.Failure.noCommand) { try ActionRunner.plan(shell("  \n"), argument: nil) }
    }

    // MARK: Quoting

    @Test(arguments: ["it's", "a; rm -rf /tmp/nothing", "$(echo pwned)", "`echo pwned`", "two\nlines", "  spaced  out ",
                      "'", "''", "\\'", "$HOME", "*", "", "end\\"])
    func anArgumentReachesTheCommandAsOneWord(_ argument: String) async throws {
        let runner = ActionRunner()
        let plan = try ActionRunner.plan(shell("printf '%s|' {query}; printf '%s' \"$#\""), argument: argument)
        guard case .code(let job) = plan else { Issue.record("not code"); return }
        let result = await runner.runToEnd(job)
        #expect(result.ending == .exited(0), "\(result.errorOutput)")
        #expect(result.output == "\(argument)|0")
    }

    @Test func quotingEscapesEmbeddedQuotes() throws {
        #expect(ActionRunner.shellQuoted("it's") == #"'it'\''s'"#)
        #expect(try ActionRunner.substitutingArgument(in: "open {query} {query}") == #"open "${LAUNCHGRID_QUERY}" "${LAUNCHGRID_QUERY}""#)
    }

    /// `{query}` inside '…', "…" or $'…' still delivers the argument as text, never as shell
    /// syntax, in the background and in a terminal; where it can't, the command is refused
    /// before it runs, in the editor too.
    @Test func quotedCommandPlaceholdersCannotExecuteArgumentSyntax() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("ran")
        let m = ActionRunner.shellQuoted(marker.path)
        let arguments = ["$(touch \(m))", "`touch \(m)`", "x; touch \(m)", "it's \"quoted\" 'twice'",
                         "a'; touch \(m); echo '", "a\"; touch \(m); echo \"", "two\nlines; touch \(m)",
                         "  spaced  out ", "$HOME ${HOME} \\$(touch \(m))", "*", ""]
        // Each prints [what {query} became], which must be the argument exactly.
        let templates = [
            "printf '[%s]' {query}",
            "printf '[%s]' '{query}'",
            "printf '[%s]' \"{query}\"",
            "printf '[%s]' $'{query}'",
            "printf '[%s]' x{query}y | cut -c1-1 >/dev/null; printf '[%s]' \"$(printf '%s' {query})\"",
            "printf '[%s]' \"$(printf '%s' \"{query}\")\"",
            "printf '[%s]' '<{query}>' | tr -d '<>'",
            "printf '[%s]' \"<{query}>\" | tr -d '<>'",
            "printf '[' # {query}\nprintf '%s]' {query}",
        ]
        let runner = ActionRunner()
        for template in templates {
            for argument in arguments {
                // What the shell sees doesn't depend on the argument at all.
                let plan = try ActionRunner.plan(shell(template), argument: argument)
                guard case .code(let job) = plan, case .shell(let command) = job.program else {
                    Issue.record("not a command: \(template)"); continue
                }
                #expect(!command.contains("{query}") || template.contains("# {query}"), "\(command)")
                #expect(argument.isEmpty || !command.contains(argument), "the argument is in the command: \(command)")
                let expected = template.contains("<") ? "[\(argument.filter { !"<>".contains($0) })]" : "[\(argument)]"
                let background = await runner.runToEnd(job)
                #expect(background.ending == .exited(0), "\(template) \(argument): \(background.errorOutput)")
                #expect(background.output == expected, "\(template) with \(argument)")
                #expect(!FileManager.default.fileExists(atPath: marker.path), "\(template) ran \(argument)")

                // The terminal runs the same command from a file that exports the argument first.
                let terminalPlan = try ActionRunner.plan(shell(template, mode: .terminal), argument: argument)
                guard case .code(let terminalJob) = terminalPlan, case .shell(let terminalCommand) = terminalJob.program else {
                    Issue.record("not a command: \(template)"); continue
                }
                #expect(terminalCommand == command)
                let file = try ActionRunner.writeCommandFile(terminalCommand, directory: dir.path, argument: argument)
                let terminal = try runZsh(file)
                #expect(terminal.status == 0, "\(template) \(argument) in a terminal")
                #expect(terminal.output == expected, "\(template) with \(argument) in a terminal")
                #expect(!FileManager.default.fileExists(atPath: file.path), "the command file stayed")
                #expect(!FileManager.default.fileExists(atPath: marker.path), "\(template) ran \(argument) in a terminal")
            }
        }

        // Where the shell would read the value as code, or the reference can't fit, nothing runs.
        let refused: [(String, ActionRunner.Failure)] = [
            ("echo `printf %s {query}`", .placeholderInBackticks),
            ("echo \"`printf %s {query}`\"", .placeholderInBackticks),
            ("echo ${x:-{query}}", .placeholderInParameter),
            ("echo \"${x:-{query}}\"", .placeholderInParameter),
            ("echo $(( {query} + 1 ))", .placeholderInArithmetic),
            ("(( {query} > 1 )) && echo big", .placeholderInArithmetic),
            ("cat <<EOF\n{query}\nEOF", .placeholderAfterHereDocument),
            ("cat <<'EOF'\n'{query}'\nEOF", .placeholderAfterHereDocument),
        ]
        for (template, failure) in refused {
            for mode in [RunMode.background, .terminal] {
                #expect(throws: failure, "\(template)") { try ActionRunner.plan(shell(template, mode: mode), argument: "$(touch \(m))") }
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [failure.message], "\(template)")
        }
        // Here-strings, escaped braces, comments and a `#` inside a word are not refused.
        #expect(try ActionRunner.substitutingArgument(in: "cat <<< {query}") == #"cat <<< "${LAUNCHGRID_QUERY}""#)
        #expect(try ActionRunner.substitutingArgument(in: "echo a#{query}") == #"echo a#"${LAUNCHGRID_QUERY}""#)
        #expect(try ActionRunner.substitutingArgument(in: #"echo \{query} # {query}"#) == #"echo \{query} # {query}"#)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    /// zsh evaluates arithmetic even on a quoted value, and on the output of a `$(…)` inside it,
    /// and a subscript in it runs `$(…)`: `{query}` anywhere inside `$((…))`, `((…))`, `$[…]`, a
    /// subscript or a `[[ … ]]` that compares numbers is refused before anything runs, in the
    /// background, in a terminal and in the editor. Next to them, text uses still run, with the
    /// argument delivered as it is.
    @Test func arithmeticCommandPlaceholdersCannotExecuteArgumentSyntax() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let arguments = ["a[$(printf INJECTED >&2)0]", "a[`printf INJECTED >&2`0]"]
        let refused: [(String, ActionRunner.Failure)] = [
            ("a=(0); echo $(( \"{query}\" ))", .placeholderInArithmetic),
            ("a=(0); [[ 1 -eq {query} ]]", .placeholderInNumericTest),
            ("a=(0); echo $(( '{query}' + 1 ))", .placeholderInArithmetic),
            ("a=(0); (( \"{query}\" > 1 )) && echo big", .placeholderInArithmetic),
            ("a=(0); echo $(( $(printf %s \"{query}\") ))", .placeholderInArithmetic),
            ("a=(0); echo \"$(( \"{query}\" ))\"", .placeholderInArithmetic),
            ("a=(0); echo $[ \"{query}\" ]", .placeholderInArithmetic),
            ("a=(0); a[\"{query}\"]=1", .placeholderInArithmetic),
            ("a=(0); echo $a[\"{query}\"]", .placeholderInArithmetic),
            ("a=(0); echo \"$a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$#a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$+a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$=a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$~a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$^a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$^=a[{query}]\"", .placeholderInArithmetic),
            ("a=(0); [[ \"{query}\" -eq 1 ]]", .placeholderInNumericTest),
            ("a=(0); [[ 1 -lt $(printf %s \"{query}\") ]] && echo less", .placeholderInNumericTest),
            ("a=(0); [[ -n {query} && 1 -ge {query} ]]", .placeholderInNumericTest),
            // Subscripts on special parameters, ((…)) and [[ … ]] right after {, and -v or -t.
            ("a=(0); echo \"$#[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo $*[{query}]", .placeholderInArithmetic),
            ("a=(0); echo \"$?[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$@[{query}]\"", .placeholderInArithmetic),
            ("a=(0); echo \"$$[{query}]\"", .placeholderInArithmetic),
            ("a=(0); {(({query}))}", .placeholderInArithmetic),
            ("a=(0); { (( {query} )) }", .placeholderInArithmetic),
            ("a=(0); {[[ 1 -eq {query} ]]}", .placeholderInNumericTest),
            ("a=(0); [[ -v {query} ]]", .placeholderInNumericTest),
            ("a=(0); [[ -t \"{query}\" ]]", .placeholderInNumericTest),
        ]
        for (template, failure) in refused {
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
            #expect(!failure.message.isEmpty)
        }

        // Text uses next to them: the argument arrives as it is and nothing in it runs.
        let accepted = [
            "exec 2>&1; a=(0); printf '[%s]' {query}",
            "exec 2>&1; a=(0); printf '[%s]' \"{query}\"",
            "exec 2>&1; a=(0); echo $(( 1 + 1 )) >/dev/null; printf '[%s]' '{query}'",
            "exec 2>&1; a=(0); [[ -n {query} ]] && printf '[%s]' \"{query}\"",
            "exec 2>&1; a=(0); [[ {query} == x ]] || printf '[%s]' {query}",
            "exec 2>&1; a=(0); [[ 1 -eq 1 ]] && printf '[%s]' \"{query}\"",
            "exec 2>&1; a=(0); b=x; printf '[%s]' \"$b{query}\" | sed 's/^\\[x/[/'",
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
                // Its output is the argument once, so the marker printed nowhere else.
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
    }

    /// Text that another program runs as code (`sh -c '…'`, `osascript -e '…'`, `eval`, `ssh`)
    /// would run the argument as that program's code even though zsh hands it over as text:
    /// `{query}` mixed into such code is refused. On its own, as that program's whole code or
    /// as an ordinary argument, it is still delivered as it is.
    @Test func placeholdersInsideAnotherProgramsCodeAreRefused() async throws {
        let refused = [
            "osascript -e 'display notification \"{query}\"'",
            "sh -c 'echo {query}'",
            "bash -lc \"echo {query}\"",
            "/bin/zsh -c 'echo x{query}'",
            "python3 -c 'print(\"{query}\")'",
            "sed -e 's/a/{query}/' file",
            "find . -name x -exec sh -c 'echo {query}' \\;",
            "eval \"echo {query}\"",
            "ssh host 'ls {query}'",
            "echo $(sh -c 'echo {query}')",
            "if true; then sh -c 'echo {query}'; fi",
            "LANG=C sh -c 'echo {query}'",
            "echo foo | perl -pe 's/foo/{query}/'",
            "perl -lne 'print \"{query}\"' file",
            "node -pe '\"x{query}\"'",
            "php -r 'echo \"{query}\";'",
            "echo a | sed 's/a/{query}/'",
            "sed -n 's/a/{query}/p' file",
            "echo a | awk '/{query}/'",
            "gawk -v x=1 '{ print \"{query}\" }'",
            "trap \"echo {query}\" EXIT",
            // The code a shell takes after `-c` comes after its other options too.
            "bash -c -- 'echo {query}'",
            "sh -c -x 'echo {query}'",
            // Options and subcommands that take code in only some programs.
            "node -p '\"x{query}\"'",
            "deno eval 'console.log(\"{query}\")'",
            "pwsh -Command 'echo {query}'",
            "php -R 'echo \"{query}\";'",
            // Quotes inside the quotes are part of the code: the shell would read "$(…)" in it.
            "sh -c '\"{query}\"'",
            // Programs that join their arguments into a command a shell reads again.
            "watch 'echo {query}'",
            "eval echo {query}",
            "ssh host echo {query}",
            "ssh -p 22 host ls {query}",
            // Input that a program reads as its code.
            "echo 'display notification \"{query}\"' | osascript",
            "echo \"echo {query}\" | sh",
            "echo {query} |& bash",
            "{ echo {query}; } | sh",
            "bash <<< \"echo {query}\"",
            "bash -s arg <<< \"x{query}\"",
            "python3 - <<< \"print('{query}')\"",
            "osascript -l JavaScript <<< \"'{query}'\"",
            "echo {query} | at now",
            "sh <(echo {query})",
            "source <(echo {query})",
            "bash < <(echo {query})",
            "awk -f <(echo '/{query}/') file",
            // sed and awk programs after options that take an argument.
            "sed -i '' 's/a/{query}/' file",
            "awk -F : '/{query}/' file",
            // zsh doesn't split words at a no-break space: all this is the code after -c.
            "bash -c :\u{00A0}'; echo {query}'",
            // `-c` anywhere in a shell's option cluster, and long clusters ending in `-e`.
            "bash -cx 'echo {query}'", "zsh -cf 'echo {query}'", "sh -cl 'echo {query}'",
            "perl -wlane 'print \"{query}\"' file", "python3 -Ic 'print(\"{query}\")'",
            // A program named with quotes or a backslash, or by a variable or a substitution.
            "\\sh -c 'echo {query}'", "\"bash\" -c \"echo {query}\"", "'sh' -c 'echo {query}'",
            "$SHELL -c \"echo {query}\"", "${SHELL} -c 'echo {query}'", "echo {query} | $SHELL",
            // Programs that run the command after their own options.
            "echo {query} | env sh", "echo {query} | sudo -u me sh", "env bash <<< \"echo {query}\"",
            "env sh <(echo {query})", "env LANG=C sh -c 'echo {query}'", "nice -n 5 bash -c 'echo {query}'",
            "timeout 5 sh -c 'echo {query}'", "caffeinate -i sh -c 'echo {query}'", "exec -a x sh -c 'echo {query}'",
            "command sh -c 'echo {query}'", "/usr/bin/env sh -c 'echo {query}'", "env -S \"sh -c 'echo {query}'\"",
            "echo {query} | xargs -I% sh -c 'echo %'", "echo {query} | xargs sh -c 'echo \"$@\"' _",
            // A script read from the input.
            "echo {query} | source /dev/stdin", ". /dev/stdin <<< {query}", "echo {query} | sh /dev/fd/0",
            // Tcl through expect and wish, m4's macros, and sqlite3's SQL and dot-commands.
            "expect -c 'puts \"{query}\"'", "echo {query} | expect", "wish -c 'puts {query}'", "echo {query} | m4",
            "m4 <<< {query}", "sqlite3 ~/x.db \"select * from t where n='{query}'\"", "sqlite3 db {query}",
            "echo {query} | sqlite3 db", "sqlite3 db <<< {query}", "/usr/bin/sqlite3 :memory: \".shell echo {query}\"",
            // Code glued to its option.
            "python3 -c\"print('{query}')\"", "perl -e\"print '{query}'\"", "perl -wle'print \"{query}\"'",
            "ruby -e\"puts '{query}'\"", "node -e\"'{query}'\"", "node --eval=\"'{query}'\"", "php -r\"echo '{query}';\"",
            "lua -e\"print('{query}')\"", "osascript -e\"display dialog \\\"{query}\\\"\"", "sed -e\"s/x/{query}/\" file",
            "sed --expression='s/x/{query}/' file", "awk -e'/{query}/' file", "$SHELL -c\"echo {query}\"",
            // A sed or awk program after an option whose argument looks like `-e` or `-f`.
            "awk -vx=one '/{query}/' file", "awk -vfile=1 '/{query}/' file", "sed -ie 's/a/{query}/' file",
            // A descriptor number or name before a redirection doesn't give a script.
            "bash 0<<< \"echo {query}\"", "osascript 0<<< \"display dialog \\\"{query}\\\"\"",
            "python3 0<<< \"print('{query}')\"", "sh 0< <(print -r -- {query})", "print -r -- {query} | sh 0<&0",
            "bash {fd}<<< \"echo {query}\"",
            // A shell reading what's typed through `>(…)` or a coprocess.
            "print -r -- {query} > >(sh)", "print -r -- {query} >>(sh)", "tee >(bash) <<< {query}",
            "print -r -- {query} > >(cat | sh)", "coproc sh; print -p -- {query}", "coproc bash\nprint -p -- {query}",
        ]
        for template in refused {
            #expect(throws: ActionRunner.Failure.placeholderInCode, "\(template)") {
                try ActionRunner.plan(shell(template), argument: "$(touch x)")
            }
            let model = ActionEditorModel(action: nil, pageID: nil, others: [])
            model.fill("name", "Refused")
            model.fill("kind", "command")
            model.fill("command", template)
            #expect(model.errors == [ActionRunner.Failure.placeholderInCode.message], "\(template)")
        }

        // Options that aren't code, programs that aren't interpreters, the placeholder as a
        // whole argument, and a comment: the argument arrives as it is.
        let argument = "\"; touch ran; echo \""
        let accepted = [
            "printf '[%s]' -e '{query}'",
            "echo -e '[{query}]'",
            "printf '%s' '[{query}]' | grep -e '{query}'",
            "printf '[%s]' {query} | sed -e 's/=/=/'",
            "printf '%s' {query} | awk '{ printf \"[%s]\", $0 }'",
            "sh -c 'printf \"[%s]\" \"$1\"' sh {query}",
            "sh -c 'printf \"[%s]\" \"$LAUNCHGRID_QUERY\"'; # sh -c 'echo {query}'",
            "sh -c 'true'; printf '%s' \"[{query}]\"",
        ]
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = ActionRunner()
        for template in accepted {
            let plan = try ActionRunner.plan(shell("cd \(ActionRunner.shellQuoted(dir.path)); " + template), argument: argument)
            guard case .code(let job) = plan else { Issue.record("not code: \(template)"); continue }
            let result = await runner.runToEnd(job)
            #expect(result.ending == .exited(0), "\(template): \(result.errorOutput)")
            #expect(result.output.trimmingCharacters(in: .newlines).hasSuffix("[\(argument)]"), "\(template): \(result.output)")
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path), "\(template) ran it")
        }
        // Data, not code: files and text after the program, input to a program given its script,
        // a file read by a program that isn't run, `||`, and a shift in arithmetic.
        for template in ["sed 's/a/b/' {query}.txt", "sed -n 's/a/b/p' notes-{query}", "awk '{print}' notes-{query}.log",
                         "gawk -v x=1 '{print}' {query}.log", "perl -e 'print 1' {query}.txt",
                         "echo {query} | python3 script.py", "echo {query} || sh", "diff <(echo {query}) file",
                         "echo $((1<<2)) {query}", "x=$((n << 1)); open {query}", "cat <<< {query}",
                         "ssh host {query}", "ssh -p 22 host {query}", "eval {query}", "watch -n 1 {query}",
                         "env LANG=C open {query}", "sudo -u me ls {query}", "nice -n 5 grep -e x {query}",
                         "echo {query} | xargs open", "echo {query} | env python3 script.py", "timeout 5 echo {query}",
                         "source script.sh {query}", "echo {query} | source script.sh", "\\ls {query}",
                         "pwsh -NoProfile -File script.ps1 {query}",
                         // The whole program glued to its option, a script after a redirection,
                         // a `>(…)` that doesn't run its input, and `2>&1` before an argument.
                         "python3 -c{query}", "perl -e\"{query}\"", "node --eval={query}", "echo {query} > >(cat)",
                         "print -r -- {query} > >(sh script.sh)", "ls 2>&1 {query}", "bash script.sh 2>/dev/null <<< {query}",
                         "sed -e 's/a/b/' -e's/c/d/' {query}.txt", "coproc cat; print -p -- {query}"] {
            #expect(throws: Never.self, "\(template)") { try ActionRunner.substitutingArgument(in: template) }
        }
        // A whole program given as the argument is what the command asks for.
        #expect(try ActionRunner.substitutingArgument(in: "sh -c {query}") == #"sh -c "${LAUNCHGRID_QUERY}""#)
        #expect(try ActionRunner.substitutingArgument(in: "osascript -e \"{query}\"") == #"osascript -e "${LAUNCHGRID_QUERY}""#)
    }

    #endif
}
