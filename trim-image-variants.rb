#!/usr/bin/env ruby
# trim-image-variants.rb - Remove srcset/sizes from HTML and delete variant images.
#
# localize-images.rb saved every imgix srcset width as a separate file
# (e.g. issues-es-image-1-w640.jpg, -w828.jpg, …) plus version variants
# (-v36.jpg).  For a static local archive we only need the largest copy
# (the plain name: issues-es-image-1.jpg).  This script:
#
#   1. Identifies "orphaned" variant groups where the base URL failed (403 at
#      download time), so no plain-name base file exists.  Promotes the largest
#      variant to the base name and rewrites remote imgix src= URLs to it.
#   2. Strips srcset= and sizes= from every <img> and <source> in every HTML file.
#      src= already points at the base image, so browsers render it.
#   3. Rewrites src= values that contain a -v<N> suffix to the base name.
#   4. Deletes the remaining variant image files.
#   5. Updates images/manifest.tsv: renames promoted variant rows, removes the rest.
#
# Usage:
#   ruby trim-image-variants.rb <site-dir>
#
# Dry-run (no changes):
#   ruby trim-image-variants.rb <site-dir> --dry-run

require 'nokogiri'
require 'fileutils'

site_dir = ARGV[0] or abort "Usage: #{$0} <site-dir> [--dry-run]"
dry_run  = ARGV.include?('--dry-run')

abort "#{site_dir}: not a directory" unless File.directory?(site_dir)

images_dir    = File.join(site_dir, 'images')
manifest_path = File.join(images_dir, 'manifest.tsv')

puts dry_run ? "DRY RUN — no files will be changed" : "Trimming variants in #{site_dir}"

VARIANT_RE = /(-w\d+|-v\d+)(\.[a-z]+)$/i

def base_name(filename)
  filename.sub(VARIANT_RE, '\2')
end

def variant?(filename)
  File.basename(filename) =~ VARIANT_RE
end

# ── Phase 0: identify orphaned variant groups and build promotion map ────────
#
# An orphaned group is a set of -w<N>/-v<N> variants whose base file (plain
# name, no suffix) was never created because the unsigned base URL returned
# 403.  We promote the largest variant to the base name so that:
#   • the local HTML copy has a file to load, and
#   • rebuild-warc.rb can include it in the WARC.
#
# We also need to rewrite the remote imgix src= attribute in the HTML back to
# the new local path.  We find the matching src= by comparing the URL path
# (before '?') extracted from the manifest against the src= value in the HTML.

manifest_rows = []
if File.exist?(manifest_path)
  File.readlines(manifest_path, encoding: 'utf-8').each do |line|
    cols = line.chomp.split("\t")
    next if cols[0] == 'file'
    manifest_rows << { file: cols[0], page: cols[1], url: cols[2] }
  end
end

# variant local filename → source URL (from manifest)
variant_to_url = manifest_rows.each_with_object({}) do |r, h|
  h[r[:file]] = r[:url] if r[:url] && variant?(r[:file])
end

all_variant_basenames = Dir.glob(File.join(images_dir, '*'))
  .select { |f| File.file?(f) && variant?(f) }
  .map    { |f| File.basename(f) }

# Group variant filenames by their would-be base name
grouped = all_variant_basenames.group_by { |f| base_name(f) }

# promotions: base_filename => { from: variant_filename, remote_url_path: String|nil }
promotions = {}

grouped.each do |base_filename, variant_files|
  base_path = File.join(images_dir, base_filename)
  next if File.exist?(base_path)

  # Sort ascending: prefer -w<N> (larger N = bigger image); -v<N> treated as smaller
  sorted = variant_files.sort_by do |f|
    if f =~ /-w(\d+)\.[a-z]+$/i
      [1, $1.to_i]
    elsif f =~ /-v(\d+)\.[a-z]+$/i
      [0, $1.to_i]
    else
      [-1, 0]
    end
  end

  largest        = sorted.last
  url            = variant_to_url[largest]
  remote_url_path = url ? url.split('?').first : nil

  promotions[base_filename] = { from: largest, remote_url_path: remote_url_path }
end

if promotions.any?
  puts "\nOrphaned variant groups (no base file) — will promote largest variant:"
  promotions.each do |base, promo|
    puts "  #{promo[:from]} → #{base}"
    puts "    (remote src: #{promo[:remote_url_path]})" if promo[:remote_url_path]
  end
else
  puts "\nNo orphaned variant groups found."
end

# ── Phase 1: rewrite HTML files ──────────────────────────────────────────────

html_files = Dir.glob(File.join(site_dir, '**', '*.html'))
puts "\nHTML files to process: #{html_files.length}"

# Build a map: remote URL path (before '?') → local images/ relative path
# for use when rewriting orphan remote src= values.
orphan_src_map = promotions.each_with_object({}) do |(base_filename, promo), h|
  next unless promo[:remote_url_path]
  h[promo[:remote_url_path]] = "images/#{base_filename}"
end

html_files.each do |path|
  original = File.read(path, encoding: 'utf-8', invalid: :replace, undef: :replace)
  doc      = Nokogiri::HTML(original)
  changed  = false

  doc.css('img, source').each do |el|
    if el['srcset']
      el.delete('srcset')
      changed = true
    end
    if el['sizes'] && %w[img source].include?(el.name)
      el.delete('sizes')
      changed = true
    end
  end

  doc.css('img[src], source[src]').each do |el|
    src = el['src'].to_s

    # Rewrite -v<N> variant src= to base name
    if src =~ VARIANT_RE
      el['src'] = base_name(src)
      changed = true
      next
    end

    # Rewrite remote imgix src= for orphaned promotions
    next unless src.include?('imgix.net')
    src_path = src.split('?').first
    if (local_path = orphan_src_map[src_path])
      el['src'] = local_path
      changed = true
    end
  end

  next unless changed

  if dry_run
    puts "  would rewrite: #{path.sub(site_dir + '/', '')}"
  else
    File.write(path, doc.to_html, encoding: 'utf-8')
    print '.'
  end
end
puts unless dry_run

# ── Phase 2: file operations ─────────────────────────────────────────────────

# Promote orphans: rename largest variant → base name
unless dry_run
  promotions.each do |base_filename, promo|
    src_path  = File.join(images_dir, promo[:from])
    dest_path = File.join(images_dir, base_filename)
    FileUtils.mv(src_path, dest_path)
    puts "Promoted: #{promo[:from]} → #{base_filename}"
  end
end

# Delete remaining variants (the promoted file is now a base; the rest are genuinely redundant)
promoted_filenames = promotions.values.map { |p| p[:from] }.to_set

variants_to_delete = Dir.glob(File.join(images_dir, '*'))
  .select { |f| File.file?(f) && variant?(f) && !promoted_filenames.include?(File.basename(f)) }

puts "\nVariant image files to delete: #{variants_to_delete.length}"
bytes_freed = variants_to_delete.sum { |f| File.size(f) }
puts "Space to free: #{(bytes_freed / 1_048_576.0).round(1)} MB"

unless dry_run
  variants_to_delete.each { |f| FileUtils.rm(f) }
  puts "Deleted #{variants_to_delete.length} files"
end

# ── Phase 3: update manifest.tsv ─────────────────────────────────────────────

if File.exist?(manifest_path)
  lines = File.readlines(manifest_path, encoding: 'utf-8')

  # For promoted variants: rename the row's filename to the base name.
  # For other variants: drop the row.
  kept = lines.map do |line|
    cols     = line.chomp.split("\t")
    filename = cols[0]

    next line if filename == 'file'  # header

    if (promo = promotions.values.find { |p| p[:from] == filename })
      base = base_name(filename)
      ([base] + cols[1..]).join("\t") + "\n"
    elsif variant?(filename)
      nil  # drop
    else
      line
    end
  end.compact

  pruned = lines.length - kept.length
  puts "\nManifest rows removed: #{pruned} (#{promotions.length} renamed to base name)"

  unless dry_run
    File.write(manifest_path, kept.join, encoding: 'utf-8')
    puts "Updated manifest.tsv"
  end
end

total_variants = variants_to_delete.length + promotions.length
puts "\n#{'DRY RUN complete' if dry_run}#{'Done' unless dry_run} — " \
     "#{total_variants} variant files processed, " \
     "#{promotions.length} promoted, " \
     "#{variants_to_delete.length} deleted, " \
     "#{(bytes_freed / 1_048_576.0).round(1)} MB freed"
