import Testing
@testable import MisakiSwift

let texts: [(originalText: String, britishPhonetization: String, americanPhoneitization: String)] = [
  ("[Misaki](/misˈɑki/) is a G2P engine designed for [Kokoro](/kˈOkəɹO/) models.",
   "misˈɑki ɪz ɐ ʤˈiːtəpˈiː ˈɛnʤɪn dɪzˈInd fɔː kˈOkəɹO mˈɒdᵊlz.",
   "misˈɑki ɪz ɐ ʤˈitəpˈi ˈɛnʤən dəzˈInd fɔɹ kˈOkəɹO mˈɑdᵊlz."),
  ("“To James Mortimer, M.R.C.S., from his friends of the C.C.H.,” was engraved upon it, with the date “1884.”",
   "“tə ʤˈAmz mˈɔːtɪmə, ˌɛmˌɑːsˌiːˈɛs, fɹɒm hɪz fɹˈɛndz ɒv ðə sˌiːsˌiːˈAʧ,” wɒz ɪnɡɹˈAvd əpˈɒn ɪt, wɪð ðə dˈAt “ˌAtˈiːn ˈAti fˈɔː.”",
   "“tə ʤˈAmz mˈɔɹTəməɹ, ˌɛmˌɑɹsˌiˈɛs, fɹʌm hɪz fɹˈɛndz ʌv ðə sˌisˌiˈAʧ,” wʌz ɪnɡɹˈAvd əpˈɑn ɪt, wɪð ðə dˈAt “ˌAtˈin ˈATi fˈɔɹ.”")
]

@Test func testStrings_BritishPhonetization() async throws {
  let englishG2P = EnglishG2P(british: true)
  
  for pair in texts {
    #expect(englishG2P.phonemize(text: pair.0).0 == pair.1)
  }
}

@Test func testStrings_AmericanPhonetization() async throws {
  let englishG2P = EnglishG2P(british: false)

  for pair in texts {
    #expect(englishG2P.phonemize(text: pair.0).0 == pair.2)
  }
}

// Retokenize Currency Index Fix Tests
@Test func testRetokenize_CurrencyWithFollowingTokens() async throws {
  let englishG2P = EnglishG2P(british: true)
  let (result, _) = englishG2P.phonemize(text: "$50 is the price for this item")
  #expect(!result.isEmpty)
  #expect(result.contains("dˈɒlə"))  // "dollar" phoneme should be present
}

// Currency appearing mid-sentence with multiple tokens before and after
@Test func testRetokenize_CurrencyInMiddleOfSentence() async throws {
  let englishG2P = EnglishG2P(british: false)
  let (result, _) = englishG2P.phonemize(text: "The total cost was $100 and we paid it yesterday")
  #expect(!result.isEmpty)
  #expect(result.contains("dˈɑləɹz"))  // American "dollar" phoneme
}

// Multiple currency symbols trigger the currency code path multiple times
@Test func testRetokenize_MultipleCurrenciesInText() async throws {
  let englishG2P = EnglishG2P(british: true)
  let (result, _) = englishG2P.phonemize(text: "I exchanged $200 for €150 at the bank today")
  #expect(!result.isEmpty)
  #expect(result.contains("dˈɒlə"))    // "dollar" phoneme
  #expect(result.contains("jˈʊəɹQz"))  // "euro" phoneme
}

@Test func testUnknownNamesUseTheBundledDialectOnCPU() {
  for (british, expected) in [
    (false, ["klˈɔɹəvˌin", "kwˌɪzOmˈɛlvəɹə"]),
    (true, ["klˈɔːɹəviːn", "kwˌɪzQmɛlvˈɛːɹə"])
  ] {
    let processor = EnglishG2P(british: british)
    for (name, phonemes) in zip(["Kloravine", "Quyzzomelvera"], expected) {
      let (actual, tokens) = processor.phonemize(text: name)
      #expect(actual == phonemes)
      let rating = tokens.first?._.rating
      #expect(rating == 1)
    }
  }
}

@Test func testExplicitPhonemesAfterUnicode() {
  let processor = EnglishG2P()
  let (_, tokens) = processor.phonemize(text: "🪴 cafe\u{0301} [a](/ˈA/) cat")
  let custom = tokens.first { $0.text == "a" }
  #expect(custom?.phonemes == "ˈA")
  let rating = custom?._.rating
  #expect(rating == 5)
}

@Test func testLongUnknownWordFitsLearnedPositions() {
  let name = String(repeating: "kloravine", count: 20)
  let (_, tokens) = EnglishG2P().phonemize(text: name)
  #expect(tokens.first?.text == name)
  let rating = tokens.first?._.rating
  #expect(rating == 1)
  #expect(tokens.first?.phonemes?.isEmpty == false)
}

// Decimal Parsing Tests
//
// A written decimal must be parsed as base-10 text. Double("1971.13") is a
// binary approximation equal to 1971.130000000000512, and toDecimal reads
// every fractional digit it is given, so routing the text through Double made
// the voice say "point one three zero zero zero zero zero zero zero zero zero
// zero five one two".
@Test func testDecimal_FractionalDigitsAreReadAsWritten() async throws {
  let englishG2P = EnglishG2P(british: false)
  let (result, _) = englishG2P.phonemize(text: "The dose is 1971.13 mg")
  #expect(!result.isEmpty)
  // "zero" is zˈɪɹO. 1971.13 has no zero in it; the binary expansion had ten.
  #expect(!result.contains("zˈɪɹO"))
}

@Test func testDecimal_ZerosThatAreActuallyWrittenAreStillRead() async throws {
  let englishG2P = EnglishG2P(british: false)
  let (result, _) = englishG2P.phonemize(text: "100.001")
  #expect(result.contains("pYnt"))
  // Two written zeros, and exactly two.
  #expect(result.components(separatedBy: "zˈɪɹO").count - 1 == 2)
}

// A short decimal is not an initialism. Without the `isalpha` guard on the
// initialism branch of `getSpecialCase`, "2.8" and "4.99" are routed to getNNP,
// which returns empty phonemes for digits, and the number is dropped from the
// utterance. "3.141" always escaped, because a part of three or more characters
// fails the initialism length test — which is why this only ever showed up on
// short decimals and looked like a currency bug.
@Test func testDecimals_ShortDecimalIsNotAnInitialism() async throws {
  let englishG2P = EnglishG2P(british: false)

  for text in ["2.8", "4.99", "$0.99", "$19.99", "It costs $4.50 today"] {
    #expect(!englishG2P.phonemize(text: text).0.isEmpty, "\(text) produced no phonemes")
  }
}

@Test func testDecimals_InitialismsStillSpelled() async throws {
  let englishG2P = EnglishG2P(british: false)

  // The guard must not break real initialisms, which are letters joined by dots.
  #expect(!englishG2P.phonemize(text: "U.S.A.").0.isEmpty)
  #expect(!englishG2P.phonemize(text: "M.R.C.S.").0.isEmpty)
}

// Numbers 21–29 keep "twenty" (the tens word was missing from the lookup used for 21–99)
@Test func testNum2Word_TwentyToTwentyNine() async throws {
  let num2Word = EnglishNum2Word()
  #expect(num2Word.convert(25) == "twenty-five")
  #expect(num2Word.convert(21) == "twenty-one")
  #expect(num2Word.convert(29) == "twenty-nine")
  #expect(num2Word.convert(121) == "one hundred and twenty-one")
  #expect(num2Word.convert(1925, to: .year) == "nineteen twenty-five")
  #expect(num2Word.convert(2025, to: .year) == "twenty twenty-five")
}
