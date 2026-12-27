#!/bin/bash
# Живой тест «камера недоступна»: скрываем /dev/video* в user-namespace
# (без root) и запускаем integration_test/call_video_nocamera_test.dart.
# Сервер должен быть уже поднят (см. run-live.sh).
set -u

CLIENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK_DIR="${VV_WORK:-/tmp/vv}"
mkdir -p "$WORK_DIR"
rm -f "$WORK_DIR/nocamera.log" "$WORK_DIR/nocamera_run.log"

unshare -rm bash -c "
  for d in /dev/video*; do mount --bind /dev/null \"\$d\" 2>/dev/null || true; done
  ls -l /dev/video0
  export VV_WORK=$WORK_DIR
  cd $CLIENT_DIR || exit 1
  flutter test integration_test/call_video_nocamera_test.dart -d linux --no-pub
" > "$WORK_DIR/nocamera_run.log" 2>&1
echo "exit=$?"
grep -E '^NOCAM \[check' "$WORK_DIR/nocamera.log" | tail -40
