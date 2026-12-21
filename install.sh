#!/usr/bin/env bash
# Установщик клиента «Тихий» (tiho-client) для Linux x64.
#
# Клиент — отдельное приложение и самодостаточен: адрес сервера и токен
# вводятся на экране входа при первом запуске. Сервер (tiho-server) и бот
# (tiho-bot) устанавливаются отдельно.
#
# Что делает:
#   - распаковывает Linux-бандл в /opt/tiho-client (под root)
#     или в ~/.local/opt/tiho-client (без root / с флагом --user);
#   - создаёт .desktop-файл («Тихий» в меню приложений) и кладёт иконку;
#   - если рядом лежит APK — копирует его в ~/Downloads и печатает
#     инструкцию по установке на Android.
#
# Бандл берётся из каталога рядом со скриптом, либо скачивается из релиза:
#   https://github.com/roman-laptev/tiho-client/releases/download/v1.3.0/tiho-client-1.3.0-linux-x64.tar.gz
#
# Флаги:
#   --user       ставить в домашний каталог (без root)
#   --system     ставить в /opt и /usr/share (нужен root)
#   --apk PATH   путь к APK (по умолчанию ищется tiho-client-*.apk рядом)
#   --no-apk     не трогать APK
#   --help       справка

set -euo pipefail

VERSION="1.3.0"
REPO="roman-laptev/tiho-client"
ASSET_TGZ="tiho-client-${VERSION}-linux-x64.tar.gz"
ASSET_APK="tiho-client-${VERSION}-android.apk"
APP_NAME="tiho-client"

MODE=""          # system | user (определяется по EUID, если не задано)
APK_PATH=""
NO_APK=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- вспомогательные функции ----------

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'ВНИМАНИЕ: %s\n' "$*" >&2; }
die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
}

# Определить домашний каталог реального пользователя (при запуске через sudo).
target_home() {
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    getent passwd "$SUDO_USER" | cut -d: -f6
  else
    printf '%s\n' "$HOME"
  fi
}

# Есть ли системная библиотека (по ldconfig).
have_lib() {
  ldconfig -p 2>/dev/null | grep -q "$1"
}

# ---------- разбор аргументов ----------

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)    MODE="user"; shift ;;
    --system)  MODE="system"; shift ;;
    --apk)     [[ $# -ge 2 ]] || die "--apk требует путь"; APK_PATH="$2"; shift 2 ;;
    --no-apk)  NO_APK=1; shift ;;
    -h|--help) usage ;;
    *) die "неизвестный аргумент: $1 (см. --help)" ;;
  esac
done

[[ "$(uname -s)" == "Linux" ]] || die "скрипт устанавливает Linux-версию клиента (APK для Android — отдельно)"
[[ "$(uname -m)" == "x86_64" ]] || die "Linux-бандл собран под x86_64, обнаружено: $(uname -m)"

if [[ -z "$MODE" ]]; then
  if [[ $EUID -eq 0 ]]; then MODE="system"; else MODE="user"; fi
fi
if [[ "$MODE" == "system" && $EUID -ne 0 ]]; then
  die "для установки в /opt нужен root: sudo ./install.sh (или выберите --user)"
fi
if [[ "$MODE" == "user" && $EUID -eq 0 ]]; then
  die "--user нельзя запускать от root — запустите от обычного пользователя"
fi

if [[ "$MODE" == "system" ]]; then
  PREFIX="/opt/${APP_NAME}"
  APPS_DIR="/usr/share/applications"
  ICON_DIR="/usr/share/icons/hicolor/256x256/apps"
else
  PREFIX="${HOME}/.local/opt/${APP_NAME}"
  APPS_DIR="${HOME}/.local/share/applications"
  ICON_DIR="${HOME}/.local/share/icons/hicolor/256x256/apps"
fi

# ---------- поиск бандла (или скачивание из релиза) ----------

TMP_DIR=""
cleanup() { if [[ -n "$TMP_DIR" ]]; then rm -rf "$TMP_DIR"; fi; }
trap cleanup EXIT

is_bundle() {
  local dir="$1"
  [[ -d "$dir/data" && -d "$dir/lib" && ( -f "$dir/tiho-client" || -f "$dir/messenger_client" ) ]]
}

BUNDLE_DIR=""
if is_bundle "$SCRIPT_DIR"; then
  BUNDLE_DIR="$SCRIPT_DIR"
elif is_bundle "${SCRIPT_DIR}/${APP_NAME}"; then
  BUNDLE_DIR="${SCRIPT_DIR}/${APP_NAME}"
else
  URL="https://github.com/${REPO}/releases/download/v${VERSION}/${ASSET_TGZ}"
  command -v curl >/dev/null 2>&1 || die "бандл не найден рядом со скриптом, а curl отсутствует — скачайте ${ASSET_TGZ} вручную"
  TMP_DIR="$(mktemp -d)"
  log "скачиваю ${URL}"
  curl -fL --retry 3 -o "${TMP_DIR}/${ASSET_TGZ}" "${URL}" || die "не удалось скачать ${ASSET_TGZ}"
  tar -xzf "${TMP_DIR}/${ASSET_TGZ}" -C "$TMP_DIR" || die "не удалось распаковать ${ASSET_TGZ}"
  for cand in "${TMP_DIR}/${APP_NAME}" "${TMP_DIR}/tiho-client-${VERSION}-linux-x64"; do
    if is_bundle "$cand"; then BUNDLE_DIR="$cand"; break; fi
  done
  [[ -n "$BUNDLE_DIR" ]] || die "в архиве не найден бандл (ожидались data/, lib/ и бинарник)"
fi
log "бандл: ${BUNDLE_DIR}"

# ---------- проверка системных зависимостей ----------

MISSING=""
have_lib "libgtk-3.so.0"     || MISSING="${MISSING} libgtk-3-0"
have_lib "libsecret-1.so.0"  || MISSING="${MISSING} libsecret-1-0"
if [[ -n "$MISSING" ]]; then
  warn "не найдены системные библиотеки:${MISSING}"
  warn "установите (Debian/Ubuntu): sudo apt-get install -y${MISSING}"
fi
if ! command -v ffmpeg >/dev/null 2>&1; then
  warn "ffmpeg не найден — превью видео на Linux работать не будет (sudo apt-get install -y ffmpeg)"
fi
if ! command -v gio >/dev/null 2>&1; then
  warn "gio не найден — открытие файлов во внешнем приложении может не работать (пакет libglib2.0-bin)"
fi

# ---------- установка бандла ----------

log "устанавливаю бандл в ${PREFIX}"
install -d -m 0755 "$PREFIX"
# Ставим «с нуля», чтобы не смешивать файлы разных версий.
rm -rf "${PREFIX:?}/data" "${PREFIX:?}/lib"
rm -f "${PREFIX}/tiho-client" "${PREFIX}/messenger_client" "${PREFIX}/install.sh"
cp -a "${BUNDLE_DIR}/." "${PREFIX}/"
if [[ ! -x "${PREFIX}/tiho-client" && -f "${PREFIX}/messenger_client" ]]; then
  # Бандл с именем бинарника по умолчанию — переименовываем в tiho-client.
  mv "${PREFIX}/messenger_client" "${PREFIX}/tiho-client"
fi
chmod 0755 "${PREFIX}/tiho-client"
# install.sh в каталоге установки не нужен (он лежит в архиве рядом с бандлом).
rm -f "${PREFIX}/install.sh"

# ---------- иконка и .desktop ----------

ICON_SRC="${BUNDLE_DIR}/tiho-client.png"
if [[ -f "$ICON_SRC" ]]; then
  install -d -m 0755 "$ICON_DIR"
  install -m 0644 "$ICON_SRC" "${ICON_DIR}/tiho-client.png"
fi

log "создаю ярлык ${APPS_DIR}/tiho-client.desktop"
install -d -m 0755 "$APPS_DIR"
cat > "${APPS_DIR}/tiho-client.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Тихий
GenericName=Мессенджер
Comment=Мессенджер «Тихий» с E2E-шифрованием
Exec=${PREFIX}/tiho-client
Icon=tiho-client
Terminal=false
Categories=Network;Chat;InstantMessaging;
StartupNotify=true
EOF
chmod 0644 "${APPS_DIR}/tiho-client.desktop"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q "$(dirname "$(dirname "$ICON_DIR")")" >/dev/null 2>&1 || true

# ---------- APK для Android ----------

APK_DEST=""
if [[ $NO_APK -eq 0 ]]; then
  if [[ -z "$APK_PATH" ]]; then
    for cand in "${SCRIPT_DIR}/${ASSET_APK}" "${SCRIPT_DIR}"/tiho-client-*.apk; do
      if [[ -f "$cand" ]]; then APK_PATH="$cand"; break; fi
    done
  fi
  if [[ -n "$APK_PATH" ]]; then
    [[ -f "$APK_PATH" ]] || die "APK не найден: ${APK_PATH}"
    DEST_HOME="$(target_home)"
    DEST_DIR="${DEST_HOME}/Downloads"
    [[ -d "$DEST_DIR" ]] || DEST_DIR="$DEST_HOME"
    APK_DEST="${DEST_DIR}/${ASSET_APK}"
    cp -f "$APK_PATH" "$APK_DEST"
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
      chown "${SUDO_USER}" "$APK_DEST" || true
    fi
    log "APK скопирован: ${APK_DEST}"
  else
    log "APK рядом не найден — пропускаю (скачайте ${ASSET_APK} из релиза)"
  fi
fi

cat <<EOF

Клиент установлен.
  программа: ${PREFIX}/tiho-client
  ярлык:     ${APPS_DIR}/tiho-client.desktop

Запуск (Linux):
  - из меню приложений («Тихий») или командой: ${PREFIX}/tiho-client
  - при первом запуске введите адрес сервера (ws://<host>:<port>/ws) и токен
    из users.json вашего сервера — дальше вход запоминается.

Android:
  - установка по USB:  adb install -r "${APK_DEST:-~/Downloads/${ASSET_APK}}"
  - или перепишите APK на телефон и откройте (разрешите установку
    из неизвестных источников), затем введите адрес сервера и токен.
EOF
