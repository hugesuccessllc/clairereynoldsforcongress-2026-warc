#!/usr/bin/env ruby
# frozen_string_literal: true
#
# rebuild-warc.rb — Rebuild the combined WARC with base images only.
#
# The original combined WARC (138 MB) includes one WARC per imgix srcset
# width variant.  This script produces a much smaller WARC (~38 MB) by:
#
#   1. Rewriting HTML response records in the pages WARC to strip srcset/sizes
#      from <img> and <source> elements, replace each src= with the base imgix
#      URL for that image, and add width=/height= from the local image files.
#   2. Combining the rewritten pages WARC with only the 85 base-image WARCs
#      (one per unique photo, largest variant), skipping all the -w<N> variants.
#
# Usage:
#   ruby rebuild-warc.rb <pages.warc.gz> <site-dir> <image-work-dir> <output.warc.gz>
#
# Prereq: run after archive.sh and trim-image-variants.rb.

require "nokogiri"
require "zlib"
require "stringio"
require "digest"
require "uri"
require "shellwords"

pages_warc     = ARGV[0] or abort "Usage: #{$0} <pages.warc.gz> <site-dir> <image-work-dir> <output.warc.gz>"
site_dir       = ARGV[1] or abort "Usage: #{$0} <pages.warc.gz> <site-dir> <image-work-dir> <output.warc.gz>"
image_work_dir = ARGV[2] or abort "Usage: #{$0} <pages.warc.gz> <site-dir> <image-work-dir> <output.warc.gz>"
output_warc    = ARGV[3] or abort "Usage: #{$0} <pages.warc.gz> <site-dir> <image-work-dir> <output.warc.gz>"

[pages_warc, site_dir, image_work_dir].each { |p| abort "#{p}: not found" unless File.exist?(p) }
abort "#{output_warc}: already exists; delete it first" if File.exist?(output_warc)

images_dir = File.join(site_dir, "images")
warc_dir   = File.join(image_work_dir, "warc")

# ── 1. Load manifest: filename → source_url (base images only after trimming) ─

manifest = {}   # filename => source_url
File.foreach(File.join(images_dir, "manifest.tsv")) do |line|
  next if line.start_with?("file")
  parts = line.chomp.split("\t")
  next unless parts.length >= 3
  manifest[parts[0]] = parts[2]
end
puts "#{manifest.size} base images in manifest"

# ── 2. Build asset-path → base-URL mapping for WARC HTML rewriting ───────────
# localize-images.rb groups imgix URLs by url.split("?").first (the asset path).
# All width variants of one photo share the same asset path, so we can map any
# variant URL we find in the WARC HTML back to its base URL.

asset_to_base = {}   # "run.imgix.net/<account>/<uuid>/photo.jpg" → base imgix URL
manifest.each_value do |base_url|
  asset_path = base_url.split("?").first.sub(%r{^https?://}, "")
  asset_to_base[asset_path] = base_url
end

def asset_path(url)
  url.to_s.split("?").first.sub(%r{^https?://}, "")
end

# ── 3. Read image dimensions with sips ───────────────────────────────────────

puts "Reading image dimensions..."
dimensions = {}   # base_url => [width, height]
manifest.each do |filename, base_url|
  img = File.join(images_dir, filename)
  next unless File.exist?(img)
  out = `sips -g pixelWidth -g pixelHeight #{Shellwords.escape(img)} 2>/dev/null`
  w = out[/pixelWidth: (\d+)/, 1]&.to_i
  h = out[/pixelHeight: (\d+)/, 1]&.to_i
  dimensions[base_url] = [w, h] if w && h
end
puts "#{dimensions.size} images with dimensions"

# ── 4. HTML rewriter (called on each HTML response body) ─────────────────────

def rewrite_html(html, asset_to_base, dimensions)
  doc = Nokogiri::HTML(html)
  doc.css("img, source").each do |el|
    el.delete("srcset")
    el.delete("sizes")
    src = el["src"].to_s
    next unless src.include?("run.imgix.net")
    base_url = asset_to_base[asset_path(src)]
    next unless base_url
    el["src"] = base_url
    if (dims = dimensions[base_url])
      el["width"]  = dims[0].to_s
      el["height"] = dims[1].to_s
    end
  end
  doc.to_html(encoding: "UTF-8")
end

# ── 5. WARC record processor ─────────────────────────────────────────────────
# Returns the (possibly rewritten) record bytes.

CRLF2 = "\r\n\r\n"

def process_record(bytes, asset_to_base, dimensions)
  sep_pos = bytes.index(CRLF2)
  return bytes unless sep_pos

  warc_headers = bytes[0, sep_pos]
  rest         = bytes[sep_pos + 4..]

  return bytes unless warc_headers.match?(/^WARC-Type: response/m)

  # rest = HTTP response + trailing \r\n\r\n (WARC block terminator)
  http = rest.end_with?(CRLF2) ? rest[0...-4] : rest

  http_sep = http.index(CRLF2)
  return bytes unless http_sep

  http_head = http[0, http_sep]
  html_body = http[http_sep + 4..]

  return bytes unless http_head.match?(/^Content-Type:.*text\/html/im)

  new_html = rewrite_html(html_body, asset_to_base, dimensions)

  new_http_head = http_head.gsub(/^Content-Length: \d+/im, "Content-Length: #{new_html.bytesize}")
  new_http      = new_http_head + CRLF2 + new_html
  new_warc_head = warc_headers.gsub(/^Content-Length: \d+/im, "Content-Length: #{new_http.bytesize}")

  new_warc_head + CRLF2 + new_http + CRLF2
end

# ── 6. Rewrite pages WARC ────────────────────────────────────────────────────
# wget writes each WARC record as its own gzip member; Ruby's GzipReader stops
# after the first member.  Decompress the whole file with gunzip, then parse
# WARC records deterministically using the Content-Length header.

puts "Rewriting pages WARC..."
rewritten_pages = "".b
records = 0
rewritten = 0

raw = IO.popen(["gunzip", "-c", pages_warc], "rb", &:read)
pos = 0
while pos < raw.bytesize
  break unless raw.byteslice(pos, 8) == "WARC/1.0"

  hdr_end = raw.index("\r\n\r\n", pos)
  break unless hdr_end

  headers = raw.byteslice(pos, hdr_end - pos)
  cl = headers[/^Content-Length: (\d+)/im, 1]&.to_i
  break unless cl

  body_start = hdr_end + 4
  body       = raw.byteslice(body_start, cl)
  pos        = body_start + cl + 4   # skip body + \r\n\r\n terminator

  record     = (headers + "\r\n\r\n" + body + "\r\n\r\n").b
  new_record = process_record(record, asset_to_base, dimensions)
  rewritten += 1 if new_record != record
  records   += 1

  buf = StringIO.new("".b)
  Zlib::GzipWriter.wrap(buf) { |w| w.write(new_record) }
  rewritten_pages << buf.string
end
puts "  #{records} records processed, #{rewritten} HTML records rewritten"

# ── 7. Collect base image WARCs ───────────────────────────────────────────────

puts "Collecting base image WARCs..."
base_warcs = []
manifest.each_value do |url|
  path = File.join(warc_dir, "#{Digest::MD5.hexdigest(url)}.warc.gz")
  if File.exist?(path)
    base_warcs << path
  else
    warn "  no WARC for #{url[0, 80]}..."
  end
end
puts "  #{base_warcs.size} base image WARCs"

# ── 8. Write combined output WARC ─────────────────────────────────────────────

puts "Writing #{output_warc}..."
File.open(output_warc, "wb") do |out|
  out.write(rewritten_pages)
  base_warcs.each { |w| out.write(File.binread(w)) }
end

size_mb = (File.size(output_warc) / 1_048_576.0).round(1)
puts "Done — #{output_warc} is #{size_mb} MB (was 138 MB)"
