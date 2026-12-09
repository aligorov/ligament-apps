#!/usr/bin/env bash
set -euo pipefail

# Сборка неподписанного Runner.app для анализа в GitHub Actions.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${CLIENT_DIR}/dist"
OUTPUT_IPA="${DIST_DIR}/Ligament-2FA.ipa"
APP_SRC="${CLIENT_DIR}/build/ios/iphoneos/Runner.app"

mkdir -p "${DIST_DIR}"

echo "========================================================"
echo " Сборка iOS пакета: Ligament 2FA (.ipa)"
echo "========================================================"

echo "--> Компиляция Flutter iOS Release (device)..."
rm -rf "${APP_SRC}"
(cd "${CLIENT_DIR}" && flutter build ios --release --no-codesign --no-tree-shake-icons --obfuscate --split-debug-info=build/ios_symbols)

if [[ ! -d "${APP_SRC}" ]]; then
  echo "ОШИБКА: Бандл ${APP_SRC} не найден после сборки."
  exit 1
fi

plutil -extract CFBundleVersion raw -expect string "${APP_SRC}/Info.plist" >/dev/null

echo "--> Упаковка Runner.app в IPA дистрибутив..."
TMP_DIR="$(mktemp -d -t ligament_ipa_XXXXXX)"
trap 'rm -rf "${TMP_DIR}"' EXIT

mkdir -p "${TMP_DIR}/Payload"
cp -R "${APP_SRC}" "${TMP_DIR}/Payload/"

(cd "${TMP_DIR}" && zip -qry "${OUTPUT_IPA}" Payload)

echo ""
echo "========================================================"
echo " УСПЕШНО СОБРАН IOS IPA ДИСТРИБУТИВ:"
echo " Файл:   ${OUTPUT_IPA}"
echo " Размер: $(du -sh "${OUTPUT_IPA}" | cut -f1)"
echo "========================================================"
echo "Неподписанный пакет для инспекции. Для iPhone и iPad используется подписанный IPA из GitHub Actions."

chmod +x "${OUTPUT_IPA}" 2>/dev/null || true
