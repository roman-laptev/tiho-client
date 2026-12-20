#!/usr/bin/env bash
# Генерация иконок приложения «Тихий» для Android и Linux из исходника 1024x1024.
# Требования: ImageMagick 7 (`magick`), python3 + Pillow (для монохромного слоя Android 13+).
# Для macOS-иконок (AppIcon.appiconset) есть отдельный скрипт generate_macos_icons.sh (sips).
# Запуск из каталога client/: bash tool/icons/generate_icons.sh
set -euo pipefail

# Переходим в корень проекта client/ (скрипт лежит в tool/icons/).
cd "$(dirname "$0")/../.."

SRC="tool/icons/tiho_1024.png"
RES="android/app/src/main/res"
LINUX_ICON="linux/runner/icons/app_icon.png"

command -v magick >/dev/null || { echo "Не найден ImageMagick 7 (magick)"; exit 1; }

# Android: legacy-иконки (Android 7 и ниже) — полный квадрат 48..192 px.
for pair in "mdpi 48" "hdpi 72" "xhdpi 96" "xxhdpi 144" "xxxhdpi 192"; do
  set -- $pair
  mkdir -p "${RES}/mipmap-$1"
  magick "$SRC" -filter Lanczos -resize "$2x$2" -strip "PNG24:${RES}/mipmap-$1/ic_launcher.png"
done

# Android: adaptive icon (Android 8+) — передний план 108 dp (исходник на весь квадрат:
# при маске видимая зона — центр 72/108, кит попадает в safe zone).
for pair in "mdpi 108" "hdpi 162" "xhdpi 216" "xxhdpi 324" "xxxhdpi 432"; do
  set -- $pair
  mkdir -p "${RES}/mipmap-$1"
  magick "$SRC" -filter Lanczos -resize "$2x$2" -strip "PNG24:${RES}/mipmap-$1/ic_launcher_foreground.png"
done

# Android 13+: монохромный (тематический) слой — белый силуэт кита.
python3 tool/icons/make_monochrome.py "$SRC" "$RES"

# Linux: иконка окна/таскбара 256 px (встраивается в бинарник через GResource).
mkdir -p "$(dirname "$LINUX_ICON")"
magick "$SRC" -filter Lanczos -resize 256x256 -strip "PNG24:${LINUX_ICON}"

# Web (PWA): favicon и обычные иконки — полная картинка.
WEB="web"
mkdir -p "${WEB}/icons"
magick "$SRC" -filter Lanczos -resize 16x16 -strip "PNG24:${WEB}/favicon.png"
for size in 192 512; do
  magick "$SRC" -filter Lanczos -resize "${size}x${size}" -strip \
    "PNG24:${WEB}/icons/Icon-${size}.png"
done

# Web maskable: кит с солнцем и так в центральной (безопасной) зоне, поэтому
# берём полную картинку без полей — иначе по краям видна рамка другого тона.
for size in 192 512; do
  cp "${WEB}/icons/Icon-${size}.png" "${WEB}/icons/Icon-maskable-${size}.png"
done

echo "Готово: иконки обновлены."
