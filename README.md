# Google Drive Plugin for KOReader

Two-way sync for highlights, bookmarks, reading progress, and vocabulary across devices via Google Drive.

## Features

- **3-way merge sync** — annotations are merged intelligently, not overwritten. Edits on multiple devices are combined without data loss (same approach as [AnnotationSync](https://github.com/nicholasgasior/koreader-plugin-annotation-sync))
- **Vocabulary sync** — syncs `vocabulary_builder.sqlite3` (timestamp-based, newer wins)
- **Auto-sync** — syncs on book open by default; sync on close is opt-in
- **Browse & download** — download single files or a selection from one Drive folder
- **Per-book sync** — each book's annotations are identified by content hash, so renaming or moving files doesn't break sync

## Installation

Copy the `gdrive.koplugin` folder into your KOReader plugins directory:

```
<koreader>/plugins/gdrive.koplugin/
```

On Kindle, this is typically `/mnt/us/koreader/plugins/`. On Kobo, `/mnt/onboard/.adds/koreader/plugins/`.

## Setup

### Get a refresh token

**Already using rclone with your own Google OAuth client?** Run `rclone config file` to locate the config. Copy the `refresh_token` value from your Drive remote's `token` JSON and use the downloaded Google credentials JSON for that exact client. The plugin accepts rclone's **Desktop app** client JSON directly; no Playground step is needed. The token must have the Drive permissions you need for browsing and sync.

**Otherwise, use OAuth Playground:**

1. In [Google Cloud Console](https://console.cloud.google.com/), enable the **Google Drive API** and configure the OAuth consent screen. If the app is External and in Testing, add the Google account you will authorize under **Google Auth Platform → Audience → Test users**.
2. Create an OAuth client of type **Web application**. Under **Authorized redirect URIs**, add exactly `https://developers.google.com/oauthplayground` (no trailing slash). Download the client JSON.
3. In [OAuth 2.0 Playground](https://developers.google.com/oauthplayground/), open the gear menu, enable **Use your own OAuth credentials**, and enter that Web client's ID and secret. Set **Access type** to **Offline** and **Force prompt** to **Consent Screen**.
4. In **Step 1**, enter `https://www.googleapis.com/auth/drive` and click **Authorize APIs**. Sign in as the account that can access your Drive files. In **Step 2**, click **Exchange authorization code for tokens** and copy the **Refresh token**, not the access token.

- **`400 redirect_uri_mismatch`:** Check that the Playground is using the **Web application** client whose authorized redirect URI matches exactly. A Desktop app client from rclone is not a substitute in the Playground.
- **Token stops working after seven days:** Google expires Drive refresh tokens for External apps in **Testing** after seven days. See [Google's token expiration rules](https://developers.google.com/identity/protocols/oauth2#expiration).

### Configure KOReader

Put the default account's files in `<koreader-data>/gdrive/accounts/default/`, outside `plugins/gdrive.koplugin/`:

- `client_id.json` — the Google credentials JSON for the client that issued the refresh token.
- `refresh_token.txt` — one line containing only the refresh token, without quotes or JSON.

The plugin loads the pair automatically. After replacing a file, use **Tools → Google Drive → Settings → Reload configuration**. Use **Test connection** to verify which Google account is connected. Keep both files private; don't commit them.

**Upgrading:** Move any old credential pair from `<koreader-data>/gdrive/` or the plugin directory to `gdrive/accounts/default/`. Neither old location is searched. Replacing the plugin directory will then leave your setup untouched.

### Profiles and multiple accounts

Without a `config.json`, a fresh setup uses the `default` account and browses My Drive. To add profiles, put a file named `config.json` in `<koreader-data>/gdrive/`:

```json
{
  "profiles": {
    "Personal": {},
    "Shared books": { "folder_id": "YOUR_SHARED_FOLDER_ID" },
    "Work": { "account": "work" }
  }
}
```

Use the ID after `/folders/` in the Drive URL, not the full URL. If you have an older `browse.json`, put its `folder_id` in a profile instead. Account names use letters, digits, hyphens, or underscores. The `work` profile reads its credential pair from `gdrive/accounts/work/`; a shared folder accessible to the default account needs no new pair. Different Google accounts need distinct refresh tokens, even if they reuse the same OAuth client JSON.

After changing files, **Reload configuration**. If there's one profile and no saved selection, KOReader selects it automatically. Otherwise, use **Tools → Google Drive → Active profile** to choose. KOReader remembers your selection. Missing account files or a removed profile stop Drive actions rather than switching accounts.

Browse starts at `folder_id` when set. Sync defaults to the selected account's **My Drive → `KOReader_Sync`**. Set `"sync_in_profile_folder": true` on a profile to place `KOReader_Sync` inside its browse folder instead. This can share annotations, reading progress, and vocabulary with people who can access that folder. Profiles separate remote destinations, not the local data on the reader.

## Usage

- **Tools → Google Drive → Sync** — manually sync the current book's annotations
- **Tools → Google Drive → Sync Vocabulary** — manually sync the vocabulary database
- **Tools → Google Drive → Browse** — files and folders sort by name, with numbers in natural order (Chapter 2 before Chapter 10). Select a file and tap **Choose folder** to browse for a destination or **Edit path** to type one. **Edit path** is also available inside the folder picker and starts with the folder you're viewing. Append a folder name and confirm **Create folder** if it doesn't exist, then tap **Download**.
- **Batch downloads** — in **Browse**, tap **Select files**, tap individual files or **Select all**, then tap **Download selected** and choose one destination. The selection applies to the current folder only, not its subfolders. The dialog shows the current file number (for example **3 of 12**) and a progress bar for that file, or a byte count if its size is unknown. Existing local files are skipped. **Cancel** stops the transfer and the remaining queue without removing files already saved.
- The last successful download folder is remembered across restarts. Failed or cancelled transfers don't change the remembered folder, replace an existing file, or leave a partial one.
- **Settings → Auto-sync on open** — sync automatically when opening a book. Drive requests run in the background so you can keep reading. If you turn a page while sync is in progress, it won't jump you back to the remote position. Leaving the book or changing profiles discards pending results.
- **Settings → Auto-sync on close** — off by default. Enabling it can delay the return to the file browser while Drive responds. Use **Sync** if you want to upload annotation changes before leaving with this option off.
- **Settings → Auto-sync vocabulary** — toggle automatic vocabulary sync
- **Settings → Set Download Dir** — manually set the initial destination for the next download.

## How Sync Works

The plugin uses a 3-way merge protocol:

1. **Local** — current annotations in memory
2. **Cached** — snapshot from the last successful sync (`.sync` file)
3. **Remote** — annotations downloaded from Google Drive

On each sync, annotations from all three sources are compared. New annotations from either side are added, and conflicts (same position edited on both sides) are resolved by keeping the most recent edit. Deleted annotations (present in cache but missing from one side) are properly removed.

Annotations live in `KOReader_Sync/annotations/`, with each book identified by a partial MD5 hash of its content. Local annotation snapshots are scoped to the account and destination; the old unscoped snapshot isn't reused.

## Files

```
gdrive.koplugin/
├── _meta.lua          # Plugin metadata
├── main.lua           # Main plugin logic and UI
├── annotations.lua    # Annotation merge helpers
├── download.lua       # Background downloads and progress dialog
├── gdrive_sync.lua    # 3-way sync protocol (download/merge/upload)
├── network.lua        # Google Drive API wrapper
├── open_sync.lua      # Background book-open sync workers
├── profiles.lua       # Configuration and account credential loading
└── utils.lua          # JSON utility
```

## License

MIT
