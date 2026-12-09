import Foundation

/// Arithmetic with the usual precedence: + − below × ÷ %, below ^ (right to left), unary minus,
/// parentheses, √ and sqrt(), π and pi. A "%" after a number is a percentage ("50%" is 0.5,
/// "200 + 10%" adds 10% of 200, as a calculator does).
struct ExpressionParser {
    private let chars: [Character]
    private var i = 0
    private let decimalSeparator: Character

    init(_ text: String, decimalSeparator: String) {
        chars = Array(text.lowercased().filter { !$0.isWhitespace })
        self.decimalSeparator = decimalSeparator.first ?? "."
    }

    mutating func parse() -> Double? {
        guard let v = sum(), i == chars.count else { return nil }
        return v
    }

    private var peek: Character? { i < chars.count ? chars[i] : nil }

    private mutating func eat(_ c: Character) -> Bool {
        if peek == c { i += 1; return true }
        return false
    }

    private mutating func sum() -> Double? {
        guard var v = product() else { return nil }
        while let c = peek, "+-\u{2212}".contains(c) {
            i += 1
            guard let rhs = product(percentOf: v) else { return nil }
            v = c == "+" ? v + rhs : v - rhs
        }
        return v
    }

    /// `percentOf`: the left side of a + or −, which a trailing % takes its share of.
    private mutating func product(percentOf base: Double? = nil) -> Double? {
        guard var v = power(percentOf: base) else { return nil }
        while let c = peek, "*/×÷%".contains(c) {
            // "%" here is the percentage sign, if nothing follows it that it could divide.
            if c == "%" {
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                if next == nil || ")+-\u{2212}*/×÷".contains(next!) { break }
            }
            i += 1
            guard let rhs = power() else { return nil }
            switch c {
            case "*", "×": v *= rhs
            case "/", "÷": guard rhs != 0 else { return nil }; v /= rhs
            default: guard rhs != 0 else { return nil }; v = v.truncatingRemainder(dividingBy: rhs)
            }
        }
        return v
    }

    private mutating func power(percentOf base: Double? = nil) -> Double? {
        guard var v = unary() else { return nil }
        // A percentage only when nothing it could take the remainder by follows it.
        if peek == "%", i + 1 == chars.count || ")+-\u{2212}*/×÷^".contains(chars[i + 1]) {
            i += 1
            v = base.map { $0 * v / 100 } ?? v / 100
        }
        if eat("^") {
            guard let e = power() else { return nil }
            v = pow(v, e)
        }
        return v
    }

    private mutating func unary() -> Double? {
        if eat("-") || eat("\u{2212}") { return unary().map { -$0 } }
        if eat("+") { return unary() }
        if eat("√") { return unary().flatMap { $0 < 0 ? nil : $0.squareRoot() } }
        return atom()
    }

    private mutating func atom() -> Double? {
        if eat("(") {
            guard let v = sum(), eat(")") else { return nil }
            return v
        }
        if word("sqrt") {
            guard eat("("), let v = sum(), eat(")"), v >= 0 else { return nil }
            return v.squareRoot()
        }
        if word("pi") || eat("π") { return .pi }
        return number()
    }

    private mutating func word(_ w: String) -> Bool {
        let letters = Array(w)
        guard i + letters.count <= chars.count, Array(chars[i..<i + letters.count]) == letters else { return false }
        i += letters.count
        return true
    }

    private mutating func number() -> Double? {
        var digits = ""
        var seenPoint = false
        while let c = peek {
            if c.isNumber, c.isASCII {
                digits.append(c)
            } else if c == decimalSeparator || (c == "." && decimalSeparator == ","), !seenPoint {
                // In a locale with a decimal comma, a point reads as a decimal point too.
                digits.append(".")
                seenPoint = true
            } else if c == "," && decimalSeparator == "." {
                // A thousands separator, between digits.
                guard i + 1 < chars.count, chars[i + 1].isNumber else { return nil }
            } else {
                break
            }
            i += 1
        }
        return digits.isEmpty || digits == "." ? nil : Double(digits)
    }
}
