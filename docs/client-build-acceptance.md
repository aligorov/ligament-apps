# Приёмочные сборки клиентов в GitHub Actions

В GitHub открыть Actions → Build Client Apps → Run workflow и выбрать ревизию для проверки. Ручной запуск собирает Windows MSI, macOS DMG, Linux DEB/RPM/TAR.GZ, Android APK и iOS IPA. Результат каждого задания доступен в разделе Artifacts запуска. Зафиксировать SHA из заголовка прогона для сравнения со стендом. Ручной запуск не создаёт GitHub Release даже при выборе тега.

Версионный тег `vX.Y.Z` запускает все пять заданий. Для тега на ревизии
вне `main` пакеты сохраняются в Artifacts. Публикация GitHub Release требует
того же коммита в истории `main`. Ручной параметр `macos_only` запускает
только macOS и доступен также при выборе тега.

Android APK требует `ANDROID_SIGNING_PROPERTIES_BASE64`. macOS DMG использует ad-hoc подпись и пригоден для тестового стенда при локальной проверке политики Gatekeeper. Для публичного распространения нужно отдельно подготовить Developer ID и нотариализацию.

## Устанавливаемый IPA для iPhone

Для задания iOS в Actions настроить три секрета репозитория:

- `BUILD_CERTIFICATE_BASE64` — сертификат Apple Development или Apple Distribution с закрытым ключом, упакованный в PKCS#12 и закодированный в Base64.
- `P12_PASSWORD` — пароль PKCS#12, если файл защищён паролем.
- `BUILD_PROVISION_PROFILE_BASE64` — профиль Development или Ad Hoc в Base64. Bundle ID — `com.ligament.twofa.ligamentAuthenticator`. В профиле должны присутствовать UDID тестовых iPhone, соответствующий сертификат и группа `group.com.ligament.authenticator`.

Артефакт **Ligament-2FA-iOS-IPA** содержит подписанный `Ligament-2FA.ipa`. Workflow проверяет подпись и встроенный профиль. Для Development потребуется тестировать входящие в окружении APNs `development`, для Ad Hoc — `production`.

Без комплекта секретов задание выдаёт **Ligament-2FA-iOS-unsigned-inspection**. Этот IPA предназначен для просмотра содержимого, штатный iPhone его не установит, а загрузка релизных файлов его пропускает. Частично настроенные или несовместимые реквизиты приводят к ошибке задания.
