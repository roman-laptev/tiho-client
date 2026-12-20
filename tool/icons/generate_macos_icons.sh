#!/usr/bin/env bash
# Генерация иконок macOS (AppIcon.appiconset) из исходника 1024x1024.
# Использует встроенную утилиту macOS `sips`, а если её нет (Linux) —
# ImageMagick 7 (`magick`): результат одинаковый по размерам.
# Запуск из каталога client/: bash tool/icons/generate_macos_icons.sh
set -euo pipefail

cd "$(dirname "$0")/../.."

SRC="tool/icons/tiho_1024.png"
OUT="macos/Runner/Assets.xcassets/AppIcon.appiconset"

[[ -f "$SRC" ]] || { echo "Не найден исходник $SRC"; exit 1; }
if ! command -v sips >/dev/null && ! command -v magick >/dev/null; then
  echo "Не найдены ни sips (macOS), ни ImageMagick 7 (magick)"
  exit 1
fi
mkdir -p "$OUT"

for size in 16 32 64 128 256 512 1024; do
  if command -v sips >/dev/null; then
    sips -s format png -z "$size" "$size" "$SRC" --out "${OUT}/app_icon_${size}.png" >/dev/null
  else
    magick "$SRC" -filter Lanczos -resize "${size}x${size}" -strip \
      "PNG24:${OUT}/app_icon_${size}.png"
  fi
done

echo "Готово: иконки macOS обновлены в $OUT."
