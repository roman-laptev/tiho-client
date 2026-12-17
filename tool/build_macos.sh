#!/usr/bin/env bash
# Сборка релизного macOS-приложения «Тихий» (tiho_client.app).
#
# Требования: macOS 12+, полный Xcode, Flutter 3.50+ (Dart 3.14+), CocoaPods.
# Запуск из каталога client/: bash tool/build_macos.sh
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Скрипт собирает macOS-версию и должен запускаться на macOS." >&2
  exit 1
fi

command -v flutter >/dev/null || { echo "Не найден flutter в PATH." >&2; exit 1; }
if ! xcodebuild -version >/dev/null 2>&1 &&
   [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
  # xcode-select может указывать на Command Line Tools — переключаемся на Xcode
  # для этого запуска, не требуя sudo.
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if ! xcodebuild -version >/dev/null 2>&1; then
  echo "xcodebuild недоступен. Установите полный Xcode из App Store и выполните:" >&2
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  echo "  sudo xcodebuild -runFirstLaunch" >&2
  exit 1
fi
if ! command -v pod >/dev/null 2>&1; then
  echo "Не найден CocoaPods (нужен для flutter_secure_storage_macos): brew install cocoapods" >&2
  exit 1
fi

flutter pub get

if command -v sips >/dev/null; then
  bash tool/icons/generate_macos_icons.sh
fi

flutter build macos --release

APP="build/macos/Build/Products/Release/tiho_client.app"
echo
echo "Готово: $APP"
echo "Запуск: open \"$APP\""
