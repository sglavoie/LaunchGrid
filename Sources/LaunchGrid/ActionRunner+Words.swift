import AppKit
import LaunchGridCore

extension ActionRunner {
    /// The words of a command as `scan` reads them, outside quotes, to tell where `{query}` would
    /// be run as code by what reads it: another program (`sh -c '…{query}…'`) or a zsh builtin
    /// that evaluates its arguments (`let`, `read`, `printf %d`) even when they're quoted.
    struct Words {
        /// Where the word being read starts.
        var start = 0
        var command: String?
        var previous: String?
        var interpreterSeen = false
        /// Whether `{query}` is in the word being read, or in a `$(…)` inside it.
        var hasPlaceholder = false
        /// Whether `{query}` was anywhere in this `$(…)` so far, for the word around it.
        var anyPlaceholder = false
        /// After `<`, `>` and the like: the next word is a file.
        var redirecting = false
        /// `print -v`, `printf -v`: an argument names a variable to assign.
        var assigns = false
        /// `printf` (or `print -f`) with a format that evaluates its arguments as numbers.
        var numericFormat = false
        /// `printf`'s format (or `print -f`'s): whether it was read, and whether the next word is
        /// it (after `print -f`) or an option's argument (after `printf -v`).
        var formatSeen = false
        var formatNext = false
        var formatOptionArgument = false
        /// `typeset -i` and the like: values are evaluated as numbers.
        var numericTypes = false
        /// `print -P`: prompt escapes, which run `$(…)` when `promptsubst` is set.
        var promptExpands = false
        /// `zstyle` with an option: one that reads a style into a variable or evaluates it.
        var zstyleOption = false
        /// For builtins whose options name a variable (`print -v`, `set -A`): whether their
        /// options ended (`--`, or an argument that isn't one), and whether the next word is
        /// an option's argument. Until then, `{query}` can start an option of its own:
        /// `print {query}` with `-vpath[$(…)]` typed assigns to that name.
        var optionsEnded = false
        var optionArgumentNext = false
        /// After `sed` or `awk`: how many of the next words that aren't options may be its program,
        /// given as an argument without `-e`. Its files come after.
        var programWordsLeft = 0
        /// After `sed` or `awk`, the next word is an option's argument (`-v x=1`, `-F :`).
        var programOptionArgument = false
        /// The interpreter last named (`bash`, `node`, `pwsh`), whose options say where code goes.
        var interpreter: String?
        /// After `bash -c` and the like: the next word that isn't an option (`--`, `-x`) is code.
        var codePending = false
        /// For `eval`, `watch` and `ssh`, which join their arguments into one command that a shell
        /// reads again: arguments that aren't options so far, and whether the next is an option's.
        var joinedOperands = 0
        var joinedOptionArgument = false
        /// Whether the word being read holds a `<(…)` or `=(…)` with `{query}` in it.
        var processPlaceholder = false
        /// Whether these are the words of a `<(…)`, `>(…)` or `=(…)`.
        var isProcessSubstitution = false
        /// Input from a pipe after `{query}` (`echo {query} | sh`), or a here-string or input
        /// redirection with it (`bash <<< "echo {query}"`), which a program can read as code.
        var pipedPlaceholder = false
        var stdinPlaceholder = false
        var redirectingInput = false
        var hereString = false
        /// For a command that reads its program from its input unless given one: whether it was
        /// told to read it there anyway (`bash -s`, `python3 -`), and whether it was given one
        /// (a script file, or code after `-c`).
        var stdinForced = false
        var programGiven = false
        var stdinOptionArgument = false
        /// Variables this command declares as numbers (`integer n`, `typeset -i n`), and the ones
        /// it assigns a value with `{query}` in it (`n={query}`), which `scan` collects.
        var numericNames: [String] = []
        var assignedNames: [String] = []
        /// A program that runs the command after its own options and operands (`env`, `sudo -u
        /// me`, `xargs -I%`): while set, words are still its own, and the next that isn't is the
        /// command it runs.
        var wrapper: String?
        var wrapperOptionArgument = false
        var wrapperOperandsLeft = 0
        /// `xargs` ran the command, handing it the input as arguments: into its code with `-I`.
        var viaXargs = false
        /// `source /dev/stdin`, `. -`: the script is the input.
        var sourcesInput = false
        /// Whether this command's input is what another command writes, through a `>(…)` around
        /// it or a pipe from one, or what `print -p` sends a coprocess (`coproc sh`).
        var readsOuterOutput = false
        var coprocess = false

        init(start: Int = 0) { self.start = start }

        /// Whether this command runs its input as code: a shell or interpreter given no script,
        /// a script read from the input, SQL, or code `xargs` hands the input to.
        var runsItsInput: Bool {
            guard let command else { return false }
            if sourcesInput || (viaXargs && interpreterSeen) || ActionRunner.readsSQL(command) { return true }
            return ActionRunner.readsProgramFromInput(command) && (stdinForced || !programGiven)
        }

        mutating func add(_ word: String) throws {
            let alone = ActionRunner.isAlone(word)
            if hasPlaceholder, let command {
                // By path too: `/usr/bin/ssh` and `/usr/bin/env` are the same programs.
                let program = ActionRunner.programName(command)
                let codeOption = previous.map { ActionRunner.runsNextWordAsCode($0, program: interpreter) } == true
                let isCode = (interpreterSeen && (codeOption || (codePending && !word.hasPrefix("-"))))
                    || (programWordsLeft > 0 && !programOptionArgument && !word.hasPrefix("-"))
                    // zsh's `zpty NAME cmd…` runs its arguments after the name as `eval` does.
                    || ["eval", "ssh", "trap", "sched", "watch", "zpty"].contains(program)
                    || ActionRunner.runsAsCommand(word, after: previous, in: command)
                    // `env -S '…'` splits its argument into a command line.
                    || (program == "env" && wrapper != nil && previous.map { $0 == "-S" || $0 == "--split-string" } == true)
                    || (program == "env" && wrapper != nil && (word.hasPrefix("-S") || word.hasPrefix("--split-string")))
                if !alone, isCode { throw Failure.placeholderInCode }
                // Code glued to its option (`python3 -c"…"`, `perl -e"…"`, `node --eval=…`) is as
                // much code as the word after it; `-c{query}` alone is the whole program, as typed.
                if interpreterSeen, let code = ActionRunner.attachedCode(word, program: interpreter),
                   !ActionRunner.isAlone(code) {
                    throw Failure.placeholderInCode
                }
                // `eval echo {query}` joins its arguments and reads them again, so even a whole
                // argument is code there, unless it starts the command (`ssh host {query}`).
                if alone, !joinedOptionArgument, !word.hasPrefix("-"),
                   ["eval", "watch", "ssh", "zpty"].contains(program), joinedOperands > (["ssh", "zpty"].contains(program) ? 1 : 0) {
                    throw Failure.placeholderInCode
                }
                if evaluates(word, command: command) { throw Failure.placeholderInBuiltin }
                if startsOption(word, command: command) { throw Failure.placeholderAsOption }
                // sqlite3's arguments after the database are SQL, whose `.shell` and writefile()
                // reach anything; the database name too can be a URI with options.
                if ActionRunner.readsSQL(command) { throw Failure.placeholderInCode }
            }
            // A `<(…)` with `{query}` that a program runs: its script (`sh <(…)`, `source <(…)`)
            // or its program file (`awk -f <(…)`).
            if processPlaceholder, let command {
                let isProgram = ["source", "."].contains(command)
                    || (ActionRunner.readsProgramFromInput(command) && !programGiven && !stdinOptionArgument && !word.hasPrefix("-"))
                    || (interpreterSeen && previous.map { ["-f", "--file", "-E"].contains($0) } == true)
                if isProgram { throw Failure.placeholderInCode }
            }
            if command == nil {
                if ActionRunner.unquoted(word) == "coproc" { coprocess = true }
                if !ActionRunner.precedesCommand(ActionRunner.unquoted(word)) {
                    start(command: word)
                } else if hasPlaceholder, let name = ActionRunner.assignedName(word) {
                    assignedNames.append(name)
                }
            } else if let wrapper {
                previous = word
                if !wrapperWord(word, of: wrapper) {
                    self.wrapper = nil
                    start(command: word)
                }
            } else {
                noteArgument(word)
                noteOptionEnd(word)
                previous = word
                notice(option: word)
                noteDeclaration(word)
            }
            if ActionRunner.isInterpreter(word) {
                interpreterSeen = true
                interpreter = ActionRunner.programName(word)
                codePending = false
            }
            if ActionRunner.takesProgramAsArgument(word) {
                programWordsLeft = 1
                programOptionArgument = false
            }
        }

        /// Takes `word` as the command, or as a wrapper whose command comes later. A command named
        /// by a variable or a substitution (`$SHELL`, `$(which sh)`) may be any program, a shell
        /// too: its options are read as an unknown interpreter's.
        private mutating func start(command word: String) {
            let name = ActionRunner.unquoted(word)
            command = name
            if ActionRunner.wrappers.contains(ActionRunner.programName(name)) {
                wrapper = ActionRunner.programName(name)
                wrapperOptionArgument = false
                wrapperOperandsLeft = ["timeout", "gtimeout", "repeat"].contains(wrapper) ? 1 : 0
                if wrapper == "xargs" { viaXargs = true }
            } else if ActionRunner.isUnknownProgram(word) {
                interpreterSeen = true
                interpreter = nil
            }
        }

        /// Whether `word` is still the wrapper's own: an option, an option's argument, a
        /// variable `env` sets, or the time `timeout` takes.
        private mutating func wrapperWord(_ word: String, of wrapper: String) -> Bool {
            if wrapperOptionArgument {
                wrapperOptionArgument = false
                return true
            }
            if word.hasPrefix("-"), word.count > 1 {
                let takesArgument: Set<String> = switch wrapper {
                case "env": ["-u", "-P", "-S", "-C", "--unset", "--chdir", "--split-string"]
                case "sudo": ["-u", "-g", "-h", "-p", "-C", "-D", "-R", "-r", "-t", "-T", "-U", "--user", "--group"]
                case "nice": ["-n"]
                case "timeout": ["-s", "-k", "--signal", "--kill-after"]
                case "caffeinate": ["-t", "-w"]
                case "arch": ["-arch"]
                case "xargs": ["-I", "-J", "-L", "-n", "-P", "-s", "-E", "-R", "-S"]
                case "exec": ["-a"]
                case "stdbuf": ["-i", "-o", "-e"]
                default: []
                }
                wrapperOptionArgument = takesArgument.contains(word)
                return true
            }
            if wrapper == "env", ActionRunner.assignedName(word) != nil { return true }
            if wrapperOperandsLeft > 0 {
                wrapperOperandsLeft -= 1
                return true
            }
            return false
        }

        /// Follows an argument through the options of the programs that read code from it.
        private mutating func noteArgument(_ word: String) {
            let isOption = word.hasPrefix("-") && word.count > 1
            // `bash -c -x -- 'code'`
            if interpreterSeen, ActionRunner.runsNextWordAsCode(word, program: interpreter) {
                codePending = true
            } else if codePending, !isOption {
                codePending = false
            }
            // sed and awk: `-e` and `-f` give the program, `-v`, `-F` and `-l` take an argument,
            // and BSD sed's `-i` takes a suffix that can look like a program (`sed -i '' 's/…/'`).
            if programWordsLeft > 0 {
                if programOptionArgument {
                    programOptionArgument = false
                } else if isOption {
                    // `-e` or `-f` in a cluster gives the program, glued to it too (`-ne's/…/'`,
                    // `-fprog.sed`), unless an option taking its own argument comes first: the
                    // `e` in `-vx=one` or `-ie` is part of that argument.
                    let givesProgram = word.dropFirst().first { c in
                        "ef".contains(c) || !c.isASCII || !c.isLetter || "vFli".contains(c)
                    }.map { "ef".contains($0) } == true
                    if ["-e", "-f", "--expression", "--file", "--source"].contains(word)
                        || ["--expression=", "--file=", "--source="].contains(where: { word.hasPrefix($0) })
                        || (!word.hasPrefix("--") && givesProgram) {
                        programWordsLeft = 0
                    } else if ["-v", "-F", "-l"].contains(word) {
                        programOptionArgument = true
                    } else if word == "-i" {
                        programWordsLeft += 1
                    }
                } else if word != "--" {
                    programWordsLeft -= 1
                }
            }
            if let command, case let program = ActionRunner.programName(command), ["eval", "watch", "ssh", "zpty"].contains(program) {
                if joinedOptionArgument {
                    joinedOptionArgument = false
                } else if isOption {
                    let takesArgument: Set<String> = program == "ssh"
                        ? ["-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w", "-B"]
                        : program == "zpty" ? [] : ["-n", "--interval", "-d", "-q"]
                    joinedOptionArgument = takesArgument.contains(word)
                } else {
                    joinedOperands += 1
                }
            }
            if let command, ["source", "."].contains(command), previous == nil, ActionRunner.namesInput(word) {
                sourcesInput = true
            }
            if let command, ActionRunner.readsProgramFromInput(command) {
                let program = ActionRunner.programName(command)
                if stdinOptionArgument {
                    stdinOptionArgument = false
                } else if ActionRunner.namesInput(word) || (word == "-s" && ActionRunner.isShell(program)) {
                    stdinForced = true
                } else if ActionRunner.runsNextWordAsCode(word, program: program) || word == "-m" {
                    programGiven = true // the code, or a module, comes after
                } else if isOption {
                    let takesArgument: Set<String> = switch program {
                    case "osascript": ["-l", "-s"]
                    case "python": ["-W", "-X", "-Q"]
                    case "perl", "ruby": ["-I", "-M", "-x"]
                    case "at", "batch": ["-q", "-t", "-f"]
                    default: ["-o", "+o", "-O", "+O"]
                    }
                    stdinOptionArgument = takesArgument.contains(word)
                    // `at -f file`: its commands come from the file.
                    if (program == "at" || program == "batch") && word == "-f" { programGiven = true }
                } else if program != "at" && program != "batch" {
                    programGiven = true // a script file; at's are times
                }
            }
        }

        /// Ends the command: input with `{query}` in it, read as its program, is refused.
        func finish() throws {
            guard pipedPlaceholder || stdinPlaceholder, let command else { return }
            // `xargs sh -c '…'` hands the input to the code, into it with `-I`: refuse it whatever
            // the options, as for `sh -c` itself.
            if sourcesInput || (viaXargs && interpreterSeen) { throw Failure.placeholderInCode }
            // Its input is SQL even with a database named.
            if ActionRunner.readsSQL(command) { throw Failure.placeholderInCode }
            guard ActionRunner.readsProgramFromInput(command) else { return }
            if stdinForced || !programGiven { throw Failure.placeholderInCode }
        }

        /// Whether `{query}` in `word` can be read as an option of `command`, one that names a
        /// variable: `print {query}`, `set {query}`, `print -{query}`.
        private func startsOption(_ word: String, command: String) -> Bool {
            guard ActionRunner.optionsNameVariables.contains(command), !optionsEnded, !optionArgumentNext else { return false }
            let text = ActionRunner.unquoted(word)
            return text.hasPrefix(ActionKind.argumentPlaceholder) || text.hasPrefix("-") || text.hasPrefix("+")
        }

        /// Follows where the options of `command` end: at `--` or `-`, or at a word that isn't
        /// an option nor an option's argument. `print -f '%s' -vX` still reads `-vX`.
        private mutating func noteOptionEnd(_ word: String) {
            guard let command, ActionRunner.optionsNameVariables.contains(command), !optionsEnded else { return }
            let text = ActionRunner.unquoted(word)
            if optionArgumentNext {
                optionArgumentNext = false
                // `set -A name a b`: what follows the name are its values.
                if command == "set" { optionsEnded = true }
            } else if text == "--" || text == "-" {
                optionsEnded = true
            } else if text.count > 1, text.hasPrefix("-") || (text.hasPrefix("+") && command == "set") {
                let takesArgument: Set<Character> = switch command {
                case "print": ["f", "u", "v", "C", "x", "X"]
                case "printf": ["v"]
                case "set": ["A", "o"]
                case "strftime": ["s"]
                case "zstat", "stat": ["A", "H", "f", "F"]
                case "syserror": ["e", "p"]
                case "sysopen": ["u", "m", "o"]
                case "zstyle": ["d", "g", "m"]
                case "zformat": ["f", "a"]
                case "syswrite": ["c", "o"]
                case "pcre_match": ["v", "a", "n"]
                default: []
                }
                if let last = text.last, takesArgument.contains(last) { optionArgumentNext = true }
            } else {
                optionsEnded = true
            }
        }

        /// The names `typeset`, `integer` and the like declare as numbers or assign `{query}` to.
        private mutating func noteDeclaration(_ word: String) {
            guard let command, ActionRunner.declares.contains(command),
                  !word.hasPrefix("-"), !word.hasPrefix("+") else { return }
            let name = ActionRunner.assignedName(word) ?? word
            if numericTypes || command == "integer" || command == "float" { numericNames.append(name) }
            if hasPlaceholder, word.contains("=") { assignedNames.append(name) }
        }

        /// Options and formats that make `command` evaluate its other arguments.
        private mutating func notice(option word: String) {
            switch command {
            case "print", "printf":
                if word == "-v" || (command == "print" && word.hasPrefix("-") && !word.hasPrefix("--") && word.contains("v")) {
                    assigns = true
                }
                if ActionRunner.hasNumericConversion(word) { numericFormat = true }
                if command == "print", word.hasPrefix("-"), !word.hasPrefix("--"), word.contains("P"), !optionsEnded {
                    promptExpands = true
                }
                // `{query}` in the format can add its own `%d`, making the arguments after it numbers.
                if !formatSeen {
                    var isFormat = false
                    if formatNext {
                        formatNext = false
                        isFormat = true
                    } else if formatOptionArgument {
                        formatOptionArgument = false
                    } else if command == "printf" {
                        if word == "-v" { formatOptionArgument = true }
                        else if !(word.hasPrefix("-") && word.count > 1) { isFormat = true }
                    } else if word.hasPrefix("-"), !word.hasPrefix("--"), word.hasSuffix("f") {
                        formatNext = true
                    }
                    if isFormat {
                        formatSeen = true
                        if hasPlaceholder { numericFormat = true }
                    }
                }
            case "typeset", "declare", "local", "export", "readonly", "private":
                if word.hasPrefix("-") || word.hasPrefix("+"), word.contains(where: { "iEF".contains($0) }) { numericTypes = true }
            case "zstyle":
                if word.hasPrefix("-"), word.count > 1, !optionsEnded { zstyleOption = true }
            default: break
            }
        }

        /// Whether zsh evaluates `{query}` in `word`, an argument of `command`, as code: arithmetic
        /// or a subscript in a variable name runs `$(…)` in what's typed.
        private func evaluates(_ word: String, command: String) -> Bool {
            switch command {
            case "let", "integer", "float", "repeat", "shift", "exit", "return", "read", "unset", "vared",
                 "getopts", "sysread", "break", "continue", "logout", "bye", "getln", "zformat",
                 // Their specs and options name variables (`zparseopts v=name`, `zregexparse name
                 // name`, `zsystem flock -f name`), and zselect reads options after its fds too.
                 "zparseopts", "zregexparse", "zsystem", "zselect":
                return true
            // A variable's name: `[ -v name ]`, `set -A name …`, `strftime -s name …`, `zstat -A name …`.
            case "[", "test":
                return previous == "-v" || previous == "-t"
            case "set":
                return previous == "-A" || previous == "+A"
            case "strftime":
                return previous == "-s"
            case "zstat", "stat":
                return previous == "-A" || previous == "-H"
            case "syserror":
                return previous == "-e"
            case "sysopen":
                return previous == "-u"
            // `syswrite -c name`, `pcre_match -v name`, `pcre_match -a name` (or `-bv name`).
            case "syswrite":
                return follows(option: "c")
            case "pcre_match":
                return follows(option: "v") || follows(option: "a")
            // `zstyle -s ctx style {query}` names a variable; `zstyle -e` stores code.
            case "zstyle":
                return zstyleOption
            case "typeset", "declare", "local", "export", "readonly", "private":
                // A name (`typeset {query}`), or a number (`typeset -i x={query}`); a plain value is text.
                if numericTypes { return true }
                guard let equals = word.firstIndex(of: "=") else { return true }
                return word[..<equals].contains(ActionKind.argumentPlaceholder)
            case "print", "printf":
                return assigns || numericFormat || promptExpands
            default:
                return false
            }
        }

        /// Whether the word before is a cluster of single-letter options ending in `letter`, whose
        /// argument is then this word: `-v`, `-bv`.
        private func follows(option letter: Character) -> Bool {
            guard let previous else { return false }
            let text = ActionRunner.unquoted(previous)
            return text.count > 1 && text.hasPrefix("-") && !text.hasPrefix("--") && text.last == letter
        }
    }
}
