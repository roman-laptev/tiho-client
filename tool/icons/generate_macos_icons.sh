#!/usr/bin/env bash
# Генерация иконок macOS (AppIcon.appiconset) из исходника 1024x1024.
# Использует только встроенную утилиту macOS `sips` — ImageMagick не нужен.
# Запуск из каталога client/: bash tool/icons/generate_macos_icons.sh
set -euo pipefail

cd "$(dirname "$0")/../.."

SRC="tool/icons/tiho_1024.png"
OUT="macos/Runner/Assets.xcassets/AppIcon.appiconset"

command -v sips >/dev/null || { echo "sips не найден (нужна macOS)"; exit 1; }
[[ -f "$SRC" ]] || { echo "Не найден исходник $SRC"; exit 1; }
mkdir -p "$OUT"

for size in 16 32 64 128 256 512 1024; do
  sips -s format png -z "$size" "$size" "$SRC" --out "${OUT}/app_icon_${size}.png" >/dev/null
done

echo "Готово: иконки macOS обновлены в $OUT."
