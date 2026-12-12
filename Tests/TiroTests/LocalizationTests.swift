import Foundation
import Testing

/// String Catalog `Localization/Localizable.xcstrings` (Quelle aller UI-Texte, s. build.sh):
/// Jeder Schlüssel hat eine deutsche Übersetzung mit denselben Platzhaltern wie der englische
/// Schlüssel – sonst zeigt die App englischen Text oder stürzt beim Formatieren ab.
@Suite struct LocalizationTests {
    static let catalogURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Localization/Localizable.xcstrings")

    /// Platzhalter eines Formats (`%@`, `%lld`, `%1$@` …), sortiert; `%%` zählt nicht.
    static func specifiers(_ s: String) -> [String] {
        s.matches(of: #/%(?:\d+\$)?(?:hh|h|ll|l|q|z|t|j)?[@dDuUxXoOfeEgGcCsSpaA%]/#)
            .map { String($0.output) }
            .filter { $0 != "%%" }
            .sorted()
    }

    /// Texte einer Lokalisierung: (Pluralform oder "", Zustand, Text).
    static func units(_ localization: [String: Any]) -> [(form: String, state: String?, value: String?)] {
        if let unit = localization["stringUnit"] as? [String: Any] {
            return [("", unit["state"] as? String, unit["value"] as? String)]
        }
        let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: Any] ?? [:]
        return plural.compactMap { form, v in
            guard let unit = (v as? [String: Any])?["stringUnit"] as? [String: Any] else { return nil }
            return (form, unit["state"] as? String, unit["value"] as? String)
        }
    }

    @Test func specifierParsing() {
        #expect(Self.specifiers("%@ – retrying every %lld min") == ["%@", "%lld"])
        #expect(Self.specifiers("100 %% sicher, %1$@") == ["%1$@"])
        #expect(Self.specifiers("exit %d") == ["%d"])
    }

    @Test func everyKeyHasAGermanTranslationWithMatchingPlaceholders() throws {
        let data = try Data(contentsOf: Self.catalogURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["sourceLanguage"] as? String == "en")
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        #expect(strings.count > 300)
        for (key, entry) in strings.sorted(by: { $0.key < $1.key }) {
            #expect(!key.isEmpty, "Leerer Schlüssel im Katalog")
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            guard let de = localizations["de"] as? [String: Any], !Self.units(de).isEmpty else {
                Issue.record("Keine deutsche Übersetzung: \(key)")
                continue
            }
            let expected = Self.specifiers(key)
            for (lang, loc) in localizations {
                guard let loc = loc as? [String: Any] else { continue }
                let units = Self.units(loc)
                if loc["variations"] != nil {
                    #expect(units.contains { $0.form == "other" }, "\(lang): Pluralform „other“ fehlt: \(key)")
                }
                for unit in units {
                    #expect(unit.state == "translated", "\(lang)/\(unit.form): nicht übersetzt: \(key)")
                    let value = unit.value ?? ""
                    #expect(!value.isEmpty, "\(lang)/\(unit.form): leer: \(key)")
                    // „one“ darf die Zahl weglassen („ein Sprecher“), alle anderen nicht.
                    let found = Self.specifiers(value)
                    let ok = found == expected || (unit.form == "one" && expected.count == 1 && found.isEmpty)
                    #expect(ok, "\(lang)/\(unit.form): Platzhalter \(found) ≠ \(expected): \(key) → \(value)")
                }
            }
        }
    }
}
