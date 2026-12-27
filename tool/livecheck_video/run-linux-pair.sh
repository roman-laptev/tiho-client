#!/bin/bash
# Парный прогон «Linux ↔ Linux»: bob (без камеры) + alice (с камерой).
# Оба — интеграционные тесты Flutter, сервер должен быть уже поднят
# (см. run-live.sh — он же и поднимает tiho-server, если тот не запущен).
set -u

CLIENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK_DIR="${VV_WORK:-/tmp/vv}"
mkdir -p "$WORK_DIR"

cd "$CLIENT_DIR" || exit 1
rm -f "$WORK_DIR/pair_bob.log" "$WORK_DIR/pair_alice.log" \
      "$WORK_DIR/pair_bob_run.log" "$WORK_DIR/pair_alice_run.log"

VV_ROLE=bob VV_WORK="$WORK_DIR" nohup \
  flutter test integration_test/call_video_linux_pair_test.dart -d linux --no-pub \
  > "$WORK_DIR/pair_bob_run.log" 2>&1 &
BOB_PID=$!

for i in $(seq 1 180); do
  if grep -qF '[bob] READY' "$WORK_DIR/pair_bob.log" 2>/dev/null; then break; fi
  sleep 1
done
if ! grep -qF '[bob] READY' "$WORK_DIR/pair_bob.log" 2>/dev/null; then
  echo "bob не готов"
  tail -20 "$WORK_DIR/pair_bob_run.log"
  kill $BOB_PID 2>/dev/null
  exit 1
fi
echo "bob готов, запускаем alice"

VV_ROLE=alice VV_WORK="$WORK_DIR" \
  flutter test integration_test/call_video_linux_pair_test.dart -d linux --no-pub \
  > "$WORK_DIR/pair_alice_run.log" 2>&1
echo "alice exit=$?"

wait $BOB_PID
echo "bob exit=$?"
