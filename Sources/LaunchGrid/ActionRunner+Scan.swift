import AppKit
import LaunchGridCore

extension ActionRunner {
    /// One pass over `command`. With `joiningOnly`, only joins backslash-newlines where the shell
    /// does and returns the joined text; otherwise substitutes `{query}` or throws.
    nonisolated static func scan(_ command: String, joiningOnly: Bool) throws -> (text: String, changed: Bool) {
        enum Context: Equatable {
            case top, substitution(depth: Int), backtick, parameter(depth: Int), arithmetic(depth: Int)
            case single, double, ansiSingle, comment
            /// `$[…]` or a subscript (`a[…]`, `$a[…]`), which zsh evaluates as arithmetic.
            case subscripted(depth: Int)
            /// `[[ … ]]`: whether it compares numbers, and whether `{query}` is in it.
            case conditional(numeric: Bool, placeholder: Bool)
            /// Parentheses opened inside a word (`*(e:'…':)`, `*(+f)`), a glob qualifier, which
            /// zsh can evaluate as code.
            case qualifier(depth: Int)

            /// Where commands' words are read: at the top or in a `$(…)`.
            var readsWords: Bool {
                switch self {
                case .top, .substitution: true
                default: false
                }
            }

            /// Where a `#` starting a word starts a comment.
            var startsCommands: Bool {
                switch self {
                case .top, .substitution, .conditional: true
                default: false
                }
            }
        }
        let placeholder = Array(ActionKind.argumentPlaceholder.unicodeScalars)
        var text = Array(command.unicodeScalars)
        var out = String.UnicodeScalarView()
        var stack: [Context] = [.top]
        var changed = false
        var afterHereDocument = false
        // The words of the command being read, outside quotes: whether `{query}` is part of code
        // another program runs (`sh -c 'echo {query}'`, `osascript -e '… "{query}"'`).
        var words = Words()
        // The words of the commands around each `$(…)` being read, outermost first.
        var outerWords: [Words] = []
        // Anywhere in the command, so the order of a declaration and an assignment doesn't matter.
        var numericNames = ActionRunner.numericVariables
        var assignedNames: Set<String> = []
        // Whether `{query}` came anywhere before, for a command reading a pipe: `echo {query} | sh`,
        // and `{ echo {query}; } | sh` too.
        var placeholderSoFar = false
        // Whether a `>(sh)` or `coproc sh` runs what it's sent: what's typed may be sent there,
        // before it or after (`print -r -- {query} > >(sh)`, `coproc sh; print -p {query}`).
        var inputRunsCode = false
        var i = 0
        func at(_ offset: Int) -> Unicode.Scalar? { i + offset < text.count ? text[i + offset] : nil }
        func copy(_ n: Int) {
            // A trailing `\` asks for two: stop at the end of the text.
            let end = min(i + n, text.count)
            out.append(contentsOf: text[i..<end])
            i = end
        }
        /// With `afterBrace`, a `{` before counts too: `{((…))}` and `{[[ … ]]}` are commands.
        func startsWord(afterBrace: Bool = false) -> Bool {
            guard i > 0 else { return true }
            let previous = text[i - 1]
            return ActionRunner.isBlank(previous) || ";&|()<>".unicodeScalars.contains(previous)
                || (afterBrace && previous == "{")
        }
        func isNameCharacter(_ c: Unicode.Scalar) -> Bool {
            c == "_" || c.properties.isAlphabetic || c.properties.numericType != nil
        }
        /// Whether a `[` here follows `$name`, a subscript wherever parameters expand, including
        /// after zsh's flags (`$#name`, `$+name`, `$=name`, `$~name`, `$^name`).
        /// Special parameters count too: `$#[…]`, `$*[…]`, `$?[…]` and the like.
        func afterParameterName() -> Bool {
            var j = i - 1
            while j >= 0, isNameCharacter(text[j]) { j -= 1 }
            if j == i - 1 {
                guard j >= 0, "@*#?-$!".unicodeScalars.contains(text[j]) else { return false }
                j -= 1
            }
            while j >= 0, "#+=~^".unicodeScalars.contains(text[j]) { j -= 1 }
            return j >= 0 && text[j] == "$"
        }
        /// Whether the text before `index` ends with `]]` or `))`, the condition of a short loop
        /// (`while (( n-- )) {`), blanks aside.
        func afterTest(before index: Int) -> Bool {
            var j = index - 1
            while j >= 0, ActionRunner.isBlank(text[j]) { j -= 1 }
            return j >= 1 && ((text[j] == "]" && text[j - 1] == "]") || (text[j] == ")" && text[j - 1] == ")"))
        }
        /// Ends the word before `i`. A new command starts after `;`, `&`, `|`, `(`, `)` or a newline.
        func endWord(newCommand: Bool) throws {
            let word = String(String.UnicodeScalarView(text[min(words.start, i)..<i]))
            // zsh reads `}` as a word of its own as the end of a body, and `{` after `function f`,
            // `always`, `repeat 3` or a short loop's head as its start: the next word is a command
            // (`function f { eval … }`, `{ … } always { eval … }`).
            let brace = !words.redirecting
                && (word == "}" || (word == "{" && (ActionRunner.opensBody(after: words) || afterTest(before: i - 1))))
            let newCommand = newCommand || brace
            if !word.isEmpty, !brace {
                if words.redirecting {
                    // A file to read or write (`<<< {query}`, `> {query}`): data, not an argument,
                    // but what a program reading code from its input runs: `bash <<< "echo {query}"`,
                    // `sh < <(echo {query})`. A file named by `{query}` alone is like `sh {query}`.
                    if words.redirectingInput, words.hasPlaceholder, words.hereString || !ActionRunner.isAlone(word) {
                        words.stdinPlaceholder = true
                    }
                    words.redirecting = false
                    words.redirectingInput = false
                    words.hereString = false
                } else {
                    try words.add(word)
                    numericNames.formUnion(words.numericNames)
                    assignedNames.formUnion(words.assignedNames)
                    words.numericNames = []
                    words.assignedNames = []
                }
            }
            words.hasPlaceholder = false
            words.processPlaceholder = false
            words.start = i + 1
            if newCommand {
                if words.readsOuterOutput || words.coprocess, words.runsItsInput { inputRunsCode = true }
                try words.finish()
                // `|` and `|&`, not `||`; a pipe at the end of a line feeds the next one.
                let previous = i > 0 ? text[i - 1] : " "
                let piped = i < text.count && ((text[i] == "|" && at(1) != "|" && previous != "|")
                    || (text[i] == "&" && previous == "|" && (i < 2 || text[i - 2] != "|"))
                    || (text[i] == "\n" && words.command == nil && words.pipedPlaceholder))
                // Still in the same `$(…)`, whose output the word around it takes.
                let any = words.anyPlaceholder
                let process = words.isProcessSubstitution
                // `>(cat | sh)` and `coproc cat | sh` feed `sh` the same input.
                let outer = words.readsOuterOutput
                let coprocess = words.coprocess
                words = Words(start: i + 1)
                words.anyPlaceholder = any
                words.isProcessSubstitution = process
                words.pipedPlaceholder = piped && placeholderSoFar
                words.readsOuterOutput = piped && outer
                words.coprocess = piped && coprocess
            }
        }
        /// The innermost failure for a placeholder in a context that evaluates or can't hold it.
        func refusal() -> Failure? {
            for context in stack.reversed() {
                switch context {
                case .backtick: return .placeholderInBackticks
                case .parameter: return .placeholderInParameter
                case .arithmetic, .subscripted: return .placeholderInArithmetic
                case .qualifier: return .placeholderInGlobQualifier
                default: continue
                }
            }
            return nil
        }
        /// `$(`, `$((`, `${`, `$[` and backticks, which can start in any context that expands, and
        /// a subscript after `$name`.
        func openExpansion() -> Bool {
            switch (at(0), at(1), at(2)) {
            case ("[", _, _) where afterParameterName(): stack.append(.subscripted(depth: 0)); copy(1)
            case ("$", "[", _): stack.append(.subscripted(depth: 0)); copy(2)
            case ("$", "(", "("): stack.append(.arithmetic(depth: 0)); copy(3)
            case ("$", "(", _):
                stack.append(.substitution(depth: 0)); copy(2)
                outerWords.append(words)
                words = Words(start: i)
            case ("$", "{", _): stack.append(.parameter(depth: 0)); copy(2)
            case ("`", _, _): stack.append(.backtick); copy(1)
            default: return false
            }
            return true
        }
        /// Quotes, escapes, expansions and comments outside quotes.
        func unquoted(_ context: Context) {
            if openExpansion() { return }
            switch text[i] {
            case "\\": copy(2)
            case "'": stack.append(.single); copy(1)
            case "\"": stack.append(.double); copy(1)
            case "$" where at(1) == "'": stack.append(.ansiSingle); copy(2)
            case "#" where context.startsCommands && startsWord(): stack.append(.comment); copy(1)
            case "(" where at(1) == "(" && startsWord(afterBrace: true): stack.append(.arithmetic(depth: 0)); copy(2)
            // `a[…]` outside quotes: a subscript when assigning, otherwise a pattern, where
            // `{query}` isn't refused for being in brackets but is safer left out anyway.
            case "[" where i > 0 && isNameCharacter(text[i - 1]): stack.append(.subscripted(depth: 0)); copy(1)
            case "[" where context.startsCommands && startsWord(afterBrace: true) && at(1) == "[" && endsWord(after: 2):
                stack.append(.conditional(numeric: false, placeholder: false)); copy(2)
            default: copy(1)
            }
        }
        /// Whether a word ends `offset` characters on.
        func endsWord(after offset: Int) -> Bool {
            guard let next = at(offset) else { return true }
            return ActionRunner.isBlank(next) || ";&|()<>".unicodeScalars.contains(next)
        }
        /// Notes `{query}` in each `[[ … ]]` around it, refused at its end if it compares numbers.
        func markConditionals() {
            for index in stack.indices {
                if case .conditional(let numeric, _) = stack[index] {
                    stack[index] = .conditional(numeric: numeric, placeholder: true)
                }
            }
        }
        while i < text.count {
            let context = stack.last ?? .top
            // Not after `<<`: a here-document whose delimiter is quoted keeps them as written, and
            // the shell joins the rest itself.
            if text[i] == "\\", at(1) == "\n", !afterHereDocument, ![.single, .ansiSingle, .comment].contains(context) {
                text.removeSubrange(i...(i + 1))
                changed = true
                continue
            }
            if text[i] == placeholder[0], i + placeholder.count <= text.count,
               Array(text[i..<i + placeholder.count]) == placeholder {
                if context == .comment || joiningOnly { copy(placeholder.count); continue }
                if afterHereDocument { throw Failure.placeholderAfterHereDocument }
                if let failure = refusal() { throw failure }
                markConditionals()
                words.hasPlaceholder = true
                words.anyPlaceholder = true
                placeholderSoFar = true
                let reference: String
                switch context {
                case .comment, .backtick, .parameter, .arithmetic, .subscripted, .qualifier: throw Failure.placeholderInArithmetic // refused above
                case .top, .substitution, .conditional: reference = #""${LAUNCHGRID_QUERY}""#
                case .double: reference = "${LAUNCHGRID_QUERY}"
                case .single: reference = #"'"${LAUNCHGRID_QUERY}"'"#
                case .ansiSingle: reference = #"'"${LAUNCHGRID_QUERY}"$'"#
                }
                out.append(contentsOf: reference.unicodeScalars)
                i += placeholder.count
                continue
            }
            // `(` inside a word (`*(e:…:)`), not `f()`, `a=(…)` or `$(…)`: a glob qualifier.
            if text[i] == "(", context.readsWords, at(1) != ")", i > 0, !startsWord(afterBrace: true),
               text[i - 1] != "=", text[i - 1] != "$" {
                stack.append(.qualifier(depth: 0))
                copy(1)
                continue
            }
            // `<(…)`, `>(…)` and zsh's `=(…)`: commands whose output (or input) is a file the word
            // names. Read like `$(…)`, so the command around it carries on after.
            if context.readsWords, "<>=".unicodeScalars.contains(text[i]), at(1) == "(", startsWord() {
                // `>(…)` reads what the command around it writes there.
                let readsOutput = text[i] == ">"
                stack.append(.substitution(depth: 0)); copy(2)
                outerWords.append(words)
                words = Words(start: i)
                words.isProcessSubstitution = true
                words.readsOuterOutput = readsOutput
                continue
            }
            if !joiningOnly, context.startsCommands {
                let c = text[i]
                let previous = i > 0 ? text[i - 1] : " "
                if c == "<" || c == ">" || (c == "&" && (previous == ">" || previous == "<" || at(1) == ">")) {
                    // A redirection (`2>&1` and `&>` too): the word after it is its file. A number
                    // or `{name}` right before it (`0<<<`, `{fd}>`) is its descriptor, not an
                    // argument: `bash 0<<< …` is given no script.
                    let before = String(String.UnicodeScalarView(text[min(words.start, i)..<i]))
                    if !words.redirecting, !words.hasPlaceholder, !before.isEmpty,
                       before.allSatisfy(\.isASCII) && before.allSatisfy(\.isNumber)
                        || before.range(of: #"^\{[A-Za-z_][A-Za-z_0-9]*\}$"#, options: .regularExpression) != nil {
                        words.start = i
                    }
                    try endWord(newCommand: false)
                    if !words.redirecting { words.redirectingInput = c == "<" }
                    if c == "<", at(1) == "<", at(2) == "<" { words.hereString = true }
                    words.redirecting = true
                } else if c == "\n" || ";&|()".unicodeScalars.contains(c) {
                    try endWord(newCommand: true)
                } else if ActionRunner.isBlank(c) {
                    try endWord(newCommand: false)
                }
            }
            // `<<` but not `<<<`, outside quotes: a here-document, whose body the shell expands.
            // In arithmetic and subscripts, `<<` shifts.
            let shifts: Bool
            switch context {
            case .arithmetic, .subscripted: shifts = true
            default: shifts = false
            }
            if !shifts, [.single, .double, .ansiSingle, .comment].contains(context) == false,
               text[i] == "<", at(1) == "<", at(2) != "<", i == 0 || text[i - 1] != "<" {
                afterHereDocument = true
                copy(2)
                continue
            }
            switch context {
            case .top:
                unquoted(context)
            case .substitution(let depth):
                switch text[i] {
                case "(" where at(1) != "(" || !startsWord(afterBrace: true): stack[stack.count - 1] = .substitution(depth: depth + 1); copy(1)
                case ")" where depth == 0:
                    stack.removeLast(); copy(1)
                    // Its output is part of the word it's in: `let x=$(echo {query})` evaluates it.
                    let inner = words
                    words = outerWords.popLast() ?? Words(start: i)
                    if inner.anyPlaceholder { words.hasPlaceholder = true; words.anyPlaceholder = true }
                    if inner.anyPlaceholder && inner.isProcessSubstitution { words.processPlaceholder = true }
                case ")": stack[stack.count - 1] = .substitution(depth: depth - 1); copy(1)
                default: unquoted(context)
                }
            case .conditional(let numeric, let placeholder):
                if text[i] == "]", at(1) == "]", startsWord(), endsWord(after: 2) {
                    if numeric && placeholder { throw Failure.placeholderInNumericTest }
                    stack.removeLast()
                    copy(2)
                } else if text[i] == "-", startsWord(), endsWord(after: 3),
                          ["eq", "ne", "lt", "le", "gt", "ge"].contains(String(String.UnicodeScalarView(text[(i + 1)..<min(i + 3, text.count)]))) {
                    stack[stack.count - 1] = .conditional(numeric: true, placeholder: placeholder)
                    copy(3)
                } else if text[i] == "-", startsWord(), endsWord(after: 2), at(1) == "v" || at(1) == "t" {
                    // `-v name` evaluates a subscript in the name, `-t fd` arithmetic.
                    stack[stack.count - 1] = .conditional(numeric: true, placeholder: placeholder)
                    copy(2)
                } else {
                    unquoted(context)
                }
            case .qualifier(let depth):
                switch text[i] {
                case "(": stack[stack.count - 1] = .qualifier(depth: depth + 1); copy(1)
                case ")" where depth == 0: stack.removeLast(); copy(1)
                case ")": stack[stack.count - 1] = .qualifier(depth: depth - 1); copy(1)
                default: unquoted(context)
                }
            case .subscripted(let depth):
                switch text[i] {
                case "[": stack[stack.count - 1] = .subscripted(depth: depth + 1); copy(1)
                case "]" where depth == 0: stack.removeLast(); copy(1)
                case "]": stack[stack.count - 1] = .subscripted(depth: depth - 1); copy(1)
                default: unquoted(context)
                }
            case .backtick:
                if text[i] == "`" { stack.removeLast(); copy(1) } else { unquoted(context) }
            case .parameter(let depth):
                switch text[i] {
                case "{": stack[stack.count - 1] = .parameter(depth: depth + 1); copy(1)
                case "}" where depth == 0: stack.removeLast(); copy(1)
                case "}": stack[stack.count - 1] = .parameter(depth: depth - 1); copy(1)
                default: unquoted(context)
                }
            case .arithmetic(let depth):
                switch text[i] {
                case "(": stack[stack.count - 1] = .arithmetic(depth: depth + 1); copy(1)
                case ")" where depth == 0 && at(1) == ")": stack.removeLast(); copy(2)
                case ")": stack[stack.count - 1] = .arithmetic(depth: max(depth - 1, 0)); copy(1)
                default: unquoted(context)
                }
            case .single:
                if text[i] == "'" { stack.removeLast() }
                copy(1)
            case .ansiSingle:
                switch text[i] {
                case "\\": copy(2)
                case "'": stack.removeLast(); copy(1)
                default: copy(1)
                }
            case .double:
                if openExpansion() { continue }
                switch text[i] {
                case "\\": copy(2)
                case "\"": stack.removeLast(); copy(1)
                default: copy(1)
                }
            case .comment:
                if text[i] == "\n" {
                    stack.removeLast()
                    if words.readsOuterOutput || words.coprocess, words.runsItsInput { inputRunsCode = true }
                    try words.finish()
                    let any = words.anyPlaceholder
                    let process = words.isProcessSubstitution
                    words = Words(start: i + 1)
                    words.anyPlaceholder = any
                    words.isProcessSubstitution = process
                }
                copy(1)
            }
        }
        if joiningOnly { return (String(String.UnicodeScalarView(text)), changed) }
        try endWord(newCommand: true)
        // A `[[` left open is a syntax error, but refuse it as if it were closed.
        for context in stack {
            if case .conditional(true, true) = context { throw Failure.placeholderInNumericTest }
        }
        // zsh evaluates a value given to a variable that holds a number as arithmetic, quoted too.
        if !assignedNames.isDisjoint(with: numericNames) { throw Failure.placeholderInBuiltin }
        // Nor anywhere it's read as a number: `n={query}; (( n > 3 ))`, `set -- {query}; $(( $1 ))`.
        if placeholderSoFar, ActionRunner.feedsArithmetic(String(out)) { throw Failure.placeholderInArithmeticVariable }
        // `functions[f]={query}`, or `x={query}; aliases[a]=$x`: refused wherever it's from.
        if placeholderSoFar, ActionRunner.storesCode(String(out)) { throw Failure.placeholderInCode }
        if placeholderSoFar, inputRunsCode { throw Failure.placeholderInCode }
        return (String(out), changed)
    }
}
