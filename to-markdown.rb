#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Usage: ruby to-markdown.rb SITE_DIR [OUT_DIR]     (OUT_DIR defaults to markdown)
#
# Converts every .html file under SITE_DIR to Markdown under OUT_DIR, mirroring
# the folder layout (SITE_DIR/events/foo.html -> OUT_DIR/events/foo.md).
# Image and file links are rewritten to be relative to the new location, and
# links to other captured pages now point at the matching .md file.
# The originals are left untouched.

require "nokogiri"
require "reverse_markdown"
require "pathname"
require "uri"

USAGE = "usage: #{$PROGRAM_NAME} SITE_DIR [OUT_DIR]"
site_dir = Pathname.new(ARGV.fetch(0) { abort USAGE }).expand_path
out_dir  = Pathname.new(ARGV.fetch(1, "markdown")).expand_path
abort "#{site_dir} not found" unless site_dir.directory?

# Page furniture to drop before converting. Nokogiri has no readability-style
# extractor, so this is a rough heuristic.
NOISE_TAGS = %w[script style noscript iframe form nav header footer].freeze
SCHEME = /\A[a-z][a-z0-9+.-]*:/i

# Turns a reference found in page `html_path` into one that works from `md_dir`.
# Returns nil when the reference should be left alone (external, mailto:, or
# not a file we captured).
retarget = lambda do |ref, html_path, md_dir|
  return nil if ref.nil? || ref.empty? || ref.match?(SCHEME) || ref.start_with?("#", "//")

  base, fragment = ref.split("#", 2)
  base = base.split("?").first.to_s
  return nil if base.empty?

  target = html_path.dirname.join(URI.decode_uri_component(base)).cleanpath
  return nil unless target.file?

  if target.extname == ".html"
    target = out_dir.join(target.relative_path_from(site_dir)).sub_ext(".md")
  end
  new_ref = target.relative_path_from(md_dir).to_s
  fragment ? "#{new_ref}##{fragment}" : new_ref
end

converted = 0
site_dir.glob("**/*.html").sort.each do |html_path|
  md_path = out_dir.join(html_path.relative_path_from(site_dir)).sub_ext(".md")
  md_dir  = md_path.dirname

  html = html_path.read(encoding: "UTF-8", invalid: :replace, undef: :replace)
  doc = Nokogiri::HTML(html)
  NOISE_TAGS.each { |tag| doc.css(tag).each(&:remove) }

  body = doc.at("main") || doc.at("article") || doc.at("body")
  if body.nil? || body.text.strip.empty?
    warn "NO CONTENT EXTRACTED #{html_path}"
    next
  end

  body.css("img[src]").each do |img|
    new_ref = retarget.(img["src"], html_path, md_dir)
    img["src"] = new_ref if new_ref
    img.remove_attribute("srcset")
  end
  body.css("a[href]").each do |a|
    new_ref = retarget.(a["href"], html_path, md_dir)
    a["href"] = new_ref if new_ref
  end

  markdown = ReverseMarkdown.convert(
    body.inner_html,
    unknown_tags: :bypass,
    github_flavored: true
  )

  md_dir.mkpath
  md_path.write("#{markdown.strip}\n", encoding: "UTF-8")
  converted += 1
  puts "converted #{html_path.relative_path_from(site_dir)} -> #{md_path.relative_path_from(out_dir)}"
end
puts "#{converted} pages written to #{out_dir}"
