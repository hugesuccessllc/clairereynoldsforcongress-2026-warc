#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Usage: ruby localize-images.rb SITE_DIR SITEMAP_URLS_FILE
#
# 1. Finds every run.imgix.net image URL in the captured HTML, page by page, in
#    sitemap order.
# 2. Downloads each unique URL with wget, one at a time, recording each into its
#    own small WARC (image-work/warc/). archive.sh concatenates those into the
#    final WARC.
# 3. Names each image after the FIRST page it appears on (issues-es-image-1.png),
#    using the real file type from `file`. Byte-identical files (same MD5) share
#    one name. Several widths of one image: the largest gets the plain name and
#    the others get a -w<width> suffix.
# 4. Copies the images to SITE_DIR/images/ and rewrites the HTML to use them.
#    URLs that failed to download are left pointing at the remote host.
#
# Run it on freshly captured pages. It is resumable: downloads already in
# image-work/ are not repeated.

require "pathname"
require "uri"
require "digest"
require "fileutils"
require "open3"

USAGE = "usage: #{$PROGRAM_NAME} SITE_DIR SITEMAP_URLS_FILE"
site_dir   = Pathname.new(ARGV.fetch(0) { abort USAGE }).expand_path
sitemap    = Pathname.new(ARGV.fetch(1) { abort USAGE })
work       = Pathname.new(ENV.fetch("IMAGE_WORK_DIR", "image-work")).expand_path
host       = ENV.fetch("IMAGE_HOST", "run.imgix.net")
images_dir = site_dir.join("images")
raw_dir    = work.join("raw")
warc_dir   = work.join("warc")
[images_dir, raw_dir, warc_dir].each(&:mkpath)

# Matches the URL in plain HTML, in &amp;-escaped attributes, and in the
# Next.js JSON blobs where & is written as the six characters &.
URL_RE = %r{https?://#{Regexp.escape(host)}/(?:[^"'\s<>)\\]|\\u0026)+}
normalize = ->(s) { s.gsub("\\u0026", "&").gsub("&amp;", "&") }

# --- Pages, in sitemap order -------------------------------------------------
html_files = site_dir.glob("**/*.html").reject { |p| p.to_s.start_with?("#{images_dir}/") }
ordered = []
sitemap.each_line do |line|
  path = begin
    URI(line.strip).path
  rescue URI::InvalidURIError
    next
  end
  path = path.to_s.delete_prefix("/").delete_suffix("/")
  path = "index" if path.empty?
  candidate = site_dir.join("#{path}.html")
  ordered << candidate if candidate.file? && !ordered.include?(candidate)
end
ordered += (html_files - ordered).sort

slug_of = lambda do |page|
  rel = page.relative_path_from(site_dir).to_s.delete_suffix(".html")
  rel == "index" ? "home" : rel.tr("/", "-")
end

pages = ordered.map do |page|
  text = page.binread.force_encoding("UTF-8").scrub
  [page, text, text.scan(URL_RE).map(&normalize).uniq]
end

all_urls = pages.flat_map { |_, _, urls| urls }.uniq
puts "#{all_urls.size} unique image URLs across #{pages.size} pages"

# --- Download, one wget per URL, one tiny WARC per URL -----------------------
raw_for  = ->(url) { raw_dir.join(Digest::MD5.hexdigest(url)) }
warc_for = ->(url) { warc_dir.join("#{Digest::MD5.hexdigest(url)}.warc.gz") }
failed = []
all_urls.each_with_index do |url, i|
  raw = raw_for.(url)
  next if raw.file? && raw.size.positive? && warc_for.(url).file?

  ok = system("wget", "-q", "--tries=2", "--timeout=30", "-O", raw.to_s,
              "--warc-file=#{warc_dir.join(Digest::MD5.hexdigest(url))}", url)
  unless ok
    raw.delete if raw.exist?
    warc_for.(url).delete if warc_for.(url).exist?
    failed << url
    warn "FAILED #{url}"
  end
  puts "  downloaded #{i + 1}/#{all_urls.size}" if ((i + 1) % 25).zero?
  sleep 0.3
end
work.join("failed-urls.txt").write(failed.join("\n") + (failed.empty? ? "" : "\n"))

# --- Name images after the first page that uses them -------------------------
EXT = {
  "image/png" => "png", "image/jpeg" => "jpg", "image/webp" => "webp",
  "image/gif" => "gif", "image/svg+xml" => "svg", "image/avif" => "avif"
}.freeze
asset_of = ->(url) { url.split("?").first }
width_of = ->(url) { url[/[?&]w=(\d+)/, 1].to_i }

assets = {} # asset path => { slug:, urls: [] }, in first-seen order
pages.each do |page, _, urls|
  urls.each do |url|
    entry = (assets[asset_of.(url)] ||= { slug: slug_of.(page), urls: [] })
    entry[:urls] << url
  end
end

used = images_dir.children.map { |c| c.basename.to_s }
counters = Hash.new(0)
name_by_md5 = {}
name_by_url = {}
manifest = []

assets.each_value do |info|
  asset_no = nil
  variants = info[:urls].select { |u| raw_for.(u).file? }
                        .each_with_index.sort_by { |u, i| [-width_of.(u), i] }.map(&:first)
  variants.each_with_index do |url, vi|
    md5 = Digest::MD5.file(raw_for.(url)).hexdigest
    if (existing = name_by_md5[md5])
      name_by_url[url] = existing
      next
    end

    mime, = Open3.capture2("file", "--mime-type", "-b", raw_for.(url).to_s)
    ext = EXT.fetch(mime.strip, "bin")
    asset_no ||= (counters[info[:slug]] += 1)
    w = width_of.(url)
    suffix = vi.zero? ? "" : (w.positive? ? "-w#{w}" : "-v#{vi + 1}")
    name = "#{info[:slug]}-image-#{asset_no}#{suffix}.#{ext}"
    name = "#{info[:slug]}-image-#{asset_no}#{suffix}-v#{vi + 1}.#{ext}" if used.include?(name)

    FileUtils.cp(raw_for.(url), images_dir.join(name))
    used << name
    name_by_md5[md5] = name
    name_by_url[url] = name
    manifest << [name, info[:slug], url]
  end
end
images_dir.join("manifest.tsv").write(
  "file\tfirst_page\tsource_url\n" + manifest.map { |row| row.join("\t") }.join("\n") + "\n"
)

# --- Rewrite the HTML --------------------------------------------------------
pages.each do |page, text, _|
  count = 0
  rewritten = text.gsub(URL_RE) do |match|
    name = name_by_url[normalize.(match)]
    next match unless name

    count += 1
    images_dir.join(name).relative_path_from(page.dirname).to_s
  end
  next if count.zero?

  page.binwrite(rewritten)
  puts "#{page.relative_path_from(site_dir)}: #{count} image references localized"
end

puts "#{name_by_url.size} URLs -> #{manifest.size} image files in #{images_dir}"
puts "#{failed.size} downloads failed (see #{work.join('failed-urls.txt')})" unless failed.empty?
