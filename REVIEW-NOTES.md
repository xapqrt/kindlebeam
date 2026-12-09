# Review notes (static audit, no Swift toolchain available)

Full read of every source file and script was done on a Linux box; nothing here
was compiled or run. Before publishing, on a Mac (macOS 14+, CommandLineTools):

1. `Scripts/build.sh` — expect a clean build and bundle assembly.
2. `Scripts/selftest.sh` — expect all 61 checks to pass.
3. `KindleBeam --convert` against a real PDF, then check the delivered file on
   the Kindle.

## Local commits to verify (not yet pushed)

* `a43a8c3` DropWatcher.rescan: `known = currentPaths` replaces intersect+union,
  so deleted paths leave the watch set.
* `9f5cb71` Shipper.send: scp now targets the ASCII temp name (`remoteTarget:
  tempPath`), so the remote `mv` guard actually fires for unicode/space names.
* `9b992e1` PayloadSync per-file scp: same temp-name fix on the payload path.
* `a91f631` README: dropped the hardcoded personal SSH path.

Verify the unicode-filename upload path end to end on the Kindle: a file with
spaces/unicode should arrive under its real name, not the temp name.

## Static findings, cosmetic only (left as-is)

* `Converter.swift`: one `try!` on a constant regex pattern; heading-level
  logic gives pattern-matched non-large headings level 1.
* `SettingsView.swift`: SSH-key footer text hardcodes the configured path instead
  of interpolating it.
* `AppModel.swift`: `friendlySendError` is an identity function; init calls
  `Paths.ensureDirectories()` twice (harmless).
* `ContentView.swift`: dead `folderModeFallback`; first thumbnail generated
  synchronously in body (cheap at 60x80).
* `make-sample-pdf.swift`: dead `baseline` variable.
