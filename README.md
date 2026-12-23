# CloudDrive

A macOS menu bar app that mounts your cloud accounts as drives in Finder.
Files live in the cloud and are downloaded only when opened, so your Mac's disk stays free.

Built on Apple's **File Provider** framework (the one iCloud Drive, Dropbox and OneDrive use).

## Status: Google Drive and OneDrive; Dropbox next

- ✅ Menu bar app that adds and removes drives
- ✅ File Provider extension: drives appear in Finder under **Locations**
- ✅ Browse, open, save, create, rename, move and delete files
- ✅ **Google Drive** (My Drive, Shared with me, shared drives): secure sign-in, tokens in the Keychain, live changes from other devices
- ✅ A **simulated cloud** for testing without an account
- ✅ **Storage limit** per drive: least recently used downloads are removed first; **Keep Downloaded** in Finder
- ✅ **Conflicted copies**: edits made on two devices at once are both kept
- ✅ **Sign-in warnings** when Google signs a drive out, and **Open at Login**
- ✅ **Sync status** in the menu ("Synced 2 minutes ago", "Uploading 3 files…") and a notification when a change fails
- ✅ **Copy Link** and **Open in Browser** when you right-click in Finder
- ✅ **Shared with me** and **Shared drives** folders, following Google's permissions
- ✅ **OneDrive** (personal, work or school): sign in with Microsoft, live changes from other devices
- ⏳ Dropbox: see Roadmap

## Layout

```
project.yml                  XcodeGen spec → generates CloudDrive.xcodeproj (don't edit the .xcodeproj)
App/                         SwiftUI menu bar app
  CloudDriveApp.swift          entry point
  DriveManager.swift           add / remove / reveal drives
  MenuView.swift               the menu bar UI
  GoogleSignIn.swift           Google sign-in sheet (ASWebAuthenticationSession)
FileProviderExt/             the "drive" that macOS loads
  FileProviderExtension.swift  create / read / modify / delete → CloudProvider calls
  FileProviderEnumerator.swift folder listings and change feed
  FileProviderItem.swift       CloudItem → what Finder sees
  FileProviderErrors.swift     cloud errors → system errors
Packages/SyncCore/           shared logic, no UI (unit-tested)
  CloudProvider.swift          the protocol every cloud implements
  SimulatedCloudProvider.swift fake cloud for development
  ProviderFactory.swift        picks a provider for each drive
  GoogleDrive/                 Drive v3 API client and mapping
  Auth/                        Google OAuth (PKCE) and Keychain token storage
scripts/dev.sh               build / run / logs / test commands (VS Code tasks call these)
```

## One-time setup

1. **Install Xcode** from the Mac App Store (needs about 35–40 GB free while installing). Then:
   ```bash
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   ```
   Open Xcode once to accept the license, then go to **Settings → Accounts** and add your Apple ID.
2. **Install Homebrew** (https://brew.sh), then XcodeGen:
   ```bash
   brew install xcodegen
   ```
3. **VS Code:** open this folder and install the recommended extensions (Swift, YAML).
4. **Personal config:**
   ```bash
   cp config.local.example config.local
   ```
   Fill in your Team ID (Xcode → Settings → Accounts → select your team) and a unique bundle ID.
5. Check everything is in place:
   ```bash
   ./scripts/dev.sh check
   ```

## Everyday use (VS Code → Terminal → Run Task…)

| Task | What it does |
|---|---|
| **CloudDrive: Build & Run** | Builds, installs to /Applications, launches |
| CloudDrive: Build | Build only (⇧⌘B) |
| CloudDrive: Stream Logs | Live logs from the app and extension |
| CloudDrive: Test SyncCore | Unit tests for the sync logic |
| CloudDrive: Extension Status | Is macOS seeing the extension? |

## Try it

1. Run **Build & Run**. A drive icon appears in the menu bar.
2. Click it → **Add Test Drive**. macOS may ask you to allow the extension
   (System Settings → General → Login Items & Extensions → File Providers).
3. Finder sidebar → **Locations → Test Cloud 1**: you'll see `Welcome.txt`, `Documents`, `Projects`.
4. Create, edit, rename and delete files. Each operation shows in **Stream Logs**.
5. Menu → ⋯ → **Simulate cloud change**: a new file appears in Finder without a refresh.
6. Right-click a file → **Remove Download**: it stays listed but no longer uses disk space.
7. Right-click a file or folder → **Keep Downloaded**: it downloads now and is never removed.
8. Open the menu: the drive shows its sync status, e.g. **Synced just now**.

## Storage limit

Each drive can keep at most a set amount downloaded: menu bar → drive's ⋯ → **Storage limit**
(No limit, 1, 5, 10, 25 or 50 GB; the default is no limit). The menu shows how much is downloaded.

- When a drive goes over its limit, the files you haven't opened for the longest are removed from
  this Mac. They stay in Finder and download again when you open them.
- Items you set to **Keep Downloaded** (right-click in Finder) are never removed and don't count
  toward the limit. A kept folder keeps everything inside it. **Stop Keeping Downloaded** undoes it.
- Files open in an app, or with changes not yet uploaded, are skipped until they're free.
- The limit is checked after each download and every minute while CloudDrive is running.

To free space yourself:

- **One file or folder:** right-click it in Finder → **Remove Download**.
- **A whole drive:** menu bar → drive's ⋯ → **Remove Downloads**. This works with or without a
  limit. Kept items, open files and changes not yet uploaded are left alone.

Removed files stay listed in Finder with a cloud icon and download again when you open them.

## Conflicts

If a file changes in the cloud (on another device) while you edit it on this Mac, neither version
is lost. The cloud version stays under the original name, and your edits are saved next to it as
`Name (conflicted copy 2026-12-14 15.30).ext`. Compare the two and delete the one you don't need.

If the file was deleted in the cloud while you edited it, your edits come back as a conflicted copy,
in the same folder if it still exists, otherwise at the top of the drive.

## Sync status

Each drive in the menu shows what it's doing: **Synced 2 minutes ago**, **Uploading 3 files…**,
**Downloading 1 file…**, or **Offline · last synced 10 minutes ago**. While files are moving, the menu
bar icon shows sync arrows.

If a change fails in a way retrying won't fix (storage full, no permission, a name the cloud
rejects), you get a notification, the menu bar icon shows a warning, and the drive lists the failure
with a **Dismiss** button. Being offline isn't reported as a failure: macOS keeps your changes and
uploads them once you're back online.

## Staying signed in and syncing

- CloudDrive checks each Google drive's sign-in every few minutes. If Google signs it out, the
  menu bar icon shows a warning, you get a notification, and the drive shows **Sign In…**.
- While your Google OAuth client is in **Testing**, Google ends sign-ins after 7 days. To stop
  that, in the Google console open **Audience** and click **Publish app**. For your own use you
  don't need Google's verification; you'll see an "unverified app" screen once when signing in.
- **Open at Login** (in the menu, on by default) starts CloudDrive when you log in, so drives
  keep syncing after a restart.

## Connect Google Drive

You create your own Google "OAuth client" once. It identifies *your* copy of CloudDrive to Google.
It's free, and nothing is shared with anyone.

1. Go to **https://console.cloud.google.com**, sign in, and create a project (top bar → project picker
   → **New project**, e.g. "CloudDrive").
2. **Enable the Drive API:** ☰ → **APIs & Services → Library** → search **Google Drive API** → **Enable**.
3. **Set up the consent screen:** ☰ → **Google Auth Platform** (older consoles: *OAuth consent screen*) → **Get started**.
   - App name: `CloudDrive`; support email: your address.
   - Audience: **External**.
   - Finish, then open **Audience** → **Test users** → **Add users** → add every Google account you'll connect.
   - **Data Access** → **Add or remove scopes** → add `https://www.googleapis.com/auth/drive` → **Save**.
4. **Create the client:** **Clients** → **Create client**.
   - Application type: **iOS** (yes, iOS: this type works for Mac apps with a custom redirect and has no secret).
   - Bundle ID: exactly your `APP_BUNDLE_ID` from `config.local`.
   - **Create**, then copy the **Client ID** (ends in `.apps.googleusercontent.com`).
5. Put it in `config.local`:
   ```
   GOOGLE_CLIENT_ID=1234567890-abcdefg.apps.googleusercontent.com
   ```
6. Run **CloudDrive: Build & Run**, then menu bar → **Connect Google Drive…** → sign in → **Allow**.
   "Google Drive (you@gmail.com)" appears in Finder under Locations.

**About "Google hasn't verified this app":** you'll see this warning because the app is in testing mode.
Click **Continue**; it's your own app. Only test users you added can sign in.

**About weekly sign-ins:** while the Google project is in *Testing*, Google expires sign-ins after **7 days**.
When files stop syncing, use ⋯ → **Sign in again…**. Publishing the app removes this limit, but
full-Drive access needs Google's verification, which is meant for public apps, not personal use.

### How Google Drive behaves

| In Finder | In Google Drive |
|---|---|
| Delete a file | Moved to Drive's **Trash** (recoverable for 30 days) |
| Google Docs / Sheets / Slides | Appear as read-only `.docx` / `.xlsx` / `.pptx`. Edit them on drive.google.com, or *Save As* a copy |
| Two files with the same name in one folder | The older keeps its name; the newer shows as `name (2).ext` (only in Finder: Drive keeps the real name) |
| Right-click → **Copy Link** / **Open in Browser** | The item's drive.google.com address. Google Docs open as the real, editable document |
| **Shared with me** folder | Items others shared with you. Something whose folder you can also see is shown in that folder instead |
| **Shared drives** folder | One folder per shared drive you're a member of (only shown if you're in one) |
| Files shared with you to view only | Read-only: open them, but not edit, rename or delete. Finder only offers what Google allows |
| Shared with me / Shared drives themselves | Nothing can be added directly to them, and shared items can't be moved into My Drive |
| Forms, Sites, shortcuts | Not shown yet |
| Changes made on other devices | Appear within about a minute, or right away with ⋯ → **Sync now** |

## Connect OneDrive

As with Google, you register your own copy of CloudDrive with Microsoft once. It's free.
Personal Microsoft accounts (outlook.com, hotmail.com) and work or school accounts both work.

1. Go to **https://entra.microsoft.com** and sign in. If it says you have no directory (tenant), sign
   up for a free Azure account at https://azure.microsoft.com/free first; it creates one for you.
2. **Applications → App registrations → New registration.**
   - Name: `CloudDrive`.
   - Supported account types: **Accounts in any organizational directory and personal Microsoft accounts**.
   - Leave *Redirect URI* empty for now and click **Register**.
3. Copy the **Application (client) ID** from the Overview page (it looks like `1a2b3c4d-…`).
4. **Authentication → Add a platform → Mobile and desktop applications.** Under *Custom redirect URIs*
   enter `msal<your client ID>://auth`, e.g. `msal1a2b3c4d-5e6f-…://auth`, and click **Configure**.
5. Put the ID in `config.local`:
   ```
   MICROSOFT_CLIENT_ID=1a2b3c4d-5e6f-7a8b-9c0d-1e2f3a4b5c6d
   ```
6. Run **CloudDrive: Build & Run**, then menu bar → **Connect OneDrive…** → sign in → **Accept**.

CloudDrive asks for access to your files (`Files.ReadWrite.All`), your email address to name the
drive (`User.Read`), and permission to stay signed in (`offline_access`). No client secret is used.

### How OneDrive behaves

| In Finder | In OneDrive |
|---|---|
| Delete a file | Moved to OneDrive's **Recycle bin** |
| Large files | Uploaded in 10 MB pieces, streamed from disk |
| Right-click → **Copy Link** / **Open in Browser** | The item's onedrive.com address |
| OneNote notebooks, shortcuts to shared folders ("Add to My files"), Shared with me | Not shown yet |
| Changes made on other devices | Appear within about a minute, or right away with ⋯ → **Sync now** |

## Troubleshooting

- **Drive doesn't appear:** run `./scripts/dev.sh status`. If nothing is listed, make sure the app
  is in /Applications (Build & Run does this) and the extension is enabled in System Settings.
- **Signing errors:** check `DEVELOPMENT_TEAM` and that `APP_BUNDLE_ID` is unique. A free
  (personal) team may not be allowed to use File Provider or app groups; if signing still
  fails, a paid developer account ($99/yr) is needed.
- **"Connect Google Drive…" is greyed out:** `GOOGLE_CLIENT_ID` isn't set. Fill it in `config.local` and rebuild.
- **"Connect OneDrive…" is greyed out:** `MICROSOFT_CLIENT_ID` isn't set (or isn't a valid ID). Fill it in and rebuild.
- **Microsoft says the redirect URI doesn't match (`AADSTS50011`):** the redirect under **Authentication** must be
  exactly `msal<client ID>://auth` on the *Mobile and desktop applications* platform.
- **Microsoft says the app isn't available for your account type (`AADSTS50020`, `unauthorized_client`):** the
  registration's *Supported account types* must include personal Microsoft accounts.
- **Google says `redirect_uri_mismatch` or `invalid_client`:** the OAuth client must be type **iOS** and its
  Bundle ID must equal `APP_BUNDLE_ID` exactly.
- **Google says `access_denied` / "app is being tested":** add that Google account under **Audience → Test users**.
- **Google files stopped syncing:** ⋯ → **Sign in again…** (see weekly sign-ins above). Stream Logs shows
  `unauthorized` when this is the cause.
- **Stale state after code changes:** remove the drive in the menu, quit, Build & Run, add it again.
  Last resort: `killall fileproviderd` (macOS restarts it automatically).

## Building and releasing

Releases are built by GitHub Actions on a Mac runner and published at
**https://github.com/pfn92/CloudStorage_OrvaApps/releases**. The latest one always downloads from

- https://github.com/pfn92/CloudStorage_OrvaApps/releases/latest/download/CloudDrive.dmg

Each release also has `SHA256SUMS.txt` with the file's SHA-256 checksum.

### One-time setup

1. On GitHub, open the repository → **Settings → Secrets and variables → Actions → New repository secret**,
   and add the values from your `config.local`:
   - `APP_BUNDLE_ID` and `GOOGLE_CLIENT_ID` (required)
   - `MICROSOFT_CLIENT_ID` (if you use OneDrive)
2. In the Google console, your iOS OAuth client's bundle ID must equal `APP_BUNDLE_ID`.
   For OneDrive, the redirect URI is the same as for your own builds.

### Publishing a release

1. Set the version in `project.yml`, e.g. `MARKETING_VERSION: "1.0.0"`, and commit it.
2. Tag that commit and push the tag:
   ```
   git tag v1.0.0
   git push origin v1.0.0
   ```
3. Watch it under the repository's **Actions** tab. It takes about 10 minutes: tests, build, DMG, release.
   If the tag doesn't match `MARKETING_VERSION`, it stops and says so: fix the version or the tag
   (delete a wrong tag with `git tag -d v1.0.0 && git push origin :refs/tags/v1.0.0`).

To build the DMG on your own Mac without releasing: `./scripts/build-macos.sh` (writes `dist/CloudDrive.dmg`).
`brew install create-dmg` gives the DMG a drag-to-Applications window; without it, `hdiutil` is used.

### Signing (needed before CloudDrive works on other Macs)

Until signing is set up, releases are published as **prereleases**. The `latest/download` link skips
them, so the download button never serves a build that can't run. An unsigned CloudDrive opens, but
its drives can't load: macOS only runs File Provider extensions that are signed with your Team ID.

To sign and notarize releases:

1. Join the **Apple Developer Program** (https://developer.apple.com/programs/, $99 a year).
2. In **Certificates, Identifiers & Profiles**, create:
   - a **Developer ID Application** certificate; export it from Keychain Access as a `.p12` with a password.
   - App IDs for `APP_BUNDLE_ID` and `APP_BUNDLE_ID.FileProvider`, both with the **App Groups** capability.
     CloudDrive's group is your Team ID, a dot, then `APP_BUNDLE_ID` (e.g. `ABCDE12345.com.you.clouddrive`).
   - a **Developer ID** provisioning profile for each of the two App IDs.
3. In **App Store Connect → Users and Access → Integrations → App Store Connect API**, create a key with
   the *Developer* role and download the `.p8` file (only possible once).
4. Add these repository secrets. For files, store their base64 text: `base64 -i file | pbcopy`.

   | Secret | Value |
   |---|---|
   | `DEVELOPMENT_TEAM` | Your 10-character Team ID |
   | `MACOS_CERTIFICATE_P12` | base64 of the `.p12` |
   | `MACOS_CERTIFICATE_PASSWORD` | the `.p12` password |
   | `MACOS_SIGNING_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
   | `MACOS_APP_PROFILE` | base64 of the app's `.provisionprofile` |
   | `MACOS_EXTENSION_PROFILE` | base64 of the extension's `.provisionprofile` |
   | `NOTARY_KEY_P8` | base64 of the `.p8` key |
   | `NOTARY_KEY_ID` | the key's ID |
   | `NOTARY_ISSUER_ID` | the Issuer ID shown above the keys |

The next tag you push is then signed, notarized and published as a normal (latest) release.
Nothing secret is ever written to the repository: the workflow imports the certificate into a
temporary keychain and deletes it when the job ends.

### What people see when they install

- **Signed and notarized** (the goal): open `CloudDrive.dmg`, drag CloudDrive to Applications, open it.
  macOS asks once to confirm an app downloaded from the internet.
- **Test builds (prereleases)**: macOS blocks the first open with *"CloudDrive" can't be opened*.
  Click **Done**, then **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**
  next to the CloudDrive message. (Right-click → Open no longer bypasses this on recent macOS.)
- **Windows:** there's no Windows version yet. When there is, an unsigned `CloudDrive-Setup.exe` shows
  a SmartScreen warning: click **More info → Run anyway**.

## Roadmap

1. ✅ Skeleton with simulated cloud
2. ✅ Google Drive
3. ✅ Storage limit: your own maximum local size; least-recently-used downloads removed first; Keep Downloaded
4. ✅ OneDrive (Microsoft Graph); Dropbox next
5. ✅ Conflicted copies, resumable uploads for large files, sign-in warnings, open at login
6. ✅ Sync status in the menu, Finder Copy Link / Open in Browser, Shared with me and Shared drives
