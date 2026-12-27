# Стенд живых проверок видеозвонков

Локальный стенд для ручных/интеграционных прогонов видеозвонков на Linux:
`tiho-server` + TURN (из `server/`), Flutter-клиент и headless Chrome как
«собеседник» с фейковой камерой.

## Состав

| Файл | Назначение |
| --- | --- |
| `config.json` | конфиг `tiho-server` для стенда: `:18080` HTTP/WS, `:13478` TURN (`allow_private_peers: true`), данные из файлов рядом |
| `users.json` | пользователи `alice` / `bob` (`*-secret-vv`) |
| `chats.json` | чат `dm:alice:bob` |
| `profiles.json`, `groups.json` | пустые заготовки профилей и групп (`{}`) |
| `harness.html` | страница-«собеседник»: WebSocket-сигналинг + WebRTC, управляется по CDP |
| `dbg.mjs` | диагностика ICE-кандидатов Chrome против TURN (`node dbg.mjs`) |
| `run-live.sh` | Flutter (реальная камера) ↔ headless Chrome |
| `run-linux-pair.sh` | Flutter ↔ Flutter (alice с камерой, bob без камеры) |
| `run-nocamera.sh` | Flutter с `/dev/video*`, скрытыми через user-namespace (без root) |

Правила прогонов (логи, профили Chrome, медиа-файлы сервера) не хранятся в
репозитории: по умолчанию это `/tmp/vv` (переопределяется `VV_WORK`).
Каталог `media/` и `*.log` в этом каталоге — в `.gitignore`.

## Требования

- Linux с X11/Xvfb (Flutter Linux desktop), `flutter` в `PATH`;
- реальная камера `/dev/video*` (для `run-live.sh` и `run-linux-pair.sh`);
- `google-chrome` (headless), `python3`;
- `node` (только для `dbg.mjs`);
- `unshare` с user-namespace (для `run-nocamera.sh`);
- собранный сервер: `tiho-server` (по умолчанию ожидается в `/tmp/vv/tiho-server`):

  ```bash
  cd ../server && go build -o /tmp/vv/tiho-server ./cmd/server
  ```

Redis стенду не нужен: без него сервер уходит в degraded mode (`keys in-memory`),
звонки при этом работают.

## Подготовка окружения

```bash
mkdir -p /tmp/vv
grep -q '127.0.0.1 localhost' /etc/hosts   # localhost должен резолвиться
```

Сервер запускается только из каталога стенда (пути `users_file`/`chats_file`/
`profiles_file`/`groups_file` в `config.json` относительные) и читает конфиг из
переменной `CONFIG` либо из `config.json` в текущем каталоге:

```bash
cd tool/livecheck_video && CONFIG=config.json /tmp/vv/tiho-server > /tmp/vv/server.log 2>&1 &
```

`run-live.sh` поднимает сервер сам, если он ещё не запущен.

## Прогоны

```bash
tool/livecheck_video/run-live.sh          # Flutter ↔ Chrome, ~2–3 мин
tool/livecheck_video/run-linux-pair.sh    # два Flutter-процесса
tool/livecheck_video/run-nocamera.sh      # камера недоступна
```

Результаты — `[check PASS]/[check FAIL]` в логах:

| Прогон | Лог проверок | Лог запуска `flutter test` |
| --- | --- | --- |
| `run-live.sh` | `$VV_WORK/live.log` | `$VV_WORK/live_run.log` |
| `run-linux-pair.sh` | `$VV_WORK/pair_alice.log`, `pair_bob.log` | `pair_alice_run.log`, `pair_bob_run.log` |
| `run-nocamera.sh` | `$VV_WORK/nocamera.log` | `$VV_WORK/nocamera_run.log` |

## Переменные окружения

| Переменная | По умолчанию | Смысл |
| --- | --- | --- |
| `VV_WORK` | `/tmp/vv` | рабочий каталог прогона: логи, профиль Chrome, `tiho-server`, `media/` |
| `VV_DIR` | `tool/livecheck_video` | каталог стенда (отдаётся `python3 -m http.server` как `--directory`) |
| `VV_LOG` | `$VV_WORK/live.log` | файл журнала живого теста |
| `VV_ROLE` | `alice` | роль в парном тесте (`alice` звонит с видео, `bob` принимает без камеры) |
| `VV_HOST` | `127.0.0.1` | запасной STUN/TURN-хост, если сервер не прислал `ice_servers` |
| `VV_SERVER` | `$VV_WORK/tiho-server` | бинарник сервера для `run-live.sh` |

## Что проверяется

- **`call_video_live_test.dart`** (`run-live.sh`): `alice` — `CallService` +
  `FlutterCallRtc` с реальной камерой/микрофоном, `bob` — Chrome с
  `--use-fake-device-for-media-stream`. Проверяем: `call_offer/answer` с
  `m=video`, удалённое видео реально идёт кадрами на обеих сторонах, своё
  превью и `localVideoActive`, переключение камеры/выключение видео, отсутствие
  ложных уведомлений «видео нет» при живых кадрах.
- **`call_video_linux_pair_test.dart`** (`run-linux-pair.sh`): два процесса
  Flutter. Камера на ноутбуке одна и открывается эксклюзивно, поэтому `bob`
  получает `EBUSY` → проверяем деградацию до аудио без падения.
- **`call_video_nocamera_test.dart`** (`run-nocamera.sh`): `/dev/video*`
  подменены на `/dev/null` — исходящий звонок без камеры и входящий видеозвонок
  с деградацией до аудио.
- **`call_video_smoke_test.dart`**: разовый smoke (`getUserMedia`, локальное
  превью, `m=video` в offer); запускается вручную
  `flutter test integration_test/call_video_smoke_test.dart -d linux --no-pub`.

Детект «видео нет» (своя камера не даёт кадров / не приходит видео собеседника)
покрыт юнит-тестами: `test/call_service_test.dart` (группы `parseVideoStats` и
`детект «видео нет»`) и `test/call_overlay_test.dart` (баннеры
`call-local-video-blocked` / `call-remote-video-blocked`).

## Известные ограничения

- Прогоны требуют реального дисплея (или `xvfb-run`) и прав на камеру.
- TURN в стенде работает с `allow_private_peers: true` и автоопределением
  локального IP (`public_ip: ""`, `urls: []` — сервер вычисляет их сам).
- Chrome запускается с `--disable-features=WebRtcHideLocalIpsWithMdns`, иначе
  в ICE попадают только mDNS-имена и локальный relay не собирается.
