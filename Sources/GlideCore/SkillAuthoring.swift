/// A fixed template. Nothing from the user's draft or library goes on the clipboard.
public enum SkillAuthoring {
    // The standalone MCP helper advertises tools in English, regardless of the app's language.
    static let guidance = """
        Use YAML frontmatter between --- lines with name (1–64 lowercase letters a-z or digits, single hyphens between words) \
        and a quoted description (up to 1024 characters). Lead with the outcome and one trigger per distinct use case. \
        List required inputs. Give ordered actions, an observable check after each, and a fallback where it matters. \
        Ask for missing inputs and stop on uncertain outcomes. Leave final submission to the user. \
        Dry-run each branch, remove repetition and replace private values with input names.
        """

    public static var prompt: String {
        switch L10n.currentLanguage {
        case .english:
            """
            Draft one self-contained Hyperglide SKILL.md in my language. Ask about any missing detail that changes the steps.
            \(guidance)
            Return only the complete file with a Markdown body, without an enclosing code fence. Leave execution and saving to me.

            My task\n
            """
        case .polish:
            """
            Przygotuj jeden samodzielny plik SKILL.md dla Hyperglide w moim języku. Dopytaj o brakujące informacje, które zmieniają przebieg zadania.
            Między liniami --- umieść nagłówek YAML z polami name (1–64 małe litery a–z lub cyfry, słowa rozdzielone pojedynczym łącznikiem) i description (do 1024 znaków, w cudzysłowie). Zacznij opis od wyniku i podaj po jednym warunku użycia dla każdego wariantu.
            Wymień wymagane dane. Ułóż kroki w kolejności wykonania. Po każdym podaj, jak sprawdzić wynik i co zrobić w razie problemu. Przy braku danych zapytaj. Przy niepewnym skutku zatrzymaj się. Końcowe zatwierdzenie zostaw użytkownikowi.
            Przejdź na sucho przez każdy wariant, usuń powtórzenia i zastąp prywatne wartości nazwami danych wejściowych.
            Zwróć wyłącznie zawartość pliku z instrukcją Markdown, bez otaczającego bloku kodu. Zapis i uruchomienie zostaw użytkownikowi.

            Moje zadanie\n
            """
        }
    }
}
