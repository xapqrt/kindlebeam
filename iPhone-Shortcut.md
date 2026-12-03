# Kindling from an iPhone — no Mac in the loop

This document builds an **iOS Shortcut** that appears in the Share Sheet: share a
PDF or EPUB from Safari, Files, Mail, Books, anywhere, and it lands in
`/mnt/us/Books/` on the Kindle over SSH.

The Mac app is the comfortable path. This is the path for when the Mac is closed,
at home in another room, or simply not the thing in your hand.

Read the honest limits at the end before you invest the ten minutes.

---

## 0. What has to be true before you start

| Requirement | How to check |
|---|---|
| Tailscale on the iPhone, signed into the **same tailnet** as the Kindle | Tailscale app → the Kindle should be listed and green |
| KOReader running on the Kindle with its SSH server started | Kindle → KOReader → **Tools → SSH server** → it shows "running" and the port (2222) |
| Kindle awake | dropbear dies when the Kindle sleeps; a sleeping Kindle is the single most likely failure |
| An SSH key authorised on the Kindle | see step 2 |
| The file is on the iPhone as a real file | Files app, iCloud Drive downloaded (not a cloud placeholder) |

If Tailscale is not available on the Kindle, the same shortcut works on the local
Wi-Fi: use the Kindle's LAN address instead of `kindle` in step 3.

---

## 1. Make a **separate** key for the phone (do this on the Mac)

Do not copy the Mac's `kindlebeam_ed25519` private key to the iPhone. A key that
lives inside a shortcut is effectively published to anything that can edit or read
that shortcut, and you want to be able to revoke the phone without touching the Mac.

```sh
ssh-keygen -t ed25519 -N '' -f ~/.ssh/kindlebeam_iphone -C kindlebeam@iphone
cat ~/.ssh/kindlebeam_iphone.pub          # ← public half, goes on the Kindle
```

Copy the **public** line (everything on that one line) into the Kindle:
KOReader → **Tools → SSH server → authorize key** → paste → save. Or append it to
`/mnt/us/koreader/settings/SSH/authorized_keys` over SSH from the Mac:

```sh
ssh -p 2222 -i ~/.ssh/kindlebeam_ed25519 root@kindle \
  'mkdir -p /mnt/us/koreader/settings/SSH && cat >> /mnt/us/koreader/settings/SSH/authorized_keys' \
  < ~/.ssh/kindlebeam_iphone.pub
```

The key must have **no passphrase**. The Shortcuts SSH action has no field to type
one.

---

## 2. Get the private key into the Shortcut, safely

The Shortcuts action wants the key as **text** in a field. Two ways:

### A. Universal Clipboard (shortest)

1. On the Mac: `pbcopy < ~/.ssh/kindlebeam_iphone`
   (this puts the private key on the clipboard; the next step must happen within a
   minute or so, before the clipboard is overwritten).
2. On the iPhone, in the Shortcut's SSH Key field (step 3.5): long-press → **Paste**.
   Universal Clipboard needs Handoff on, both devices on the same Apple ID, and
   Bluetooth + Wi-Fi enabled.
3. Immediately on the Mac: `pbcopy < /dev/null` to clear the clipboard.

### B. AirDrop the file, then copy the text

1. Finder → `~/.ssh` (⌘⇧G, type `~/.ssh`) → AirDrop `kindlebeam_iphone` (no
   extension) to your iPhone. It arrives in **Files → Downloads**.
2. Long-press the file → **Quick Look** → select all → copy. (If Quick Look offers
   no selection, rename a copy to `kindlebeam_iphone.txt` first, open it in TextEdit
   on the Mac, and AirDrop the `.txt` instead.)
3. Paste into the Shortcut when step 3.5 asks for it.

The pasted text must start with `-----BEGIN OPENSSH PRIVATE KEY-----` and end with
`-----END OPENSSH PRIVATE KEY-----`. If the field shows anything else, the paste
was truncated — try again.

**Security notes, plainly:** the key lives inside the shortcut, in the Shortcuts
database, and — if "Sync Shortcuts" is on — in iCloud. Anyone who can unlock the
phone and open the Shortcut editor can read it. That is why it is a dedicated,
throwaway key limited to writing into `/mnt/us/Books`. To revoke it, delete its line
from `authorized_keys` on the Kindle; the Mac's key is unaffected.

---

## 3. Build the Shortcut, click by click

Open **Shortcuts** on the iPhone.

1. Tap **+** (top right) to create a new shortcut.
2. Tap the shortcut's name at the top ("New Shortcut") → rename it **Beam to Kindle**
   → **Done** if a keyboard sheet appears.
3. Tap the **ⓘ / Details** button (bottom centre, or the ⓘ at the bottom of the
   editor on iOS 17+), and set:
   * **Show in Share Sheet** → on.
   * **Share Sheet Types** → tap it, choose **Clear** (deselect everything), then
     tick **PDFs** and **EPUBs**. If "EPUBs" is not offered, tick **Files** and
     **Documents** — the shortcut still receives the file.
   * **Accept Multiple Items** → off (one book at a time keeps the SSH script simple).
   * Close the details panel.
4. In the editor, the first block is **Receive … input from Share Sheet**. It needs
   no changes.
5. Add the **Get Details of Files** action (search "Get Details"): set it to get
   **Name** from **Shortcut Input**. This becomes the remote filename.
   *Tap the action's recipient field and pick Shortcut Input; set the detail to Name.*
6. Add the **Base64 Encode** action (search "Base64"): input **Shortcut Input**,
   **Line Breaks → None**, **Mode → Encode**. (This is the action that turns the
   book into text the SSH command can carry.)
7. Add the **Run Script Over SSH** action (search "SSH", category *Scripting*):
   * **Host**: `kindle` — the Tailscale MagicDNS name. If it never resolves, use the
     Kindle's `100.x.y.z` Tailscale address here instead.
   * **Port**: `2222`
   * **User**: `root`
   * **Authentication**: **SSH Key** → paste the private key from step 2 into the
     key field.
   * **Script**: tap the Script field and build exactly this, inserting the
     **Base64 Encoded** variable where shown and the **Name** variable from step 5:

     ```sh
     base64 -d > "/mnt/us/Books/[Name]"
     echo "saved /mnt/us/Books/[Name]"
     ```

     In the field it looks like: type `base64 -d > "/mnt/us/Books/`, insert the
     **Name** variable chip, type `"` then a newline, then
     `echo "saved /mnt/us/Books/` + **Name** chip + `"`.

     The action feeds the Base64 text into the script's **standard input**, which is
     what `base64 -d` reads.

8. Add **Show Notification** (or **Quick Look**) with the **Script Output** variable,
   so you see either `saved /mnt/us/Books/…` or the SSH error, instead of silence.
   Quick Look is more useful: it shows the whole error text, and an SSH failure on
   iOS is often a wall of text.
9. Tap **Done**. The shortcut now appears in the Share Sheet under Shortcuts.

**Test it:** open Files, pick a small PDF, Share → **Beam to Kindle**. First run may
ask for permission to use the network. A successful run shows
`saved /mnt/us/Books/<name>`. On the Kindle, KOReader's file browser may need a
refresh (**File browser → Menu → Refresh**) before the book appears.

---

## 4. If it fails

| Symptom | Cause | Fix |
|---|---|---|
| `ssh: connect to host kindle port 2222: Operation timed out` | Kindle asleep, or KOReader's SSH server stopped | wake the Kindle, re-open KOReader, **Tools → SSH server** → start |
| `Could not resolve hostname kindle` | Tailscale not running on the iPhone, or MagicDNS off | open the Tailscale app, confirm the Kindle is green; or use the `100.x` address |
| `Permission denied (publickey)` | key not authorised on the Kindle | re-check step 1 — the **public** key must be in `authorized_keys` |
| `Host key verification failed` | the Kindle's host key changed (KOReader reinstall) | in the shortcut, prefix the script with `-o` options is not possible; instead run once from the Mac with `-o StrictHostKeyChecking=accept-new` to refresh the Mac's copy — the iOS action keeps its own store |
| Nothing happens, no error | "Show Notification" was left out | add it, with Script Output |
| Works for a 2 MB book, fails for a 40 MB one | iOS share-sheet runs are time-limited; large uploads get cut | send big files from the Mac instead |

Note the base64 step inflates the payload by ~33%, and an SSH action is not
resumable: a 100 MB PDF over a mobile link will usually fail. The Mac app has no
such limit because it uses `scp` directly.

---

## 5. Honest limits of this whole iPhone path

* **The Mac cannot install this shortcut for you.** iOS has no supported API to push
  a shortcut to a device; Apple's model is that the person taps **Add Shortcut**.
  Everything above has to be built or imported by hand once.
* **No importable `.shortcut` file is shipped with this repo, on purpose.** A
  `.shortcut` is a signed archive of Apple's private workflow format. It can only be
  authored reliably with Apple's own tooling, it embeds the SSH private key — which
  is specific to *your* Kindle and *your* phone — and there is no way to verify an
  iOS import from this Mac. Shipping an untested file that might silently do nothing
  would be worse than the ten-minute manual build above. (`/usr/bin/shortcuts sign`
  exists on macOS and can sign a *finished* shortcut file, but generating the
  workflow itself is not something this repo pretends to do.)
* **Tailscale must be running on the iPhone.** The Tailscale app has to stay
  installed and signed in; its VPN can be off, but the app must be able to bring the
  tunnel up. If you are on the same Wi-Fi as the Kindle and the Kindle has a LAN
  address, the shortcut works without Tailscale at all — just change **Host**.
* **The Kindle must be awake with KOReader's SSH server running.** This is the
  number one cause of failures: the Kindle sleeps aggressively, and dropbear dies
  with KOReader.
* **One file at a time, no queue, no conversion.** The Shortcut uploads as-is; it
  cannot convert PDF → EPUB (no PDFKit on iOS in Shortcuts). For conversion, use the
  Mac, or convert on the Kindle side with KOReader's own PDF viewer.
* **Shortcuts stores the key in plain text** inside the workflow (see step 2). Treat
  the phone key as revocable, not as a secret you keep forever.
* **Background limits:** a share-sheet run is short-lived. Roughly: fine under
  ~10 MB, unreliable over ~30 MB, and not the right tool for a 300 MB scan.

---

## 6. The alternative that needs no phone at all

If the Kindle and the Mac are both on Tailscale, the Mac app is strictly better:
drag the file in, or drop it in `~/Documents/KindleDrop`, and it is converted,
validated, and delivered with retry. From a script:

```sh
/Applications/KindleBeam.app/Contents/MacOS/KindleBeam \
  --convert ~/Downloads/book.pdf --mode regular --out ~/Documents/KindleDrop
```

The drop folder is watched, so that command alone is a complete "send this to the
Kindle" — no window, no clicks.
