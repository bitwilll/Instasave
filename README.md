# Savebox

A Mac app that backs up your saved Instagram posts to a folder on your Mac. It downloads **All Posts** and
**every saved collection**, including photos, videos, reels and carousels, together with captions and post
details. Each collection becomes its own folder.

You sign in to Instagram on Instagram's own login page inside the app. Savebox never sees or stores
your password. It keeps the session cookie in its web view, the same way Safari does.

## Using it

1. Open `dist/Savebox.app`. The first time, macOS may say it can't verify the developer: right-click the app,
   choose **Open**, then confirm. You only need to do this once.
2. Click **Log In to Instagram** and sign in as you normally would. Two-factor codes, "Log in with Facebook"
   and security checks all work in that window. Facebook and Meta's Accounts Center may open a second,
   smaller window. Finish the steps there and it closes on its own.
3. Click **Back Up Now** (⌘B). The first backup lists everything you've saved and downloads it. After that,
   each backup only looks at the newest saves and fetches what's new.

Backups go to `~/Pictures/Savebox` unless you choose another folder in Settings (⌘,).

| Menu item | What it does |
| --- | --- |
| Back Up Now (⌘B) | Downloads anything new |
| Back Up and Re-check Everything (⇧⌘B) | Lists every post again and refills missing files. Use this after deleting files by hand. |
| Stop Backup (⌘.) | Stops at a safe point. The next backup carries on from there. |
| Show Backup in Finder (⇧⌘R) / Open Offline Gallery (⌘G) | Opens the backup |

### What ends up on disk

```
~/Pictures/Savebox/<your username>/
├── All Posts/                  every saved post
├── Recipes/                    one folder per collection
├── Travel - 2026/              ("/" and ":" are replaced in folder names)
├── Open Gallery.html           browse everything offline in any web browser
└── Savebox Data/
    ├── posts/<id>.json         Instagram's full data for each post
    ├── library.json            Savebox's index
    └── gallery-data.js
```

- Files are named `<author>_<shortcode>.jpg`. Carousel slides add `_1`, `_2`, and so on. Each file's date is
  set to the day the post was published.
- A post saved in several collections is downloaded once, then copied into each collection folder. The copies
  use APFS clones, so they take no extra space.
- Nothing is ever deleted from your backup. Posts you unsave, and collections you delete on Instagram, stay
  in their folders. Posts that were deleted from Instagram before they were backed up show as unavailable.

### Going easy on your account

Savebox makes one request at a time to Instagram, with a 3–6 second pause between requests. Settings has a
**Gentle pace** option that doubles those pauses. If Instagram asks it to slow down, it waits up to
half an hour and then continues. If Instagram asks you to confirm it's you, Savebox stops and offers to open
Instagram so you can deal with it there. Run the backup again afterwards and it carries on.

Backing up your own saved posts for personal use is the intended use. Automated access may still go against
Instagram's terms, so use it at your own discretion.

## Building

You need Xcode, or the Swift 6 toolchain, on macOS 14 or later.

```bash
Scripts/build-app.sh        # → dist/Savebox.app (release build, icon, ad-hoc signed)
swift test                  # unit tests
Tools/e2e.sh                # full end-to-end run against a local fake Instagram
```

`Tools/e2e.sh` starts `Tools/mock_instagram.py`, a local stand-in for Instagram with fake accounts, posts,
collections, expiring links, deleted posts, GraphQL and a popup-based "Log in with Facebook". It then
runs the app against the mock twice, off screen: the first time it logs in with a password, the second
time through the Facebook popup. It checks every file after each run. Your Instagram account is never involved. Screenshots of each screen are saved
in the work folder that the script prints at the end.

The app is signed ad hoc, which is enough to run it on the Mac that built it. To give it to someone else,
sign it with a Developer ID and notarize it.

## How it works

- `Sources/SaveboxCore`: the Instagram client (`InstagramAPI`), the post parser, the library on disk
  (`LibraryStore`), the downloader and the backup engine. It uses only Foundation and has unit tests.
- `Sources/Savebox`: the app itself, built with AppKit, SwiftUI and WebKit. Requests go through a hidden web
  view that is signed in to instagram.com, so they carry the same cookies and headers as the website.
- Collections are listed through the same GraphQL query the Instagram website uses. If that query stops
  working, Savebox falls back to older routes. As a last resort it finds collections from the
  collection labels on each saved post, so you still get every collection's folder.
- Media links from Instagram expire after a day or two. When one has expired, Savebox fetches a fresh link
  for that post and tries again.

Logs are written to `~/Library/Logs/Savebox/savebox.log`, and you can view them under **Window ▸ Activity** (⌥⌘L).
If a login ends back on Instagram's login page, the log shows each page the login passed through and what
Instagram answered at each step. It records addresses without their query values, and yes/no answers
without tokens, so it is safe to share.
