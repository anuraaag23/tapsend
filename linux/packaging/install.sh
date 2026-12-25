#!/usr/bin/env bash
set -euo pipefail

APP_DIR="${HOME}/.local/share/tapsend"
BIN_DIR="${HOME}/.local/bin"
DESKTOP_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/hicolor/256x256/apps"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installing Tap Send for Linux into ${APP_DIR}..."
mkdir -p "${APP_DIR}" "${BIN_DIR}" "${DESKTOP_DIR}" "${ICON_DIR}"
rm -rf "${APP_DIR:?}/"*
cp -a "${SCRIPT_DIR}/." "${APP_DIR}/"
chmod +x "${APP_DIR}/tapsend"

ln -sf "${APP_DIR}/tapsend" "${BIN_DIR}/tapsend"
if [ -f "${APP_DIR}/data/flutter_assets/assets/images/app_logo.png" ]; then
  cp -f "${APP_DIR}/data/flutter_assets/assets/images/app_logo.png" "${ICON_DIR}/com.tapsend.app.png"
fi
if [ -f "${APP_DIR}/com.tapsend.app.desktop" ]; then
  sed "s|^Exec=.*|Exec=${APP_DIR}/tapsend %u|" "${APP_DIR}/com.tapsend.app.desktop" > "${DESKTOP_DIR}/com.tapsend.app.desktop"
  chmod 644 "${DESKTOP_DIR}/com.tapsend.app.desktop"
fi
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "${DESKTOP_DIR}" >/dev/null 2>&1 || true

echo "Tap Send installed! Launch from your app menu or run: tapsend"
