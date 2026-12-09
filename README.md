<div align="center">

<img src="docs/icon.png" width="120" alt="Familiar" />

# Familiar

**Тихий помощник для macOS, живущий в строке меню.**

Прячет лишние значки в строке меню, как Bartender, управляет поведением Safari — и задуман как место для других мелких системных удобств.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-111111?logo=apple&logoColor=white)
![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)
![SwiftUI · AppKit](https://img.shields.io/badge/SwiftUI%20·%20AppKit-2C2C2C)
![Лицензия MIT](https://img.shields.io/badge/Лицензия-MIT-3DA639)

</div>

---

Familiar работает в фоне: значок в строке меню, без иконки в Dock. Настроил один раз — и забыл.

## Возможности

### 🪟 Окно Safari не закрывается на последней вкладке

Когда в окне осталась одна вкладка и ты жмёшь <kbd>⌘</kbd> + <kbd>W</kbd>, Safari обычно закрывает всё окно. Familiar перехватывает это: открывает новую пустую вкладку и закрывает старую — окно остаётся на месте. Если вкладок несколько, поведение обычное.

### 🔀 Переключение профилей Safari по горячей клавише

Назначь свою комбинацию в настройках и переключайся между профилями Safari одним нажатием, по кругу. Familiar поднимает уже открытое окно нужного профиля (а если такого нет — открывает одно). Профили в Safari недоступны для AppleScript, поэтому переключение работает через Accessibility.

### 🧹 Скрытие значков в строке меню (macOS 27)

Как Bartender: в настройках у каждого приложения со значком в строке меню выбирается место — **видно**, **в панели** или **скрыто**.

- **Панель** открывается кликом по значку Familiar (или своим хоткеем) — в ней настоящие значки приложений «в панели»; клик по значку открывает его меню на обычном месте.
- **Часы, Пункт управления, батарея, Wi‑Fi** остаются системными. Центр уведомлений по клику на часы открывается как обычно — спрятанные значки при этом не мелькают.
- **«Сейчас играет»** macOS в этом режиме не показывает — Familiar ставит свой значок ▶, который открывает настоящую панель «Сейчас играет».
- Меню Familiar — правым кликом по его значку. Значок Familiar можно сменить в настройках.

Ограничения (общие для всех таких программ на macOS 27): прячется приложение целиком, а не отдельный значок; приложения не из `/Applications` прятать нельзя — пока скрытие включено, их значки пропадают совсем. Работает на закрытом API Apple и может сломаться с обновлением macOS.

## Установка

Готового бинарника в репозитории нет — `.app` собирается из исходников.

### 1. Сборка

Нужны [XcodeGen](https://github.com/yonaskolb/XcodeGen) и Xcode.

```bash
brew install xcodegen
./build.sh                 # генерирует проект, собирает Release и пакует dist/Familiar.dmg
```

`build.sh` подписывает сборку личным сертификатом «Familiar Local Signing» из связки ключей, если он есть, — тогда выданные разрешения переживают обновления. Без него подпись ad-hoc, и после каждой пересборки разрешения нужно выдавать заново. Сертификат создаётся один раз:

```bash
cat > cert.cnf <<'EOF'
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = Familiar Local Signing
[ ext ]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cert.cnf
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out familiar.p12 -passout pass:familiar -name "Familiar Local Signing"
security import familiar.p12 -k ~/Library/Keychains/login.keychain-db -P familiar -T /usr/bin/codesign
rm key.pem familiar.p12
```

### 2. Установка

1. Открой `dist/Familiar.dmg`, перетащи `Familiar.app` в «Программы».
2. При первом запуске macOS предупредит о непроверенном разработчике (приложение не из App Store) — открой через правый клик → «Открыть».
3. Выдай разрешения, когда система попросит (см. ниже).

Для разработки в Xcode:

```bash
xcodegen generate
open Familiar.xcodeproj
```

## Разрешения

Familiar работает вне песочницы (нужно для перехвата клавиш и управления Safari). При первом запуске система попросит:

- **Универсальный доступ (Accessibility)** — для перехвата <kbd>⌘</kbd> + <kbd>W</kbd> и горячих клавиш, а также для переключения профилей.
- **Автоматизация → Safari** — для управления вкладками.
- **Запись экрана** — для скрытия значков: Familiar делает снимок строки меню, чтобы значки не мелькали при клике по часам, и снимает картинки значков для панели. Раз в месяц macOS переспрашивает это разрешение — так она поступает со всеми программами, снимающими экран.

Без этих разрешений значок в строке меню будет приглушённым, а функции — неактивными.

## Архитектура

| Файл | Назначение |
| --- | --- |
| `main.swift` | Точка входа, режим `.accessory` (только строка меню) |
| `AppDelegate.swift` | Значок, меню, окно настроек |
| `AppState.swift` | Состояние и настройки — единый источник правды |
| `TabGuard.swift` | Перехват ⌘W и управление вкладками Safari |
| `ProfileSwitcher.swift` | Переключение профилей Safari через Accessibility |
| `Hotkey.swift` | Глобальные горячие клавиши (Carbon) |
| `MenuBarHider.swift` | Скрытие значков строки меню: места приложений, панель |
| `MenuBarRestriction.swift` | Закрытый API macOS 27, который прячет значки |
| `SystemItemBridge.swift` | Клики по часам, батарее, Wi‑Fi, пока значки спрятаны |
| `MenuBarCurtain.swift` | «Стоп-кадр» строки меню, чтобы значки не мелькали |
| `MenuBarPanel.swift` | Панель со значками «в панели» |
| `NowPlayingStandIn.swift`, `MediaActivity.swift` | Замена «Сейчас играет» |
| `SettingsView.swift` | Окно настроек (SwiftUI) |

Новые функции добавляются такими же отдельными модулями; ядро (`AppState`, `Hotkey`) от Safari не зависит.

## Требования

macOS 13 (Ventura) и новее — из-за `SMAppService` (автозапуск) и профилей Safari. Скрытие значков — для macOS 27 и только когда Familiar лежит в `/Applications`.

## Лицензия

[MIT](LICENSE).
