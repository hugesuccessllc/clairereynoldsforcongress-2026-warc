#!/usr/bin/env bash
# archive.sh - Full pipeline: sitemap → pages → images → trim variants →
#              rebuild WARC (base images only, with sizing) → Markdown.
set -euo pipefail
shopt -s nullglob

SITE=www.clairereynoldsforcongress.org
# Hosts wget may fetch page assets from. The image CDN (run.imgix.net) is
# deliberately NOT listed: localize-images.rb handles those images itself.
DOMAINS=clairereynoldsforcongress.org,purecatamphetamine.github.io
WARC=clairereynoldsforcongress-2026

# 1. Get the list of URLs from the sitemap
curl -s "https://$SITE/sitemap.xml" \
  | grep -o '<loc>[^<]*</loc>' \
  | sed 's/<[^>]*>//g' > sitemap-urls.txt
echo "Sitemap lists $(grep -c . sitemap-urls.txt) URLs"

# 2. Capture every sitemap URL plus the non-image-CDN assets each page needs.
#    wget exits with 8 if any URL returned an error; that's not fatal here.
wget -i sitemap-urls.txt \
  --page-requisites --convert-links --adjust-extension --restrict-file-names=windows \
  --no-parent --wait=1 --random-wait \
  --span-hosts --domains="$DOMAINS" \
  --warc-file="$WARC-pages" --warc-cdx \
  || [ $? -eq 8 ]

# 3. Download the CDN images (each into its own small WARC under image-work/warc),
#    name them after the first page that uses them, and point the local HTML at them.
ruby localize-images.rb "$SITE" sitemap-urls.txt

# 4. Remove srcset width/version image variants from www/ (keeps only the base
#    copy of each image; strips srcset=/sizes= from HTML so browsers don't request
#    the missing variants). Drops images/ from ~120 MB to ~33 MB.
ruby trim-image-variants.rb "$SITE"

# 5. Rebuild the combined WARC with base images only, with width/height attrs on
#    <img> tags so layout is correct without srcset. Drops WARC from ~138 MB to
#    ~38 MB, within GitHub's 100 MB per-file limit.
bundle exec ruby rebuild-warc.rb \
  "$WARC-pages.warc.gz" "$SITE" image-work "$WARC.warc.gz"

# 6. Convert every HTML page to Markdown in markdown/ (after images are localized
#    and variants trimmed, so the Markdown links to the base images only).
bundle exec ruby to-markdown.rb "$SITE" markdown
