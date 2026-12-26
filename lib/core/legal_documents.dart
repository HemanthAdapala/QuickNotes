/// Single shared source of truth for Quick Notes in-app legal documents
/// (used by both SettingsScreen and LoginScreen).
class LegalDocuments {
  LegalDocuments._();

  static const String supportEmail = 'hemanth1.adapala@gmail.com';
  static const String lastUpdatedLabel = 'Pending publication date';

  static const String faqTitle = 'FAQ';
  static const String termsOfServiceTitle = 'Terms of Service';
  static const String privacyPolicyTitle = 'Privacy Policy';

  static const String faqMarkdown = '''
# Frequently Asked Questions

## 1. What is Quick Notes?
Quick Notes helps you capture notes, organize folders, manage tasks, and keep reminders on your device.

## 2. How is my data stored and protected?
By default, your notes, tasks, folders, images, and voice recordings are stored locally in the app's private storage on your device. Standard SQLite records, images, voice recordings, and `.qnb` backup archives are **not** encrypted, though `.qnb` backups include SHA-256 checksums to verify file integrity. App credentials stored in Android secure storage (such as authentication tokens and cached Premium entitlement state) are protected by Android Keystore-backed encryption. Android OS cloud backup and device-to-device transfer are disabled so incompatible local data is not copied by the operating system.

## 3. Where are cloud backups stored?
When you choose to enable Google Drive backup, `.qnb` backup archives are uploaded directly to **your own Google Drive** using the least-privilege `drive.file` scope. Quick Notes does not store your notes on developer-operated servers. Automatic scheduled backups are **off by default**; if you enable them, you can choose a daily, weekly, or monthly schedule, and the app retains up to **3** local automatic backups and up to **5** automated Google Drive backups (older automatic backups may be pruned automatically, while manual backups are not pruned by this policy).

## 4. How do I delete my data?
You can move notes to Trash, permanently delete individual notes, empty the Trash, or use **Delete Data** in Settings. Moving a note to Trash does **not** remove its managed voice recording; permanently deleting the note or emptying the Trash removes unreferenced managed voice recordings from device storage. **Delete Data** in Settings removes active notes, tasks, and folders, and cleans up unreferenced managed `.m4a` voice recordings associated with those deleted active notes; it does **not** empty the Trash or remove local `.qnb` backups, image files, app preferences, secure-storage entries, or profile metadata. Signing out stops scheduled automatic backups for the previous user, but does **not** automatically delete local backup files or backups stored in your Google Drive. Deleting local data also does **not** automatically delete backup files stored in your Google Drive; you can remove those through Backup & Sync or directly in Google Drive.

## 5. Does Quick Notes support Markdown?
Yes. Quick Notes supports rich text editing and Markdown formatting.

## 6. How can I contact support?
You can reach support at **$supportEmail**.
''';

  static const String termsOfServiceMarkdown = '''
# Terms of Service

**Last Updated: $lastUpdatedLabel**

Welcome to Quick Notes. By using our application, you agree to these terms.

## 1. Acceptance of Terms
By accessing and using Quick Notes, you accept and agree to be bound by these Terms of Service.

## 2. Privacy Policy
Our Privacy Policy explains how Quick Notes stores, uses, and protects your information. Please review it inside the app under Settings or from the Login screen.

## 3. User Content & Backups
You retain ownership of the notes, tasks, images, and voice recordings you create in Quick Notes. By default, your content is stored locally on your device, and you are responsible for maintaining independent backups of important data. Local `.qnb` backups and optional Google Drive backups are provided as convenience features and are not guaranteed recovery services. Automatic scheduled backups are optional (off by default) and support daily, weekly, and monthly schedules. When automatic backups are enabled, the app retains up to **3** local automatic backups and up to **5** automated Google Drive backups; older automatic backups may be removed automatically when these limits are exceeded, while manual backups are not automatically pruned. Signing out stops scheduled automatic backups for the previous user, but does not automatically delete existing local backup files or backups stored in your Google Drive.

## 4. Premium Purchases, Billing & Refunds
Quick Notes offers an optional one-time, non-consumable lifetime Premium purchase (`quicknotes_premium_lifetime`) processed through Google Play Billing. Google Play governs payment processing, billing disputes, and refund requests under its own terms and policies. Eligible purchases can be restored through the app while signed in to the Google Play account used for the purchase. Access to Premium features is subject to entitlement verification: release builds use a seven-day signed entitlement lease, periodic online re-verification may be required, and offline Premium access is not guaranteed indefinitely. If a purchase is refunded, cancelled, or revoked through Google Play, Premium entitlement may be revoked.

## 5. User Conduct
You agree not to use Quick Notes for any unlawful purpose or in any way that might harm, damage, or interfere with the application or any other party.

## 6. Modifications
We reserve the right to update these terms as the application evolves. Continued use of Quick Notes after changes take effect constitutes acceptance of the updated terms.

## 7. Contact
Quick Notes is published by **byhmnth**. For questions about these terms, contact **$supportEmail**.
''';

  static const String privacyPolicyMarkdown = '''
# Privacy Policy

**Last Updated: $lastUpdatedLabel**

Quick Notes is a local-first note-taking application. This policy describes how the app actually stores, processes, and shares information.

## 1. Data Storage & Local Processing
By default, all notes, folders, tasks, preferences, images, and voice recordings are stored locally in the app's private storage on your device:
- **SQLite database (`quick_notes.db`):** Stores notes, folders, tasks, user profile metadata, identity records, and sync outbox entries.
- **App-private files:** Stores persisted images (`images/`), finalized voice recordings (`audio/`), local `.qnb` backup archives (`backups/`), and note notification ID mappings. While a voice recording is in progress, it is temporarily staged in the app's cache directory before being moved to `audio/` when you stop recording.
- **SharedPreferences:** Stores non-sensitive app flags such as onboarding completion, session type, active user ID, and sync cursors.
- **Secure Storage (Android Keystore-backed):** Stores authentication tokens and cached Premium entitlement state.

If you choose **Continue Offline**, Quick Notes creates a local-only offline identity on your device with no network transmission of your notes or profile.

## 2. Analytics & Crash Reporting
Based on the current application implementation, Quick Notes does **not** include analytics, advertising, or third-party crash-reporting SDKs.

## 3. Third-Party Services & Data Sharing
Quick Notes does not sell or trade your personal information. External services are used only for specific features:

- **Google Sign-In:** Used if you choose to sign in with Google. Requests basic account identity scopes (`email` and `profile`).
- **Google Drive (`drive.file` scope):** Used only if you enable cloud backup. Uploads and downloads `.qnb` backup files in **your own Google Drive** (`Google Drive/Quick Notes/Backups/`). Quick Notes does not copy your notes or attachments to developer-operated servers. Automatic scheduled backups are **off by default**. If you optionally enable them, you can choose a daily, weekly, or monthly schedule; backups may run in the background and be stored locally (`backups/auto/`) or in Google Drive depending on your configuration.
- **Google Play Billing:** Processes non-consumable lifetime Premium purchases through Google Play.
- **Cloudflare Workers & D1 (Purchase Verification Backend):** When a verification backend URL is configured for a build, receives purchase-verification requests containing the Google Play purchase token, package name, product ID, and optional app version / supported key versions. The backend stores a SHA-256 hash of the purchase token, verification/entitlement status metadata, and—while a purchase is not authoritatively cancelled—an encrypted copy of the purchase token to issue signed entitlement leases and prevent fraudulent reuse. Signed verification leases have a **7-day validity period**, so periodic online re-verification may be required, and offline Premium access is subject to the application's entitlement validation rules. When Google Play authoritatively reports a purchase as cancelled, the stored encrypted purchase token is cleared while the hashed identifier and revocation status metadata remain. **Notes, titles, tasks, images, voice recordings, emails, and user IDs are not sent to this backend.**
- **Google Play Developer API:** Called by the purchase-verification backend solely to confirm purchase state and revocation status with Google Play.

## 4. Security: Encryption, Access Protection & Integrity
Quick Notes uses distinct safeguards that serve different purposes:
- **Encryption:** Entries stored inside `FlutterSecureStorage` (such as authentication tokens and cached Premium entitlement state) are encrypted using AES-GCM wrapped by an Android Keystore key.
- **Access Protection:** Local data resides inside Android's app-private sandbox. Android OS cloud backup and Android 12+ device-to-device transfer are explicitly disabled (`allowBackup="false"` and data-extraction exclusions) to prevent OS-level copying of local databases and Keystore-bound secrets.
- **Integrity Verification (Not Encryption):** `.qnb` backup archives use SHA-256 checksums in `manifest.json` to detect corruption or tampering.

**Important:** SQLite database records, note metadata, images, `.m4a` voice recordings, and `.qnb` backup archives are **not** encrypted by the `.qnb` format or stored as encrypted database rows. If you store `.qnb` backups in Google Drive or share them manually, protect them accordingly.

## 5. Data Retention & Deletion
- **Trash vs. permanent note deletion:** Moving a note to Trash does **not** permanently delete its managed `.m4a` voice recording. Permanently deleting a note or emptying the Trash removes its SQLite record and cleans up unreferenced managed `.m4a` files in `audio/`. Shared audio files referenced by surviving notes are preserved.
- **Settings Delete Data:** Using **Delete Data** in Settings deletes your active notes, tasks, and folders on this device, and cleans up unreferenced managed `.m4a` voice recordings associated with those deleted active notes. It does **not** empty the Trash or remove local `.qnb` backups in `backups/`, image files, `SharedPreferences`, secure-storage entries, or user profile metadata.
- **Automatic backup retention:** When automatic scheduled backups are enabled, the app retains up to **3** local automatic backups (in `backups/auto/`) and up to **5** automated Google Drive backups. Older automatic backups may be removed automatically when these limits are exceeded. **Manual backups are not automatically pruned by this retention policy.**
- **Signing out:** Signing out stops scheduled automatic backups for the previous user. Signing out does **not** automatically delete local backup files or backup files already stored in your Google Drive.
- **Google Drive backups:** Deleting local app data does **not** automatically delete `.qnb` backups stored in your Google Drive. Remove remote backup files via Backup & Sync or directly in Google Drive.
- **Purchase-verification records:** Backend verification records (the SHA-256 token hash, verification/revocation status metadata, and—until authoritative cancellation—the encrypted purchase token) are retained as needed to verify entitlement and handle revocation/refund checks.

## 6. Contact
If you have questions about this Privacy Policy or your data, contact **$supportEmail**.
''';
}
