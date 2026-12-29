# Hyperglide

**Ustawienia** otworzysz kołem zębatym w pasku Hyperglide, przez **⌘,** w aktywnym pasku albo mówiąc „Otwórz ustawienia Hyperglide”. W menu macOS nadal działa **ikona fali → Settings**. W sekcji **Commands** kliknięcie kopiuje przykład do schowka. Przełącznik **Uruchamiaj przy starcie systemu** w **Settings → Behavior** (oraz w menu ikony fali) uruchamia Hyperglide po zalogowaniu cicho w tle na pasku menu, bez otwierania paska ani ustawień.

## Instalacja

**[Pobierz Hyperglide 0.6.0 Preview 11 (DMG)](https://github.com/Szewowsky/Hyperglide/releases/download/v0.6.0-preview.11/Hyperglide-0.6.0-preview.11-arm64.dmg)** · build 45 · Apple Silicon · macOS 14 lub nowszy

To wersja testowa podpisana certyfikatem Developer ID i notaryzowana przez Apple. Publiczny kod na gałęzi `main` odpowiada tej wersji (0.6.0 Preview 11, build 45). Suma SHA-256 instalatora wynosi `e32e3a791bb5eae197a76c6c7e357ff2d8331d0836d0ab06a159b18cc924c74a`.

1. Pobierz DMG z linku powyżej i zamknij działającą kopię Hyperglide.
2. Otwórz obraz DMG i przeciągnij `Hyperglide.app` na skrót folderu `Applications`. Jeśli masz uruchomione starsze `Glide.app`, zamknij je wcześniej; przy pierwszym starcie Hyperglide przeniesie automatycznie Twoje ustawienia, klucze z Pęku kluczy, notatki i pobrane modele mowy (bez usuwania starych ustawień Glide).
3. Pierwsze uruchomienie: otwórz **Hyperglide** z folderu Aplikacje. Aplikacja nie ma ikony w Docku - na pasku menu pojawi się ikona fali, a pasek poleceń otworzysz domyślnym skrótem **⌃⌥Space** (Control + Option + spacja).
4. Uprawnienia macOS: przy pierwszym starcie Hyperglide i system macOS poproszą o nadanie uprawnień w **Ustawienia systemowe → Prywatność i ochrona**:
   - **Dostępność (Accessibility)** - odczyt kontrolek aktywnej aplikacji, klikanie, pisanie oraz zauważanie klawiszy w innych aplikacjach (podwójne Escape i pauza przy pisaniu); globalne skróty działają bez tej zgody;
   - **Nagrywanie ekranu (Screen Recording)** - wykonywanie zrzutów ekranu i klipów Astry;
   - **Mikrofon** i **Rozpoznawanie mowy** - przy pierwszym użyciu poleceń głosowych lub trybu rozmowy. Apple Speech może przesyłać dźwięk do serwerów Apple i pyta o osobną zgodę; lokalne modele działają na Macu.
   - **Automatyzacja: Finder** - macOS pyta raz, gdy agent ma usunąć ponad 20 plików albo gdy ikony nie mieszczą się w oknie lub są w grupach. Hyperglide pyta wtedy Findera o pełną listę zaznaczonych plików, żeby pokazać ją przed usunięciem.
   Po przejściu z `Glide.app` trzeba nadać powyższe uprawnienia ponownie oraz ponownie włączyć **Uruchamiaj przy starcie systemu**, jeśli z niego korzystasz.

   **Co działa bez zgód:**
   - Bez **Nagrywania ekranu** działają rozmowa z AI, lokalne komendy, wpisy tekstowe na Półce i klikanie po liście elementów. Zatrzymują się zrzuty na Półkę, klipy Astry oraz zadania w chwili, gdy potrzebny jest obraz (model o niego prosi albo zrzuty są ustawione na **Zawsze**).
   - Bez **Dostępności** działają rozmowa z AI (bez listy elementów okna), otwieranie aplikacji i T3 Code, komendy samego Hyperglide oraz Półka bez zapisu zaznaczenia. Zatrzymują się klikanie i pisanie, wklejanie do innej aplikacji, szkice w T3 Code oraz zapis zaznaczenia na Półkę.

   Gdy podczas pracy brakuje zgody, polecenie zostaje w polu, a pasek pokazuje przyciski **Włącz zgodę** i **Nie teraz** (po **Nie teraz** ta sama zgoda nie przypomina się do końca dnia). Po kliknięciu **Włącz zgodę** otwiera się pływająca **karta uprawnienia** obok Ustawień systemowych, bez zabierania im klawiatury: do macOS 27.2 pozwala przeciągnąć ikonę albo użyć „+”, a od macOS 27.3 pokazuje tylko „+”. Jeśli aplikacja działa z obrazu dysku lub folderu tymczasowego, karta poprosi najpierw o przeniesienie jej do Aplikacji. Przy zgodzie na ekran, gdy macOS jeszcze jej nie potwierdza, użyj **Otwórz Hyperglide ponownie**. Na macOS 27.3 aplikacja może pokazać stan nieznanego zakresu (**„macOS mógł zezwolić tylko na wybrane aplikacje. Jeśli gdzieś nie zadziała, tu to zmienisz.”**), a przy odmowie sterowania jedną aplikacją zatrzymuje się z komunikatem **„macOS nie pozwala sterować aplikacją \<nazwa\>.”**. Hyperglide nie był sprawdzony na macOS 27.3 z zezwoleniem tylko dla wybranych aplikacji.

## Pierwsze 30 sekund

<p align="center"><a href="images/setup-steps-pl.png"><img src="images/setup-steps-pl.png" alt="Sześć z siedmiu kroków kreatora: klimat, pasek i kulka, AI, klikanie, mikrofon i pierwsza udana komenda" width="880"></a></p>

Przy pierwszym uruchomieniu zobaczysz kreator z siedmioma krokami: klimat, obecność (układ paska i kulka), AI, ekran, klikanie, mikrofon i próba. Są trzy wyjścia: **Pomiń** pomija jeden krok, **Pomiń konfigurację** kończy całość, a zamknięcie okna (lub Esc) przerywa na teraz i pozwala wrócić do tego samego kroku przez **Dokończ konfigurację (krok X z 7)** w menu ikony fali. Raz ukończona lub pominięta konfiguracja nigdy nie wraca sama przy starcie ani po aktualizacji. Ponowne otwarcie **Konfiguracja i uprawnienia…** z menu zaczyna się od kroku AI i nie zmienia działającego AI, dopóki sam go nie zmienisz.

W kroku **Mikrofon** wybierasz sposób mówienia po przytrzymaniu skrótu: **Model na Macu** (pobiera Parakeet ok. 640 MB i trzyma głos na Macu; prosi tylko o mikrofon), **Apple Speech** (najpierw osobna zgoda Hyperglide, potem pytania macOS o mikrofon i rozpoznawanie mowy) albo **Będę pisać**. Pod wyborem jest przypomnienie, że rozmowa ciągła i mikrofon w pasku używają Apple Speech i pytają o to osobno. W kroku **Próba** możesz powiedzieć lub wpisać **„Pokaż komendy”**, żeby zobaczyć prawdziwą listę komend w środku okna, bez wywoływania AI; inne rozpoznane komendy odpowiadają **„To zadziała po zamknięciu tego okna.”**.

1. Przytrzymaj **⌃⌥Space** (Control + Option + spacja). Gdy zobaczysz falę, powiedz „Zapisz na półce. Przygotować pomysły do odcinka”. Puść skrót. W czasie trzymania pauzy nie wysyłają części zdania.
2. Przytrzymaj skrót jeszcze raz i powiedz „Pokaż półkę”. Możesz też kliknąć zakładkę przy mikrofonie albo wybrać **Półka Hyperglide** w menu.
3. Naciśnij **⌃⌥Space** krótko. Wpisz polecenie albo wybierz **Rozmowa ⌘D**. Po pauzie Hyperglide wysyła wypowiedź i słucha dalej. Długość pauzy zmienisz w **Voice**.

**Esc** anuluje nagrywanie podczas trzymania skrótu. Dwa naciśnięcia **Esc** w ciągu sekundy zatrzymują działające zadanie agenta. W **Settings → Shortcuts** można zmienić globalne skróty. W **Settings → Voice** wybierasz mikrofon tylko dla Hyperglide. Wyłączenie **Push-to-Talk Sounds** w menu wycisza sygnały początku i końca.

## Rozmowa i odpowiedzi

| Chcesz | Użyj | Co kończy wypowiedź |
| --- | --- | --- |
| Wydać jedno polecenie | Przytrzymaj **⌃⌥Space** | Puszczenie skrótu wysyła całość i wyłącza mikrofon |
| Dopytywać bez trzymania klawiszy | **⌃⌥D** w każdej aplikacji, **⌘D** w aktywnym pasku lub mikrofon | Pauza wysyła słowa. Kwadrat, kolejne **⌃⌥D** albo **⌘D** w aktywnym pasku wysyła ostatnie słowa i zamyka mikrofon |
| Podyktować tekst do pola w innej aplikacji | Dyktowanie macOS lub własne narzędzie do dyktowania | Oba tryby Hyperglide kierują wypowiedź do asystenta. Wpisanie tekstu w inne miejsce wymaga osobnego polecenia |

**⌃⌥D** pokazuje pasek, ale nie zabiera klawiatury: możesz dalej pisać w swojej aplikacji. Skrót zmienisz lub wyłączysz w **Settings → Shortcuts**. Głosem działa „Włącz rozmowę” i „Zakończ rozmowę”.

W rozmowie **Esc** wyłącza mikrofon i odrzuca bieżącą wypowiedź. Wcześniejsze polecenia mogły już wystartować. Kliknij ikonę dwóch kartek, żeby skopiować odpowiedź. **New Conversation** czyści historię paska, która mieści do 200 wiadomości w pamięci. Osobno zapisane notatki zostają.

### Wygląd paska

Wybierz **ikona fali w menu macOS → Wygląd paska** albo **Ustawienia → Zachowanie → Pasek i kulka**. W Ustawieniach zobaczysz podgląd na żywo. Zmiana działa od razu. Zachowuje szkic, rozmowę i model. Hyperglide zapamiętuje wybór po ponownym uruchomieniu.

<p align="center"><img src="images/bar-pl.png" alt="Pasek hybrydowy z odpowiedzią w dwóch krokach" width="560"></p>

1. **Hybrydowy** zostawia ostatnią odpowiedź nad polem rozmowy. Kliknij **Historia**, żeby przejrzeć starsze pytania. Kliknięcie starszego pytania zwija lub rozwija jego odpowiedź. **Zwiń** wraca do ostatniej odpowiedzi. Przytrzymanie skrótu pokazuje samą falę. Podczas rozmowy przez **⌘D** pod odpowiedzią pojawiają się Twoje słowa i licznik mikrofonu. W czasie pracy bez aktywnego mikrofonu albo szkicu mały wskaźnik z przyciskiem Stop zajmuje prawy górny róg. Odpowiedź i prośby o zgodę wracają na miejsce paska. Jeśli schowasz pasek, a kulka jest włączona, odpowiedź przyjdzie w dymku przy kulce. To domyślny widok w nowych instalacjach.
2. **Klasyczny** przywraca układ z wersji 0.3.0. Odpowiedź pojawia się pod dyktowanym tekstem. Po otwarciu pola do pisania widać historię z podpisami **Ty** i **Hyperglide**.

Przy włączonej kulce schowany pasek nie wraca sam z odpowiedzią. Wraca tylko z pytaniem o zgodę albo z błędem, który zakończył zadanie. Gdy kulka jest ukryta, wraca też z odpowiedzią. Kolor paska zmienisz w dziale [Wygląd](#wygląd).

### Nagrywanie i transmisje

Domyślnie pasek Hyperglide, okno **Półki Hyperglide**, kulka, dymek odpowiedzi oraz pytania o zgodę proszą system macOS o pominięcie ich podczas przechwytywania ekranu (niezależnie od wyglądu paska i **Trybu prezentacji**). Jeśli chcesz pokazać wybrane z nich na nagraniu lub transmisji, możesz włączyć osobne przełączniki w **Ustawienia → Zachowanie → Nagrywanie i transmisje**:

- **Pokaż pasek Hyperglide w nagraniach i transmisjach** (ang. **Show Hyperglide bar in recordings & streams**) - udostępnia wpisywanie promptów, mówienie, transkrypcję na żywo oraz odpowiedzi.
- **Pokaż Półkę Hyperglide w nagraniach i transmisjach** (ang. **Show Hyperglide Shelf in recordings & streams**) - udostępnia okno Półki wraz z zapisanym tekstem i zrzutami ekranu (zmiana działa od razu dla otwartego okna i nie otwiera go automatycznie).
- **Pokaż kulkę w nagraniach i transmisjach** (ang. **Show orb in recordings & streams**) - udostępnia kulkę, krótki podpis stanu i przycisk Stop.
- **Pokaż dymek odpowiedzi w nagraniach i transmisjach** (ang. **Show reply bubble in recordings & streams**) - udostępnia treść ostatniej odpowiedzi w dymku.
- **Pokaż pytania o zgodę w nagraniach i transmisjach** (ang. **Show approval questions in recordings & streams**) - udostępnia całe pytanie o zgodę (także treść wiadomości, odbiorców i nazwy plików) oraz kartę zgody na Apple Speech. Działa niezależnie od przełącznika paska. Karta pojawia się u widzów po ok. sekundzie. Gdy pasek jest ukryty, a w polu pytania o czynność jest tekst albo trwa dyktowanie, to pytanie zostaje ukryte.
- Każda z tych zgód jest **niezależna** i **tymczasowa dla bieżącego uruchomienia aplikacji** - wygasa po zamknięciu Hyperglide (zamknięcie samego okna Ustawień ani okna notatek jej nie resetuje).
- Gdy zgoda na pasek jest włączona, polecenie głosowe `„Rozpocznij nagrywanie”` nie chowa automatycznie otwartego paska. Ręczne ukrywanie („Ukryj pasek”, przycisk zamknięcia, skrót) działa bez zmian.
- **Karta modelu i menu kulki** zawsze zostają ukryte (Hyperglide prosi macOS o ich pominięcie). To samo dotyczy systemowych menu, arkuszy i alertów otwieranych z ukrytych okien, a ukryte powierzchnie nie pokazują systemowych podpowiedzi.
- **Tryb prezentacji** ma w Ustawieniach i w menu ikony fali dopisek **Do zamknięcia aplikacji**.
- Podczas nagrywania i transmisji zalecamy przechwytywanie **ekranu lub obszaru**, a nie pojedynczego okna aplikacji.
- **Ograniczenia:** przy wyłączonym przełączniku, a dla karty modelu i menu kulki zawsze, wykluczenie okna z przechwytywania jest prośbą do systemu macOS (*best effort*). macOS i programy do nagrywania nie gwarantują pełnego ukrycia okna w każdej konfiguracji. Zawsze sprawdź podgląd w nagrywarce przed startem nagrania lub transmisji, a przed włączeniem zgody pamiętaj, że wpisane polecenia, transkrypcja, odpowiedzi, pytania o zgodę (z treścią wiadomości, odbiorcami i nazwami plików) lub zapisany tekst i zrzuty na Półce będą widoczne dla odbiorców.

## Kulka

<p align="center"><img src="images/orb-pl.png" alt="Kulka: słucha, klika i pokazuje odpowiedź w dymku" width="820"></p>

Kulka to mały znak Hyperglide pod notchem. Na ekranie bez notcha stoi u góry na środku. Pokazuje, co się dzieje, i przynosi odpowiedzi. Rozmowa jest ta sama co w pasku.

| Chcesz | Zrób |
| --- | --- |
| Otworzyć pasek | Kliknij kulkę. Działa tak samo jak **⌃⌥Space** |
| Przesunąć kulkę | Przeciągnij ją, także na drugi monitor. Hyperglide zapamięta miejsce |
| Odstawić ją na miejsce | Kliknij ją dwa razy albo wybierz z menu **Wróć na miejsce** |
| Przerwać | Kliknij Stop po lewej stronie kulki. Widać go, gdy jest co zatrzymać |
| Zmienić model lub effort | Najedź na kulkę i kliknij **⋯** |
| Otworzyć menu | Kliknij kulkę prawym przyciskiem |

**Stany.** Gdy pasek jest schowany, pod kulką widać krótki podpis, np. „Słucham”, „Myślę”, „Czekam na zgodę”, „Gotowe” albo „Nie udało się”. W spoczynku podpisu nie ma. Pytania o czynności w zadaniu pojawiają się w karcie paska. Parowanie z agentem ma osobną kartę.

**Dymek z odpowiedzią.** Odpowiedź jest w jednym miejscu: w pasku, gdy jest otwarty, a w dymku, gdy jest schowany. W dymku możesz skopiować odpowiedź, przypiąć ją albo zamknąć. Przy długiej odpowiedzi kliknij **Pokaż całość**. Kliknięcie tekstu otwiera pasek. Nieprzypięty dymek po pewnym czasie znika sam. Najechanie myszą go zatrzymuje. Przypięty znika razem z rozmową, gdy zaczniesz nową.

**Pięć charakterów.** W **Ustawienia → Wygląd → Kulka** wybierzesz Falę, Kroplę, Luzaka, Klamrę albo Kadr. Tam zmienisz też kształt i wielkość. Na start działa Luzak.

**Ukrywanie.** Kulkę ukryjesz i pokażesz w **Ustawienia → Zachowanie → Pasek i kulka**, w **Ustawienia → Wygląd** i w menu ikony fali. Ukryjesz ją także w jej własnym menu. Bez kulki nadal wiesz, czy mikrofon słucha: ikona w pasku menu zmienia się wtedy w mikrofon, a menu podaje jego stan. Jest tam też **Zatrzymaj zadanie**.

Hyperglide prosi macOS o ukrycie kulki, dymka, karty modelu i menu, ale nie gwarantuje tego. Kulkę i dymek możesz osobno pokazać na jedną sesję. Szczegóły są w części [Nagrywanie i transmisje](#nagrywanie-i-transmisje).

## Wygląd

<p align="center"><img src="images/settings-pl.png" alt="Ustawienia, dział Wygląd: podgląd na żywo, sześć zestawów i kolory" width="720"></p>

Otwórz **Ustawienia → Wygląd**. Na górze jest podgląd na żywo. Zmiany zapisują się od razu.

1. Wybierz jeden z sześciu zestawów: Hyperglide, Aurora, Atrament, Notatnik, Poblask albo Cisza. Zestaw ustawia kolor, linię, grubość i ruch.
2. Zmień kolor. Masz osiem gotowych i własny. Jeśli własny kolor jest blisko koloru ostrzeżeń lub błędów, Hyperglide Cię uprzedzi.
3. Dobierz linię wskazówek: Czysta, Przejście, Pióro, Odręczna albo Blask. Niżej ustawisz jej grubość i ruch.
4. Wybierz podpis: **Sam tekst** albo **Na tle**, czyli na ciemnej płytce.

**Przywróć zestaw** cofa Twoje zmiany koloru, linii, grubości i ruchu do ostatnio wybranego zestawu. Przycisk pojawia się dopiero po takiej zmianie.

Wybrany kolor przejmuje cała aplikacja. Pytania o zgodę i ostrzeżenia zostają pomarańczowe, żeby zawsze było je widać.

## Mikrofon i model transkrypcji

1. W pasku kliknij koło zębate lub naciśnij **⌘,** i otwórz **Voice**. Model mowy wybierasz niezależnie od modelu, który odpowiada na Twoje pytania.
2. Wybierz [Parakeet TDT v3](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) albo Cohere Transcribe 2 Nano. Oba obsługują język polski. **Pobierz i użyj** pobiera brakujące pliki. **Wybierz** przełącza na już zainstalowany model. Na gotowość trzeba czasem poczekać podczas pierwszego uruchomienia. Apple Speech nie wymaga dodatkowego pakietu Hyperglide.
3. Ustaw **Polski** i mikrofon. Przycisk ze strzałką odświeża listę urządzeń. **Sprawdź mikrofon** rejestruje do sześciu sekund w pamięci, pokazuje sygnał i korzysta z gotowego modelu lokalnego, aby wypisać usłyszane słowa i spodziewane działanie. Ta próba nie wysyła nic do agenta. Zamknięcie okna, wyjście z Voice lub rozpoczęcie normalnego nasłuchu anuluje próbę.
4. Powiedz **„Ustaw poziom rozumowania na wysoki”**. Poza testem zmiana jest możliwa między zadaniami i tylko w zakresie obsługiwanym przez wybrany model. Powiedz „ustaw poziom rozumowania na średni”, żeby wrócić do Medium. Słowo „efekt” samo w sobie nie jest nazwą ustawienia.

Gdy model lokalny jest gotowy, przytrzymanie skrótu korzysta tylko z niego: w trakcie widzisz falę, a tekst pojawia się po puszczeniu. Dopóki model się ładuje, zastępuje go Apple Speech. Wyłącz **Przytrzymanie skrótu · transkrypcja bez Apple**, jeśli wolisz widzieć słowa na żywo. Jeśli ten przełącznik włączysz samodzielnie, Hyperglide przy niegotowym modelu odmówi nagrania, zamiast użyć Apple. Mikrofon włącza się już w chwili naciśnięcia skrótu, żeby nie ucinać pierwszego słowa. Krótkie naciśnięcie od razu kasuje to nagranie i wyłącza mikrofon. Rozmowa **⌘D** nadal korzysta z Apple do wyświetlania słów na żywo. Lokalna transkrypcja nie zmienia tego, dokąd trafia rozpoznane polecenie.

### Czuwanie: „Hej Hyperglide”

Możesz wydać polecenie bez skrótu: „Hej Hyperglide, otwórz Notatki”. Czuwanie włączysz, mówiąc „Włącz czuwanie”, albo w menu kulki, w menu na pasku systemu i w **Ustawienia → Głos → Czuwanie**. Pierwszy raz po starcie aplikacji karta mówi, co to oznacza, a mikrofon otwiera się dopiero po kliknięciu **Włącz**. Po samym „Hej Hyperglide” usłyszysz krótki sygnał i masz 8 sekund na polecenie.

- **Mikrofon jest otwarty cały czas.** macOS pokazuje pomarańczową kropkę, a przy kulce stoi podpis **Czuwam**.
- **Słucha tylko model Parakeet na tym Macu**, nawet gdy do dyktowania masz wybrany inny. Jeśli go nie masz, karta zaproponuje pobranie. Zdania bez hasła są od razu wyrzucane: nie są zapisywane i nigdzie nie wychodzą.
- **Hyperglide nie rozpoznaje, czyj to głos.** Polecenie może wydać każdy, kogo słychać, także głos z głośników. Dlatego głosem z czuwania niczego nie zatwierdzisz. Przy otwartym pytaniu działa tylko „Hej Hyperglide, nie”, „anuluj” i „stop”, a zgoda wymaga kliknięcia.
- **„Hej Hyperglide, stop”** zatrzymuje zadanie. Inne polecenie w trakcie zadania dopisuje się do niego, tak jak zwykły głos.
- **Wstrzymuje się samo**, gdy Mac jest zablokowany, ekran jest zgaszony, Hyperglide mówi albo mikrofonu używa inna jego funkcja. Przytrzymanie skrótu działa jak zawsze.
- **Działa do wyłączenia** („Wyłącz czuwanie”) albo zamknięcia Hyperglide. Po ponownym starcie jest wyłączone.

Zdanie, które brzmi jak opowiadanie o programie („Hej Hyperglide ma nową wersję”), nic nie zrobi. Dotyczy to też poleceń zaczynających się od „ma”, „to” albo „nie działa”: powiedz je inaczej. Słuchawki Bluetooth z otwartym mikrofonem grają gorzej, więc wybierz wtedy inny mikrofon.

## Własne komendy

W **Ustawienia → Komendy** możesz zmienić frazę startową albo dodać drugi sposób wywołania tej samej czynności. Lista jest w języku interfejsu, a komendy zawsze działają po polsku i po angielsku.

- **Ołówek przy wbudowanej komendzie** zmienia jej brzmienie. Przy „Wklej screen 4 do T3 Code” wpisz np. „Czwarty kadr”. Zapisz i sprawdź nową oraz starą frazę w polu **Sprawdź frazę bez uruchamiania…**. Stara fraza i jej angielska wersja wyświetlą lokalną wskazówkę. Inne rozpoznawane sformułowania i dodatkowe skróty nadal działają. Przywrócisz domyślną frazę strzałką lub przez **Przywróć oryginał**.
- **Plus** dodaje skrót obok obecnej frazy. Przy poleceniu z wielokropkiem dopowiedz tekst, np. treść wpisu. W swoich komendach ołówkiem zmienisz skrót, a koszem go usuniesz.
- **Dodaj komendę** pozwala też wybrać **Własne polecenie dla asystenta**. Taka instrukcja trafi po wywołaniu do modelu.

Własne frazy i instrukcje są zapisane lokalnie w ustawieniach aplikacji. Nie umieszczaj w nich haseł ani kluczy. Działania zachowują standardowe potwierdzenia, również przed startem nagrywania.

## Potwierdzanie czynności

<p align="center"><a href="images/consent-pl.png"><img src="images/consent-pl.png" alt="Trzy pytania: wysłanie wiadomości, usunięcie pliku bez skrótu Return i start nagrywania" width="820"></a></p>

W nowszych wydaniach nie ma osobnych trybów pracy - bezpieczeństwo opiera się na pytaniach o zgodę przed konkretną czynnością. W **Ustawienia → Zachowanie → Potwierdzanie działań** możesz włączyć **Pytaj przed każdą zmianą zewnętrzną**. Po 60 sekundach bez odpowiedzi pytanie wygasa jako odmowa. Włączenie **Zdalnego dostępu** wymaga wyłączenia tego przełącznika, co wpływa też na Twoje własne zadania.

Karta pytania o zgodę nazywa na przycisku to, co naprawdę się stanie: **Wyślij**, **Opublikuj**, **Usuń**, **Zapłać**, **Otwórz**, **Wklej**, **Nagrywaj** albo **Kontynuuj** (zawsze **Kontynuuj** dla pytań od AI, podpisanych **Pytanie od AI**). Ostrzeżenia i cel czynności zostają przypięte nad przewijaną treścią, a strona, aplikacja, element i okno stoją w osobnych wierszach. Ukryte znaki sterujące są usuwane z podglądu z ostrzeżeniem. Gdy karta jest ukryta przed nagraniem, a działa Tryb prezentacji albo zgoda na pokazanie paska lub pytań, nosi podpis **Poproszono o ukrycie**.

**Return i Enter nie zatwierdzają** usunięcia, płatności, wylogowania (`⇧⌘Q`), `⌘⌫`, ostrzeżenia systemowego, uruchomienia wiersza lub wklejenia w terminalu ani wpisania rozpoznanego niebezpiecznego polecenia gdziekolwiek. Znika wtedy znak Return, a zatwierdza kliknięcie albo spacja na przycisku (Tab z pustego pola idzie na **Anuluj**, potem na przycisk czynności). W pozostałych pytaniach Return działa tylko wtedy, gdy sam przeszedłeś do paska i pole jest puste (kliknięcie lub Return w pierwszych 0,4 s jest ignorowane).

**Groźna komenda na raty.** Hyperglide pamięta, co AI wpisało w danej linii, w każdej aplikacji. Gdy z kawałków powstaje groźna komenda, np. `rm -rf`, `sudo` albo pobranie z internetu od razu uruchomione, pyta, zanim linia będzie gotowa, i jeszcze raz przed Returnem, jeśli coś się w niej zmieniło. Po strzałkach, kliknięciu albo skrócie nie zna już dokładnej treści linii. Pyta wtedy przy Returnie, gdy któryś kawałek wyglądał groźnie, i mówi, że linii nie widzi. Gdy nie da się przeczytać całego okna, np. w Notatkach, karta mówi, że sprawdziła tylko to pole. Tam, gdzie Return może coś wysłać (strona, aplikacja webowa jak VS Code czy Claude, pole jednoliniowe, komunikator), Hyperglide zatrzymuje się wtedy przed Returnem, do końca zadania także w innych polach tej aplikacji. Gdy komenda ma wejść razem z Returnem, zatrzymuje się jeszcze przed wpisaniem. W terminalu wewnątrz innej aplikacji, np. edytora kodu, każdy Return i każde ⌘V pyta tak jak w Terminalu, o ile aplikacja zgłasza to pole jako terminal. Gdy AI pisze tekst o komendach takich jak `rm` czy `sudo`, pytań może być więcej niż wcześniej. Ta pamięć jest tylko w RAM, nie obejmuje pól haseł i kodów i znika po zadaniu, a gdy zatrzymał je limit kroków, po następnym.

Przed zatwierdzeniem wysyłki, publikacji, płatności lub usunięcia sprawdź, co ma się stać i w której aplikacji. Przy wiadomości sprawdź odbiorcę i treść, przy płatności także kwotę. Jeśli brakuje istotnych informacji, anuluj. Po zmianie formularza lub celu sprawdź go ponownie przed wydaniem kolejnego polecenia.

Na przykład przy przenoszeniu wpisu z Półki do T3 sprawdź jego numer oraz to, czy wybrano otwarte pole, czy nowy szkic. Własne skróty podlegają tym samym regułom. Esc odrzuca pytanie. Stop przerywa kolejne działania, ale nie cofa już wykonanych.

Tuż przed kliknięciem Hyperglide jeszcze raz sprawdza, co jest pod kursorem. Przy dwukliku robi to także przed drugim kliknięciem. Jeśli pojawił się tam ryzykowny przycisk, nie klika. Przy przeciąganiu liczy się przycisk, na którym upuszczasz. Pytanie podaje jego nazwę.

**Gdy wiadomość nie wyszła mimo zgody.** W niektórych czatach tytuł okna zmienia się sam, np. po nowej wiadomości. Hyperglide może wtedy przerwać wysyłanie, bo nie ma pewności, że to nadal ta sama rozmowa. Powtórz polecenie.

W tym trybie otwarcie T3 i wstawienie treści mają osobne pytania. Gdy pole jest zajęte, Hyperglide nie zastąpi zawartości schowka szkicem. Jeśli Screen Studio nie udostępnia identyfikatora trwającego nagrania, pauza, wznowienie, dodanie znacznika i zakończenie przez komendę są w tym trybie niedostępne. Użyj przycisków Screen Studio.

Gdy nazwa strony przypomina plik, np. „readme.md”, podaj pełny adres z `https://`, aby wskazać stronę internetową.

## Wskazówki na ekranie

Zapytaj „Gdzie zmienić model?”. Hyperglide może wskazać przycisk strzałką, podświetlić wartość, zaznaczyć narożniki sekcji albo zakreślić okrągłą kontrolkę. Rysuje cienkimi liniami w kolorze i stylu z działu [Wygląd](#wygląd). Przy braku podpisu używa nazwy kontrolki, jeśli jest dostępna i odpowiednia, albo krótkiej wskazówki. Ponowne oznaczenie tego samego celu zastępuje wcześniejszą figurę.

Przy dwóch lub więcej równocześnie oznaczonych celach Hyperglide pokazuje numery w kolejności wskazywania. Poprawienie podpisu tej samej kontrolki nie dodaje kolejnego kroku. Notatki i odręczne linie pozostają poza numeracją.

Podpis bez płytki dopasowuje się do wyglądu Maca: w jasnym jest ciemny, w ciemnym biały. W Trybie prezentacji podpis zawsze ma ciemną płytkę, żeby był czytelny na nagraniu.

Domyślnie ruch myszy o ponad 6 punktów usuwa wszystkie wskazówki. Pozostawione w bezruchu znikają 8 sekund po zakończeniu zadania. **Settings → Behavior → Screen drawings** pozwala wyłączyć każdą opcję oddzielnie. Aby zachować podpisy do nagrania, wyłącz obie i powiedz „Wyczyść adnotacje” po ujęciu. Rozpoczęcie kolejnego zadania także usuwa poprzednie oznaczenia.

## Półka Hyperglide

Powiedz „Pokaż półkę”, „Otwórz moją półkę” albo „Pokaż półkę w Hyperglide”. Możesz też wybrać **Półka Hyperglide** pod ikoną fali na pasku macOS. Wklejanie do T3 działa także przy zamkniętym oknie Półki.

Wpisy trafiają na ten Mac. Po zapisie zobaczysz „Zapisano na Półce Hyperglide”. Jeśli powiesz samo „Zapisz notatkę…”, Hyperglide poprosi o wskazanie miejsca. Aby użyć aplikacji Apple, powiedz wyraźnie „Otwórz Notatki Apple” lub „Zapisz w Notatkach Apple…”. Takie polecenie obsługuje asystent i może je przesłać wybranemu dostawcy AI.

| Powiedz albo wpisz | Co zapisuje lub otwiera Hyperglide |
| --- | --- |
| „Zapisz na półce. Lepszy początek filmu” lub „Dodaj do półki: Lepszy początek filmu” | Podyktowany tekst |
| „Zapisz ekran na półce” | Jeden zrzut całego ekranu pod kursorem w chwili wykonania komendy |
| „Zapisz ekran na półce z opisem. Podoba mi się animacja na dole” | Zrzut z własnym opisem |
| „Zapisz zaznaczenie na półce” | Tekst zaznaczony w aktywnym polu aplikacji, jeśli macOS go udostępnia |
| „Zapisz schowek na półce” | Skopiowany tekst lub obraz |
| „Pokaż półkę” | Wyszukiwarkę, podgląd, edycję i kopiowanie |
| „Skopiuj ostatni wpis z półki” | Najnowszy obraz albo tekst w schowku macOS, gotowy do wklejenia |

Hyperglide odczytuje schowek macOS wyłącznie na polecenie. Pomija pliki i treść oznaczoną jako poufna lub tymczasowa. Gdy aplikacja nie udostępnia zaznaczenia, użyj **⌘C** i powiedz „Zapisz schowek na półce”. W **Settings → Behavior** ustawienie **Screenshots → Never** blokuje zapis nowych zrzutów. Dla pojedynczych aplikacji możesz użyć **Ustawienia → Zachowanie → Bez zrzutów**.

Materiały są w `~/Library/Application Support/Hyperglide/Notes/`. Każdy folder wpisu zawiera `note.json` i opcjonalnie `image.jpg`. Przy obrazach od agentów `image.jpg` to podgląd, a obok niego jest oryginał w pliku `original.png` lub `original.jpg`. Pliki są lokalne i nie mają osobnego szyfrowania. Wyszukiwanie obejmuje treść, opis i nazwę aplikacji, bez OCR zdjęć. W oknie Półki **⌘N** tworzy wpis. Kliknięcie kosza wymaga potwierdzenia i przenosi cały folder wpisu do Kosza macOS. Domyślnie okno Półki prosi system macOS o pominięcie podczas przechwytywania ekranu; aby pokazać je na nagraniu lub transmisji, włącz **Ustawienia → Zachowanie → Nagrywanie i transmisje → Pokaż Półkę Hyperglide w nagraniach i transmisjach**.

**Kilka wpisów naraz.** Na liście Półki zaznaczasz jak w Finderze. **⌘-klik** dodaje lub odejmuje wpis, **⇧-klik** zaznacza zakres, a **⌘A** albo **Zaznacz wszystkie** bierze wszystkie wpisy widoczne przy obecnym filtrze i wyszukiwaniu. Strzałki zmieniają wpis, a z **⇧** rozszerzają zaznaczenie. Klawisz **Delete**, **⌘Delete** lub przycisk **Usuń** pyta raz, np. „Przenieść 5 wpisów do Kosza?”. Jeśli któregoś wpisu nie da się przenieść, zostaje zaznaczony, a komunikat podaje, ilu wpisów to dotyczy. **Esc** albo **Odznacz** wraca do jednego wpisu, a kolejny Esc zamyka okno. Wpis ukryty przez zmianę filtra lub wyszukiwania wypada z zaznaczenia.

## Model, effort i Astra

W pasku kliknij nazwę modelu, aby go zmienić. Kliknij poziom obok, aby odsłonić suwak. Przesuń kółko albo skorzystaj z klawiszy strzałek. Zmiana zachowuje szkic. Poziomy są dostępne dla Claude Code i obsługiwanych modeli Codexa. Hyperglide pamięta wybór dla każdego modelu Codexa.

To samo zrobisz przy kulce. Najedź na nią i kliknij **⋯** albo wybierz z jej menu **Model i effort…**. Na karcie są ostatnio używane pary modelu i poziomu, suwak oraz lista modeli. Parę włączasz jednym kliknięciem. Suwak widać tylko przy modelach z poziomami. W czasie zadania karta jest zablokowana, więc poczekaj na jego koniec.

- „Przełącz na Astrę” wybiera **Codex · GPT-6.3 Astra**.
- „Ustaw effort na wysoki” zmienia poziom na **High**. Dostępne wartości zależą od modelu.
- „Wróć do Sonneta” przywraca Claude Code.
- Wybierz **Ustawienia → AI → Dodaj dostawcę → Codex (logowanie ChatGPT)**. Jeśli masz już aktywną sesję w Codex CLI, Hyperglide pobierze listę modeli. W przeciwnym razie wybierz **Zaloguj przez ChatGPT** i dokończ logowanie w przeglądarce. Zmiana konta dotyczy również Codex CLI. OpenAI rozlicza dostęp przez API osobno.

**Astra Clips** wymaga osobnej zgody w ustawieniach, wybranej Astry, dostępnego skrótu, dozwolonych zrzutów, wejścia obrazu i uprawnienia do nagrywania ekranu. Włącz klipy, odtwórz materiał i trzymaj **⌃⌥V**. Po zwolnieniu skrótu lub po 10 sekundach Hyperglide przesyła do OpenAI do 20 klatek z ekranu pod kursorem i dźwięk systemowy. Mogą być widoczne i słyszalne inne aplikacje. Jeśli aplikacja z włączonym **Bez zrzutów** działa choćby przez część nagrania, cały klip jest bez dźwięku. Zmiana tej listy podczas nagrania odrzuca klip. Klip nie zawiera mikrofonu. W czasie nagrywania **Esc** odrzuca materiał. Po wysłaniu zatrzymanie analizy nie cofa transmisji. Wynik jest opisem do czytania, bez wykonywania poleceń.

### Gdy skończy się limit

Plany Claude i Codex mają limity. Gdy limit skończy się w trakcie zadania, może je dokończyć inne AI, które masz podłączone. Wybierz je w **Ustawienia → AI → Gdy skończy się limit**, w polach **Zamiast Claude** i **Zamiast Codex**, razem z konkretnym modelem. Model na pasku się od tego nie zmienia. Dopóki nikogo nie wybierzesz, limit zatrzymuje zadanie, a pasek pokazuje przycisk **Wybierz następcę**.

- **Zapytaj mnie** (na start): karta mówi, kto przejmie zadanie, co dostanie i kiedy wróci limit.
- **Przejmij sam**: do odnowienia limitu następca przejmuje zadania bez pytania. Gdy w czasie pracy aplikacji zmieni się jego adres, klucz albo konto, Hyperglide znów zapyta. Po ponownym starcie sprawdza sam adres.
- **Zatrzymaj zadanie**: nic nie trafia do innego AI.

Na karcie masz trzy przyciski:

- **Dokończ to zadanie**: zgoda tylko na to zadanie. Następne zapyta od nowa.
- **Używaj Codex do 14:00**: zgoda także na kolejne zadania, do odnowienia limitu albo zamknięcia Hyperglide.
- **Zatrzymaj**: koniec zadania. Tak samo działa **Esc**, „nie” lub „stop” powiedziane na głos i brak odpowiedzi przez 60 sekund.

Return nie zatwierdza tej karty, a głosem możesz tylko odmówić. Następca dostaje Twoje polecenia z tego zadania, listę wykonanych kroków i ekran. Nie dostaje wcześniejszej rozmowy. Twój wybór modelu się nie zmienia: pasek mówi, kto go zastępuje i do kiedy, a potem nowe zadania znów idą do niego.

Gdy nie wiadomo, czy ostatni krok się udał, np. wysłanie wiadomości, Hyperglide zatrzyma zadanie i poprosi Cię o sprawdzenie, zamiast oddawać je dalej. Wszystko to dotyczy limitów planu Claude i Codex, nie kluczy API.

### Jak zapisać połączenie API

W **Ustawieniach → AI** wybierz dostawcę lub własny serwer. Adres bazowy może zawierać port i ścieżkę, np. `https://gateway.example/v1`. Klucz wpisz w polu **Klucz API**. Hyperglide zapisze go w Pęku kluczy dopiero przy zapisie konfiguracji.

- **Zapisz** zachowuje konfigurację nieaktywnej usługi. Nadal korzystasz z dotychczasowego modelu.
- **Użyj modelu** zapisuje konfigurację i przełącza model. Przy edycji aktywnego połączenia wybierz **Zapisz i używaj**.
- **Usuń klucz** wymaga potwierdzenia. Do czasu zapisania zmian możesz cofnąć usunięcie.

**Odśwież modele** i **Testuj połączenie** mogą wysłać klucz z formularza jeszcze przed zapisem. Najpierw sprawdź adres odbiorcy. Test wysyła krótkie pytanie bez zrzutu ekranu i historii rozmowy. Dostawca może naliczyć opłatę. Jeśli lista modeli zwróci błąd 404, wpisz znany identyfikator w polu **Własny model**. Przy odmowie dostępu sprawdź klucz i uprawnienia konta.

## Screen Studio

W Screen Studio włącz lokalny serwer MCP. Wybierz wcześniej właściwy mikrofon, kamerę oraz dźwięk systemu.

| Komenda | Efekt |
| --- | --- |
| „Rozpocznij nagrywanie” | Hyperglide pyta o potwierdzenie. Screen Studio wybiera ekran pod kursorem w chwili rozpoczęcia. |
| „Dodaj marker” | Oznacza bieżący moment |
| „Wstrzymaj nagrywanie” albo „Zatrzymaj nagrywanie” | Pauza |
| „Wznów nagrywanie” | Kontynuacja |
| „Zakończ nagrywanie” | Zapis projektu i otwarcie w edytorze |
| „Status nagrywania” | Sprawdzenie stanu, czasu i liczby markerów oraz synchronizacja trybu prezentacji |
| „Wyczyść adnotacje” | Usunięcie rysunków Hyperglide |

Do nagrywania strzałek i podpisów wybierz **ekran albo obszar**. Przy pojedynczym oknie osobna nakładka Hyperglide może nie trafić do filmu. W **Zachowanie → Rysunki na ekranie → Tryb prezentacji** (ang. **Behavior → Screen drawings → Presentation Mode**) włącz tryb prezentacji przed ręcznym startem. Jeśli chcesz pokazać kroki bez znikania po ruchu myszą, wyłącz oba przełączniki usuwania. Powiedz np. „Wskaż po kolei, gdzie wybrać model, poziom rozumowania i przycisk wysyłania”. Po ujęciu powiedz „Wyczyść adnotacje” i wyłącz ręczny tryb prezentacji.

**Tryb prezentacji** (**Presentation Mode**) udostępnia adnotacje nagrywarce i wyłącza sygnały PTT, czytanie odpowiedzi, poświatę i przyciski usuwania. Hyperglide włącza go przy rozpoczęciu nagrania z własnego paska (jeśli zgoda **Pokaż pasek Hyperglide w nagraniach i transmisjach** jest wyłączona, pasek chowa się przy starcie nagrania). Jeśli nagrywasz ręcznie, użyj przełącznika w menu lub sprawdź status. Mikrofon Screen Studio może zarejestrować Twoje komendy. Po błędzie lub przekroczeniu czasu sprawdź status przed kolejną próbą.

## T3 Code

**Z Półki do T3**. „Wklej z półki do nowego wątku w T3” otwiera nowy szkic w bieżącym kontekście T3 Code. Możesz też powiedzieć „Skopiuj ostatni wpis z półki i wklej go do nowego wątku w T3 bez wysyłania”. Jeśli masz już otwarte puste pole wiadomości, użyj „Wklej z półki do T3” lub „Półka do T3”. Obie komendy rozpoznają również wymowę „te trzy”.

**Jak liczyć wpisy.** Półka numeruje Twoje wpisy od najnowszego. Grupa **Od agentów** ma osobne oznaczenia A1, A2… Dodanie wpisu przez agenta nie zmienia Twojej numeracji. „Wpis” liczy wszystkie Twoje wpisy, „screen” liczy obrazy, a „tekst” wpisy bez obrazu. Obraz ze schowka też ma numer screena. Filtry **Wszystkie**, **Screeny** i **Teksty** oraz wyszukiwanie zachowują oba numery. Po dodaniu lub usunięciu wpisu numery mogą się zmienić.

Załóżmy, że na Półce masz od góry obraz A, tekst, obraz B z opisem „Poprawić przycisk”, obraz C i obraz D. Gdy T3 jest na pierwszym planie i masz otwarte puste pole wiadomości, możesz użyć krótkiej komendy.

| Powiedz | W szkicu T3 |
|---|---|
| „Wklej drugi wpis” | Tekst z pozycji 2 |
| „Wklej pierwszy tekst” | Ten sam tekst |
| „Wklej drugi screen” | Sam obraz B z pozycji 3 |
| „Wklej drugi screen z opisem” | Obraz B z pozycji 3 i „Poprawić przycisk” |
| „Wklej drugi wpis z opisem” | W tym przykładzie próba zatrzyma się, bo wpis 2 jest tekstem |
| „Wklej screen 4 do T3 Code” | Obraz D z pozycji 5, bez opisu |

**Dwa monitory.** Hyperglide pobiera materiał z lokalnego archiwum. Możesz zostawić Półkę na innym ekranie albo ją zamknąć. Przy krótkiej komendzie, także „Wklej screen 4 do T3 Code”, najpierw ustaw kursor w pustym szkicu T3. Jeśli widzisz pole odpowiedzi na pytanie, wróć do pola nowej wiadomości. W razie odmowy sprawdź treść szkicu i powtórz komendę z tym samym numerem.

**Pełne komendy.** Powiedz „Wklej drugi wpis z półki do T3” lub „Wklej drugi screen z opisem z półki do nowego wątku w T3 Code”. Działają też przy zamkniętym oknie Półki. Jeśli powiesz „Wklej drugi screen z półki do obecnego wątku w T3”, Hyperglide użyje wyłącznie pustego pola, które było aktywne w T3 w chwili przyjęcia komendy. Zmiana wątku przerwie próbę. Bez numeru Hyperglide używa zaznaczonego wpisu na otwartej Półce lub najnowszego wpisu po jej zamknięciu. Gdy zaznaczysz kilka wpisów, nie zgaduje: prosi o wybranie jednego albo podanie numeru. „Wklej screen z półki do nowego wątku w T3 Code” i przycisk **Do T3** dołączają tylko obraz.

**Opis obrazu.** Przy obrazie wybierz **Dodaj opis** lub **Edytuj opis**, wpisz tekst i zapisz. „Z opisem” dołącza opis tego konkretnego obrazu. Jeśli brakuje opisu, Hyperglide zatrzyma próbę. Aby wkleić sam obraz, powtórz tę samą komendę z tym samym numerem, pomijając „z opisem”. Gdy w szkicu pojawi się tylko obraz, sprawdź pole wiadomości przed kolejną próbą.

Hyperglide otwiera szkic i sprawdza puste pole. Tekst wstawia bezpośrednio. Dla obrazu używa na chwilę schowka macOS i przywraca poprzednią zawartość, o ile w międzyczasie nikt nie skopiował czegoś nowego. Menedżer schowka może zachować kopię. Hyperglide nie naciska Entera. T3 może zapisywać szkice zgodnie z własnymi ustawieniami.

**Własnymi słowami.** Przy modelu podłączonym przez API albo przez Claude Code możesz też powiedzieć „Weź, proszę, wklej screen jeden z półki” albo „Chciałbym skopiować ostatni tekst z półki”. Zdanie musi nazywać półkę i wpis oraz prosić o jedną czynność: wklej, skopiuj albo pokaż. Model wskazuje wpis, a Hyperglide sprawdza, czy odpowiedź zgadza się z Twoim zdaniem, i dopiero wtedy wykonuje komendę. Jeśli nie podasz numeru, a pasuje kilka wpisów, przed wklejeniem albo skopiowaniem zobaczysz pytanie z numerem i opisem wpisu wybranego przez model. Gdy coś się nie zgadza, zobaczysz dotychczasową podpowiedź i nic się nie wykona. Co dostaje model, opisuje sekcja [Prywatność](#prywatność).

**Własna fraza.** W **Ustawienia → Komendy → Półka Hyperglide** kliknij plus przy wariancie z opisem lub bez niego. Wybierz, czy wklejasz do otwartego pola, czy do nowego wątku. Wpisz np. „Materiał do kodu”, zapisz i sprawdź frazę w podglądzie. W swoich komendach ołówkiem zmienisz frazę lub akcję, a koszem usuniesz skrót. Wpis na Półce pozostanie bez zmian.

Jeśli nie widzisz miniatury, sprawdź bieżący szkic przed ponowieniem. Możesz użyć **Kopiuj obraz** i ręcznie wkleić załącznik przez **⌘V**.

**Z dyktowania do T3**

„Otwórz T3 Code” uruchamia aplikację lub przenosi ją na pierwszy plan. „Wpisz w T3 Code. Przygotuj testy do tej zmiany” przygotowuje szkic. Hyperglide wkleja go tylko po wykryciu pustego pola wiadomości. W innych przypadkach zastępuje zawartość schowka szkicem i informuje o **⌘V**. Wysyłka, wybór projektu, wątku i agenta pozostają po Twojej stronie.

## Nazwa w komendach

W komendach z nazwą aplikacji, np. „Otwórz ustawienia Hyperglide” albo „Włącz rozmowę z Hyperglide”, działa też dawna nazwa Glide. Rozpoznawane są typowe zapisy mowy: „hyper glide”, „hajperglajd”, „hajper glajd” i „hiperglajd”.

## Polecane ustawienia

Nowe instalacje startują z poniższymi wartościami domyślnymi (wcześniej zapisane ustawienia użytkownika zawsze mają pierwszeństwo):

| Ustawienie | Wartość domyślna | Dlaczego |
| --- | --- | --- |
| Model | `sonnet` (Balanced) | Daje wyższą skuteczność w wieloetapowych zadaniach na ekranie przy zachowaniu dobrej szybkości. |
| Effort | `low` | Ogranicza opóźnienie na myślenie między kolejnymi krokami sterowania. |
| Max steps per task | `80` | Zapewnia zapas kroków dla dłuższych zadań bez przedwczesnego przerywania. |
| Wygląd paska | Hybrydowy | Zachowuje ostatnią odpowiedź nad polem wpisywania i zwija się podczas pracy. |
| Kulka | Włączona (Luzak) | Pokazuje, co się dzieje, i przynosi odpowiedź bez otwierania paska. |
| Pauza rozmowy (⌘D) | `0,7 s` (Stała pauza) | Szybko wysyła krótkie polecenia głosowe w przewidywalnym momencie. |
| Model mowy | `Parakeet TDT v3` | Działa szybko na Neural Engine, obsługuje szeroki zestaw języków (w tym polski) i korzysta z fallbacku Apple dla nieobsługiwanych języków. |
| Język | Systemowy | Dopasowuje się automatycznie do języka macOS, dopóki nie wskażesz innego. |
| Start z systemem | Wyłączony | Nie dodaje aplikacji do elementów logowania bez wyraźnej zgody użytkownika. |
| Log pomiarów | Wyłączony | Nie zapisuje plików pomiarowych na dysku, dopóki świadomie go nie włączysz. |
| Custom instructions | Puste | Pozwala zacząć bez narzuconych reguł i dopisać własne preferencje. |

> **Wskazówka:** Kto mówi z namysłem i robi dłuższe przerwy między myślami, może wydłużyć pauzę rozmowy do `1,5 s` albo włączyć wykrywanie ciszy (**Settings → Voice → Koniec wypowiedzi (⌘D) → Automatycznie (cisza)**).

Opcjonalny, neutralny szablon do wklejenia w **Custom instructions**:

```text
Odpowiadaj w tym samym języku, w którym zadaję polecenie (po polsku lub po angielsku).
Pisz zwięźle i konkretnie - podawaj efekt działania albo dokładną przyczynę blokady.
Przed wysłaniem wiadomości lub e-maila, zakupem, wysłaniem formularza albo usunięciem plików zatrzymaj się i poproś o potwierdzenie.
Gdy pytam „jak” albo „gdzie” coś zrobić w aplikacji, wskaż elementy na ekranie strzałkami lub podświetleniem zamiast klikać za mnie.
```

## Zapis ustawień

Zmiany zapisują się same, a stopka Ustawień pokazuje **Autozapis**. Hyperglide sprawdza na dysku, czy macOS naprawdę je zapisał. Jeśli nie, w Ustawieniach, w menu ikony fali i w kreatorze zobaczysz **Nie udało się zapisać ustawień** z radą **Uruchom Maca ponownie.** Zamykanie aplikacji z menu albo przez **⌘Q** pyta wtedy **„Tych zmian macOS nie zapisał. Zamknąć mimo to?”**, a aktualizacja czeka.

Sześć ostrzejszych wyborów prywatności jest zapisanych także osobno, więc zostają nawet po nieudanym zapisie: cofnięta zgoda na Klipy Astry i na Apple Speech, zrzuty ustawione na **Nigdy** (ogólnie lub dla jednego dostawcy), wyłączone rozpoznawanie komend przez model, włączone pytanie przed każdą zmianą oraz mówienie bez Apple. Gdy nie uda się zapisać nawet tego, zobaczysz **Nie udało się tego zapisać na stałe**.

Gdy przy starcie nie da się odczytać ustawień, Hyperglide niczego nie zmienia, robi kopię (trzyma najwyżej trzy) i otwiera okno **„Nie mogę odczytać Twoich ustawień. Nic nie zostało zmienione.”** z przyciskami **Pokaż kopię**, **Spróbuj ponownie** i **Zamknij**. **Zacznij od nowych ustawień** pojawia się od razu przy uszkodzonym pliku, a przy nieudanym odczycie dopiero, gdy nie pomogło ponowne uruchomienie Maca. Klucze API i Półka zostają, a o zgody aplikacja zapyta od nowa.

## Agenci i zadania

W **Ustawienia → Agenci** zgody **Półka**, **Skille** i **Zadania** są na każdej nowej karcie parowania domyślnie wyłączone i ustawiane osobno. Zgoda **Zadania** działa wyłącznie przy trwałym połączeniu **T3 Code na tym Macu** z zaznaczoną opcją **Zapamiętaj połączenie** i wymaga **Claude Code 2.1.358+** w T3 Code. Połączenie obejmuje wszystkie obecne i przyszłe projekty T3 na tym Macu. Przy włączonym **Zdalnym dostępie** zadania mogą ruszać bez osobnego pytania w jednej dozwolonej aplikacji. Klucz wkleja się tylko jako wartość zmiennej z zaznaczonym **Secret**.

### Co wybrać na Macu

1. W **Ustawienia → Agenci** połącz **T3 Code na tym Macu** z opcją **Zapamiętaj połączenie** i włącz zgodę **Zadania** osobno od **Półki** i **Skilli**.
2. W sekcji **Dozwolone aplikacje** kliknij **Dodaj aplikację…** i wybierz zainstalowaną aplikację, którą chcesz dodać, na przykład Notatki. Na macOS 27.3 lub nowszym użyj **Uruchom i sprawdź**, jeśli przycisk jest widoczny. Działająca aplikacja może zostać sprawdzona automatycznie.
3. Jeśli chcesz ukryć obraz wybranej aplikacji, włącz ją w **Ustawienia → Zachowanie → Bez zrzutów**. Przy takiej pozycji na liście pojawi się dopisek **Bez zrzutów, na karcie same kroki**.
4. W sekcji **Zdalny dostęp** wybierz **Godzina**, **8 godzin** albo **Do wyłączenia** i kliknij **Włącz zdalny dostęp**. Gdy masz włączone **Pytaj przed każdą zmianą zewnętrzną**, trzeba najpierw kliknąć **Wyłącz pytanie**, co dotyczy również Twoich własnych zadań.

### Przykład polecenia

W rozmowie z Claude Code w T3 Code możesz wysłać takie polecenie dla jednej dozwolonej aplikacji, tutaj Notatek.

```text
Użyj Hyperglide w aplikacji Notatki, sprawdź najnowszą notatkę ze słowem „Zakupy” i streść jej pozycje bez zmieniania treści.
```

### Co robić na telefonie

Otwórz ten sam wątek w T3 Code i wyślij polecenie. Na karcie widzisz stan zadania (**W trakcie**, **Gotowe**, **Twoja kolej**, **Przerwane** albo **Nie udało się**) i listę kroków. Podgląd aplikacji i zrzuty zależą od ustawień oraz uprawnień macOS. Przy włączonym **Bez zrzutów** albo gdy aplikacja nie jest na wierzchu, widzisz same kroki bez obrazu. **Pokaż wynik** służy do obudzenia uśpionej rozmowy, a T3 prosi wtedy o wysłanie krótkiej wiadomości. Odzyskanie wyniku po zamknięciu wątku nie jest gwarantowane. Sprawdzono z telefonu jedno zadanie w Kalkulatorze. Karta przez całą próbę pozostawała bez obrazu.

### Kto co widzi

- Agent zlecający (Claude Code w T3 Code) dostaje identyfikator zadania, stan, powód zakończenia i pole `changed`, bez obrazu i odpowiedzi. Pole `changed` mówi, czy Hyperglide wpisywał, zmieniał pole lub przeciągał (`yes`), tylko klikał lub naciskał klawisze (`unknown`), czy nic z tych rzeczy (`no`), bez potwierdzania skutku. Przy odmowie może też dostać listę dozwolonych aplikacji, więc nie dodawaj aplikacji o nazwach, których nie chcesz ujawniać. Tekst odpowiedzi otrzyma dopiero po wybraniu **Przekaż agentowi** i potwierdzeniu wysyłki w T3 Code, co może przekazać tę treść dostawcy modelu agenta.
- Właściciel widzi kartę w rozmowie, czyli stan, listę kroków, podgląd aplikacji (zależnie od ustawień i uprawnień, albo same kroki przy **Bez zrzutów**) oraz treść odpowiedzi.
- Model Hyperglide dostaje polecenie, listę elementów i możliwy tekst z tej jednej aplikacji. Otrzymuje też jej zrzuty, chyba że aplikacja ma włączone **Bez zrzutów**. Nie zostawiaj czułych danych w aplikacji, w której pozwalasz pracować zadaniom.

### Jak przerwać i wyłączyć zdalny dostęp

Trwające zadanie zatrzymasz przyciskiem **Zatrzymaj** na karcie albo ruchem myszy lub klawiszem na Macu. Usunięcie aplikacji z listy **Dozwolone aplikacje** także od razu kończy zadanie. Aby zakończyć dostęp, kliknij **Wyłącz** w **Ustawienia → Agenci → Zdalny dostęp** albo wybierz **Wyłącz zdalny dostęp** w menu ikony fali. Wyłączenie działa od razu i kończy trwające zadanie, a wyniki zakończonych zadań nadal odczytasz w T3 Code.

### Bez zrzutów

W **Ustawienia → Zachowanie → Bez zrzutów** wyłączasz obraz wybranych aplikacji z nowych zrzutów. Gdy chroniona aplikacja działa choćby przez część nagrania, cały klip Astry jest bez dźwięku. Zmiana listy podczas nagrania odrzuca klip. Gdy choć jedna aplikacja ma ten przełącznik, ze zrzutów znikają też powiadomienia, Dock i tapeta. Tekst aplikacji nadal może trafić do wybranego modelu AI, a wcześniejsze wpisy na Półce zostają. Jeśli nie da się odczytać listy, Hyperglide nie robi żadnych zrzutów, dopóki nie włączysz wybranych aplikacji i nie klikniesz **Zatwierdź listę**.

### Ograniczenia prywatności i czasu

Zadanie ma się zatrzymać przed wysłaniem, zakupem, usunięciem, publikacją, nadpisaniem lub wpisaniem hasła. Może przeoczyć nieopisany przycisk.

Aplikacje z grupy **Zawsze zamknięte** nie mogą trafić na listę dozwolonych. Należą do nich Hyperglide, agenci, terminale, edytory uruchamiające kod, przeglądarki, aplikacje obsługujące adresy WWW, strony zapisane jako aplikacje, Finder, Ustawienia systemowe, menedżery haseł, automatyzacja i zdalny ekran.

**Zdalny dostęp** jest zawsze wyłączony po restarcie Hyperglide albo Maca. Gdy jest włączony, Hyperglide trzyma włączony ekran i nie zmienia ustawień blokady Maca, więc każda osoba, która podejdzie, może go użyć.

Jedno zadanie działa w jednej aplikacji i kończy się najpóźniej po 10 minutach. Przerywa się też po 3 minutach bez pytania agenta o wynik, po zablokowaniu lub uśpieniu Maca, gdy inny program będzie na wierzchu drugi raz albo dłużej niż 5 sekund, a także po użyciu myszy lub klawiatury na Macu. Podgląd na karcie zakrywa się po 5 sekundach bez nowego obrazu. Wyniki pozostają w pamięci do 24 godzin od początku zadania i mogą zniknąć wcześniej po cofnięciu zgody, zamknięciu Hyperglide lub przekroczeniu 50 wpisów.

## Prywatność

**Połączeni agenci.** Dostęp do **Półki**, **Skilli** i **Zadań** jest domyślnie wyłączony. Po Twojej zgodzie agent z dostępem do **Półki** lub **Skilli** może czytać całą Półkę lub zatwierdzone skille, a odczytana treść może trafić do dostawcy jego modelu. Może też dodawać wpisy i proponować dodanie, zmianę lub usunięcie skilla, przy czym każdą propozycję zatwierdzasz osobno. Zgoda **Zadania** dotyczy tylko trwałego połączenia **T3 Code na tym Macu** przy włączonym **Zdalnym dostępie**, co opisuje sekcja [Agenci i zadania](#agenci-i-zadania). **Odłącz** kończy dostęp od razu, ale nie cofa tego, co agent już dostał.

Polecenia rozpoznane lokalnie obsługuje aplikacja. Swobodny tekst trafia do wybranego modelu wraz z kontekstem ekranu zgodnie z ustawieniami. Błąd rozpoznania mowy może sprawić, że fraza zostanie potraktowana jako swobodny tekst. Wpis dodany przez **⌘N** na Półce też może przeczytać agent z dostępem do Półki. Rozpoznawanie na żywo używa mechanizmów Apple, które mogą skorzystać z serwerów Apple. W zwykłym trybie gotowy model lokalny przygotowuje ostateczny tekst. Jeśli nie zdąży lub zwróci nieprawdopodobny zapis, Hyperglide korzysta z transkrypcji Apple. W trybie przytrzymania bez Apple nie ma tego przełączenia. Codex może dołączać globalne instrukcje z `~/.codex/AGENTS.md`. Konto ChatGPT ma własne limity.

**Czuwanie.** Gdy je włączysz, mikrofon jest otwarty, dopóki go nie wyłączysz albo nie zamkniesz Hyperglide. Dźwięk zostaje w pamięci, a mowę rozpoznaje model Parakeet na tym Macu. Zdania bez „Hej Hyperglide” znikają od razu: nie trafiają do logów, na dysk, do Apple ani do AI. Polecenie po haśle działa jak wpisane, więc może trafić do wybranego modelu.

**Gdy zadanie przejmuje inne AI.** Jeśli limit Claude lub Codex skończy się w trakcie zadania, a Ty zgodzisz się na karcie albo masz włączone **Przejmij sam**, wskazane AI dostaje Twoje polecenia z tego zadania, listę wykonanych kroków i ekran. Listę pisze Hyperglide. Tekst wpisany w pola (od trzech znaków) jest z niej usuwany, także gdy powtarza go przycisk albo podpowiedź. Wcześniejsza rozmowa i odpowiedzi poprzedniego modelu nie są wysyłane. Dopóki karta czeka, nic z zadania nigdzie nie trafia.

**Półka i model.** Gdy poprosisz o wpis z Półki słowami, których Hyperglide nie zna („Weź, proszę, wklej screen jeden z półki”), a aktywny jest model podłączony przez API albo Claude Code, wybrany model dostaje osobne, jednorazowe zapytanie. Zawiera ono Twoje zdanie, spis najwyżej 50 Twoich najnowszych wpisów bez grupy **Od agentów** (numer, rodzaj, aplikacja, zaznaczony wiersz) i **opisy screenów**, skrócone do 120 znaków. To zapytanie nie zawiera obrazów ani treści notatek tekstowych, zaznaczeń i wpisów ze schowka. Spis nie trafia do zwykłych zadań asystenta. Zanim pójdzie pierwszy raz, Hyperglide raz o tym poinformuje. Wyłączysz to przełącznikiem **Ustawienia → Komendy → Model rozpoznaje komendy, których nie znam**. Ten przełącznik nie zmienia dostępu agentów do Półki. Przy Claude Code spis trafia do osobnego, jednorazowego procesu bez narzędzi. Codex i OpenCode nie rozpoznają tych komend.

Wpis wklejony do aplikacji jest od tej chwili na ekranie. Może trafić do modelu w kolejnym zadaniu, tak jak po ręcznym wklejeniu.

**Aktualizacje.** Przy starcie i raz dziennie Hyperglide sprawdza na GitHubie, czy jest nowsza wersja. GitHub widzi wtedy Twój adres IP i wersję aplikacji, nic więcej. Nowa wersja pobiera się, też z GitHuba, dopiero po Twoim kliknięciu. Sprawdzanie wyłączysz w **Ustawienia → Zachowanie → Aktualizacje**. **Sprawdź teraz** dalej tam działa.

Przed zrzutem usuń z ekranu poufne treści. Hyperglide pomija wartości zabezpieczonych pól w drzewie dostępności. Widoczne informacje mogą jednak zostać uwiecznione na obrazie.

## Wymagania

- **macOS 14+, Apple Silicon** - lokalne modele mowy (Parakeet TDT v3 i Cohere Transcribe 2.0 Nano) działają przez Core ML na układzie Neural Engine.
- `scripts/build_app.sh` buduje paczkę wyłącznie dla `arm64` i na Macach Intel kończy się komunikatem błędu. Bezpośrednie budowanie ze źródeł przez `swift build` na Intelu nie było weryfikowane i nie jest wspierane.
- Xcode 26+ (Swift 6.2+) lub zgodne narzędzia wiersza poleceń do zbudowania paczki przez `scripts/build_app.sh` (korzysta z `Package@swift-6.2.swift`, budując wyłącznie rozpoznawanie mowy z FluidAudio).

## Budowanie i weryfikacja

```sh
nice -n 15 swift test -j 1
nice -n 15 bash scripts/build_app.sh
codesign --verify --deep --strict build/Hyperglide.app
open build/Hyperglide.app
```

Zamknij wcześniej drugą uruchomioną kopię aplikacji, bo obie używają tych samych skrótów. Hyperglide używa własnego identyfikatora `app.hyperglide.mac` oraz folderów `~/Library/Application Support/Hyperglide` i `~/Library/Caches/Hyperglide`, dzięki czemu nie koliduje z oryginalnym Glide. Przy pierwszym uruchomieniu przenosi jednorazowo ustawienia, klucze z Pęku kluczy, notatki, pobrane modele mowy i logi pomiarów ze starszych wydań (bez nadpisywania nowych danych i bez kasowania starej domeny ustawień). Zmiana identyfikatora wymaga ponownego nadania uprawnień macOS oraz ponownego włączenia opcji **Uruchamiaj przy starcie systemu** (element logowania `SMAppService` jest powiązany z identyfikatorem aplikacji).

Testy z prawdziwym kontem Codex i lokalnym Screen Studio są opcjonalne. Pierwsze wysyłają syntetyczny tekst, obrazy i audio do OpenAI. Drugie odczytują stan dostępności nagrywania.

```sh
GLIDE_CODEX_SMOKE=1 SCREEN_STUDIO_LIVE=1 nice -n 15 swift test -j 1
```
