#!/bin/bash
#
# selftest.sh — end-to-end check of the PDF → EPUB converter and the EPUB validator.
# Generates a sample PDF (no external dependencies), converts it in every mode, and
# asserts on the resulting archives. Exits non-zero if anything fails.
#
#   Scripts/selftest.sh
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BIN="$ROOT/.build/release/KindleBeam"
WORK="${TMPDIR:-/tmp}/kindlebeam-selftest"
UNZIP=/usr/bin/unzip
XMLLINT=/usr/bin/xmllint
SIPS=/usr/bin/sips
PASS=0
FAIL=0
FAILED_NAMES=()
LAST_LOG=/tmp/kb-check.out

green() { printf '\033[32m%s\033[0m' "$1"; }
red()   { printf '\033[31m%s\033[0m' "$1"; }

check() {
  local name="$1"; shift
  if "$@" >"$LAST_LOG" 2>&1; then
    PASS=$((PASS + 1)); printf '  %s %s\n' "$(green PASS)" "$name"
  else
    FAIL=$((FAIL + 1)); FAILED_NAMES+=("$name")
    printf '  %s %s\n' "$(red FAIL)" "$name"
    sed 's/^/       /' "$LAST_LOG" | head -6
  fi
}

check_inverse() {
  local name="$1"; shift
  if "$@" >"$LAST_LOG" 2>&1; then
    FAIL=$((FAIL + 1)); FAILED_NAMES+=("$name")
    printf '  %s %s\n' "$(red FAIL)" "$name"
    sed 's/^/       /' "$LAST_LOG" | head -6
  else
    PASS=$((PASS + 1)); printf '  %s %s\n' "$(green PASS)" "$name"
  fi
}

# ---- EPUB helpers -----------------------------------------------------------

epub_ok()          { "$UNZIP" -t "$1" | tail -2 | grep -q 'No errors detected'; }
first_entry_is()   { [ "$("$UNZIP" -Z1 "$1" | head -1)" = "$2" ]; }
# These read the whole stream before matching. Piping straight into `grep -q`
# makes unzip die of SIGPIPE whenever the match lands early, and `set -o
# pipefail` then reports a failure for a check that actually passed.
mimetype_stored()  {
  local raw; raw="$("$UNZIP" -Z -v "$1" mimetype 2>/dev/null)" || return 1
  [[ "$raw" =~ compression\ method:[[:space:]]*none ]]
}
mimetype_value()   { [ "$("$UNZIP" -p "$1" mimetype)" = "application/epub+zip" ]; }
epub_has()         {
  local data; data="$("$UNZIP" -p "$1" "$2" 2>/dev/null)" || return 1
  [[ "$data" == *"$3"* ]]
}
epub_lacks()       {
  local data; data="$("$UNZIP" -p "$1" "$2" 2>/dev/null)" || return 1
  [[ "$data" != *"$3"* ]]
}
epub_text_has()    {
  local data; data="$("$UNZIP" -p "$1" 'OEBPS/text/*.xhtml' 2>/dev/null)" || return 1
  [[ "$data" == *"$2"* ]]
}
epub_text_lacks()  {
  local data; data="$("$UNZIP" -p "$1" 'OEBPS/text/*.xhtml' 2>/dev/null)" || return 1
  [[ "$data" != *"$2"* ]]
}
epub_h1_count()    { "$UNZIP" -p "$1" 'OEBPS/text/*.xhtml' 2>/dev/null | grep -c '<h1>'; }
epub_wellformed()  {
  local tmp; tmp="$(mktemp -t kbxml)"
  "$UNZIP" -p "$1" "$2" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  "$XMLLINT" --noout "$tmp" 2>/dev/null; local rc=$?
  rm -f "$tmp"; return $rc
}
image_width() {
  local dir="$WORK/px-$RANDOM"
  rm -rf "$dir"; mkdir -p "$dir"
  "$UNZIP" -q -o "$1" "$2" -d "$dir" || return 1
  local file; file="$(find "$dir" -name "$(basename "$2")" | head -1)"
  [ -n "$file" ] || return 1
  "$SIPS" -g pixelWidth "$file" | awk -F': ' '/pixelWidth/ {print $2}'
}

echo "==> build"
if ! swift build -c release --product KindleBeam >/tmp/kb-build.log 2>&1; then
  echo "build failed:"; tail -20 /tmp/kb-build.log; exit 1
fi
[ -x "$BIN" ] || { echo "no binary at $BIN"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK/out"

echo "==> sample PDF"
swift Scripts/make-sample-pdf.swift "$WORK/kindlebeam-sample.pdf" || exit 1
cp "$WORK/kindlebeam-sample.pdf" "$WORK/Ärgerliche Größe 日本語 sample.pdf"

echo
echo "==> EPUB metadata"

metadata_field() {
  "$BIN" --describe-metadata "$1" 2>/dev/null | sed -n "s/^$2: //p"
}
sample_with_name() {
  cp "$WORK/kindlebeam-sample.pdf" "$WORK/$1"
}

# Filename-only cleanup: the sample PDF carries no /Title, so the filename is the
# only source of truth for these.
sample_with_name "the_maze_runner_-_full_novel_pdf.pdf"
sample_with_name "Microsoft Word - Foundation's Edge - Isaac Asimov_75d6f6b6-bb3a-4712-9560-0c74db35aa29.pdf"
sample_with_name "Madhushala ( PDFDrive ).pdf"
sample_with_name "Book01-Asimov’s New Guide to Science-cdeKey_1B896FA7DC0D4D50B29126127431368C.pdf"
sample_with_name "the-tragedy-of-the-commons-pdf.pdf"

check "filename title: underscores + 'full novel pdf'" \
  test "$(metadata_field "$WORK/the_maze_runner_-_full_novel_pdf.pdf" title)" = "The Maze Runner"
check "filename title: Word prefix + author + UUID" \
  test "$(metadata_field "$WORK/Microsoft Word - Foundation's Edge - Isaac Asimov_75d6f6b6-bb3a-4712-9560-0c74db35aa29.pdf" title)" = "Foundation's Edge"
check "filename title: '( PDFDrive )' suffix" \
  test "$(metadata_field "$WORK/Madhushala ( PDFDrive ).pdf" title)" = "Madhushala"
check "filename title: book prefix + hash + cdeKey" \
  test "$(metadata_field "$WORK/Book01-Asimov’s New Guide to Science-cdeKey_1B896FA7DC0D4D50B29126127431368C.pdf" title)" = "Asimov’s New Guide to Science"
check "filename title: hyphen slug" \
  test "$(metadata_field "$WORK/the-tragedy-of-the-commons-pdf.pdf" title)" = "The Tragedy of the Commons"

# A PDF that really does carry /Title and /Author.
swift Scripts/make-sample-pdf.swift "$WORK/kb-meta.pdf" \
  --title "Foundation's Edge" --author "Isaac Asimov" || exit 1
cp "$WORK/kb-meta.pdf" "$WORK/ugly_download_name_91af.pdf"
check "PDF /Title beats filename" \
  test "$(metadata_field "$WORK/ugly_download_name_91af.pdf" title)" = "Foundation's Edge"
check "PDF /Author is used" \
  test "$(metadata_field "$WORK/ugly_download_name_91af.pdf" author)" = "Isaac Asimov"
check "language detected from text" \
  test "$(metadata_field "$WORK/ugly_download_name_91af.pdf" language)" = "en"

# Junk /Title ("Microsoft Word - untitled.docx") must fall back to the filename.
swift Scripts/make-sample-pdf.swift "$WORK/kb-junk-meta.pdf" \
  --title "Microsoft Word - untitled.docx" || exit 1
cp "$WORK/kb-junk-meta.pdf" "$WORK/clean-file-name.pdf"
check "junk /Title falls back to filename" \
  test "$(metadata_field "$WORK/clean-file-name.pdf" title)" = "Clean File Name"

# End to end: the OPF that KOReader/Kindle actually read.
"$BIN" --convert "$WORK/the_maze_runner_-_full_novel_pdf.pdf" --mode regular --out "$WORK/out" \
  >"$WORK/metadata.log" 2>&1
check "metadata conversion exits 0" test $? -eq 0
MAZE="$WORK/out/the_maze_runner_-_full_novel_pdf.epub"
check "OPF title cleaned from filename" \
  epub_has "$MAZE" OEBPS/content.opf '<dc:title>The Maze Runner</dc:title>'
check "no dc:creator without PDF author" \
  epub_lacks "$MAZE" OEBPS/content.opf '<dc:creator'
check "no 'KindleBeam' author placeholder" \
  epub_lacks "$MAZE" OEBPS/content.opf '<dc:creator>KindleBeam'
check "dc:language is set" \
  epub_has "$MAZE" OEBPS/content.opf '<dc:language>en</dc:language>'
check "dc:identifier is a urn:uuid" \
  epub_has "$MAZE" OEBPS/content.opf '<dc:identifier id="bookid">urn:uuid:'
check "metadata OPF well-formed" epub_wellformed "$MAZE" OEBPS/content.opf

cp "$WORK/kb-meta.pdf" "$WORK/out/author-book.pdf"
"$BIN" --convert "$WORK/out/author-book.pdf" --mode regular --out "$WORK/out" \
  >"$WORK/metadata-author.log" 2>&1
AUTHORED="$WORK/out/author-book.epub"
check "PDF title written to OPF" \
  epub_has "$AUTHORED" OEBPS/content.opf '>Foundation&apos;s Edge</dc:title>'
check "PDF author written to dc:creator" \
  epub_has "$AUTHORED" OEBPS/content.opf '<dc:creator>Isaac Asimov</dc:creator>'
check "authored OPF well-formed" epub_wellformed "$AUTHORED" OEBPS/content.opf

echo
echo "==> regular (reflowable) mode"
"$BIN" --convert "$WORK/Ärgerliche Größe 日本語 sample.pdf" --mode regular --out "$WORK/out" \
  >"$WORK/regular.log" 2>&1
check "converter exits 0" test $? -eq 0
sed 's/^/       /' "$WORK/regular.log"

REG="$WORK/out/Ärgerliche Größe 日本語 sample.epub"
check "EPUB created with unicode filename" test -f "$REG"
check "unzip -t passes"                   epub_ok "$REG"
check "mimetype is first entry"           first_entry_is "$REG" mimetype
check "mimetype stored uncompressed"      mimetype_stored "$REG"
check "mimetype content is correct"       mimetype_value "$REG"
check "container.xml references rootfile" epub_has "$REG" META-INF/container.xml rootfile
check "OPF is EPUB 3"                     epub_has "$REG" OEBPS/content.opf 'version="3.0"'
check "OPF has dc:title + spine"          epub_has "$REG" OEBPS/content.opf '<spine'
check "OPF declares dcterms:modified"     epub_has "$REG" OEBPS/content.opf 'dcterms:modified'
check "nav.xhtml has epub:type=toc"       epub_has "$REG" OEBPS/nav.xhtml 'epub:type="toc"'
check "container.xml well-formed"         epub_wellformed "$REG" META-INF/container.xml
check "content.opf well-formed"           epub_wellformed "$REG" OEBPS/content.opf
check "chapter XHTML well-formed"         epub_wellformed "$REG" OEBPS/text/chap001.xhtml
check "paragraph text survives"           epub_text_has "$REG" 'separation of instruction from execution'
check "headings kept as h1"               epub_text_has "$REG" '<h1>The Brass and the Card</h1>'
check "multiple chapters produced"        test "$(epub_h1_count "$REG")" -ge 2
check_inverse "running header stripped"   epub_text_has "$REG" 'THE ANALYTIC ENGINE'
check_inverse "bare page numbers stripped" epub_text_has "$REG" '<p>2</p>'
check "bullet text preserved"             epub_text_has "$REG" 'Logarithms of every integer'

echo
echo "==> technical (fixed-layout) mode"
"$BIN" --convert "$WORK/kindlebeam-sample.pdf" --mode technical --out "$WORK/out" \
  >"$WORK/technical.log" 2>&1
check "converter exits 0" test $? -eq 0
sed 's/^/       /' "$WORK/technical.log"

TECH="$WORK/out/kindlebeam-sample.epub"
check "technical EPUB exists"             test -f "$TECH"
check "unzip -t passes"                   epub_ok "$TECH"
check "mimetype first + stored"           first_entry_is "$TECH" mimetype
check "mimetype content is correct"       mimetype_value "$TECH"
check "pre-paginated layout declared"     epub_has "$TECH" OEBPS/content.opf 'pre-paginated'
check "rendition prefix declared"         epub_has "$TECH" OEBPS/content.opf 'prefix="rendition:'
check "four page documents"               test "$("$UNZIP" -Z1 "$TECH" | grep -c 'OEBPS/pages/page.*xhtml')" -eq 4
check "four page images"                  test "$("$UNZIP" -Z1 "$TECH" | grep -c 'OEBPS/images/page.*png')" -eq 4
check "page image is ~1264px wide"        test "$(image_width "$TECH" OEBPS/images/page-0001.png)" -ge 1200
check "viewport matches image size"       epub_has "$TECH" OEBPS/pages/page0001.xhtml 'content="width=1264'
check "page XHTML well-formed"            epub_wellformed "$TECH" OEBPS/pages/page0001.xhtml
check "OPF well-formed"                   epub_wellformed "$TECH" OEBPS/content.opf

echo
echo "==> keep-PDF mode"
cp "$WORK/kindlebeam-sample.pdf" "$WORK/out/keep-me.pdf"
"$BIN" --convert "$WORK/out/keep-me.pdf" --mode keep --out "$WORK/out" >"$WORK/keep.log" 2>&1
check "keep mode succeeds"                test $? -eq 0
check "PDF delivered byte-identical"      cmp -s "$WORK/kindlebeam-sample.pdf" "$WORK/out/keep-me.pdf"

echo
echo "==> EPUB passthrough"
cp "$REG" "$WORK/out/passthrough.epub"
check "copied EPUB stays a valid zip"     epub_ok "$WORK/out/passthrough.epub"

echo
echo "==> CLI error handling"
"$BIN" --convert "$WORK/does-not-exist.pdf" --mode regular >/dev/null 2>&1
check "missing input exits 2"             test $? -eq 2
"$BIN" --convert "$WORK/kindlebeam-sample.pdf" --mode nonsense >/dev/null 2>&1
check "unknown mode exits 2"              test $? -eq 2

echo
echo "==> app bundle"
if Scripts/build.sh >/tmp/kb-bundle.log 2>&1; then
  APP="$ROOT/.build/KindleBeam.app"
  check "build.sh assembles the bundle"   test -d "$APP"
  check "Info.plist is valid"             plutil -lint "$APP/Contents/Info.plist"
  check "bundle signature verifies"       codesign --verify --strict "$APP"
  check "bundle launches as CLI"          test "$("$APP/Contents/MacOS/KindleBeam" --version)" = "KindleBeam 1.0"
else
  FAIL=$((FAIL + 1)); FAILED_NAMES+=("build.sh")
  printf '  %s build.sh\n' "$(red FAIL)"
  tail -10 /tmp/kb-bundle.log | sed 's/^/       /'
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "$(green "ALL $PASS CHECKS PASSED")"
  echo "artifacts in $WORK"
  exit 0
else
  echo "$(red "$FAIL FAILED") · $PASS passed"
  printf '  failed: %s\n' "${FAILED_NAMES[*]}"
  exit 1
fi
