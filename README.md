# Claire Reynolds for Congress 2026 — website archive

An archive of Claire's campaign site at `clairereynoldsforcongress.org`, captured before the full site content was replaced with a placeholder page. The site was built on [Designed to Run](https://www.designedtorun.com), a hosted campaign-site platform with no built-in export — this repo documents how to do it yourself.

**Why this exists:** once a good archive is in hand, the live Designed to Run site can be stripped down to a simple placeholder ("campaigning resumes for 2028 — stay tuned") without losing any content. When the 2028 campaign starts, the text and images here are the source of truth for rebuilding the site, so nothing has to be recreated from scratch.

The archive is **not** a restorable copy of the site. It captures text and images so the content can be reused in a future campaign site.

Three outputs are produced, all committed to git:

| Output | What it is | Size |
|---|---|---|
| `www.clairereynoldsforcongress.org/` | Local HTML copy with images | ~73 MB |
| `markdown/` | One `.md` per page, images linked | small |
| `clairereynoldsforcongress-2026.warc.gz` | Replay-capable web archive | ~38 MB |


## Adapting this for a future Designed to Run site

The scripts are written for `clairereynoldsforcongress.org`. To reuse them for a different campaign site on the same platform, change these three variables at the top of `archive.sh`:

```bash
SITE=www.clairereynoldsforcongress.org    # → new site hostname
DOMAINS=clairereynoldsforcongress.org,purecatamphetamine.github.io  # → new site's domain(s)
WARC=clairereynoldsforcongress-2026       # → new archive basename
```

`purecatamphetamine.github.io` is a Designed to Run platform dependency; keep it in `DOMAINS`. The image CDN (`run.imgix.net`) is handled separately by `localize-images.rb` and must **not** be in `DOMAINS`.

Also update the cleanup command and the gitignore to match the new `SITE` and `WARC` names.


## Requirements

- **Ruby 3.3** (rbenv works; run `ruby --version` to confirm)
- **Bundler** — `gem install bundler`
- **wget** — `brew install wget` on macOS
- **curl** and **file** — preinstalled on macOS and Linux


## Running the archive pipeline

### 0. Install Ruby dependencies

```
bundle install
```

### 1. Delete any previous output

Always start clean. Stale pages or images from an earlier run will corrupt the archive.

```
rm -rf www.clairereynoldsforcongress.org run.imgix.net image-work markdown \
  clairereynoldsforcongress-2026*.warc.gz clairereynoldsforcongress-2026*.cdx \
  sitemap-urls.txt
```

### 2. Run `archive.sh`

```
chmod +x archive.sh
./archive.sh
```

This does six things in order:

1. **Fetches the sitemap** (`/sitemap.xml`) and writes the page URLs to `sitemap-urls.txt`. The sitemap is required — Designed to Run renders its navigation in JavaScript, so a link-following crawl misses pages like `/issues-es`.

2. **Captures every sitemap page** plus its non-image assets (CSS, JS, fonts) with wget, saving files to `www.clairereynoldsforcongress.org/` and recording everything in `clairereynoldsforcongress-2026-pages.warc.gz`.

3. **Downloads images** from the imgix CDN (`run.imgix.net`) one at a time, each into its own WARC in `image-work/warc/`. `localize-images.rb` then: names each image after the first page that uses it (`issues-es-image-1.jpg`, etc.), using the real file type from `file` rather than the URL extension; deduplicates by MD5 (the same photo at two different sizes → two files; identical bytes → one); saves the largest variant with the plain name and smaller variants with a `-w<width>` suffix; copies all images to `www.clairereynoldsforcongress.org/images/`, writes `images/manifest.tsv`, and rewrites the local HTML `src=` attributes to point at them.

4. **Trims image variants** — removes the `-w<N>` and `-v<N>` srcset variants from `www/images/` (keeps only the base/largest copy per image) and strips `srcset=` and `sizes=` attributes from all HTML. Drops the images folder from ~120 MB to ~33 MB.

5. **Rebuilds the combined WARC** with only the base image per photo, rewrites HTML records to strip `srcset` and add `width=`/`height=` attributes, and brings the WARC down to ~38 MB (from ~138 MB), within GitHub's 100 MB per-file limit.

6. **Converts every HTML page to Markdown** in `markdown/`, mirroring the site folder layout (`events/foo.html` → `markdown/events/foo.md`). Image links point at the copies in `www.clairereynoldsforcongress.org/images/`; links between pages point at `.md` files.

Expect the whole run to take 15–30 minutes. wget respects `--wait=1 --random-wait` to avoid hammering the server.

### 3. Check for failed images

```
wc -l image-work/failed-urls.txt
```

Images that returned a 403 or other error are listed there. Their `src=` attributes stay pointing at the remote imgix URL in the local HTML. A handful of failures is normal. If you see a large number of failures or a specific important image is missing, the only safe path is to start fresh: delete the output directories and re-run `archive.sh` (do not re-run `localize-images.rb` in isolation — see the warning in the Known Issues section below).

### 4. Commit and tag

```
git add .
git commit -m "Add completed archive"
git tag archive-2026-12-12
```

All three outputs — HTML, markdown, and the rebuilt WARC — are under GitHub's 100 MB per-file limit and safe to push.


## Viewing the archive

### Markdown

Open any file in `markdown/` in a text editor or on GitHub. Images render if the repo is cloned locally (the markdown links to relative paths in `www.clairereynoldsforcongress.org/images/`).

### Local HTML

Open `www.clairereynoldsforcongress.org/index.html` in a browser. No web server needed; images load from the `images/` subfolder.

### WARC (full replay)

Download the [ReplayWeb.page](https://replayweb.page) desktop app and drag in `clairereynoldsforcongress-2026.warc.gz`.

ReplayWeb will show a **Pages** tab that says "No Pages are defined in this archive." This is normal for WARCs produced by wget — it does not mean the archive is empty. Click **"Try browsing by URL"** (the link in that message), type `https://www.clairereynoldsforcongress.org/` in the address bar, and the archived site loads with images.

To navigate to other pages, click the **URLs** tab (the puzzle-piece icon). It lists all captured resources; click any row with media type `text/html` to open that page.


## Known issues

- **Sitemap-only capture.** Pages not listed in the sitemap are not captured. While this shouldn't be a problem, if you have somehow snuck pages in that aren't reflected in the sitemap, you won't catch them.
- **Failed images stay remote.** If `image-work/failed-urls.txt` is non-empty, those images will not display in the local HTML copy. The WARC also lacks them, since imgix is not in `--domains`.
- **Never re-run over a good archive.** `localize-images.rb` expects freshly captured pages. Running it a second time against already-rewritten HTML will produce wrong results. Always delete old output first (step 1 above).
- **CDX covers only the pages WARC.** The `.cdx` index built by wget covers `clairereynoldsforcongress-2026-pages.warc.gz` only, not the combined WARC.


## Files

| File | Purpose |
|---|---|
| `archive.sh` | Full pipeline: sitemap → wget → images → trim → WARC → markdown |
| `localize-images.rb` | Downloads imgix images, names them, rewrites HTML |
| `trim-image-variants.rb` | Deletes `-w<N>`/`-v<N>` variant images, strips srcset from HTML |
| `rebuild-warc.rb` | Rebuilds WARC with base images only + width/height in HTML records |
| `to-markdown.rb` | Converts captured HTML pages to Markdown |
| `add-pages-index.rb` | (unused) Attempted to add a ReplayWeb pages index to the WARC |
| `make-wacz.rb` | (unused) Attempted to build a WACZ; kept for reference |
| `Gemfile` / `Gemfile.lock` | Ruby dependencies (nokogiri, reverse_markdown) |


## License

This repository uses two licenses depending on what you are reusing:

| What | License |
|---|---|
| Scripts and tooling (`*.rb`, `*.sh`, `Gemfile`) | [BSD 2-Clause](LICENSE) |
| Campaign text, photographs, and other media (`www/`, `markdown/`, WARC) | [CC BY-SA 4.0](LICENSE-CC-BY-SA) |

Some images in the archive were sourced from third-party providers (Pixabay and similar royalty-free services) and carry their own licenses. The CC BY-SA 4.0 grant does not override those. See [LICENSE-CC-BY-SA](LICENSE-CC-BY-SA) for the full notice.
