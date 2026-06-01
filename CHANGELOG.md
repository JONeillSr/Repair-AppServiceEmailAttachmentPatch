# Changelog

All notable changes to this project are documented here.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
Versioning follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [1.0.0] — 2026-06-01

### Added
- `Repair-AppServiceEmailAttachmentPatch.ps1` — PowerShell 7.x script that
  detects and re-applies the attachment path fix to the App Service Email plugin
  on Azure App Service WordPress containers via the Kudu REST API.
- `README.md` — Full documentation including root cause analysis, manual SSH
  fix, automated PowerShell fix, diagnostic steps, and plugin update warning.
- `CHANGELOG.md` — This file.

### Fixed
- **Root cause identified:** App Service Email plugin v1.2.1 uses `ABSPATH` to
  resolve WooCommerce email attachment paths. On Azure App Service containerized
  WordPress, `ABSPATH` resolves to `/var/www/html` while the actual WordPress
  root is `/var/www/wordpress`, causing `file_exists()` to return false,
  attachments to be silently dropped, and the ACS REST API to reject the
  malformed request body with "ContentBytes invalid. Should be base64".
- **Fix:** Replaced `ABSPATH` path resolution with a `WP_CONTENT_DIR`-derived
  root path, which correctly resolves regardless of container layout. Added
  empty path guard and immediate trim to prevent related edge case failures.

### Affected versions
- App Service Email Plugin: v1.2.1 (and likely earlier versions)
- Azure App Service: Linux containerized WordPress deployments
- WooCommerce: Any version that attaches invoice PDFs to order emails

---

*For questions or contributions open an issue or pull request.*
*Built by [Azure Innovators](https://www.jtcustomtrailers.com)*
