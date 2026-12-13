# Savebox

A Mac app for your saved Instagram posts and your stories. Browse any saved folder straight from Instagram
without downloading it, and keep the folders you choose on your Mac: any of your collections, **Unsorted**
(posts saved in no collection), **All Posts**, your **story highlights** and your **story archive**. Savebox
downloads only what you choose, including photos, videos, reels and carousels, with captions and details,
each into a folder named after it. Nothing is downloaded until you press a Download or Sync button.

You sign in to Instagram on Instagram's own login page inside the app. Savebox never sees or stores
your password. It keeps the session cookie in its web view, the same way Safari does.

## Using it

1. Open `dist/Savebox.app`. The first time, macOS may say it can't verify the developer: right-click the app,
   choose **Open**, then confirm. You only need to do this once.
2. Click **Log In to Instagram** and sign in as you normally would. Two-factor codes, "Log in with Facebook"
   and security checks all work in that window. Facebook and Meta's Accounts Center may open a second,
   smaller window. Finish the steps there and it closes on its own.

   "Log in with Facebook" only works if the Facebook account is connected to your Instagram account
   (in Meta's Accounts Center). If Facebook approves but Instagram finds no connected account, Instagram
   quietly returns to its login page. Savebox notices this and says so at the top of the login window.
   **Use a Different Facebook Account** signs Savebox out of Facebook only, so Facebook asks which
   account to use next time. Otherwise, log in with your Instagram username and password, using
   "Forgot password?" if you have never set one.

   If your Facebook account is connected to several Instagram accounts, Instagram's own account
   picker can't appear inside an app: it checks your Facebook login using Facebook cookies on
   Instagram's page, and WebKit blocks those. Savebox shows the connected accounts itself. Pick one,
   and Instagram's own login step runs for that account, including two-factor codes.
3. Open any folder in the sidebar. **On Instagram** shows its posts straight from Instagram without
   downloading them: pictures and videos load into the window only. Click a post to see it larger, and
   **Download This Post** to keep just that one. **On this Mac** shows what is downloaded.
4. To keep whole folders, click **Choose Folders**, tick them, and click **Download**. You can also open a
   folder and click **Download This Folder**, or right-click it in the sidebar. Each folder in the sidebar
   shows how many of its posts are on the Mac out of how many Instagram holds; a green arrow marks the
   folders you keep.
5. Later, click **Sync** (⌘B) to fetch what is new in the folders you keep. A sync only looks at the newest
   saves and downloads only what isn't on the Mac yet: a post that is already downloaded is never
   downloaded again. **Refresh** (⌘R, the round arrow) reads your folders and their counts from Instagram
   again, and reloads the folder you are viewing, without downloading anything.

**Several folders at once.** While a sync is running you can ask for more: **Download This Folder** on
another folder, **Add Folders** in the toolbar, **Download This Post** on a post you are viewing, or **Try
Again** on a failed post. They join the sync that is running. The new folder is listed alongside the one in
progress and all of them download together; nothing waits for the first folder to finish. Requests to
Instagram are still paced one at a time, so adding folders does not hammer your account.

**Failed downloads.** A post that could not be downloaded is listed under **Failed to Download** in the
sidebar, with the reason, the folders it is in and when it was last tried. Posts Instagram reports gone
(deleted, or from an account that went private) are listed there too. **Try All Again**, or **Try Again**
on one post, asks Instagram for fresh links and downloads only the missing files. In a folder, a failed
post has a red frame and a **Failed** mark; the status bar shows how many failed. A sync tries a failed
post again on its own up to three times, then leaves it in the list for you to try by hand.

**Stories.** Under **Stories** in the sidebar, **Highlights** lists your story highlights and **Story
Archive** your archived stories by month. Open them to see the stories without downloading, or download
a single highlight, a month, or all of them. Highlights go into `Highlights/<name>/` and archived stories
into `Story Archive/<year-month>/`, named by when they were posted.

**Already downloaded everything into All Posts?** Choose **File ▸ Sort Downloads into Folders**. It files
every downloaded post into the folder of each collection it belongs to, and posts in no collection into
**Others**. It works offline from what Savebox has recorded, without contacting Instagram. The copies are
APFS clones, so they take no extra space.

Backups go to `~/Pictures/Savebox` unless you choose another folder in Settings (⌘,).

| Menu item | What it does |
| --- | --- |
| Sync Now (⌘B) | Downloads what is new in the folders you keep, and nothing that is already on the Mac |
| Refresh from Instagram (⌘R) | Reads the folder list and counts again. Downloads nothing. |
| Sync and Re-check Everything (⇧⌘B) | Lists the kept folders again and refills missing files. Use this after deleting files by hand. |
| Retry Failed Downloads | Tries every post under Failed to Download again |
| Stop (⌘.) | Stops at a safe point. The next sync carries on from there. |
| Choose Offline Folders… (⇧⌘O) | Chooses which folders to keep on this Mac |
| Sort Downloads into Folders | Files what is already downloaded into collection folders and Others, offline |
| Show Backup in Finder (⇧⌘R) / Open Offline Gallery (⌘G) | Opens the backup |

### What ends up on disk

```
~/Pictures/Savebox/<your username>/
├── Recipes/                    one folder per collection
├── Travel - 2026/              ("/" and ":" are replaced in folder names)
├── Unsorted/                   saved posts that are in no collection
├── All Posts/                  every downloaded post that was listed through All Posts
├── Highlights/<name>/          each story highlight you downloaded
├── Story Archive/2026-12/      archived stories, one folder per month
├── Open Gallery.html           browse everything offline in any web browser
└── Savebox Data/
    ├── posts/<id>.json         Instagram's full data for each post
    ├── library.json            Savebox's index: account and folders
    ├── index/posts-NNNN.json   the index's post records, split so a save only rewrites what changed
    └── gallery-data.js
```

- Files are named `<author>_<shortcode>.jpg`. Carousel slides add `_1`, `_2`, and so on. Each file's date is
  set to the day the post was published.
- A downloaded post appears in every folder it belongs to. It is downloaded once; the other copies are APFS
  clones, so they take no extra space. So a post in Recipes and Travel shows up in Travel too, even if you
  keep only Recipes.
- Nothing is ever deleted from your backup. Posts you unsave, and collections you delete on Instagram, stay
  in their folders. Posts that were deleted from Instagram before they were backed up show as unavailable.

### Very large accounts

Instagram allows hundreds of thousands of saved posts, and a full copy can need hundreds of gigabytes.
Savebox is built for that:

- **It never fills your disk.** It stops downloading while the backup disk has less than 10 GB free. If the
  folders you chose will not fit, it says so at the start, with an estimate based on the posts already on
  disk. To keep more than fits, quit Savebox, move the `Savebox` folder to an external drive, choose that
  folder in Settings, and update: it carries on from there.
- **It never starts over.** A long first listing that is interrupted (a closed app, a full disk, Instagram
  asking for a pause) remembers where it stopped. The next update checks the newest saves, then carries on
  from that point.
- **Unfinished downloads are retried cheaply.** Instagram's download links carry their expiry time. Links
  still valid are simply used; only expired ones are asked for again.
- **Collections need no separate listing** when All Posts is being listed: every saved post carries the
  collections it belongs to.
- **The index stays fast.** Saving it rewrites only the parts that changed: about 0.06 s at 150,000 posts.
- **Updates start at once.** The collection list read at sign-in is reused, and Savebox's hidden request
  page keeps full speed when the window is in the background.
- Six downloads run at a time by default (Settings allows 1–8).

### Going easy on your account

Savebox makes one request at a time to Instagram, with a 1.5–3 second pause between requests, about the
pace of someone scrolling. Settings has a **Gentle pace** option (4–8 seconds). If Instagram asks it to slow
down, Savebox switches to the gentle pace for the rest of the session, waits up to half an hour, and then
continues. If Instagram asks you to confirm it's you, Savebox stops and offers to open
Instagram so you can deal with it there. Run the backup again afterwards and it carries on.

Backing up your own saved posts for personal use is the intended use. Automated access may still go against
Instagram's terms, so use it at your own discretion.

Instagram changes its story requests often. Savebox reads highlights and the archive the way Instagram's
website does now, falls back to older routes, and says in the log and in a message when Instagram refuses
one, without stopping the rest of an update.

## Building

You need Xcode, or the Swift 6 toolchain, on macOS 14 or later.

```bash
Scripts/build-app.sh        # → dist/Savebox.app (release build, icon, ad-hoc signed)
swift test                  # unit tests
Tools/e2e.sh                # full end-to-end run against a local fake Instagram
```

`Tools/e2e.sh` starts `Tools/mock_instagram.py`, a local stand-in for Instagram with fake accounts, posts,
collections, expiring links, deleted posts, GraphQL and two kinds of "Log in with Facebook". It then
runs the app against the mock eight times, off screen:

1. It logs in with a password, downloads everything, and checks every folder, Unsorted, the highlights and
   the archive months included.
2. It logs in through a Facebook popup; the update must download nothing new.
3. It uses a Facebook account with no Instagram account connected; the login window must explain it.
4. It uses a Facebook account linked to three Instagram accounts and logs in through Savebox's account list.
5. It keeps only Recipes and Unsorted on the Mac; nothing else may be downloaded. It also views a folder and
   the Highlights from Instagram without downloading them.
6. One post's files are broken on the mock: the post must be on record under Failed to Download with a
   reason, and everything else in its folder must be downloaded.
7. With the files working again, it tries the failed posts again: only the missing files may be fetched,
   and no folder may be listed.
8. It asks for a second folder while the first is syncing: both must be complete after that one sync, and
   nothing else may be downloaded.

The first run also opens a downloaded video and a video streamed from the mock, which once stopped the app.

Your Instagram account is never involved. Screenshots of each screen are saved in the work folder that the
script prints at the end. `SAVEBOX_BENCHMARK=1 swift test --filter IndexBenchmark` times the index at
150,000 posts.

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
