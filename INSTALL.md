# Установка клиента «Тихий» (tiho-client)

Клиент — отдельное приложение (Flutter) для Linux x64 и Android; macOS —
экспериментально (см. ниже). Самодостаточен: адрес сервера и токен вводятся на
экране входа при первом запуске. Сервер `tiho-server` и бот `tiho-bot`
устанавливаются отдельно — без сервера клиент запустится, но подключиться
будет некуда.

## Требования

### macOS

- macOS 12 Monterey или новее (arm64 или x86_64)
- полный Xcode из App Store (одних Command Line Tools недостаточно для сборки
  macOS-приложений Flutter) + `sudo xcodebuild -runFirstLaunch`
- Flutter 3.50+ (Dart 3.14+)
- CocoaPods (`brew install cocoapods`) — обязателен, пока плагин
  `flutter_secure_storage_macos` не поддерживает Swift Package Manager
- опционально: `ffmpeg` (превью видео; без него на macOS используется Quick Look)

### Linux

- дистрибутив x86_64 с GTK3 (Debian 12 / Ubuntu 22.04 и новее)
- системные библиотеки:

      sudo apt-get install -y libgtk-3-0 libsecret-1-0

- звуковые сигналы звонков (гудок/рингтон, плагин `audioplayers_linux`)
  используют библиотеки GStreamer `libgstapp-1.0`, `libgstbase-1.0`,
  `libgstreamer-1.0` — в готовом бандле из релиза достаточно рантайма
  (`libgstreamer1.0-0`, `libgstreamer-plugins-base1.0-0`; в Fedora —
  `gstreamer1-plugins-base`), обычно уже установлены с системой
- **для сборки из исходников** — dev-пакеты GStreamer (без них
  `flutter build linux` падает на `pkg_check_modules` → `gstreamer-app-1.0`):

      # Debian / Ubuntu
      sudo apt-get install -y libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev
      # Fedora / RHEL
      sudo dnf install -y gstreamer1-plugins-base-devel

- опционально: `ffmpeg` (превью видео на Linux), `libglib2.0-bin`
  (команда `gio` — открытие файлов во внешнем приложении)

### Android

- Android 7.0+ (API 24)
- сервер доступен по сети (адрес вида `ws://<host>:8080/ws`)
- разрешение на установку APK из неизвестных источников

## macOS (экспериментально)

> ⚠️ **Внимание:** поддержка macOS — экспериментальная. Код принят из PR
> (вклад сообщества), командой проекта не тестируется, работоспособность и
> совместимость не гарантируются. Патчи и баг-репорты приветствуются.

## Сборка и установка (macOS, экспериментально)

Готового `.dmg` в релизе пока нет — приложение собирается из исходников:

    cd tiho-client
    bash tool/build_macos.sh

Или вручную (если `xcode-select` указывает на Command Line Tools, задайте
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`):

    flutter pub get
    flutter build macos --release

Готовый бандл лежит в
`build/macos/Build/Products/Release/tiho_client.app`. Его можно запустить
двойным кликом или скопировать в `/Applications`:

    cp -R build/macos/Build/Products/Release/tiho_client.app /Applications/Тихий.app
    open "/Applications/Тихий.app"

Для запуска из исходников в режиме разработки:

    flutter run -d macos

Без сертификата Apple Developer приложение подписывается ad-hoc
(`Sign to Run Locally`) — этого достаточно для локального запуска. Для
распространения на другие Mac понадобится Developer ID-сертификат и нотаризация.

Первый запуск может потребовать разрешения на входящие сетевые соединения
(для отладки/Flutter DevTools) и доступа к локальной сети, если сервер
находится в той же Wi-Fi/локальной сети.

Особенности macOS-версии:

- App Sandbox включён; исходящая сеть (`network.client`) и доступ к выбранным
  пользователем файлам разрешены через `macos/Runner/*.entitlements`;
- токен и ключ шифрования локальной БД (SQLCipher) хранятся в Keychain
  (обычная связка ключей macOS, `useDataProtectionKeyChain: false`, чтобы
  работала ad-hoc подпись);
- локальная БД — в контейнере приложения:
  `~/Library/Containers/com.example.messengerClient/Data/Documents/messenger_<client_id>.sqlite`;
- видео воспроизводится встроенным `video_player` (AVFoundation); при ошибке
  плеера показывается кнопка «Открыть в плеере»;
- превью видео генерируется через `ffmpeg`, а при его отсутствии — через
  Quick Look (`qlmanage` + `sips`);
- ATS (App Transport Security) отключён намеренно (`NSAllowsArbitraryLoads`):
  адрес сервера задаёт пользователь, допустим `ws://` без TLS; переписка
  защищена E2E (libsignal), медиа — AES-256-GCM;
- иконка приложения генерируется скриптом
  `bash tool/icons/generate_macos_icons.sh` (нужен только `sips` из macOS).

## Установка (Linux)

    curl -fLO https://github.com/roman-laptev/tiho-client/releases/download/v1.5.1/install.sh
    chmod +x install.sh
    sudo ./install.sh

Скрипт скачает архив `tiho-client-1.5.1-linux-x64.tar.gz` из релиза, распакует
бандл в `/opt/tiho-client`, создаст ярлык «Тихий» в меню приложений и иконку.
Если рядом со скриптом лежит APK (`tiho-client-1.5.1-android.apk`), он будет
скопирован в `~/Downloads`.

Проверить целостность скачанных файлов (по желанию):

    for f in install.sh tiho-client-1.5.1-linux-x64.tar.gz \
             tiho-client-1.5.1-android.apk SHA256SUMS; do
      curl -fLO "https://github.com/roman-laptev/tiho-client/releases/download/v1.5.1/$f"
    done
    sha256sum -c SHA256SUMS

Установка вручную из архива:

    tar -xzf tiho-client-1.5.1-linux-x64.tar.gz
    sudo ./tiho-client-1.5.1-linux-x64/install.sh

Без root (в домашний каталог):

    ./install.sh --user    # в ~/.local/opt/tiho-client, ярлык в ~/.local/share/applications

Флаги `install.sh`:

- `--user` / `--system` — куда ставить (по умолчанию: root → `/opt`, иначе `~/.local`);
- `--apk PATH` — указать APK вручную; `--no-apk` — не трогать APK.

Пути при системной установке:

| Что | Где |
|---|---|
| программа | `/opt/tiho-client/tiho-client` |
| библиотеки/данные | `/opt/tiho-client/lib`, `/opt/tiho-client/data` |
| ярлык | `/usr/share/applications/tiho-client.desktop` |
| иконка | `/usr/share/icons/hicolor/256x256/apps/tiho-client.png` |

## Установка (Android)

1. Скачайте `tiho-client-1.5.1-android.apk` из релиза.
2. Установка по USB (с включённой отладкой):

       adb install -r tiho-client-1.5.1-android.apk

3. Или перепишите APK на телефон, откройте файловым менеджером и разрешите
   установку из неизвестных источников.

APK подписан релизным ключом проекта. Для обновления на телефоне должен стоять
APK из этого же репозитория (с той же подписью).

### Звонки на заблокированном экране (Android)

При входящем звонке (аудио или видео) на заблокированном экране показывается
экран звонка — «Принять» / «Отклонить» работают без разблокировки. Для этого
используется полноэкранное уведомление (`fullScreenIntent`) + показ приложения
поверх экрана блокировки.

- **Android 14 и новее** — нужно разрешение «Полноэкранные уведомления».
  Приложение один раз предложит его при входе; повторно разрешить можно в
  «Настройки → Звонки на заблокированном экране → Полноэкранные уведомления».
  Пока разрешения нет, звонок на локскрине показывается обычным уведомлением с
  кнопками «Принять» / «Отклонить».
- **Xiaomi/HyperOS, Oppo/ColorOS, Vivo** — прошивки могут блокировать
  полноэкранные уведомления даже при выданном разрешении. Если экран звонка не
  появляется на блокировке, разрешите «Полноэкранные уведомления» (иногда
  «Всплывающие уведомления») в настройках приложения вручную — плюс
  «Автозапуск» и отключение оптимизации батареи (см. Troubleshooting).

## Первый запуск и настройка

- Linux: меню приложений → «Тихий» или `/opt/tiho-client/tiho-client`.
- Android: иконка «Тихий».
- macOS: `open build/macos/Build/Products/Release/tiho_client.app` или
  скопированное в `/Applications` приложение «Тихий».

На экране входа:

1. **Адрес сервера** — `ws://<host>:8080/ws`:
   - локальный сервер на этой же машине — `ws://127.0.0.1:8080/ws`;
   - Android-эмулятор — `ws://10.0.2.2:8080/ws` (хост-машина из эмулятора);
   - реальное устройство — `ws://<IP-сервера>:8080/ws` (та же сеть/Wi-Fi).
2. **Профиль локальной базы** — «общий» (история и ключи переживают переезд
   сервера) или «по серверу» (у каждого сервера своя история и ключи).
3. **Токен** — пароль из `users.json` вашего сервера (поле `secret`).

После успешного входа токен запоминается (системное хранилище ключей —
libsecret на Linux, keystore на Android), дальше вход автоматический.

Данные на Linux: локальная зашифрованная БД лежит в
`~/Документы/messenger_<client_id>.sqlite` (у каждого `client_id` своя).
История хранится только на устройстве — сервер её не хранит.

## Обновление

- Linux: скачайте `install.sh` из нового релиза и запустите `sudo ./install.sh` —
  бандл заменяется целиком, ярлык обновляется, ваши БД и настройки не трогаются.
- Android: установите новый APK поверх старого (`adb install -r ...`).
- macOS: пересоберите `flutter build macos --release` и замените `.app`.

## Удаление

Linux (системная установка):

    sudo rm -rf /opt/tiho-client
    sudo rm -f /usr/share/applications/tiho-client.desktop
    sudo rm -f /usr/share/icons/hicolor/256x256/apps/tiho-client.png

Данные (если нужно удалить и переписку): `~/Документы/messenger_*.sqlite`
и записи в связке ключей (libsecret). Для установки `--user` — удалите
`~/.local/opt/tiho-client` и `~/.local/share/applications/tiho-client.desktop`.

Android: удалите приложение обычным способом.

macOS: удалите приложение из `/Applications`. Данные (если нужно удалить и
переписку): удалите контейнер
`~/Library/Containers/com.example.messengerClient/` и записи в связке ключей
(Keychain) для `com.example.messengerClient`.

## Troubleshooting

| Симптом | Причина и решение |
|---|---|
| Linux: приложение не стартует | проверьте зависимости: `ldd /opt/tiho-client/tiho-client \| grep 'not found'`; доустановите `libgtk-3-0 libsecret-1-0` |
| Linux: `flutter build linux` падает на `gstreamer-app-1.0` / `pkg_check_modules` | не хватает dev-пакетов GStreamer: `sudo dnf install -y gstreamer1-plugins-base-devel` (Fedora) или `sudo apt-get install -y libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev` (Debian/Ubuntu) |
| «Не удалось подключиться» / бесконечный реконнект | неверный адрес (нужен `ws://host:port/ws`), сервер не запущен или порт 8080 закрыт файрволом; с Android нельзя `localhost` — только IP сервера (`10.0.2.2` для эмулятора) |
| Подключение есть, но не загружаются медиа/аватарки/ключи | клиент использует тот же хост и порт для HTTP; проверьте доступность `http://<host>:8080` с устройства, адрес должен быть с тем же портом |
| Неверный токен / отказ входа | токен должен совпадать с `secret` в `users.json` сервера; проверьте логи сервера |
| «Ключ безопасности изменился» | собеседник переустановил приложение или сбросил ключи (TOFU); подтвердите ключ в диалоге — отправка блокируется до подтверждения |
| «Сессия вытеснена» | кто-то вошёл с тем же токеном на другом устройстве — мультиустройство не поддерживается; войдите снова |
| Видео на Linux не воспроизводится | `video_player` на Linux не работает — используйте кнопку «Открыть в плеере» в баббле сообщения |
| Нет превью видео | установите `ffmpeg` (Linux) |
| Файлы не открываются во внешнем приложении | установите `libglib2.0-bin` (команда `gio`) |
| Android: установка APK отклонена | разрешите установку из неизвестных источников; при обновлении поверх старой версии должна быть та же подпись |
| Android: входящий звонок на заблокированном экране не показывает экран звонка | на Android 14+ разрешите «Полноэкранные уведомления» (настройки приложения или «Настройки → Звонки на заблокированном экране»), на Xiaomi/Oppo/Vivo дополнительно разрешите «Автозапуск» и отключите оптимизацию батареи; пока разрешения нет — работает обычное уведомление с кнопками |
| Нет истории после переустановки сервера | история только локально на устройстве; при выборе профиля «по серверу» и другом адресе появляется другая локальная БД |
| macOS: `xcodebuild` не найден или сборка падает на Xcode | установите полный Xcode из App Store и выполните `sudo xcodebuild -runFirstLaunch`; одних Command Line Tools недостаточно |
| macOS: ошибка CocoaPods при сборке | установите CocoaPods (`brew install cocoapods`); он обязателен для `flutter_secure_storage_macos` |
| macOS: `-34018 A required entitlement is not present` | не включайте `keychain-access-groups`/Data Protection Keychain без provisioning profile; в проекте уже используется обычная связка ключей (`appSecureStorage` в `lib/data/db_crypto.dart`) |
| macOS: не открываются медиа/аватарки/ключи | нажмите «Разрешить» в запросе доступа к локальной сети или проверьте доступность `http://<host>:8080` |
| macOS: видео не воспроизводится встроенно | проверьте, что используется `video_player_avfoundation` (macOS) и файл не повреждён; как запасной вариант — «Открыть в плеере» |

## Смежные компоненты

- Сервер «Тихий» — <https://github.com/roman-laptev/tiho-server>
  (установка: `INSTALL.md` в том репозитории);
- Бот «DeepSeek» — <https://github.com/roman-laptev/tiho-bot>
  (установка: `INSTALL.md` в том репозитории).
