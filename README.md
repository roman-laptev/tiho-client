# Клиент «Тихого мессенджера» (Flutter)

Клиент мессенджера для 1:1-чатов, групп и голосовых звонков 1:1. Работает с сервером из `../server`
(см. `PROTOCOL.md`, `ARCHITECTURE.md` там). Переписка шифруется E2E
(libsignal: PQXDH/X3DH + Double Ratchet для 1:1, Sender Keys для групп;
медиа — AES-256-GCM). История — в локальной БД SQLite + SQLCipher (Drift),
WebSocket — транспорт, offline-first: UI читает из БД, WS пишет в БД.

## Релизы

Последний релиз: [v1.5.1](https://github.com/roman-laptev/tiho-client/releases/latest)
— `tiho-client-1.5.1-linux-x64.tar.gz`, `tiho-client-1.5.1-android.apk`,
`install.sh`, SHA256-суммы.

Установка Linux-версии (x86_64):

    curl -fLO https://github.com/roman-laptev/tiho-client/releases/latest/download/install.sh
    chmod +x install.sh
    sudo ./install.sh

Android: скачайте APK из релиза и установите
(`adb install -r tiho-client-1.5.1-android.apk`). Подробно —
[INSTALL.md](INSTALL.md).

## История изменений

### 1.5.1 (2026-12-31)

- **Экран больше не отключается во время видеозвонка** (`wakelock_plus`):
  удержание берётся на видеозвонке в состояниях «вызов идёт»/«соединено»,
  независимо от того, включена ли своя камера (кнопка «Камера» удержание не
  снимает); аудиозвонок, входящий вызов до ответа, завершённый звонок и
  деградация видео → аудио удержание отпускают — экран гаснет по системному
  таймауту, как раньше. На Linux — через `org.freedesktop.portal.Inhibit`
  (D-Bus), новых зависимостей нет (`wakelock_plus` уже был транзитивно).
- **Аватарка отправителя в ленте группы** — слева от пузыря у последнего
  сообщения серии одного автора (свои сообщения и чаты 1:1 — без аватарки).
- **Просмотр аватарки на полный экран** — тап по аватарке в ленте группы или
  в шапке чата (1:1 и группа): чёрный фон, масштаб 1:1 в физических пикселях
  (без растягивания), закрытие крестиком или тапом по фону; зума нет.
- **Аватарки 1024×1024** вместо 512×512 (нужен `tiho-server` 1.3.1 или новее:
  лимит загрузки поднят до 512 КБ; клиент дополнительно подбирает качество
  под лимит).
- **Шапка группы**: тап по аватарке больше не меняет её (смена — в
  «Редактировать группу»); тап по подписи «печатает…» открывает список
  участников, как и по «N участников».
- `ver. 1.5.1 (9) release`, Android `versionCode 9`.
- Тесты: 43 файла / 522 теста.

### 1.5.0 (2026-12-27)

- **Видеозвонки 1:1 (WebRTC)** — видео в звонке: удалённое видео на весь экран
  и перетаскиваемое PiP-превью своей камеры; выбор типа звонка в чате
  (видео/аудио), входящий видеозвонок, «Переключить камеру» на PiP (Android),
  детект «видео нет» с уведомлением в оверлее; на Android — разрешение
  `CAMERA` и FGS-тип `camera|microphone` на время видеозвонка. Нужен сервер
  `tiho-server` 1.3.0 (флаг `video`), иначе звонок деградирует до аудио.
- **Шапки чатов: меню «три точки»** — в списке чатов (профиль, настройки,
  выход с подтверждением, версия клиента) и в чате 1-на-1 (видеозвонок,
  звонок, безопасность, очистка чата) + быстрая кнопка последнего типа звонка.
- **Тёмная тема по умолчанию** — на чистой установке клиент стартует в тёмной
  теме; выбор пользователя в настройках («Тёмная тема») сохраняется и
  приоритетнее значения по умолчанию.
- **Акцент тёмной темы `#3D8E9A`** (приглушённый бирюзовый) вместо яркого
  `#40E6C5`: кнопка отправки сообщения, галочки «доставлено»/«прочитано»,
  счётчик непрочитанных, «печатает…», ссылки в сообщениях, домен в превью
  ссылок, активные сегменты и чипы в настройках («Размер шрифта», «Качество
  фото», «Хранение истории»), спиннеры, переключатели и кнопки.
- Светлая тема не менялась.
- `ver. 1.5.0 (8) release`, Android `versionCode 8`.
- Тесты: 40 файлов / 487 тестов.

### 1.4.1 (2026-12-26)

- **Звонки: стабильность аудио (Android)** — инициализация аудио-модуля (ADM)
  до старта WebRTC-потока, удержание аудиорежима на время звонка, корректный
  маршрут для Bluetooth- и проводных гарнитур (`BLUETOOTH_CONNECT`),
  принудительное включение громкой связи.
- **Звонки: длинный гудок** при исходящем вызове (`dialtone.wav`: 1.4 с тон +
  1.2 с пауза, зациклен до ответа/отмены); ранее гудок звучал один раз.
- **Android: датчик приближения** — экран гаснет у уха во время активного
  звонка (`PROXIMITY_SCREEN_OFF_WAKE_LOCK`), после звонка подсветка
  возвращается.
- **Звонки: путь медиа (P2P/Relay)** — выбранная candidate-pair из `getStats`,
  строка `[call][path]` в debug-логе и бейдж `call-connection-path` на экране
  звонка.
- Тесты: 37 файлов / 392 теста.

### 1.4.0 (2026-12-24)

- Голосовые звонки 1:1 (WebRTC): экран звонка, сигналинг `call_*`, ICE-серверы
  из `auth_ok`, уведомления о входящем/активном звонке, FGS на Android,
  диагностика звука `[call][stats]` в debug-логе.
- `ver. 1.4.0 (6) release`, Android `versionCode 6`.

## Поддерживаемые платформы

| Платформа | Статус | Примечания |
|---|---|---|
| Android | ✅ Поддерживается | FGS-уведомления, релизные APK |
| Linux | ✅ Поддерживается | системные уведомления, релизные сборки |
| macOS | ⚠️ Экспериментально | код принят из PR, не тестируется командой, поддержка не гарантируется |
| Windows | ❌ Не поддерживается | в планах |

## Требования

- Flutter 3.47+ (Dart 3.10+; в `pubspec.yaml` — `sdk: ^3.10.0`)
- Linux: `libsecret-devel`, `gtk3-devel` (для `flutter_secure_storage`,
  `window_manager`), dev-пакеты GStreamer `gstreamer1-plugins-base-devel`
  (Fedora) или `libgstreamer1.0-dev` + `libgstreamer-plugins-base1.0-dev`
  (Debian/Ubuntu) — для `audioplayers` (звуки звонков), см. `INSTALL.md`
- Android: Android SDK + эмулятор/устройство (для `flutter run -d android`)
- macOS: Flutter 3.50+ (Dart 3.14+), полный Xcode (не только Command Line
  Tools), CocoaPods (`brew install cocoapods` — нужен для
  `flutter_secure_storage_macos`); опционально `ffmpeg` для превью видео
  (без него используется Quick Look)

## Установка

    flutter pub get
    dart run build_runner build   # генерирует lib/data/database.g.dart

`database.g.dart` уже в репозитории, но если меняли схему Drift — перегенерируйте.

## Запуск (Linux desktop)

Терминал 1 — сервер:

    cd ../server
    go run ./cmd/server -v

Терминал 2 — клиент alice:

    flutter run -d linux --dart-define=CLIENT_ID=alice

Терминал 3 — клиент bob:

    flutter run -d linux --dart-define=CLIENT_ID=bob

`--dart-define=CLIENT_ID=...` — слот для secure storage (`token_alice`/`token_bob`)
и суффикс файла БД (`messenger_alice.sqlite`/`messenger_bob.sqlite`). Без него —
`default` (один клиент).

Первый запуск: экран логина, введите токен из `../server/users.json` (файл
создаётся из `users.example.json`; примеры: `alice-secret-change-me`,
`bob-secret-change-me`, `carol-secret-change-me`,
`deepseek-secret-change-me` для бота `DeepSeek`). Дальше — автологин.

## Запуск (macOS, экспериментально)

> ⚠️ Поддержка macOS — экспериментальная: код принят из PR, командой не
> тестируется, работоспособность не гарантируется. Патчи приветствуются.

Требуется macOS 12+, Flutter 3.50+ (Dart 3.14+), полный Xcode (сборка
десктопных приложений Flutter не работает с одними Command Line Tools) и
CocoaPods (`brew install cocoapods`).

    flutter pub get
    flutter run -d macos

Если `xcode-select` всё ещё указывает на Command Line Tools, переключитесь на
Xcode (нужен пароль) или задайте `DEVELOPER_DIR` на время команды:

    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
    # или:
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

Сборка релизного `.app` одной командой (сама находит `/Applications/Xcode.app`
и проверяет CocoaPods):

    bash tool/build_macos.sh

Готовый бандл: `build/macos/Build/Products/Release/tiho_client.app`.
Адрес сервера (`127.0.0.1:8080` для локального) и токен вводятся на экране входа.

Особенности macOS-сборки:
- сеть (WebSocket/HTTP к серверу) разрешена через entitlements
  (`network.client`), App Sandbox включён;
- токен и ключ SQLCipher хранятся в Keychain (`flutter_secure_storage`);
  на macOS используется обычная связка ключей
  (`useDataProtectionKeyChain: false`), чтобы работала ad-hoc подпись без
  provisioning profile;
- локальная БД лежит в контейнере приложения
  `~/Library/Containers/com.example.messengerClient/Data/Documents/`;
- файлы открываются через `url_launcher` / `open`;
- превью видео — через `ffmpeg`, а без него через Quick Look (`qlmanage` + `sips`);
- видео воспроизводится встроенным `video_player` (macOS-реализация через
  AVFoundation), при ошибке — кнопка «Открыть в плеере»;
- системные уведомления macOS (Notification Center) при неактивном/свёрнутом
  окне, клик по уведомлению открывает нужный чат; in-app баннер о новом
  сообщении в другом чате показывается только внутри чата;
- ATS (App Transport Security) в `Info.plist` отключён намеренно
  (`NSAllowsArbitraryLoads`): адрес сервера задаёт пользователь, допустим
  `ws://` без TLS; содержимое переписки защищено E2E (libsignal), медиа —
  AES-256-GCM;
- если macOS не разрешает Notification Center для ad-hoc подписи (macOS 27+),
  автоматически используется fallback: звук, бейдж на иконке и подпрыгивание
  Dock-иконки; полноценные баннеры Notification Center работают при подписи
  Apple Development / Developer ID.

## Запуск (Android)

Эмулятор: хост-машина доступна как `10.0.2.2` (не `localhost`).

    flutter run -d android \
      --dart-define=CLIENT_ID=alice \
      --dart-define=WS_URL=ws://10.0.2.2:8080/ws \
      --dart-define=HTTP_URL=http://10.0.2.2:8080

Реальное устройство (та же Wi-Fi сеть):

    flutter run -d <device> \
      --dart-define=CLIENT_ID=alice \
      --dart-define=WS_URL=ws://<IP-хоста>:8080/ws \
      --dart-define=HTTP_URL=http://<IP-хоста>:8080

Сервер слушает `:8080` (все интерфейсы), так что доступен по IP.

## `--dart-define`

- `CLIENT_ID` — слот клиента (secure storage + имя БД). По умолчанию `default`.
- `WS_URL` — WebSocket URL. По умолчанию `ws://127.0.0.1:8080/ws`.
- `HTTP_URL` — HTTP-база для медиа, аватарок и pre-key bundle'ов (`/media`,
  `/avatar`, `/keys`). По умолчанию `http://127.0.0.1:8080`. Для Android-эмулятора
  и реальных устройств обязателен (иначе медиа/аватарки/ключи не загрузятся).

## Тесты

    flutter test

На macOS отдельно проверяется запись/чтение Keychain в реальном приложении:

    flutter test integration_test/macos_keychain_smoke_test.dart -d macos

Сейчас — 40 файлов / 487 тестов: libsignal (PQXDH, Double Ratchet, Sender Keys,
TOFU), SQLCipher-БД (`db_crypto`), `read_hwm`, история, медиа (AES-256-GCM),
звонки (WebRTC-клиент, ICE/TURN из `auth_ok`, уведомления о входящем, FGS
активного звонка на Android, статистика звука `[call][stats]`, звуки звонков,
proximity-лок, путь медиа P2P/Relay), уведомления,
оптимизация батареи и OEM-автозапуск (Android), жёсткий сброс ключей по
`key_request`, метрики/цвета аватарок, тема (тёмная по умолчанию, акцент
`#3D8E9A`), версия клиента и smoke-тест логина.

## Структура

    lib/
    ├── main.dart                  — ProviderScope, MaterialApp, window_manager
    ├── window_state.dart          — сохранение размера окна
    ├── data/
    │   ├── database.dart          — Drift-схема (Chats, Messages, Outbox, ReadHwm, E2E)
    │   ├── database.g.dart        — сгенерировано build_runner
    │   ├── db_crypto.dart         — SQLCipher: ключ БД в secure storage
    │   ├── signal_stores.dart     — Drift-хранилища libsignal (identity, сессии, sender keys)
    │   ├── address_lock.dart      — сериализация операций с одним ProtocolAddress
    │   ├── avatar_versions.dart   — кэш версий аватарок
    │   └── ws_client.dart         — WebSocket (dart:io), ping/pong, reconnect
    ├── providers/
    │   ├── data_providers.dart    — database, secureStorage, wsClient, clientId
    │   ├── auth_provider.dart     — логин, обработка всех кадров, E2E, реконнект
    │   ├── messages_provider.dart — StreamProvider из Drift
    │   ├── outbox_provider.dart   — отправка, E2E-шифрование, resendAll
    │   ├── reactions_provider.dart — реакции (одна на пользователя)
    │   ├── presence_provider.dart — онлайн-статусы участников
    │   ├── profiles_provider.dart — имена и аватарки пользователей/групп
    │   ├── untrusted_provider.dart — TOFU-диалог подтверждения ключа
    │   ├── security_notice_provider.dart — баннер «ключ безопасности изменился»
    │   ├── notifications_provider.dart — in-app уведомления
    │   ├── call_provider.dart     — звонки: состояние, сигналинг, звук
│   ├── battery_optimization_provider.dart — статус оптимизации батареи и разовый промпт
    │   ├── unread_provider.dart   — непрочитанные
    │   ├── history_provider.dart  — срок хранения истории
    │   ├── theme_provider.dart    — тёмная/светлая тема
    │   ├── font_scale_provider.dart — размер шрифта (мелкий/средний/крупный)
    │   └── link_preview_provider.dart — store и сервис превью ссылок
    ├── screens/
    │   ├── login_screen.dart      — ввод токена
    │   ├── chat_list_screen.dart  — список чатов (личные и группы)
    │   ├── chat_screen.dart       — сообщения, отправка, reply/forward, реакции, медиа
    │   ├── profile_screen.dart    — имя/аватарка, название/аватарка группы
    │   ├── settings_screen.dart   — тема, размер шрифта, превью ссылок, история
    │   ├── superseded_screen.dart — сессия вытеснена (вход с другого устройства)
    │   ├── image_full_screen.dart — полноэкранный просмотр фото
    │   └── video_bubble.dart      — воспроизведение видео (chewie/video_player)
    ├── widgets/
    │   ├── user_avatar.dart       — аватарка пользователя (кэш/заглушка)
    │   ├── group_avatar.dart      — аватарка группы
    │   ├── avatar_cropper.dart    — кроп аватарки
    │   ├── in_app_banner.dart     — баннеры уведомлений/безопасности
    │   ├── call_overlay.dart      — экран звонка поверх приложения
    │   └── link_preview_card.dart — карточка превью и промпт «Включить превью»
    └── services/
        ├── signal_service.dart    — E2E: libsignal, bundle, шифрование/расшифровка
        ├── media_service.dart     — HTTP upload/download медиа + AES-256-GCM
        ├── avatar_service.dart    — сжатие, upload/download, кэш аватарок
        ├── history_service.dart   — очистка истории по сроку хранения
        ├── open_external.dart     — открытие файлов (gio на Linux, url_launcher/open на macOS, fallback OpenFilex)
        ├── video_thumb.dart       — кадр-превью для видео (video_thumbnail / ffmpeg)
        ├── link_preview.dart      — загрузка og-метаданных и картинки превью
        ├── link_preview_store.dart — белый список доменов и бессрочный кэш превью
        ├── call_service.dart      — WebRTC-звонок: CallService, ICE, статистика звука
        └── battery_optimization.dart — MethodChannel `tiho/battery` (оптимизация батареи, автозапуск)

## Что реализовано

- Логин по токену, автологин (secure storage).
- Список чатов: личные (имя собеседника) и группы (название, аватарка).
- Приём/отправка сообщений, дедуп по `(chatId, seq)`.
- E2E-шифрование (libsignal):
  - 1:1 — PQXDH (X3DH + Kyber1024) + Double Ratchet;
  - группы — Sender Keys; SKDM рассылается по 1:1-сессиям до текста;
  - TOFU: смена identity key человека → блокировка отправки + диалог
    подтверждения; для бота `DeepSeek` (без персистентности) новый identity
    принимается автоматически;
  - `key_request` от собеседника = жёсткий сброс: сессия, свои sender keys,
    `pending_key`→`signal_error`, принудительная рассылка новых SKDM;
  - `pending_key` для «позднего участника» группы + авто-повтор после SKDM.
- Статусы: ⏳ (`pending`/`queued`), ✓ (`delivered`), ✓✓ (`read`).
- `ack` на входящие, `read` по видимым сообщениям (`VisibilityDetector`).
- Outbox: E2E-шифрование на отправке (открытым текстом не уходит), повторная
  отправка после реконнекта (`resendAll`).
- SQLCipher: ключ БД в secure storage; срок хранения истории; `read_hwm`
  без отката.
- Реконнект с бэкоффом (1s→30s); экран «сессия вытеснена» при входе с другого
  устройства.
- Автоскролл к новому/своему сообщению.
- Время в сообщениях (`hh:mm` сегодня, `YYYY-MM-DD hh:mm` иначе).
- Фокус остаётся в поле после отправки; Shift+Enter — новая строка.
- Заголовок окна = `Messenger — <clientId>`, сохранение размера окна.
- Reply: ответ на сообщение с превью исходного.
- Forward: пересылка в другой чат, блок «Переслано из …».
- Реакции: эмодзи-пикер, одна реакция на пользователя на сообщение.
- Медиа: отправка фото/видео/файлов, upload/download, полноэкранный просмотр;
  файлы шифруются AES-256-GCM, ключ — внутри E2E-сообщения.
- Аватарки пользователей и групп: кроп, сжатие 512×512, кэш по версии;
  заглушки красятся детерминированно по id, диаметр следует за размером шрифта.
- Presence: онлайн-статусы участников (`presence_query`).
- Уведомления: in-app баннер о новом сообщении в другом чате и системные уведомления, когда приложение не на переднем плане: Android — foreground service (FGS), Linux — `flutter_local_notifications`, macOS — Notification Center; общая настройка «Уведомления в фоне» на всех платформах; клик по уведомлению открывает чат.
- Android: запрос отключения оптимизации батареи (системный диалог, один раз при входе) и быстрый переход к OEM-настройкам автозапуска (Xiaomi/HyperOS, Huawei/Honor, Oppo/Realme, Vivo, Samsung, Asus; фоллбек — страница приложения); раздел «Работа в фоне» в настройках.
- Звонки 1:1 (голос, WebRTC): кнопка «Позвонить» в чате, экран звонка поверх
  приложения (входящий/исходящий, таймер длительности, «Принять»/«Отклонить»/
  «Отменить»/«Завершить»), сигналинг `call_*` через сервер, ICE-серверы
  (STUN/TURN) из `auth_ok`, входящий звонок в фоне — системное уведомление с
  кнопками «Принять»/«Отклонить» (Linux и Android), активный звонок — FGS на
  Android; в debug-сборке — лог статистики звука `[call][stats]` раз в 2 с и
  лог пути медиа `[call][path]` (P2P/Relay), бейдж `call-connection-path` на
  экране звонка.
- Видеозвонки 1:1 (WebRTC): удалённое видео на весь экран и перетаскиваемое
  PiP-превью своей камеры, выбор типа звонка в чате (видео/аудио), входящий
  видеозвонок, «Переключить камеру» на PiP (Android), детект «видео нет»;
  нужен сервер `tiho-server` 1.3.0 (флаг `video`).
- Android-звонки: датчик приближения гасит экран у уха
  (`PROXIMITY_SCREEN_OFF_WAKE_LOCK`); звук — инициализация ADM до старта
  потока, удержание аудиорежима на звонок, маршрут для Bluetooth- и проводных
  гарнитур (`BLUETOOTH_CONNECT`), громкая связь.
- Звуковые сигналы звонков: длинный гудок при исходящем (`calling`,
  `dialtone.wav` зациклен до ответа/отмены), рингтон при входящем (`ringing`),
  тишина при соединении/завершении; Android — системный рингтон и гудок из
  ресурсов (`MediaPlayer`, silent mode учитывается), Linux — `audioplayers`;
  переключатель «Звуки звонков» в настройках.
- Настройки: тёмная тема (по умолчанию; акцент `#3D8E9A`), размер шрифта
  (мелкий/средний/крупный); в меню «три точки» списка чатов — неактивная
  подпись версии клиента (`ver. 1.5.1 (9) release`).
- Превью ссылок: карточка под сообщением (og:image, заголовок, описание, домен),
  тап по карточке открывает ссылку в браузере.
- Превью видео: кадр-превью в списке чатов, в reply и в баббле (Linux/macOS — через `ffmpeg`, на macOS без него — Quick Look).
- Открытие файлов во внешнем приложении (`gio open` на Linux, `url_launcher`/`open` на macOS, `OpenFilex` иначе).

## Превью ссылок

Превью грузятся только для доменов из белого списка — это защита от утечки IP
на произвольные сайты из чужих сообщений.

- Под сообщением со ссылкой на неразрешённый домен показывается строка
  «Включить превью с `<домен>`». Тап добавляет домен в белый список и грузит
  превью для этой ссылки.
- Старые сообщения проактивно не грузятся: после включения домена превью
  появляются только у тех ссылок, где пользователь нажал, и у новых сообщений,
  пришедших при открытом чате.
- Кэш превью бессрочный (метаданные — `SharedPreferences`, картинки —
  `<appSupport>/link_previews/`). Если превью уже в кэше, оно показывается сразу,
  в том числе после повторного входа в чат, и повторно не скачивается.
- Крестик на карточке убирает домен из белого списка и удаляет только это превью.
- Настройки → «Превью ссылок»: переключатель «Разрешить все домены», добавление
  и удаление доменов, «Очистить кэш превью».
- Кодировки: `Content-Type` → `<meta charset>` → UTF-8; поддержаны windows-1251
  и KOI8-R (для старых сайтов).

## Ограничения

- Одно соединение на `client_id` — мультиустройство не поддерживается
  (новый вход вытесняет старую сессию, см. `superseded_screen.dart`).
- История хранится только локально; сервер её не хранит.
- Состав групп задаёт админ в `chats.json`; клиент может менять только
  название и аватарку группы.

Возможные улучшения: верификация ключей по fingerprint (сравнение вручную/QR),
мультиустройство.
