//
//  CatalogPluralizationTests.swift
//  Lutheran RadioTests
//
//  Protects String Catalog `variations.plural` on count keys. The catalog cannot
//  inflect if the call site uses `String(format: String(localized:), n)` — that
//  localizes first (always `other`) and only then substitutes the number
//  ("1 minutes remaining"). Production uses String(localized:defaultValue:)
//  interpolation so Foundation can select the CLDR category.
//
//  Coverage is both catalog structure and compiled runtime for every language
//  this gate lists (68 codes, including Catalan), not a 10-locale subset. A missing or
//  wrong Slovak `few` string, a dropped Northern Sami `two`, or a missing
//  Latvian `zero` must fail CI. Integer-unreachable `many` (cs, sk, lt) and
//  decimal-only `other` (be, pl, ru, uk) are catalog-gated; integer probes skip them.
//
//  - SeeAlso: `Localizable.xcstrings` (`%lld languages`,
//    `sleep_timer_accessibility_remaining`, `accessibility_value_volume`,
//    `volume_set_to`), `PlayerViewModel.sleepTimerAccessibilityValue`,
//    `SystemVolume.accessibilityValueText(for:)`, README.md Localizations.
//
//  Created by Jari Lammi on 13.8.2026.
//

import XCTest
@testable import Lutheran_Radio

final class CatalogPluralizationTests: XCTestCase {

    /// App bundle that contains the compiled `*.lproj` catalogs.
    ///
    /// Two axes must both match the language under test:
    /// - `bundle` — which `*.lproj` table is loaded (preferred localizations).
    /// - `locale` — which CLDR plural rules pick `zero`/`one`/`two`/`few`/`many`/`other`.
    /// A Finnish simulator with only `locale: "pl"` still loads Finnish strings;
    /// a Polish `.lproj` without `locale: "pl"` still applies Finnish one/other rules.
    private let appBundle = Bundle(for: PlayerViewModel.self)

    /// UI catalog languages this plural gate checks (68 codes, including `ca`).
    /// Playback catalog remains the five radio streams.
    private let supportedLanguages: [String] = [
        "af", "am", "be", "bem", "bg", "bn", "ca", "cs", "da", "de", "el", "en", "es", "et", "fi", "fit",
        "fo", "fr", "gag", "ha", "haw", "hi", "hr", "hu", "id", "is", "it", "ja", "kl", "ko", "lt",
        "lv", "mg", "mk", "ms", "nb", "ng", "nl", "nn", "ny", "om", "or", "pl", "pt", "pt-BR", "ro", "ru",
        "se", "smn", "sms", "sk", "sl", "sq", "sr", "sv", "sw", "ta", "te", "th", "ti", "to", "tr", "uk", "vi", "yo", "zu",
        "zh-Hans", "zh-Hant",
    ]

    private let pluralKeys: [String] = [
        "%lld languages",
        "sleep_timer_accessibility_remaining",
        "accessibility_value_volume",
        "volume_set_to",
    ]

    /// CLDR cardinal categories the String Catalog must ship per locale.
    ///
    /// AGENT NOTE: Single source of truth for which slots CI requires — do not
    /// derive this from the current catalog, or a deleted Slovak `few` would
    /// still pass. Integer-unreachable `many` (cs, sk, lt) and decimal-only
    /// `other` (be, pl, ru, uk) stay in this map because Xcode still compiles them.
    /// - SeeAlso: README.md Localizations, `Localizable.xcstrings` variations.plural.
    private let requiredCatalogCategories: [String: Set<String>] = [
        "af": ["one", "other"],
        "am": ["one", "other"],
        "be": ["one", "few", "many", "other"],
        "bem": ["one", "other"],
        "bg": ["one", "other"],
        "bn": ["one", "other"],
        "ca": ["one", "other"],
        "cs": ["one", "few", "many", "other"],
        "da": ["one", "other"],
        "de": ["one", "other"],
        "el": ["one", "other"],
        "en": ["one", "other"],
        "es": ["one", "other"],
        "et": ["one", "other"],
        "fi": ["one", "other"],
        "fit": ["one", "other"],
        "fo": ["one", "other"],
        "fr": ["one", "other"],
        "gag": ["one", "other"],
        "ha": ["one", "other"],
        "haw": ["one", "other"],
        "hi": ["one", "other"],
        "hr": ["one", "few", "other"],
        "hu": ["one", "other"],
        "id": ["other"],
        "is": ["one", "other"],
        "it": ["one", "other"],
        "ja": ["other"],
        "kl": ["one", "other"],
        "ko": ["other"],
        "lt": ["one", "few", "many", "other"],
        "lv": ["zero", "one", "other"],
        "mg": ["one", "other"],
        "mk": ["one", "other"],
        "ms": ["other"],
        "nb": ["one", "other"],
        "ng": ["other"],
        "nl": ["one", "other"],
        "nn": ["one", "other"],
        "ny": ["one", "other"],
        "om": ["one", "other"],
        "or": ["one", "other"],
        "pl": ["one", "few", "many", "other"],
        "pt": ["one", "other"],
        "pt-BR": ["one", "other"],
        "ro": ["one", "few", "other"],
        "ru": ["one", "few", "many", "other"],
        "se": ["one", "two", "other"],
        "smn": ["one", "two", "other"],
        "sms": ["one", "two", "other"],
        "sk": ["one", "few", "many", "other"],
        "sl": ["one", "two", "few", "other"],
        "sq": ["one", "other"],
        "sr": ["one", "few", "other"],
        "sv": ["one", "other"],
        "sw": ["one", "other"],
        "ta": ["one", "other"],
        "te": ["one", "other"],
        "th": ["other"],
        "ti": ["one", "other"],
        "to": ["other"],
        "tr": ["one", "other"],
        "uk": ["one", "few", "many", "other"],
        "vi": ["other"],
        "yo": ["other"],
        "zu": ["one", "other"],
        "zh-Hans": ["other"],
        "zh-Hant": ["other"],
    ]

    /// Locales whose CLDR `many` is decimals only — runtime `%lld` probes cannot hit it.
    private let decimalOnlyManyLocales: Set<String> = ["cs", "lt", "sk"]

    /// Locales whose CLDR `other` is decimals only — integer `5` is `many`.
    /// Belarusian matches Russian: 11 is `many`, not `one`.
    private let decimalOnlyOtherLocales: Set<String> = ["be", "pl", "ru", "uk"]

    // MARK: - Source catalog (authoritative for translator completeness)

    /// Every count key ships every UI language and the CLDR slots that locale needs.
    ///
    /// Why this is required: compiled stringsdict falls back to `other` when `few`
    /// is absent. For keys where `few` and `other` happen to share wording (Croatian
    /// volume `%lld posto`), only this structural gate fails a missing slot.
    func testPluralKeysCoverEveryLanguageAndRequiredCLDRCategory() throws {
        XCTAssertEqual(
            Set(requiredCatalogCategories.keys),
            Set(supportedLanguages),
            "requiredCatalogCategories must list exactly the 68 plural-gate languages"
        )

        let catalog = try loadLocalizableCatalog()
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])

        for key in pluralKeys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "Missing plural key \(key)")
            let localizations = try XCTUnwrap(
                entry["localizations"] as? [String: Any],
                "Missing localizations for \(key)"
            )
            let missingLanguages = Set(supportedLanguages).subtracting(localizations.keys)
            XCTAssertTrue(
                missingLanguages.isEmpty,
                "\(key) is missing languages: \(missingLanguages.sorted())"
            )

            for language in supportedLanguages {
                let localization = try XCTUnwrap(
                    localizations[language] as? [String: Any],
                    "\(key) missing \(language)"
                )
                let variations = try XCTUnwrap(
                    localization["variations"] as? [String: Any],
                    "\(key) \(language) is not a variations.plural entry"
                )
                let plural = try XCTUnwrap(
                    variations["plural"] as? [String: Any],
                    "\(key) \(language) is missing variations.plural"
                )
                let required = try XCTUnwrap(
                    requiredCatalogCategories[language],
                    "No required categories for \(language)"
                )
                XCTAssertEqual(
                    Set(plural.keys),
                    required,
                    "\(key) \(language) CLDR categories \(Set(plural.keys).sorted()) != required \(required.sorted())"
                )
                for category in required {
                    let slot = try XCTUnwrap(
                        plural[category] as? [String: Any],
                        "\(key) \(language) missing \(category)"
                    )
                    let unit = try XCTUnwrap(slot["stringUnit"] as? [String: Any])
                    let value = try XCTUnwrap(unit["value"] as? String)
                    XCTAssertFalse(
                        value.isEmpty,
                        "\(key) \(language) \(category) is empty"
                    )
                    XCTAssertTrue(
                        value.contains("%lld"),
                        "\(key) \(language) \(category) dropped the integer placeholder: \(value)"
                    )
                    // stringsdict is a format string: a literal `%` (Northern Sami
                    // illative "%-ii") must be `%%` or Foundation consumes it as a
                    // specifier (`%-i`).
                    let withoutIntegerPlaceholder = value.replacingOccurrences(of: "%lld", with: "")
                    var index = withoutIntegerPlaceholder.startIndex
                    while index < withoutIntegerPlaceholder.endIndex {
                        if withoutIntegerPlaceholder[index] == "%" {
                            let next = withoutIntegerPlaceholder.index(after: index)
                            XCTAssertTrue(
                                next < withoutIntegerPlaceholder.endIndex
                                    && withoutIntegerPlaceholder[next] == "%",
                                "\(key) \(language) \(category) has an unescaped %: \(value)"
                            )
                            if next < withoutIntegerPlaceholder.endIndex {
                                index = withoutIntegerPlaceholder.index(after: next)
                                continue
                            }
                        }
                        index = withoutIntegerPlaceholder.index(after: index)
                    }
                }
            }
        }
    }

    // MARK: - Compiled runtime (Foundation CLDR selection + golden strings)

    /// Sleep-timer VoiceOver values inflect for every UI language, including
    /// Slovak `few`, Northern Sami `two`, and Latvian `zero`.
    func testSleepTimerPluralizesEverySupportedLocale() {
        assertCases(sleepTimerCases, format: minutesRemaining)
    }

    /// Siri / Shortcuts language-count strings inflect for every UI language.
    func testLanguageCountPluralizesEverySupportedLocale() {
        assertCases(languageCountCases, format: languageCount)
    }

    /// Volume VoiceOver values inflect for every UI language.
    func testVolumePercentPluralizesEverySupportedLocale() {
        assertCases(volumePercentCases, format: volumePercent)
    }

    /// Volume-set confirmation strings inflect for every UI language.
    func testVolumeSetToPluralizesEverySupportedLocale() {
        assertCases(volumeSetToCases, format: volumeSetTo)
    }

    /// Runtime tables must execute every UI language and every integer-reachable
    /// CLDR slot. Prevents shrinking coverage back to a 10-locale subset.
    func testRuntimeProbesCoverEveryLocaleAndIntegerReachableCategory() {
        let tables: [(String, [PluralCase])] = [
            ("sleep_timer_accessibility_remaining", sleepTimerCases),
            ("%lld languages", languageCountCases),
            ("accessibility_value_volume", volumePercentCases),
            ("volume_set_to", volumeSetToCases),
        ]
        for (key, cases) in tables {
            let locales = Set(cases.map(\.locale))
            XCTAssertEqual(
                locales,
                Set(supportedLanguages),
                "\(key) runtime table skipped languages: \(Set(supportedLanguages).subtracting(locales).sorted())"
            )
            for language in supportedLanguages {
                let required = requiredCatalogCategories[language] ?? []
                var expected = required
                if decimalOnlyManyLocales.contains(language) {
                    expected.remove("many")
                }
                if decimalOnlyOtherLocales.contains(language) {
                    expected.remove("other")
                }
                let probed = Set(cases.filter { $0.locale == language }.map(\.category))
                XCTAssertEqual(
                    probed,
                    expected,
                    "\(key) \(language) probes \(probed.sorted()) != integer-reachable \(expected.sorted())"
                )
            }
        }
    }

    // MARK: - View-model rounding still feeds the catalog

    @MainActor
    func testSleepTimerAccessibilityValueIsNilWhenInactive() {
        let vm = PlayerViewModel.makeMock(sleepTimerRemaining: nil)
        XCTAssertNil(vm.sleepTimerAccessibilityValue)
    }

    @MainActor
    func testSleepTimerAccessibilityValueRoundsUpToAtLeastOneMinute() {
        let vm = PlayerViewModel.makeMock(sleepTimerRemaining: 30)
        let value = vm.sleepTimerAccessibilityValue
        XCTAssertNotNil(value)
        XCTAssertTrue(value?.contains("1") == true, "30s remaining must surface 1 minute; got \(value ?? "nil")")
    }

    // MARK: - Production lookup shape (must stay interpolation)

    private func minutesRemaining(_ count: Int, locale: String) -> String {
        formatCount(
            key: "sleep_timer_accessibility_remaining",
            count: count,
            language: locale
        )
    }

    private func languageCount(_ count: Int, locale: String) -> String {
        formatCount(key: "%lld languages", count: count, language: locale)
    }

    private func volumePercent(_ count: Int, locale: String) -> String {
        formatCount(key: "accessibility_value_volume", count: count, language: locale)
    }

    private func volumeSetTo(_ count: Int, locale: String) -> String {
        formatCount(key: "volume_set_to", count: count, language: locale)
    }

    /// Loads the compiled stringsdict format (`%#@value@`) from `language.lproj`
    /// and applies that locale's CLDR plural rules.
    ///
    /// Production uses `String(localized:defaultValue:)` interpolation (see
    /// `PlayerViewModel.sleepTimerAccessibilityValue`). That API follows the
    /// process preferred language; tests cannot switch it per assertion, so they
    /// go through the compiled stringsdict with an explicit `Locale`.
    private func formatCount(key: String, count: Int, language: String) -> String {
        let format = localizationBundle(language: language)
            .localizedString(forKey: key, value: "", table: "Localizable")
        // SAFETY: format is the trusted stringsdict template from our catalog;
        // the argument is a single Int. Tests inherit SWIFT_STRICT_MEMORY_SAFETY.
        return unsafe String(
            format: format,
            locale: Locale(identifier: cldrLocaleIdentifier(for: language)),
            count
        )
    }

    /// ICU locale whose cardinal rules select slots in `language.lproj`.
    ///
    /// Meänkieli (`fit`) has no ICU plural table; `Locale(identifier: "fit")`
    /// treats every integer as `other` ("1 kieltä"). Finnish `one`/`other` is
    /// the grammar those translations were written for. The bundle is still
    /// `fit.lproj`.
    ///
    /// - SeeAlso: README.md Localizations (Tornedalen Finnish).
    private func cldrLocaleIdentifier(for language: String) -> String {
        language == "fit" ? "fi" : language
    }

    private func localizationBundle(language: String) -> Bundle {
        guard let path = appBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else {
            XCTFail("App bundle is missing \(language).lproj")
            return appBundle
        }
        return bundle
    }

    private func loadLocalizableCatalog() throws -> [String: Any] {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let catalogURL = testsDir
            .deletingLastPathComponent()
            .appendingPathComponent("Lutheran Radio/Localizable.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any], "Localizable.xcstrings is not a dictionary")
    }

    private func assertCases(
        _ cases: [PluralCase],
        format: (Int, String) -> String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for testCase in cases {
            let actual = format(testCase.count, testCase.locale)
            XCTAssertEqual(
                actual,
                testCase.expected,
                "\(testCase.locale) count \(testCase.count) (\(testCase.category)): got \(actual.debugDescription)",
                file: file,
                line: line
            )
        }
    }

    /// Golden strings are independent of parsing the catalog at assertion time
    /// so a wrong Slovak `few` (or a `two` copied onto Northern Sami `other`) fails.
    /// AGENT NOTE: A new UI language must append integer-reachable cases to all
    /// four tables. `testRuntimeProbesCoverEveryLocaleAndIntegerReachableCategory`
    /// is the completeness gate — listing the code in `supportedLanguages` alone
    /// is not enough. Yoruba (`yo`), Chinese Simplified (`zh-Hans`), Chinese
    /// Traditional (`zh-Hant`), Tongan (`to`), Japanese (`ja`), and Korean (`ko`)
    /// are `other` only, same slot as `id` and `ng`. Tongan, Japanese, and Korean
    /// have no `one`; the probe is count 2. The Tongan okina is U+02BB, and
    /// `pēseti` uses macron U+0113.
    /// Serbian (`sr`) follows Croatian: `one` is integers ending in 1 except 11,
    /// `few` is 2–4 except 12–14, and 5 and 11 are `other`. Belarusian (`be`)
    /// follows Russian, so 11 is `many` and fractional `other` is not probed.
    /// Macedonian (`mk`) `one` is integers ending in 1 except 11; 2 and 11 are `other`.
    /// Odia (`or`) `one` is exactly 1; 0, 2, and 11 are `other`. Counted nouns stay
    /// in the base form, so both slots share wording.
    /// Malay (`ms`), Vietnamese (`vi`), and Thai (`th`) are `other` only, same
    /// slot as `id` and `ko`. They have no `one`; the probe is count 2. Malay
    /// uses `minit`, `peratus`, and `Kelantangan`.
    /// Catalan (`ca`) `one` is exactly 1; 0, 2, and 11 are `other`.
    private struct PluralCase {
        let locale: String
        let count: Int
        let category: String
        let expected: String

        init(_ locale: String, _ count: Int, _ category: String, _ expected: String) {
            self.locale = locale
            self.count = count
            self.category = category
            self.expected = expected
        }
    }

    private let sleepTimerCases: [PluralCase] = [
        .init("af", 1, "one", "Nog 1 minuut"),
        .init("af", 2, "other", "Nog 2 minute"),
        .init("am", 1, "one", "1 ደቂቃ ቀርቷል"),
        .init("am", 2, "other", "2 ደቂቃዎች ቀርተዋል"),
        .init("be", 1, "one", "Засталася 1 хвіліна"),
        .init("be", 2, "few", "Засталіся 2 хвіліны"),
        .init("be", 5, "many", "Засталося 5 хвілін"),
        .init("be", 11, "many", "Засталося 11 хвілін"),
        .init("be", 21, "one", "Засталася 21 хвіліна"),
        .init("bem", 1, "one", "Mineti 1 yashele"),
        .init("bem", 2, "other", "Imineti 2 shashele"),
        .init("bg", 1, "one", "Остава 1 минута"),
        .init("bg", 2, "other", "Остават 2 минути"),
        .init("bn", 1, "one", "1 মিনিট বাকি"),
        .init("bn", 2, "other", "2 মিনিট বাকি"),
        .init("ca", 1, "one", "Resta 1 minut"),
        .init("ca", 2, "other", "Resten 2 minuts"),
        .init("cs", 1, "one", "Zbývá 1 minuta"),
        .init("cs", 3, "few", "Zbývají 3 minuty"),
        .init("cs", 5, "other", "Zbývá 5 minut"),
        .init("da", 1, "one", "1 minut tilbage"),
        .init("da", 2, "other", "2 minutter tilbage"),
        .init("de", 1, "one", "Noch 1 Minute"),
        .init("de", 2, "other", "Noch 2 Minuten"),
        .init("el", 1, "one", "Απομένει 1 λεπτό"),
        .init("el", 2, "other", "Απομένουν 2 λεπτά"),
        .init("en", 1, "one", "1 minute remaining"),
        .init("en", 2, "other", "2 minutes remaining"),
        .init("en", 12, "other", "12 minutes remaining"),
        .init("es", 1, "one", "Queda 1 minuto"),
        .init("es", 2, "other", "Quedan 2 minutos"),
        .init("et", 1, "one", "1 minut jäänud"),
        .init("et", 2, "other", "2 minutit jäänud"),
        .init("fi", 1, "one", "1 minuutti jäljellä"),
        .init("fi", 2, "other", "2 minuuttia jäljellä"),
        .init("fit", 1, "one", "1 minuutti jäljellä"),
        .init("fit", 2, "other", "2 minuuttia jäljellä"),
        .init("fo", 1, "one", "1 minuttur eftir"),
        .init("fo", 2, "other", "2 minuttir eftir"),
        .init("fr", 1, "one", "1 minute restante"),
        .init("fr", 2, "other", "2 minutes restantes"),
        .init("fr", 12, "other", "12 minutes restantes"),
        .init("gag", 1, "one", "1 minut kaldı"),
        .init("gag", 2, "other", "2 minut kaldı"),
        .init("ha", 1, "one", "minti 1 ya saura"),
        .init("ha", 2, "other", "mintuna 2 sun saura"),
        .init("haw", 1, "one", "1 minuke i koe"),
        .init("haw", 2, "other", "2 minuke i koe"),
        .init("hi", 1, "one", "1 मिनट शेष"),
        .init("hi", 2, "other", "2 मिनट शेष"),
        .init("hr", 1, "one", "Još 1 minuta"),
        .init("hr", 2, "few", "Još 2 minute"),
        .init("hr", 5, "other", "Još 5 minuta"),
        .init("hr", 21, "one", "Još 21 minuta"),
        .init("hu", 1, "one", "1 perc van hátra"),
        .init("hu", 2, "other", "2 perc van hátra"),
        .init("id", 2, "other", "2 menit tersisa"),
        .init("is", 1, "one", "1 mínúta eftir"),
        .init("is", 2, "other", "2 mínútur eftir"),
        .init("is", 21, "one", "21 mínúta eftir"),
        .init("it", 1, "one", "1 minuto rimanente"),
        .init("it", 2, "other", "2 minuti rimanenti"),
        .init("it", 12, "other", "12 minuti rimanenti"),
        .init("ja", 2, "other", "残り2分"),
        // Geminated participle.
        .init("kl", 1, "one", "1 minutsi sinneruttoq"),
        .init("kl", 2, "other", "2 minutit sinneruttut"),
        .init("ko", 2, "other", "2분 남음"),
        .init("lt", 1, "one", "Liko 1 minutė"),
        .init("lt", 2, "few", "Liko 2 minutės"),
        .init("lt", 10, "other", "Liko 10 minučių"),
        .init("lv", 0, "zero", "Atlicis 0 minūšu"),
        .init("lv", 1, "one", "Atlikusi 1 minūte"),
        .init("lv", 2, "other", "Atlikušas 2 minūtes"),
        .init("lv", 10, "zero", "Atlicis 10 minūšu"),
        .init("mg", 1, "one", "1 minitra sisa"),
        .init("mg", 2, "other", "2 minitra sisa"),
        .init("mk", 1, "one", "Преостанува 1 минута"),
        .init("mk", 2, "other", "Преостануваат 2 минути"),
        .init("mk", 11, "other", "Преостануваат 11 минути"),
        .init("mk", 21, "one", "Преостанува 21 минута"),
        .init("ms", 2, "other", "Berbaki 2 minit"),
        .init("nb", 1, "one", "1 minutt igjen"),
        .init("nb", 2, "other", "2 minutter igjen"),
        .init("ng", 2, "other", "2 oominute dha shala"),
        .init("nl", 1, "one", "Nog 1 minuut"),
        .init("nl", 2, "other", "Nog 2 minuten"),
        .init("nn", 1, "one", "1 minutt att"),
        .init("nn", 2, "other", "2 minutt att"),
        .init("ny", 1, "one", "Miniti 1 yatsala"),
        .init("ny", 2, "other", "Mamineti 2 atsala"),
        .init("om", 1, "one", "Daqiiqaan 1 hafe"),
        .init("om", 2, "other", "Daqiiqoonni 2 hafan"),
        .init("or", 1, "one", "1 ମିନିଟ୍ ବାକି"),
        .init("or", 2, "other", "2 ମିନିଟ୍ ବାକି"),
        .init("pl", 1, "one", "Pozostała 1 minuta"),
        .init("pl", 2, "few", "Pozostały 2 minuty"),
        .init("pl", 5, "many", "Pozostało 5 minut"),
        .init("pl", 22, "few", "Pozostały 22 minuty"),
        .init("pt", 1, "one", "1 minuto restante"),
        .init("pt", 2, "other", "2 minutos restantes"),
        .init("pt", 12, "other", "12 minutos restantes"),
        .init("pt-BR", 1, "one", "Falta 1 minuto"),
        .init("pt-BR", 2, "other", "Faltam 2 minutos"),
        .init("pt-BR", 12, "other", "Faltam 12 minutos"),
        .init("ro", 1, "one", "1 minut rămas"),
        .init("ro", 2, "few", "2 minute rămase"),
        .init("ro", 20, "other", "20 de minute rămase"),
        .init("ru", 1, "one", "Осталась 1 минута"),
        .init("ru", 2, "few", "Осталось 2 минуты"),
        .init("ru", 5, "many", "Осталось 5 минут"),
        .init("ru", 21, "one", "Осталась 21 минута"),
        .init("se", 1, "one", "1 minuhtta báhcán"),
        .init("se", 2, "two", "2 minuhta báhcán"),
        .init("se", 5, "other", "5 minuhtta báhcán"),
        .init("smn", 1, "one", "1 miinut páácá"),
        .init("smn", 2, "two", "2 miinut páácá"),
        .init("smn", 5, "other", "5 miinut páácá"),
        .init("sms", 1, "one", "1 minuutt pääcc"),
        .init("sms", 2, "two", "2 minuutt pääcc"),
        .init("sms", 5, "other", "5 minuutt pääcc"),
        .init("sk", 1, "one", "Zostáva 1 minúta"),
        .init("sk", 3, "few", "Zostávajú 3 minúty"),
        .init("sk", 5, "other", "Zostáva 5 minút"),
        .init("sl", 1, "one", "Še 1 minuta"),
        .init("sl", 2, "two", "Še 2 minuti"),
        .init("sl", 3, "few", "Še 3 minute"),
        .init("sl", 5, "other", "Še 5 minut"),
        .init("sq", 1, "one", "1 minutë e mbetur"),
        .init("sq", 2, "other", "2 minuta të mbetura"),
        .init("sr", 1, "one", "Још 1 минут"),
        .init("sr", 2, "few", "Још 2 минута"),
        .init("sr", 5, "other", "Још 5 минута"),
        .init("sr", 11, "other", "Још 11 минута"),
        .init("sr", 21, "one", "Још 21 минут"),
        .init("sv", 1, "one", "1 minut kvar"),
        .init("sv", 2, "other", "2 minuter kvar"),
        .init("sw", 1, "one", "Dakika 1 imesalia"),
        .init("sw", 2, "other", "Dakika 2 zimesalia"),
        .init("ta", 1, "one", "1 நிமிடம் மீதமுள்ளது"),
        .init("ta", 2, "other", "2 நிமிடங்கள் மீதமுள்ளன"),
        .init("te", 1, "one", "1 నిమిషం మిగిలింది"),
        .init("te", 2, "other", "2 నిమిషాలు మిగిలాయి"),
        .init("th", 2, "other", "เหลือ 2 นาที"),
        .init("ti", 1, "one", "1 ደቒቕ ተሪፉ"),
        .init("ti", 2, "other", "2 ደቓይቕ ተሪፎም"),
        .init("to", 2, "other", "miniti ʻe 2 ʻoku toe"),
        .init("tr", 1, "one", "1 dakika kaldı"),
        .init("tr", 2, "other", "2 dakika kaldı"),
        .init("uk", 1, "one", "Залишилася 1 хвилина"),
        .init("uk", 2, "few", "Залишилося 2 хвилини"),
        .init("uk", 5, "many", "Залишилося 5 хвилин"),
        .init("uk", 21, "one", "Залишилася 21 хвилина"),
        .init("vi", 2, "other", "Còn 2 phút"),
        .init("yo", 2, "other", "2 ìṣẹ́jú ló kù"),
        .init("zu", 1, "one", "Kusele umzuzu ongu-1"),
        .init("zu", 2, "other", "Kusele imizuzu engu-2"),
        .init("zh-Hans", 2, "other", "还剩2分钟"),
        .init("zh-Hant", 2, "other", "還剩2分鐘"),
    ]

    private let languageCountCases: [PluralCase] = [
        .init("af", 1, "one", "1 taal"),
        .init("af", 2, "other", "2 tale"),
        .init("am", 1, "one", "1 ቋንቋ"),
        .init("am", 2, "other", "2 ቋንቋዎች"),
        .init("be", 1, "one", "1 мова"),
        .init("be", 2, "few", "2 мовы"),
        .init("be", 5, "many", "5 моў"),
        .init("be", 11, "many", "11 моў"),
        .init("be", 21, "one", "21 мова"),
        .init("bem", 1, "one", "1 ululimi"),
        .init("bem", 2, "other", "2 indimi"),
        .init("bg", 1, "one", "1 език"),
        .init("bg", 2, "other", "2 езика"),
        .init("bn", 1, "one", "1টি ভাষা"),
        .init("bn", 2, "other", "2টি ভাষা"),
        .init("ca", 1, "one", "1 idioma"),
        .init("ca", 2, "other", "2 idiomes"),
        .init("cs", 1, "one", "1 jazyk"),
        .init("cs", 3, "few", "3 jazyky"),
        .init("cs", 5, "other", "5 jazyků"),
        .init("da", 1, "one", "1 sprog"),
        .init("da", 2, "other", "2 sprog"),
        .init("de", 1, "one", "1 Sprache"),
        .init("de", 2, "other", "2 Sprachen"),
        .init("el", 1, "one", "1 γλώσσα"),
        .init("el", 2, "other", "2 γλώσσες"),
        .init("en", 1, "one", "1 language"),
        .init("en", 2, "other", "2 languages"),
        .init("en", 12, "other", "12 languages"),
        .init("es", 1, "one", "1 idioma"),
        .init("es", 2, "other", "2 idiomas"),
        .init("et", 1, "one", "1 keel"),
        .init("et", 2, "other", "2 keelt"),
        .init("fi", 1, "one", "1 kieli"),
        .init("fi", 2, "other", "2 kieltä"),
        .init("fit", 1, "one", "1 kieli"),
        .init("fit", 2, "other", "2 kieltä"),
        .init("fo", 1, "one", "1 mál"),
        .init("fo", 2, "other", "2 mál"),
        .init("fr", 1, "one", "1 langue"),
        .init("fr", 2, "other", "2 langues"),
        .init("fr", 12, "other", "12 langues"),
        .init("gag", 1, "one", "1 dil"),
        .init("gag", 2, "other", "2 dil"),
        .init("ha", 1, "one", "1 harshe"),
        .init("ha", 2, "other", "2 harsuna"),
        .init("haw", 1, "one", "1 ʻōlelo"),
        .init("haw", 2, "other", "2 ʻōlelo"),
        .init("hi", 1, "one", "1 भाषा"),
        .init("hi", 2, "other", "2 भाषाएँ"),
        .init("hr", 1, "one", "1 jezik"),
        .init("hr", 2, "few", "2 jezika"),
        .init("hr", 5, "other", "5 jezika"),
        .init("hr", 21, "one", "21 jezik"),
        .init("hu", 1, "one", "1 nyelv"),
        .init("hu", 2, "other", "2 nyelv"),
        .init("id", 2, "other", "2 bahasa"),
        .init("is", 1, "one", "1 tungumál"),
        .init("is", 2, "other", "2 tungumál"),
        .init("is", 21, "one", "21 tungumál"),
        .init("it", 1, "one", "1 lingua"),
        .init("it", 2, "other", "2 lingue"),
        .init("it", 12, "other", "12 lingue"),
        .init("ja", 2, "other", "2言語"),
        .init("kl", 1, "one", "1 oqaaseq"),
        .init("kl", 2, "other", "2 oqaatsit"),
        .init("ko", 2, "other", "2개 언어"),
        .init("lt", 1, "one", "1 kalba"),
        .init("lt", 2, "few", "2 kalbos"),
        .init("lt", 10, "other", "10 kalbų"),
        .init("lv", 0, "zero", "0 valodu"),
        .init("lv", 1, "one", "1 valoda"),
        .init("lv", 2, "other", "2 valodas"),
        .init("lv", 10, "zero", "10 valodu"),
        .init("mg", 1, "one", "1 fiteny"),
        .init("mg", 2, "other", "2 fiteny"),
        .init("mk", 1, "one", "1 јазик"),
        .init("mk", 2, "other", "2 јазика"),
        .init("mk", 11, "other", "11 јазика"),
        .init("mk", 21, "one", "21 јазик"),
        .init("ms", 2, "other", "2 bahasa"),
        .init("nb", 1, "one", "1 språk"),
        .init("nb", 2, "other", "2 språk"),
        .init("ng", 2, "other", "2 omalaka"),
        .init("nl", 1, "one", "1 taal"),
        .init("nl", 2, "other", "2 talen"),
        .init("nn", 1, "one", "1 språk"),
        .init("nn", 2, "other", "2 språk"),
        .init("ny", 1, "one", "1 chinenero"),
        .init("ny", 2, "other", "2 zinenero"),
        .init("om", 1, "one", "1 afaan"),
        .init("om", 2, "other", "2 afaanota"),
        .init("or", 1, "one", "1ଟି ଭାଷା"),
        .init("or", 2, "other", "2ଟି ଭାଷା"),
        .init("pl", 1, "one", "1 język"),
        .init("pl", 2, "few", "2 języki"),
        .init("pl", 5, "many", "5 języków"),
        .init("pl", 22, "few", "22 języki"),
        .init("pt", 1, "one", "1 língua"),
        .init("pt", 2, "other", "2 línguas"),
        .init("pt", 12, "other", "12 línguas"),
        .init("pt-BR", 1, "one", "1 idioma"),
        .init("pt-BR", 2, "other", "2 idiomas"),
        .init("pt-BR", 12, "other", "12 idiomas"),
        .init("ro", 1, "one", "1 limbă"),
        .init("ro", 2, "few", "2 limbi"),
        .init("ro", 20, "other", "20 de limbi"),
        .init("ru", 1, "one", "1 язык"),
        .init("ru", 2, "few", "2 языка"),
        .init("ru", 5, "many", "5 языков"),
        .init("ru", 21, "one", "21 язык"),
        .init("se", 1, "one", "1 giella"),
        .init("se", 2, "two", "2 giela"),
        .init("se", 5, "other", "5 giela"),
        .init("smn", 1, "one", "1 kielâ"),
        .init("smn", 2, "two", "2 kielâ"),
        .init("smn", 5, "other", "5 kielâ"),
        .init("sms", 1, "one", "1 ǩiõll"),
        .init("sms", 2, "two", "2 ǩiõl"),
        .init("sms", 5, "other", "5 ǩiõl"),
        .init("sk", 1, "one", "1 jazyk"),
        .init("sk", 3, "few", "3 jazyky"),
        .init("sk", 5, "other", "5 jazykov"),
        .init("sl", 1, "one", "1 jezik"),
        .init("sl", 2, "two", "2 jezika"),
        .init("sl", 3, "few", "3 jeziki"),
        .init("sl", 5, "other", "5 jezikov"),
        .init("sq", 1, "one", "1 gjuhë"),
        .init("sq", 2, "other", "2 gjuhë"),
        .init("sr", 1, "one", "1 језик"),
        .init("sr", 2, "few", "2 језика"),
        .init("sr", 5, "other", "5 језика"),
        .init("sr", 11, "other", "11 језика"),
        .init("sr", 21, "one", "21 језик"),
        .init("sv", 1, "one", "1 språk"),
        .init("sv", 2, "other", "2 språk"),
        .init("sw", 1, "one", "1 lugha"),
        .init("sw", 2, "other", "2 lugha"),
        .init("ta", 1, "one", "1 மொழி"),
        .init("ta", 2, "other", "2 மொழிகள்"),
        .init("te", 1, "one", "1 భాష"),
        .init("te", 2, "other", "2 భాషలు"),
        .init("th", 2, "other", "2 ภาษา"),
        .init("ti", 1, "one", "1 ቋንቋ"),
        .init("ti", 2, "other", "2 ቋንቋታት"),
        .init("to", 2, "other", "lea ʻe 2"),
        .init("tr", 1, "one", "1 dil"),
        .init("tr", 2, "other", "2 dil"),
        .init("uk", 1, "one", "1 мова"),
        .init("uk", 2, "few", "2 мови"),
        .init("uk", 5, "many", "5 мов"),
        .init("uk", 21, "one", "21 мова"),
        .init("vi", 2, "other", "2 ngôn ngữ"),
        .init("yo", 2, "other", "2 èdè"),
        .init("zu", 1, "one", "1 ulimi"),
        .init("zu", 2, "other", "2 izilimi"),
        .init("zh-Hans", 2, "other", "2种语言"),
        .init("zh-Hant", 2, "other", "2種語言"),
    ]

    private let volumePercentCases: [PluralCase] = [
        .init("af", 1, "one", "1 persent"),
        .init("af", 2, "other", "2 persent"),
        .init("am", 1, "one", "1 በመቶ"),
        .init("am", 2, "other", "2 በመቶ"),
        .init("be", 1, "one", "1 працэнт"),
        .init("be", 2, "few", "2 працэнты"),
        .init("be", 5, "many", "5 працэнтаў"),
        .init("be", 11, "many", "11 працэнтаў"),
        .init("be", 21, "one", "21 працэнт"),
        .init("bem", 1, "one", "1 pesenti"),
        .init("bem", 2, "other", "2 pesenti"),
        .init("bg", 1, "one", "1 процент"),
        .init("bg", 2, "other", "2 процента"),
        .init("bn", 1, "one", "1 শতাংশ"),
        .init("bn", 2, "other", "2 শতাংশ"),
        .init("ca", 1, "one", "1 per cent"),
        .init("ca", 2, "other", "2 per cent"),
        .init("cs", 1, "one", "1 procento"),
        .init("cs", 3, "few", "3 procenta"),
        .init("cs", 5, "other", "5 procent"),
        .init("da", 1, "one", "1 procent"),
        .init("da", 2, "other", "2 procent"),
        .init("de", 1, "one", "1 Prozent"),
        .init("de", 2, "other", "2 Prozent"),
        .init("el", 1, "one", "1 τοις εκατό"),
        .init("el", 2, "other", "2 τοις εκατό"),
        .init("en", 1, "one", "1 percent"),
        .init("en", 2, "other", "2 percent"),
        .init("en", 12, "other", "12 percent"),
        .init("es", 1, "one", "1 por ciento"),
        .init("es", 2, "other", "2 por ciento"),
        .init("et", 1, "one", "1 protsent"),
        .init("et", 2, "other", "2 protsenti"),
        .init("fi", 1, "one", "1 prosentti"),
        .init("fi", 2, "other", "2 prosenttia"),
        .init("fit", 1, "one", "1 prosentti"),
        .init("fit", 2, "other", "2 prosenttia"),
        .init("fo", 1, "one", "1 prosent"),
        .init("fo", 2, "other", "2 prosent"),
        .init("fr", 1, "one", "1 pour cent"),
        .init("fr", 2, "other", "2 pour cent"),
        .init("fr", 12, "other", "12 pour cent"),
        .init("gag", 1, "one", "1 proţent"),
        .init("gag", 2, "other", "2 proţent"),
        .init("ha", 1, "one", "kashi ɗari 1"),
        .init("ha", 2, "other", "kashi ɗari 2"),
        .init("haw", 1, "one", "1 pākēneka"),
        .init("haw", 2, "other", "2 pākēneka"),
        .init("hi", 1, "one", "1 प्रतिशत"),
        .init("hi", 2, "other", "2 प्रतिशत"),
        .init("hr", 1, "one", "1 posto"),
        .init("hr", 2, "few", "2 posto"),
        .init("hr", 5, "other", "5 posto"),
        .init("hr", 21, "one", "21 posto"),
        .init("hu", 1, "one", "1 százalék"),
        .init("hu", 2, "other", "2 százalék"),
        .init("id", 2, "other", "2 persen"),
        .init("is", 1, "one", "1 prósent"),
        .init("is", 2, "other", "2 prósent"),
        .init("is", 21, "one", "21 prósent"),
        .init("it", 1, "one", "1 percento"),
        .init("it", 2, "other", "2 percento"),
        .init("it", 12, "other", "12 percento"),
        .init("ja", 2, "other", "2パーセント"),
        // Absolutive.
        .init("kl", 1, "one", "1 procenti"),
        .init("kl", 2, "other", "2 procentit"),
        .init("ko", 2, "other", "2퍼센트"),
        .init("lt", 1, "one", "1 procentas"),
        .init("lt", 2, "few", "2 procentai"),
        .init("lt", 10, "other", "10 procentų"),
        .init("lv", 0, "zero", "0 procentu"),
        .init("lv", 1, "one", "1 procents"),
        .init("lv", 2, "other", "2 procenti"),
        .init("lv", 10, "zero", "10 procentu"),
        .init("mg", 1, "one", "1 isan-jato"),
        .init("mg", 2, "other", "2 isan-jato"),
        .init("mk", 1, "one", "1 процент"),
        .init("mk", 2, "other", "2 проценти"),
        .init("mk", 11, "other", "11 проценти"),
        .init("mk", 21, "one", "21 процент"),
        .init("ms", 2, "other", "2 peratus"),
        .init("nb", 1, "one", "1 prosent"),
        .init("nb", 2, "other", "2 prosent"),
        .init("ng", 2, "other", "2 opercent"),
        .init("nl", 1, "one", "1 procent"),
        .init("nl", 2, "other", "2 procent"),
        .init("nn", 1, "one", "1 prosent"),
        .init("nn", 2, "other", "2 prosent"),
        .init("ny", 1, "one", "1 peresenti"),
        .init("ny", 2, "other", "2 maperesenti"),
        .init("om", 1, "one", "dhibbeentaa 1"),
        .init("om", 2, "other", "dhibbeentaa 2"),
        .init("or", 1, "one", "1 ପ୍ରତିଶତ"),
        .init("or", 2, "other", "2 ପ୍ରତିଶତ"),
        .init("pl", 1, "one", "1 procent"),
        .init("pl", 2, "few", "2 procenty"),
        .init("pl", 5, "many", "5 procentów"),
        .init("pl", 22, "few", "22 procenty"),
        .init("pt", 1, "one", "1 por cento"),
        .init("pt", 2, "other", "2 por cento"),
        .init("pt", 12, "other", "12 por cento"),
        .init("pt-BR", 1, "one", "1 por cento"),
        .init("pt-BR", 2, "other", "2 por cento"),
        .init("pt-BR", 12, "other", "12 por cento"),
        .init("ro", 1, "one", "1 la sută"),
        .init("ro", 2, "few", "2 la sută"),
        .init("ro", 20, "other", "20 la sută"),
        .init("ru", 1, "one", "1 процент"),
        .init("ru", 2, "few", "2 процента"),
        .init("ru", 5, "many", "5 процентов"),
        .init("ru", 21, "one", "21 процент"),
        .init("se", 1, "one", "1 proseanta"),
        .init("se", 2, "two", "2 proseantta"),
        .init("se", 5, "other", "5 proseantta"),
        .init("smn", 1, "one", "1 prooseent"),
        .init("smn", 2, "two", "2 prooseent"),
        .init("smn", 5, "other", "5 prooseent"),
        .init("sms", 1, "one", "1 proseent"),
        .init("sms", 2, "two", "2 proseent"),
        .init("sms", 5, "other", "5 proseent"),
        .init("sk", 1, "one", "1 percento"),
        .init("sk", 3, "few", "3 percentá"),
        .init("sk", 5, "other", "5 percent"),
        .init("sl", 1, "one", "1 odstotek"),
        .init("sl", 2, "two", "2 odstotka"),
        .init("sl", 3, "few", "3 odstotki"),
        .init("sl", 5, "other", "5 odstotkov"),
        .init("sq", 1, "one", "1 për qind"),
        .init("sq", 2, "other", "2 për qind"),
        .init("sr", 1, "one", "1 проценат"),
        .init("sr", 2, "few", "2 процента"),
        .init("sr", 5, "other", "5 процената"),
        .init("sr", 11, "other", "11 процената"),
        .init("sr", 21, "one", "21 проценат"),
        .init("sv", 1, "one", "1 procent"),
        .init("sv", 2, "other", "2 procent"),
        .init("sw", 1, "one", "asilimia 1"),
        .init("sw", 2, "other", "asilimia 2"),
        .init("ta", 1, "one", "1 சதவீதம்"),
        .init("ta", 2, "other", "2 சதவீதம்"),
        .init("te", 1, "one", "1 శాతం"),
        .init("te", 2, "other", "2 శాతం"),
        .init("th", 2, "other", "2 เปอร์เซ็นต์"),
        .init("ti", 1, "one", "1 ብመቶ"),
        .init("ti", 2, "other", "2 ብመቶ"),
        .init("to", 2, "other", "pēseti ʻe 2"),
        .init("tr", 1, "one", "yüzde 1"),
        .init("tr", 2, "other", "yüzde 2"),
        .init("uk", 1, "one", "1 відсоток"),
        .init("uk", 2, "few", "2 відсотки"),
        .init("uk", 5, "many", "5 відсотків"),
        .init("uk", 21, "one", "21 відсоток"),
        .init("vi", 2, "other", "2 phần trắm"),
        .init("yo", 2, "other", "2 ìdá ọgọ́rùn-ún"),
        .init("zu", 1, "one", "iphesenti elingu-1"),
        .init("zu", 2, "other", "amaphesenti angu-2"),
        .init("zh-Hans", 2, "other", "百分之2"),
        .init("zh-Hant", 2, "other", "百分之2"),
    ]

    private let volumeSetToCases: [PluralCase] = [
        .init("af", 1, "one", "Volume ingestel op 1 persent"),
        .init("af", 2, "other", "Volume ingestel op 2 persent"),
        .init("am", 1, "one", "ድምጽ ወደ 1 በመቶ ተቀናብሯል"),
        .init("am", 2, "other", "ድምጽ ወደ 2 በመቶ ተቀናብሯል"),
        .init("be", 1, "one", "Гучнасць усталявана на 1 працэнт"),
        .init("be", 2, "few", "Гучнасць усталявана на 2 працэнты"),
        .init("be", 5, "many", "Гучнасць усталявана на 5 працэнтаў"),
        .init("be", 11, "many", "Гучнасць усталявана на 11 працэнтаў"),
        .init("be", 21, "one", "Гучнасць усталявана на 21 працэнт"),
        .init("bem", 1, "one", "Ishiwi lyabikwa pa pesenti 1"),
        .init("bem", 2, "other", "Ishiwi lyabikwa pa pesenti 2"),
        .init("bg", 1, "one", "Силата на звука е зададена на 1 процент"),
        .init("bg", 2, "other", "Силата на звука е зададена на 2 процента"),
        .init("bn", 1, "one", "ভলিউম 1 শতাংশে নির্ধারিত হয়েছে"),
        .init("bn", 2, "other", "ভলিউম 2 শতাংশে নির্ধারিত হয়েছে"),
        .init("ca", 1, "one", "Volum ajustat al 1 per cent"),
        .init("ca", 2, "other", "Volum ajustat al 2 per cent"),
        .init("cs", 1, "one", "Hlasitost nastavena na 1 procento"),
        .init("cs", 3, "few", "Hlasitost nastavena na 3 procenta"),
        .init("cs", 5, "other", "Hlasitost nastavena na 5 procent"),
        .init("da", 1, "one", "Lydstyrke sat til 1 procent"),
        .init("da", 2, "other", "Lydstyrke sat til 2 procent"),
        .init("de", 1, "one", "Lautstärke auf 1 Prozent eingestellt"),
        .init("de", 2, "other", "Lautstärke auf 2 Prozent eingestellt"),
        .init("el", 1, "one", "Η ένταση ορίστηκε στο 1 τοις εκατό"),
        .init("el", 2, "other", "Η ένταση ορίστηκε στο 2 τοις εκατό"),
        .init("en", 1, "one", "Volume set to 1 percent"),
        .init("en", 2, "other", "Volume set to 2 percent"),
        .init("en", 12, "other", "Volume set to 12 percent"),
        .init("es", 1, "one", "Volumen ajustado al 1 por ciento"),
        .init("es", 2, "other", "Volumen ajustado al 2 por ciento"),
        .init("et", 1, "one", "Helitugevus seatud 1 protsendile"),
        .init("et", 2, "other", "Helitugevus seatud 2 protsendile"),
        .init("fi", 1, "one", "Äänenvoimakkuus asetettu 1 prosenttiin"),
        .init("fi", 2, "other", "Äänenvoimakkuus asetettu 2 prosenttiin"),
        .init("fit", 1, "one", "Äänenvoimakkuus asetettu 1 prosenttiin"),
        .init("fit", 2, "other", "Äänenvoimakkuus asetettu 2 prosenttiin"),
        .init("fo", 1, "one", "Ljóðstyrki stillaður til 1 prosent"),
        .init("fo", 2, "other", "Ljóðstyrki stillaður til 2 prosent"),
        .init("fr", 1, "one", "Volume réglé sur 1 pour cent"),
        .init("fr", 2, "other", "Volume réglé sur 2 pour cent"),
        .init("fr", 12, "other", "Volume réglé sur 12 pour cent"),
        .init("gag", 1, "one", "Ses 1 proţentä ayarlandı"),
        .init("gag", 2, "other", "Ses 2 proţentä ayarlandı"),
        .init("ha", 1, "one", "An saita sauti zuwa kashi ɗari 1"),
        .init("ha", 2, "other", "An saita sauti zuwa kashi ɗari 2"),
        .init("haw", 1, "one", "Ua hoʻonohonoho ʻia ka leo i ka 1 pākēneka"),
        .init("haw", 2, "other", "Ua hoʻonohonoho ʻia ka leo i ka 2 pākēneka"),
        .init("hi", 1, "one", "वॉल्यूम 1 प्रतिशत पर सेट किया गया"),
        .init("hi", 2, "other", "वॉल्यूम 2 प्रतिशत पर सेट किया गया"),
        .init("hr", 1, "one", "Glasnoća postavljena na 1 posto"),
        .init("hr", 2, "few", "Glasnoća postavljena na 2 posto"),
        .init("hr", 5, "other", "Glasnoća postavljena na 5 posto"),
        .init("hr", 21, "one", "Glasnoća postavljena na 21 posto"),
        .init("hu", 1, "one", "Hangerő 1 százalékra állítva"),
        .init("hu", 2, "other", "Hangerő 2 százalékra állítva"),
        .init("id", 2, "other", "Volume diatur ke 2 persen"),
        .init("is", 1, "one", "Hljóðstyrkur stilltur á 1 prósent"),
        .init("is", 2, "other", "Hljóðstyrkur stilltur á 2 prósent"),
        .init("is", 21, "one", "Hljóðstyrkur stilltur á 21 prósent"),
        .init("it", 1, "one", "Volume impostato al 1 percento"),
        .init("it", 2, "other", "Volume impostato al 2 percento"),
        .init("it", 12, "other", "Volume impostato al 12 percento"),
        .init("ja", 2, "other", "音量を2パーセントに設定しました"),
        // Allative.
        .init("kl", 1, "one", "Nipitussuseq 1 procentimut inissinneqarpoq"),
        .init("kl", 2, "other", "Nipitussuseq 2 procentinut inissinneqarpoq"),
        .init("ko", 2, "other", "음량을 2퍼센트로 설정했습니다"),
        .init("lt", 1, "one", "Garsumas nustatytas 1 procento"),
        .init("lt", 2, "few", "Garsumas nustatytas 2 procentų"),
        .init("lt", 10, "other", "Garsumas nustatytas 10 procentų"),
        .init("lv", 0, "zero", "Skaļums iestatīts uz 0 procentiem"),
        .init("lv", 1, "one", "Skaļums iestatīts uz 1 procentu"),
        .init("lv", 2, "other", "Skaļums iestatīts uz 2 procentiem"),
        .init("lv", 10, "zero", "Skaļums iestatīts uz 10 procentiem"),
        .init("mg", 1, "one", "Napetraka amin'ny 1 isan-jato ny volume"),
        .init("mg", 2, "other", "Napetraka amin'ny 2 isan-jato ny volume"),
        .init("mk", 1, "one", "Јачината на звукот е поставена на 1 процент"),
        .init("mk", 2, "other", "Јачината на звукот е поставена на 2 проценти"),
        .init("mk", 11, "other", "Јачината на звукот е поставена на 11 проценти"),
        .init("mk", 21, "one", "Јачината на звукот е поставена на 21 процент"),
        .init("ms", 2, "other", "Kelantangan ditetapkan kepada 2 peratus"),
        .init("nb", 1, "one", "Volum satt til 1 prosent"),
        .init("nb", 2, "other", "Volum satt til 2 prosent"),
        .init("ng", 2, "other", "Volume ya tulwa ko 2 opercent"),
        .init("nl", 1, "one", "Volume ingesteld op 1 procent"),
        .init("nl", 2, "other", "Volume ingesteld op 2 procent"),
        .init("nn", 1, "one", "Volum sett til 1 prosent"),
        .init("nn", 2, "other", "Volum sett til 2 prosent"),
        .init("ny", 1, "one", "Mawu ayikidwa pa 1 peresenti"),
        .init("ny", 2, "other", "Mawu ayikidwa pa 2 maperesenti"),
        .init("om", 1, "one", "Sagaleen dhibbeentaa 1 irratti kaa'ameera"),
        .init("om", 2, "other", "Sagaleen dhibbeentaa 2 irratti kaa'ameera"),
        .init("or", 1, "one", "ଧ୍ୱନି ମାତ୍ରା 1 ପ୍ରତିଶତକୁ ସ୍ଥିର ହୋଇଛି"),
        .init("or", 2, "other", "ଧ୍ୱନି ମାତ୍ରା 2 ପ୍ରତିଶତକୁ ସ୍ଥିର ହୋଇଛି"),
        .init("pl", 1, "one", "Głośność ustawiona na 1 procent"),
        .init("pl", 2, "few", "Głośność ustawiona na 2 procenty"),
        .init("pl", 5, "many", "Głośność ustawiona na 5 procentów"),
        .init("pl", 22, "few", "Głośność ustawiona na 22 procenty"),
        .init("pt", 1, "one", "Volume definido para 1 por cento"),
        .init("pt", 2, "other", "Volume definido para 2 por cento"),
        .init("pt", 12, "other", "Volume definido para 12 por cento"),
        .init("pt-BR", 1, "one", "Volume ajustado para 1 por cento"),
        .init("pt-BR", 2, "other", "Volume ajustado para 2 por cento"),
        .init("pt-BR", 12, "other", "Volume ajustado para 12 por cento"),
        .init("ro", 1, "one", "Volum setat la 1 la sută"),
        .init("ro", 2, "few", "Volum setat la 2 la sută"),
        .init("ro", 20, "other", "Volum setat la 20 la sută"),
        .init("ru", 1, "one", "Громкость установлена на 1 процент"),
        .init("ru", 2, "few", "Громкость установлена на 2 процента"),
        .init("ru", 5, "many", "Громкость установлена на 5 процентов"),
        .init("ru", 21, "one", "Громкость установлена на 21 процент"),
        .init("se", 1, "one", "Hárdu lea settet 1 %-ii"),
        .init("se", 2, "two", "Hárdu lea settet 2 %-ii"),
        .init("se", 5, "other", "Hárdu lea settet 5 %-ii"),
        .init("smn", 1, "one", "Jienâ lii asâttum 1 prooseentân"),
        .init("smn", 2, "two", "Jienâ lii asâttum 2 prooseentân"),
        .init("smn", 5, "other", "Jienâ lii asâttum 5 prooseentân"),
        .init("sms", 1, "one", "Jiõnn lij piijjum 1 proseent"),
        .init("sms", 2, "two", "Jiõnn lij piijjum 2 proseent"),
        .init("sms", 5, "other", "Jiõnn lij piijjum 5 proseent"),
        .init("sk", 1, "one", "Hlasitosť nastavená na 1 percento"),
        .init("sk", 3, "few", "Hlasitosť nastavená na 3 percentá"),
        .init("sk", 5, "other", "Hlasitosť nastavená na 5 percent"),
        .init("sl", 1, "one", "Glasnost nastavljena na 1 odstotek"),
        .init("sl", 2, "two", "Glasnost nastavljena na 2 odstotka"),
        .init("sl", 3, "few", "Glasnost nastavljena na 3 odstotke"),
        .init("sl", 5, "other", "Glasnost nastavljena na 5 odstotkov"),
        .init("sq", 1, "one", "Volumi u vendos në 1 për qind"),
        .init("sq", 2, "other", "Volumi u vendos në 2 për qind"),
        .init("sr", 1, "one", "Јачина звука је подешена на 1 проценат"),
        .init("sr", 2, "few", "Јачина звука је подешена на 2 процента"),
        .init("sr", 5, "other", "Јачина звука је подешена на 5 процената"),
        .init("sr", 11, "other", "Јачина звука је подешена на 11 процената"),
        .init("sr", 21, "one", "Јачина звука је подешена на 21 проценат"),
        .init("sv", 1, "one", "Volym inställd på 1 procent"),
        .init("sv", 2, "other", "Volym inställd på 2 procent"),
        .init("sw", 1, "one", "Sauti imewekwa asilimia 1"),
        .init("sw", 2, "other", "Sauti imewekwa asilimia 2"),
        .init("ta", 1, "one", "வால்யூம் 1 சதவீதத்திற்கு செட் செய்யப்பட்டது"),
        .init("ta", 2, "other", "வால்யூம் 2 சதவீதத்திற்கு செட் செய்யப்பட்டது"),
        .init("te", 1, "one", "వాల్యూమ్ 1 శాతానికి సెట్ చేయబడింది"),
        .init("te", 2, "other", "వాల్యూమ్ 2 శాతానికి సెట్ చేయబడింది"),
        .init("th", 2, "other", "ตั้งระดับเสียงไว้ที่ 2 เปอร์เซ็นต์"),
        .init("ti", 1, "one", "ድምጺ ናብ 1 ብመቶ ተቐኒዑ"),
        .init("ti", 2, "other", "ድምጺ ናብ 2 ብመቶ ተቐኒዑ"),
        .init("to", 2, "other", "Kuo fokotuʻu ʻa e leʻo ki he pēseti ʻe 2"),
        .init("tr", 1, "one", "Ses düzeyi yüzde 1 olarak ayarlandı"),
        .init("tr", 2, "other", "Ses düzeyi yüzde 2 olarak ayarlandı"),
        .init("uk", 1, "one", "Гучність встановлено на 1 відсоток"),
        .init("uk", 2, "few", "Гучність встановлено на 2 відсотки"),
        .init("uk", 5, "many", "Гучність встановлено на 5 відсотків"),
        .init("uk", 21, "one", "Гучність встановлено на 21 відсоток"),
        .init("vi", 2, "other", "Đã đặt âm lượng ở mức 2 phần trắm"),
        .init("yo", 2, "other", "A ti ṣètò ohùn sí 2 ìdá ọgọ́rùn-ún"),
        .init("zu", 1, "one", "Ivolumu ibekwe ku-iphesenti elingu-1"),
        .init("zu", 2, "other", "Ivolumu ibekwe kumaphesenti angu-2"),
        .init("zh-Hans", 2, "other", "音量已设为百分之2"),
        .init("zh-Hant", 2, "other", "音量已設為百分之2"),
    ]
}
