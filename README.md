# App Service Email — WooCommerce Attachment Path Fix

> **Fixes the "ContentBytes invalid. Should be base64" error** that prevents WooCommerce order notification emails from sending on Azure App Service WordPress deployments.

---

## The Problem

If you're running WordPress on **Azure App Service** with **WooCommerce** and the Microsoft **App Service Email plugin (v1.2.1)**, WooCommerce order emails silently fail with this error in your Azure Email Logs:

```
Request body validation error. ContentBytes invalid. Should be base64
```

Basic emails work fine — contact forms, password resets, freight requests. But the moment WooCommerce tries to send an order confirmation with an attached invoice, it dies. No notification reaches the store owner. No confirmation reaches the customer.

### Root Cause

WooCommerce order emails include an attached invoice PDF stored in a WordPress temp directory. The App Service Email plugin resolves attachment paths using `ABSPATH`:

```php
// Original buggy code in class-azure_app_service_email-controller.php
foreach ($filePaths as $path) {
    if ($path[0] !== '/') {
        $path = ABSPATH . trim($path);  // ← Wrong root on Azure containers
    }
    if (file_exists($path)) { ... }
}
```

On Azure App Service's containerized WordPress environment, `ABSPATH` points to `/var/www/html` — but the actual running WordPress root is `/var/www/wordpress`. The path resolves incorrectly, `file_exists()` returns false, the attachment is silently dropped, and the ACS REST API rejects the malformed request body.

**The base64 error is a red herring.** The real issue is a path mismatch between `ABSPATH` and the actual WordPress root inside the Azure App Service container.

---

## The Fix

Replace the broken path resolution with one that uses `WP_CONTENT_DIR` — which correctly resolves to the active WordPress content directory regardless of which container path the runtime is using:

```php
// Patched code
foreach ($filePaths as $path) {
    $path = trim($path);
    if (empty($path)) { continue; }
    if ($path[0] !== '/') {
        $wp_root = rtrim(str_replace('wp-content', '', WP_CONTENT_DIR), '/');
        $path = $wp_root . '/' . $path;
    }
    if (file_exists($path)) { ... }
}
```

### What changed:
| | Original | Patched |
|---|---|---|
| Path root | `ABSPATH` (wrong on Azure) | Derived from `WP_CONTENT_DIR` (correct) |
| Empty path handling | Crashes on `$path[0]` | Skips gracefully with `continue` |
| Whitespace | Not trimmed before check | Trimmed immediately |

---

## Quick Manual Fix (SSH)

If you want to apply the fix immediately via SSH into your App Service container:

```bash
# 1. Back up the original
cp /var/www/wordpress/wp-content/plugins/app_service_email/admin/mailer/class-azure_app_service_email-controller.php \
   /var/www/wordpress/wp-content/plugins/app_service_email/admin/mailer/class-azure_app_service_email-controller.php.bak

# 2. Apply the patch
python3 -c "
path = '/var/www/wordpress/wp-content/plugins/app_service_email/admin/mailer/class-azure_app_service_email-controller.php'
with open(path, 'r') as f:
    content = f.read()

old = '''        foreach (\$filePaths as \$path) {
            if (\$path[0] !== '/') {
                \$path = ABSPATH . trim(\$path);
            }'''

new = '''        foreach (\$filePaths as \$path) {
            \$path = trim(\$path);
            if (empty(\$path)) { continue; }
            if (\$path[0] !== '/') {
                \$wp_root = rtrim(str_replace('wp-content', '', WP_CONTENT_DIR), '/');
                \$path = \$wp_root . '/' . \$path;
            }'''

if old in content:
    content = content.replace(old, new)
    with open(path, 'w') as f:
        f.write(content)
    print('PATCHED OK')
else:
    print('PATTERN NOT FOUND - no changes made')
"

# 3. Verify
grep -A 10 'foreach (\$filePaths as \$path)' \
  /var/www/wordpress/wp-content/plugins/app_service_email/admin/mailer/class-azure_app_service_email-controller.php
```

---

## Automated Fix (PowerShell)

For repeatable, maintenance-friendly patching — especially after plugin updates — use the included PowerShell script. It connects to your App Service via the **Kudu REST API** using your existing Azure CLI credentials. No SSH session required.

### Prerequisites

- [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli) — install via `winget install Microsoft.AzureCLI`
- PowerShell 7.x+
- Authenticated Azure CLI session (`az login`)

### Usage

```powershell
# Check and patch if needed
.\Repair-AppServiceEmailAttachmentPatch.ps1 `
    -SiteName "yoursite" `
    -ResourceGroup "YourResourceGroup"

# Preview without making any changes
.\Repair-AppServiceEmailAttachmentPatch.ps1 `
    -SiteName "yoursite" `
    -ResourceGroup "YourResourceGroup" `
    -WhatIf

# Specify a subscription explicitly
.\Repair-AppServiceEmailAttachmentPatch.ps1 `
    -SiteName "yoursite" `
    -ResourceGroup "YourResourceGroup" `
    -SubscriptionId "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
```

### What the script does

1. Authenticates via `az` CLI — no credentials to manage
2. Retrieves Kudu publishing credentials for your App Service automatically
3. Reads the plugin file directly from the container
4. Detects whether the patch is already applied
5. If not patched: backs up the original file, applies the fix, and verifies it wrote correctly
6. If the plugin structure has changed significantly: flags for manual review rather than blindly patching

### Script outputs

| Result | Meaning |
|---|---|
| `UP TO DATE ✓` | Patch already applied — nothing to do |
| `PATCHED + Verification passed` | Fix successfully applied |
| `ALREADY CHANGED` | Plugin updated with structural changes — manual review needed |
| `PATTERN NOT FOUND` | Target block not found — inspect the file manually |

---

## Diagnosing the Issue

Not sure if this is your problem? Quick test:

**If non-attachment emails work but order emails fail — this is your bug.**

- Contact Form 7 emails ✅
- Password reset emails ✅
- WooCommerce order confirmation emails ❌
- WooCommerce new order notifications ❌

You can also verify the path mismatch in your container:

```bash
php -r "echo 'ABSPATH: ' . ABSPATH . PHP_EOL;"
php -r "echo 'WP_CONTENT_DIR parent: ' . dirname(WP_CONTENT_DIR) . PHP_EOL;"
```

If these print different paths, you're affected.

---

## After Applying the Fix

Test immediately:

1. **WooCommerce → Orders → any order**
2. Change status to **Processing** and save
3. Check your admin email — the order notification with attachment should arrive within seconds
4. Confirm in **WordPress Admin → Azure Email Logs** that the send shows **Success**

---

## ⚠️ Plugin Update Warning

This patch modifies a Microsoft-maintained plugin file directly. **It will be overwritten if the plugin is updated through WordPress.**

**Recommended maintenance approach:**
- Run `Repair-AppServiceEmailAttachmentPatch.ps1` after every App Service Email plugin update
- Or better yet — add it to your deployment pipeline so it runs automatically

We've submitted this fix upstream. Check the [App Service Email plugin repository](https://github.com/Azure/Wordpress-on-Linux-App-Service-plugins) to see if it has been incorporated into a newer release before applying manually.

---

## Environment

Confirmed on:

| Component | Version |
|---|---|
| Azure App Service | Linux, containerized |
| App Service Email Plugin | v1.2.1 by Microsoft |
| WooCommerce | 8.x+ |
| PHP | 8.x |
| PowerShell | 7.x |

---

## Files

| File | Description |
|---|---|
| `Repair-AppServiceEmailAttachmentPatch.ps1` | PowerShell script — automated detection and patching via Kudu API |
| `README.md` | This file |
| `CHANGELOG.md` | Version history |

---

## Contributing

Found this helpful? Found a case where it breaks? PRs and issues welcome.

If you're a Microsoft employee working on the App Service Email plugin — please consider incorporating this fix into the next release. The change is small, safe, and benefits every WooCommerce store on Azure App Service.

---

## License

MIT — use freely, attribution appreciated.

---

*Built in the field by [Azure Innovators](https://www.jtcustomtrailers.com) — real-world Azure solutions from people who build on it every day.*
