// Matcher.swift -- find the verification code in one message, without a model or a network call.
//
// The message is split into tokens. Every token shaped like a code is a candidate. A candidate is
// thrown out when its neighbours say it is something else (money, a phone number, an order, a door
// code), and the rest are scored by how clearly the words around them call them a code.
//
// A false positive overwrites the clipboard, so when in doubt the answer is nil.
import Foundation

struct CodeMatch: Equatable {
    let code: String
    let rule: String   // "domain-bound", "after-label", "before-label", "near-cue"
}

enum Matcher {
    struct Token {
        let lead: String    // punctuation before the word: "#", "$", "(", "+"
        let core: String    // the word itself
        let tail: String    // punctuation after it
        let line: Int
        var lower: String { core.lowercased() }
    }

    private struct Candidate {
        let code: String
        let first: Int      // token range, inclusive
        let last: Int
        let digitsOnly: Bool
    }

    // ----- vocabulary

    static let codeNouns: Set<String> = ["code", "passcode", "otp", "código", "codigo", "codice"]
    static let codeQualifiers: Set<String> = ["verification", "security", "login", "log-in", "signin", "sign-in",
        "confirmation", "authentication", "authorization", "access", "activation", "one-time", "2fa"]
    static let otherKinds: Set<String> = ["zip", "post", "postal", "area", "country", "dialling", "dialing", "sort",
        "order", "booking", "tracking", "reference", "ref", "product", "item", "tax", "dress", "door", "gate",
        "entry", "promo", "discount", "referral", "voucher", "coupon", "lockbox", "keypad", "alarm", "buzzer",
        "wifi", "wi-fi", "network", "router", "error", "qr"]
    /// A number right after one of these is that thing's number.
    static let numberLabels: Set<String> = ["order", "account", "ref", "reference", "ticket", "invoice", "tracking",
        "ending", "flight", "room", "postcode", "zip", "call", "tel", "phone", "text"]
    static let fillers: Set<String> = ["is", "in", "no", "number", ""]
    static let unitsAfter: Set<String> = ["minutes", "minute", "mins", "min", "seconds", "hours", "days", "points",
        "miles", "km", "gb", "mb", "usd", "gbp", "eur", "dollars", "pounds", "euros"]
    static let currencySigns = "$£€¥₹"
    static let promoWords: Set<String> = ["promo", "discount", "voucher", "coupon", "referral", "checkout", "giftcard"]

    // ----- entry point

    static func find(_ text: String) -> CodeMatch? {
        if let code = domainBound(text)?.code { return CodeMatch(code: code, rule: "domain-bound") }
        let tokens = tokenize(text)
        guard !isPromotion(tokens) else { return nil }
        let cues = tokens.indices.filter { isStrongCue(tokens, at: $0) }
        var best: (match: CodeMatch, score: Int)?
        for c in candidates(tokens) {
            guard !isSomethingElse(tokens, c), let (rule, score) = evidence(tokens, c, cues: cues) else { continue }
            if score > (best?.score ?? 0) { best = (CodeMatch(code: c.code, rule: rule), score) }
        }
        return best?.match
    }

    // ----- "@example.com #123456" on the last line (origin-bound one-time codes in SMS)

    static func domainBound(_ text: String) -> (domain: String, code: String)? {
        guard let last = text.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }) else { return nil }
        let parts = last.split(separator: " ").map(String.init)
        guard parts.count == 2 || (parts.count == 3 && parts[2].hasPrefix("@")),
              parts[0].hasPrefix("@"), parts[0].contains("."), parts[1].hasPrefix("#") else { return nil }
        let code = String(parts[1].dropFirst())
        guard (4...10).contains(code.count), code.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter) }),
              code.contains(where: \.isNumber) else { return nil }
        return (String(parts[0].dropFirst()), code)
    }

    // ----- tokens

    private static func isIdeograph(_ c: Character) -> Bool {
        c.unicodeScalars.first.map { (0x3400...0x9FFF).contains($0.value) } ?? false
    }

    static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        for (lineNumber, line) in text.split(whereSeparator: \.isNewline).enumerated() {
            // Break "code:123456" after the colon, and Chinese text where it meets Latin letters or digits.
            var spaced = ""
            var previous: Character = " "
            for c in line {
                let atColon = previous == ":" && c != "/" && spaced.dropLast().last?.isLetter == true
                let atScript = (isIdeograph(previous) && c.isASCII && (c.isLetter || c.isNumber))
                    || (isIdeograph(c) && previous.isASCII && (previous.isLetter || previous.isNumber))
                if atColon || atScript { spaced.append(" ") }
                if "：，。【】、".contains(c) { spaced += c == "：" ? ": " : " \(c) " } else { spaced.append(c) }
                previous = c
            }
            for chunk in spaced.split(whereSeparator: \.isWhitespace) {
                let s = String(chunk)
                guard let start = s.firstIndex(where: { $0.isLetter || $0.isNumber }),
                      let end = s.lastIndex(where: { $0.isLetter || $0.isNumber }) else {
                    tokens.append(Token(lead: s, core: "", tail: "", line: lineNumber))
                    continue
                }
                tokens.append(Token(lead: String(s[..<start]), core: String(s[start...end]),
                                    tail: String(s[s.index(after: end)...]), line: lineNumber))
            }
        }
        return tokens
    }

    // ----- cues

    static func isCodeNoun(_ t: Token) -> Bool {
        codeNouns.contains(t.lower) || ["码", "码是", "码为"].contains { t.core.hasSuffix($0) }
    }

    /// "door code", "ZIP code": a noun whose qualifier makes it some other kind of code.
    private static func isOtherKind(_ tokens: [Token], nounAt i: Int) -> Bool {
        i > 0 && otherKinds.contains(tokens[i - 1].lower)
    }

    /// Words that make the whole message a verification message.
    private static func isStrongCue(_ tokens: [Token], at i: Int) -> Bool {
        let t = tokens[i]
        let word = t.lower
        if ["passcode", "otp", "2fa", "verification", "verify", "two-factor", "vérification", "código", "codigo"].contains(word) { return true }
        if word == "password" || word == "pin" { return i > 0 && codeQualifiers.contains(tokens[i - 1].lower) }
        guard isCodeNoun(t), !isOtherKind(tokens, nounAt: i) else { return false }
        if word != "code" { return true }
        if i > 0, codeQualifiers.contains(tokens[i - 1].lower) || ["enter", "this", "in"].contains(tokens[i - 1].lower) { return true }
        if (1...3).contains(where: { i - $0 >= 0 && tokens[i - $0].lower == "your" }) { return true }
        return t.tail.hasPrefix(":") || (i + 1 < tokens.count && tokens[i + 1].lower == "is")
    }

    private static func isPromotion(_ tokens: [Token]) -> Bool {
        for (i, t) in tokens.enumerated() {
            if promoWords.contains(t.lower) { return true }
            let previous = i > 0 ? tokens[i - 1] : nil
            if t.lower == "off", previous?.tail.contains("%") == true { return true }
            // card PIN notices quote a secret that is not a one-time code
            if t.lower == "pin", let p = previous?.lower, p == "card" || p == "card's" || p == "card’s" { return true }
        }
        return false
    }

    // ----- candidates

    private static func isDigits(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber } }

    /// "123 456": two groups of three with nothing but a space between, and no third group beside them.
    private static func isSplitPair(_ tokens: [Token], at i: Int) -> Bool {
        guard i >= 0, i + 1 < tokens.count else { return false }
        let a = tokens[i], b = tokens[i + 1]
        guard a.line == b.line, a.tail.isEmpty, b.lead.isEmpty, a.core.count == 3, b.core.count == 3,
              isDigits(a.core), isDigits(b.core) else { return false }
        if i > 0, isDigits(tokens[i - 1].core) { return false }
        if i + 2 < tokens.count, isDigits(tokens[i + 2].core) { return false }
        return true
    }

    private static func candidates(_ tokens: [Token]) -> [Candidate] {
        var found: [Candidate] = []
        for (i, t) in tokens.enumerated() {
            if isSplitPair(tokens, at: i) {
                found.append(Candidate(code: t.core + tokens[i + 1].core, first: i, last: i + 1, digitsOnly: true))
                continue
            }
            if i > 0, isSplitPair(tokens, at: i - 1) { continue }
            let parts = t.core.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            var digits: String?
            if isDigits(t.core), (4...8).contains(t.core.count) { digits = t.core }
            // "123-456"
            if parts.count == 2, parts.allSatisfy({ isDigits($0) && $0.count == 3 }) { digits = parts.joined() }
            // "G-123456": one capital, then the code
            if parts.count == 2, parts[0].count == 1, parts[0].first!.isUppercase,
               isDigits(parts[1]), (4...8).contains(parts[1].count) { digits = parts[1] }
            if let digits {
                found.append(Candidate(code: digits, first: i, last: i, digitsOnly: true))
            } else if isLetterCode(t.core) {
                found.append(Candidate(code: t.core, first: i, last: i, digitsOnly: false))
            }
        }
        return found
    }

    /// Codes with letters: "7KQ2XD" or an all-capitals "QWMZRTKA". Never a lowercase word or "100GB".
    static func isLetterCode(_ s: String) -> Bool {
        guard (4...10).contains(s.count), s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              s.contains(where: \.isUppercase) else { return false }
        if !s.contains(where: \.isNumber) { return s.count >= 6 && s.allSatisfy(\.isUppercase) }
        let afterNumber = s.drop(while: \.isNumber)
        let isQuantity = s.first!.isNumber && afterNumber.count <= 2 && afterNumber.allSatisfy(\.isLetter)
        return !isQuantity
    }

    // ----- vetoes

    private static func isSomethingElse(_ tokens: [Token], _ c: Candidate) -> Bool {
        let first = tokens[c.first], last = tokens[c.last]
        if first.lead.contains("#") || first.lead.contains("+") { return true }
        if (first.lead + last.tail).contains(where: { currencySigns.contains($0) }) { return true }
        let previous = c.first > 0 ? tokens[c.first - 1] : nil
        let next = c.last + 1 < tokens.count ? tokens[c.last + 1] : nil
        if let next, unitsAfter.contains(next.lower) { return true }
        // part of a phone or account number: another long group of digits right beside it
        for neighbour in [previous, next].compactMap({ $0 }) where neighbour.line == first.line {
            if neighbour.core.count >= 3, neighbour.core.allSatisfy({ $0.isNumber || $0 == "-" }) { return true }
        }
        var i = c.first - 1
        while i >= 0, fillers.contains(tokens[i].lower) { i -= 1 }
        if i >= 0, numberLabels.contains(tokens[i].lower) { return true }
        // the nearest "... code" or "... password" before it says what kind of number it is
        var j = c.first - 1
        while j >= max(0, c.first - 8), !tokens[j].core.contains(where: \.isNumber) {
            if isCodeNoun(tokens[j]) || tokens[j].lower == "password" { return isOtherKind(tokens, nounAt: j) }
            j -= 1
        }
        return false
    }

    // ----- scoring

    private static func evidence(_ tokens: [Token], _ c: Candidate, cues: [Int]) -> (String, Int)? {
        // "code is 123456", "passcode: 123456"
        var i = c.first - 1
        var sawColonOrIs = false
        while i >= 0, ["is", "es", ""].contains(tokens[i].lower) { sawColonOrIs = true; i -= 1 }
        if i >= 0, isCodeNoun(tokens[i]), !isOtherKind(tokens, nounAt: i) {
            let colon = tokens[i].tail.contains(":") || tokens[c.first - 1].tail.contains(":")
                || tokens[c.first - 1].lead.contains(":")
            let allLetters = !c.code.contains(where: \.isNumber)
            if c.digitsOnly || (allLetters ? colon : colon || sawColonOrIs) { return ("after-label", 100) }
        }
        // "123456 is your Example verification code"
        var j = c.last + 1
        if j + 1 < tokens.count, tokens[j].lower == "is", ["your", "the", "my"].contains(tokens[j + 1].lower), c.digitsOnly {
            for k in (j + 2)..<min(tokens.count, j + 8) where isCodeNoun(tokens[k]) {
                return isOtherKind(tokens, nounAt: k) ? nil : ("before-label", 90)
            }
        }
        // a bare number in a message that is plainly about a code; years do not count
        guard c.digitsOnly, !(c.code.count == 4 && (c.code.hasPrefix("19") || c.code.hasPrefix("20"))) else { return nil }
        j = cues.map { min(abs($0 - c.first), abs($0 - c.last)) }.min() ?? Int.max
        return j <= 25 ? ("near-cue", 50 - j) : nil
    }

    // ----- who the code is for

    static let notServices: Set<String> = ["your", "the", "this", "use", "enter", "my", "our", "a", "an", "hi", "hello",
        "subject", "do", "never", "new", "code", "password", "pin", "verification", "security", "login", "sign-in"]

    /// The service named in the message, or nil. Never the code itself: the name is logged.
    static func service(in text: String, code: String) -> String? {
        func usable(_ name: String) -> Bool {
            name.count >= 2 && name.count <= 30 && name.first!.isUppercase && !name.contains(code)
                && !name.contains(where: \.isNumber) && !notServices.contains(name.lowercased())
        }
        if let domain = domainBound(text)?.domain, !domain.contains(code) { return domain }
        var head = Substring(text)
        if head.hasPrefix("Subject: ") { head = head.dropFirst(9) }
        // "[Example] ..." and "Example: ..."
        if let open = head.first, "[【".contains(open), let close = head.firstIndex(where: { "]】".contains($0) }) {
            let name = String(head[head.index(after: head.startIndex)..<close])
            if usable(name) { return name }
        }
        if let colon = head.firstIndex(of: ":") {
            let words = head[..<colon].split(separator: " ")
            if (1...2).contains(words.count), words.allSatisfy({ usable(String($0)) }) { return words.joined(separator: " ") }
        }
        // "Your Example verification code": the word before the noun and its qualifiers
        let tokens = tokenize(text)
        for (i, t) in tokens.enumerated() where isCodeNoun(t) {
            var j = i - 1
            while j >= 0, codeQualifiers.contains(tokens[j].lower) { j -= 1 }
            if j >= 0, tokens[j].tail.isEmpty, usable(tokens[j].core) { return tokens[j].core }
        }
        return nil
    }
}
