---
name: writing-for-agents
description: "Tworzy SKILL.md na podstawie opisu zadania lub pokazu. Poprawia istniejący skill, gdy uruchamia się w złym momencie, pomija kroki albo za wcześnie zgłasza sukces."
---

# Przygotuj skill do przeglądu

1. Ustal, z czym użytkownik zaczyna, co ma otrzymać i po czym pozna wynik. Przy poprawce odtwórz przypadek, w którym dotychczasowa instrukcja zawodzi. Jeśli brakuje informacji zmieniającej przebieg, zapytaj o nią przed napisaniem szkicu.
2. Wybierz jedną powtarzalną czynność. Nadaj jej nazwę do 64 znaków z małych liter a–z i cyfr. Słowa oddziel pojedynczymi łącznikami. Przy edycji zachowaj nazwę, metadane i działające zabezpieczenia.
3. W polu `description` zacznij od wyniku. Wymień po jednym rozpoznawalnym warunku użycia dla każdego wariantu. Sprawdź, czy opis odróżnia zadanie od podobnej czynności.
4. Zapisz kroki w kolejności wykonania. Przy każdym podaj widoczny rezultat i co zrobić, gdy go brak. Umieść wyjątek przy kroku, którego dotyczy. Pisz wprost, co agent ma zrobić. Zastąp prywatne wartości nazwami danych wejściowych.
5. Przejdź na sucho przez zwykły przypadek, każdy wariant i brak wymaganej danej. Każda ścieżka ma kończyć się sprawdzalnym wynikiem albo pytaniem do użytkownika. Jeśli skutek jest niepewny, zatrzymaj się przed ponowieniem. Zapis, wysłanie i publikację pozostaw użytkownikowi.
6. Usuń powtórzenia. Zwróć kompletny plik z nagłówkiem YAML między liniami `---`, polami `name` i `description` oraz instrukcją Markdown. Jeśli użytkownik poprosił o propozycję w Hyperglide, przekaż plik przez `skills_propose` i zaczekaj na decyzję.

## Przykład

Opis skilla `tytul-filmu` może brzmieć „Przygotowuje tytuł filmu w YouTube Studio, gdy użytkownik wskazuje film i podaje gotowy tytuł”. Samo „Pomaga w YouTube Studio” pasowałoby też do zmiany miniatury.

Po wpisaniu tytułu porównaj zawartość pola z podanym tytułem. Gdy wartości są identyczne, pokaż użytkownikowi gotowy szkic. Jeśli nie możesz odczytać pola, zostaw je bez dalszych zmian i poproś o sprawdzenie.
