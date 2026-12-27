#!/bin/bash
# Живой стенд видеозвонков: Flutter (Linux, реальная камера) ↔ headless Chrome.
#
# Поднимает tiho-server с конфигом стенда и запускает
# integration_test/call_video_live_test.dart (alice — Flutter, bob — Chrome
# с фейковой камерой). Логи прогона — в $VV_WORK (по умолчанию /tmp/vv).
#
# Нужно: flutter (Linux desktop), google-chrome/chromium, python3,
#        реальная камера /dev/video*, бинарник сервера $VV_SERVER
#        (по умолчанию /tmp/vv/tiho-server, собрать:
#         cd ../../../server && go build -o /tmp/vv/tiho-server ./cmd/server).
set -u

CLIENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STAND_DIR="$CLIENT_DIR/tool/livecheck_video"
WORK_DIR="${VV_WORK:-/tmp/vv}"
SERVER_BIN="${VV_SERVER:-$WORK_DIR/tiho-server}"
mkdir -p "$WORK_DIR"

if [ ! -x "$SERVER_BIN" ]; then
  echo "нет бинарника сервера: $SERVER_BIN"
  echo "соберите: cd $CLIENT_DIR/../server && go build -o $WORK_DIR/tiho-server ./cmd/server"
  exit 1
fi

# Сервер уже запущен? Иначе стартуем из каталога стенда (относительные пути
# users_file/chats_file считаются от CWD, CONFIG — от CWD).
if ! pgrep -f "$SERVER_BIN" >/dev/null 2>&1; then
  (cd "$STAND_DIR" && CONFIG=config.json nohup "$SERVER_BIN" >"$WORK_DIR/server.log" 2>&1 &)
  sleep 1
fi

cd "$CLIENT_DIR" || exit 1
rm -f "$WORK_DIR/live.log" "$WORK_DIR/live_run.log"

VV_DIR="$STAND_DIR" VV_WORK="$WORK_DIR" \
  flutter test integration_test/call_video_live_test.dart -d linux --no-pub \
  > "$WORK_DIR/live_run.log" 2>&1
echo "exit=$?"
grep -E '^LIVE \[check' "$WORK_DIR/live.log" | tail -40
