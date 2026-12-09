import Foundation
import Testing
@testable import LaunchGridCore

@Suite struct SearchTests {
    @Test func otherScriptsLigaturesAndSeparatorOnlyQueries() {
        #expect(Search.score("网易云音乐", query: "网音") != nil, "two characters are enough outside ASCII")
        #expect(Search.score("Google Chrome", query: "gc") != nil, "initials, not the subsequence")
        #expect(Search.score("Mail", query: "ml") == nil, "two ASCII letters still aren't a subsequence")
        #expect(Search.score("カメラ", query: "かめら") == 1000)
        // Half-width katakana's sound marks join their letter, as the full-width spelling has them.
        #expect(Search.score("ﾊﾟｽﾜｰﾄﾞ", query: "パスワード") == 1000)
        #expect(Search.score("パスワード", query: "ﾊﾟｽﾜｰﾄﾞ") == 1000)
        #expect(Search.score("ﾊﾞﾝﾄﾞ", query: "ばんど") == 1000)
        #expect(Search.normalize("ﾊﾟｽﾜｰﾄﾞ").unicodeScalars.elementsEqual("パスワード".unicodeScalars))
        #expect(Search.score("Æther", query: "aeth") != nil)
        #expect(Search.score("Wi-Fi Explorer", query: "-") == nil)
        #expect(Search.score("Wi-Fi Explorer", query: " - ") == nil)
        #expect(Search.score("Почта", query: "пт") == nil, "two Cyrillic letters aren't a subsequence either")
        #expect(Search.score("Почта", query: "пчт") != nil)
    }

    @Test func aConsonantTypedBeforeItsVowelSignStillMatches() {
        // In Devanagari and Thai, a consonant and its vowel or tone mark are one character.
        #expect(Search.score("किताब", query: "क") != nil)
        #expect(Search.score("किताब", query: "कि") != nil)
        #expect(Search.score("किताब", query: "कित") != nil)
        #expect(Search.score("กินข้าว", query: "ก") != nil)
        #expect(Search.score("กินข้าว", query: "ข") != nil, "inside the name, as a substring")
        #expect(Search.score("กินข้าว", query: "กินข") != nil)
        #expect(Search.score("Hindi किताब", query: "क")! > 650, "a word start")
        #expect(Search.score("Mail", query: "mai") == 900 - 4, "Latin as before")
    }

    @Test func devanagariWordsRunTogetherAndInitialsMatchAsLatinOnesDo() {
        // Words run together: "शब" starts "शब्द", whose last character is the cluster "ब्द".
        #expect(Search.score("Hindi Shabd", query: "hindish")! >= 750)
        #expect(Search.score("हिंदी शब्द", query: "हिंदीशब")! >= 750)
        // Initials: each word's first letter, without its vowel signs.
        #expect(Search.score("Visual Studio", query: "vs") == 600)
        #expect(Search.score("हिंदी शब्द", query: "हश") == 600)
        #expect(Search.score("हिंदी शब्द नया", query: "हश न") == 600, "initials among query words")
        #expect(Search.acronym(of: "Visual Studio Code") == "vsc", "Latin as before")
        #expect(Search.score("카카오 톡", query: "카톡") == 600, "a Hangul syllable stays whole")
        #expect(Search.score("\u{110F}\u{1161}\u{110F}\u{1161}\u{110B}\u{1169} \u{1110}\u{1169}\u{11A8}", query: "카톡") == 600,
                "decomposed, as from an HFS+ disk")
    }

    @Test func halfWidthKatakanaNeedsTwoCharactersAsFullWidthDoes() {
        #expect(Search.score("カメラ", query: "カラ") != nil)
        #expect(Search.score("カメラ", query: "ｶﾗ") == Search.score("カメラ", query: "カラ"))
    }

    @Test func koreanNamesAreFoundByTheirFirstConsonants() {
        #expect(Search.score("한글", query: "ㅎㄱ") == 600)
        #expect(Search.score("카카오톡", query: "ㅋㅋ") == 600)
        #expect(Search.score("카카오톡", query: "ㅋㅋㅇㅌ") == 600)
        #expect(Search.score("네이버 지도", query: "ㅈㄷ") == 600, "a later word")
        #expect(Search.score("한글", query: "ㅎ")! > 600, "a prefix of the letters as typed is better")
        #expect(Search.score("카카오톡", query: "ㄱㄴ") == nil)
        #expect(Search.score("Keynote", query: "ㅋ") == nil)
    }

    @Test func initialsSkipCapitalsInsideEarlierWordsAndApostrophes() {
        #expect(Search.score("QuickTime Player", query: "qp") == 600)
        #expect(Search.score("QuickTime Player", query: "qtp") == 600, "the humps still count")
        #expect(Search.score("iPhone Mirroring", query: "im") == 600)
        #expect(Search.score("Don't Sleep", query: "ds") == 600)
        #expect(Search.score("Don’t Sleep", query: "ds") == 600, "a curly apostrophe too")
        // The letter after an apostrophe doesn't start a word: "t" isn't a word of "Don't".
        #expect(Search.score("Don't Sleep", query: "t")! < Search.score("Notes", query: "t")!)
        #expect(Search.score("Don’t Sleep", query: "t sl")! < 600)
        #expect(Search.score("Don't Sleep", query: "sl") == 700 - 11)
        #expect(Search.score("Visual Studio Code", query: "vsc") == 600)
    }

    @Test func oneHangulSyllableIsNotEnoughForAFuzzyMatch() {
        #expect(Search.score("학습 노트", query: "한") == nil)
        #expect(Search.score("카카오톡", query: "칵") == nil)
        #expect(Search.score("카카오톡", query: "카톡") == nil, "two syllables are two letters, as in Latin")
        #expect(Search.score("카카오톡", query: "카오톡") != nil)
    }

    @Test func aHangulSyllableStillBeingTypedMatches() {
        #expect(Search.score("한글", query: "하") != nil)
        #expect(Search.score("한글", query: "한ㄱ") != nil)
        #expect(Search.score("한글", query: "한글") == 1000)
        #expect(Search.score("카카오톡", query: "톡") != nil)
        #expect(Search.score("카카오톡", query: "하") == nil)
    }

    @Test func aCompoundLetterStillBeingTypedMatches() {
        // Each is one keystroke short of the name's first syllable.
        #expect(Search.score("과자", query: "고") != nil)
        #expect(Search.score("왜곡", query: "오") != nil)
        #expect(Search.score("닭갈비", query: "달") != nil)
        #expect(Search.score("앉다", query: "안") != nil)
        // A final consonant waiting to become the next syllable's first: 갈 + ㅂ is 갋 until ㅣ.
        #expect(Search.score("갈비", query: "갋") != nil)
        #expect(Search.score("과자", query: "과자") == 1000)
        #expect(Search.score("고양이", query: "과") == nil)
    }

    @Test func aLongNameStaysInItsTier() {
        // A true prefix comes before one that only skips a separator, however long the name.
        let long = "Abc" + String(repeating: "x", count: 60)
        #expect(Search.score(long, query: "abc")! > Search.score("Ab-c", query: "abc")!)
        #expect(Search.score("Ab-c " + String(repeating: "y", count: 60), query: "abc")! > Search.score("Xyz Abc", query: "abc")!)
    }

    @Test func aHangulNameInDecomposedFormMatches() {
        let decomposed = "한글".decomposedStringWithCanonicalMapping
        #expect(decomposed.unicodeScalars.count > 2)
        #expect(Search.score(decomposed, query: "한") != nil)
        #expect(Search.score(decomposed, query: "하") != nil)
        #expect(Search.score(decomposed, query: "한글") == 1000)
    }

    @Test func initialsAndWordsTogether() {
        let code = app("Visual Studio Code")
        #expect(Search.score(code.name, query: "vs code") == 600, "as initials, not a fuzzy match")
        #expect(Search.score(code.name, query: "visual sc") == 600)
        #expect(Search.score(code.name, query: "vs") == 600)
        #expect(Search.score(code.name, query: "code vs") == nil || Search.score(code.name, query: "code vs")! < 600, "in order")
        #expect(Search.score("Final Cut Pro", query: "fc pro") == 600)
    }

    @Test func ranking() {
        let apps = ["Notes", "Keynote", "Notion", "Sonoma Notes", "Final Cut Pro", "GarageBand"].map { app($0) }
        let no = Search.results(in: apps, query: "no").map(\.name)
        #expect(no == ["Notes", "Notion", "Sonoma Notes", "Keynote"])
        #expect(Search.results(in: apps, query: "fcp").map(\.name) == ["Final Cut Pro"])
        #expect(Search.results(in: apps, query: "gb").map(\.name) == ["GarageBand"])
        #expect(Search.results(in: apps, query: "grbd").map(\.name) == ["GarageBand"])
        #expect(Search.results(in: apps, query: "zzz").isEmpty)
        #expect(Search.acronym(of: "PDFExpert") == "pe", "a hump after a run of capitals")
        #expect(Search.acronym(of: "Visual Studio Code") == "vsc")
        #expect(Search.acronym(of: "GarageBand") == "gb")
        #expect(Search.acronym(of: "iMovie") == "im")
        #expect(Search.acronym(of: "VLC") == "v")
    }

    @Test func wordStartBeatsInitialsForLongNames() {
        let long = app("Some Very Long Application Name That Goes On And On And On Pro")
        let initials = app("Photo Raw Organizer")
        #expect(Search.results(in: [initials, long], query: "pro").map(\.name) == [long.name, initials.name])
        for n in [1, 20, 50, 51, 99, 150] {
            let name = String(repeating: "x", count: n)
            let word = Search.score(name + " Pro", query: "pro")!
            #expect(Search.score("pro" + name, query: "pro")! > word)
            #expect(word > Search.score("Photo Raw Organizer", query: "pro")!)
            #expect(Search.score("Photo Raw Organizer", query: "pro")! > Search.score("x" + name + "pro", query: "pro")!)
            #expect(Search.score("x" + name + "pro", query: "pro")! > Search.score("p" + name + "ro", query: "pro")!)
        }
    }

    @Test func separatorsDontCountTowardsAPrefix() {
        let apps = ["WiFiman", "Kiwifier", "Wi-Fi Explorer", "Visual Studio Code"].map { app($0) }
        #expect(Search.results(in: apps, query: "wifi").map(\.name) == ["WiFiman", "Wi-Fi Explorer", "Kiwifier"])
        #expect(Search.results(in: apps, query: "visual-").map(\.name) == ["Visual Studio Code"])
        #expect(Search.results(in: apps, query: "code.").map(\.name) == ["Visual Studio Code"])
        #expect(Search.results(in: apps, query: "wi fi").map(\.name) == ["WiFiman", "Wi-Fi Explorer"])
    }

    @Test func aNameWithTheSymbolsTypedComesFirst() {
        let apps = ["C++ Builder Studio", "Clock", "Chess", "Calendar", "F# Interactive", "Finder"].map { app($0) }
        #expect(Search.results(in: apps, query: "c++").first?.name == "C++ Builder Studio")
        #expect(Search.results(in: apps, query: "f#").first?.name == "F# Interactive")
    }

    @Test func manyLikeWordsDontTakeLong() {
        let name = Array(repeating: "alpha", count: 10).joined(separator: " ")
        let start = ContinuousClock.now
        #expect(Search.score(name, query: String(repeating: "a ", count: 11)) == nil)
        #expect(Search.score(name, query: String(repeating: "a ", count: 10)) != nil)
        #expect(Search.score(name + " beta", query: String(repeating: "al ", count: 10) + "zz") == nil)
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func aWordStartingAtACapitalInsideANameIsAWordStart() {
        #expect(Search.humpWords(of: "TextEdit") == ["edit"])
        #expect(Search.humpWords(of: "PDFExpert") == ["expert"])
        let apps = ["TextEdit", "Script Editor", "Keynote", "OneNote"].map { app($0) }
        #expect(Search.results(in: apps, query: "edit").map(\.name) == ["Script Editor", "TextEdit"])
        #expect(Search.results(in: apps, query: "note").first?.name == "OneNote", "a word start before a substring")
        #expect(Search.score("Some Long Name With Notes In It", query: "notes")! > Search.score("OneNotes", query: "notes")!,
                "one after a separator still comes first")
    }

    @Test func aNamesWordsTypedRunTogetherAreNearlyAPrefix() {
        #expect(Search.score("App Store", query: "appstore")! > 750)
        #expect(Search.score("App Store", query: "appst")! > 750)
        #expect(Search.score("App Store", query: "appstore")! < Search.score("App Store", query: "app store")!)
        #expect(Search.score("Visual Studio Code", query: "visualstudioc") == nil || Search.score("Visual Studio Code", query: "visualstudioc")! < 750,
                "one letter of the next word isn't enough")
        #expect(Search.score("Visual Studio Code", query: "visualstudioco")! > 750)
    }

    @Test func aPrefixDoesNotRunAcrossASpaceInTheName() {
        #expect(Search.score("App Store", query: "apps").map { $0 < 500 } ?? true)
        #expect(Search.score("Visual Studio Code", query: "visuals").map { $0 < 500 } ?? true)
        #expect(Search.score("Visual  Studio Code", query: "visual studio")! > 800, "runs of spaces count as one")
        let apps = ["Notes", "Note Station", "Notes Manager Pro"].map { app($0) }
        #expect(Search.results(in: apps, query: "notes").map(\.name) == ["Notes", "Notes Manager Pro", "Note Station"])
    }

    @Test func eachQueryWordStartsADifferentWord() {
        let apps = ["Microsoft Word", "Word Counter"].map { app($0) }
        #expect(Search.results(in: apps, query: "word word").isEmpty)
        #expect(Search.results(in: apps, query: "word co").map(\.name) == ["Word Counter"])
    }

    @Test func queryWordsMatchInAnyOrder() {
        let apps = ["Microsoft Word", "Microsoft Excel", "Wordle", "Visual Studio Code"].map { app($0) }
        #expect(Search.results(in: apps, query: "word micro").map(\.name) == ["Microsoft Word"])
        #expect(Search.results(in: apps, query: "code  visual").map(\.name) == ["Visual Studio Code"])
        #expect(Search.score("Microsoft Word", query: "word micro") == Search.score("Microsoft Word", query: "wor"),
                "ranked in the word-start tier")
        #expect(Search.score("Microsoft Word", query: "word zzz") == nil)
        #expect(Search.score("Microsoft Word", query: "ord micro") == nil, "each word must start a word")
    }

    @Test func diacriticInsensitiveAndRenames() {
        var a = app("Café")
        a.displayName = "Coffee"
        #expect(Search.results(in: [a], query: "cafe").count == 1)
        #expect(Search.results(in: [a], query: "coff").count == 1)
    }
}

@Suite struct EmptiedPagesTests {
    @Test func removesOnlyPagesEmptiedByTheChange() {
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A"))]), Page(), Page(items: [.app(app("B"))])])
        let b = g.pages[2].items[0].id
        g.removingEmptiedPages { $0.move([b], toPage: 0, at: 1) }
        #expect(g.pages.count == 2) // the user-made empty page survives
        #expect(titles(g.pages[0]) == ["A", "B"])
    }
}
