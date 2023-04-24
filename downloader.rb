#!/usr/bin/env ruby
# frozen_string_literal: true

# Usage:
#   ruby downloader.rb https://example-store.com ~/Downloads/images
#   ruby downloader.rb https://example-store.com ~/Downloads/images --verbose
#
# Dependency:
#   gem install httpx

begin
  require "httpx"
rescue LoadError
  warn "Missing dependency: httpx"
  warn "Install it with: gem install httpx"
  exit 1
end

require "uri"
require "json"
require "fileutils"
require "cgi"
require "thread"
require "time"
require "optparse"

OPTIONS = { verbose: false }

parser = OptionParser.new do |opts|
  opts.banner = "Usage: ruby #{File.basename(__FILE__)} STORE_URL OUTPUT_DIR [options]"
  opts.on("-v", "--verbose", "Show detailed fetch/download/progress output") { OPTIONS[:verbose] = true }
  opts.on("-h", "--help", "Show this help message") { puts opts; exit }
end

parser.parse!

ROOT_URL = ARGV[0]
OUTPUT_DIR = ARGV[1] || Dir.pwd
THREADS = (ENV["THREADS"] || 24).to_i
LIMIT = 250
MAX_RETRIES = (ENV["RETRIES"] || 4).to_i
TIMEOUT = (ENV["TIMEOUT"] || 30).to_i
USER_AGENT = ENV["USER_AGENT"] || "Mozilla/5.0 Shopify product image downloader"
PROGRESS_EVERY_SECONDS = (ENV["PROGRESS_EVERY"] || 5).to_i

unless ROOT_URL
  warn parser
  exit 1
end

def verbose?
  OPTIONS[:verbose]
end

def log_verbose(message)
  puts message if verbose?
end

def log_state(message)
  puts message
end

class RunStats
  def initialize
    @started_at = monotonic
    @mutex = Mutex.new
    @counters = Hash.new(0)
    @timings = Hash.new(0.0)
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def elapsed
    monotonic - @started_at
  end

  def measure(key)
    start = monotonic
    result = yield
    add_time(key, monotonic - start)
    result
  end

  def increment(key, amount = 1)
    @mutex.synchronize { @counters[key] += amount }
  end

  def add_time(key, seconds)
    @mutex.synchronize { @timings[key] += seconds }
  end

  def snapshot
    @mutex.synchronize { { counters: @counters.dup, timings: @timings.dup, elapsed: elapsed } }
  end

  def format_duration(seconds)
    seconds = seconds.to_f
    hours = (seconds / 3600).floor
    minutes = ((seconds % 3600) / 60).floor
    secs = seconds % 60

    if hours.positive?
      format("%dh %02dm %05.2fs", hours, minutes, secs)
    elsif minutes.positive?
      format("%dm %05.2fs", minutes, secs)
    else
      format("%.2fs", secs)
    end
  end

  def summary
    snap = snapshot
    counters = snap[:counters]
    timings = snap[:timings]
    total = snap[:elapsed]
    downloaded = counters[:downloaded_images]
    skipped = counters[:skipped_existing_images]
    failed = counters[:failed_images]
    bytes = counters[:downloaded_bytes]
    mb = bytes / 1024.0 / 1024.0
    images_per_second = total.positive? ? downloaded / total : 0
    mb_per_second = total.positive? ? mb / total : 0

    <<~TEXT

      ================= Run summary =================
      Total elapsed time:      #{format_duration(total)}
      Product fetch time:      #{format_duration(timings[:product_fetch])}
      Image download time:     #{format_duration(timings[:image_download])}

      Products found:          #{counters[:products_found]}
      Unique image URLs:       #{counters[:unique_images]}
      Images downloaded:       #{downloaded}
      Images skipped:          #{skipped}
      Images failed:           #{failed}

      Data downloaded:         #{format("%.2f MB", mb)}
      Avg image throughput:    #{format("%.2f images/sec", images_per_second)}
      Avg data throughput:     #{format("%.2f MB/sec", mb_per_second)}
      Threads used:            #{THREADS}
      Finished at:             #{Time.now.iso8601}
      ===============================================
    TEXT
  end

  def compact_summary
    snap = snapshot
    counters = snap[:counters]

    "Done — #{counters[:products_found]} products, #{counters[:unique_images]} images, " \
      "#{counters[:downloaded_images]} downloaded, #{counters[:skipped_existing_images]} skipped, " \
      "#{counters[:failed_images]} failed in #{format_duration(snap[:elapsed])}."
  end
end

$stats = RunStats.new

def parameterize(str)
  value = str.to_s.strip.downcase
  value = value.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
  value.gsub!(/['’]/, "")
  value.gsub!(/[^a-z0-9]+/, "-")
  value.gsub!(/^-|-$/, "")
  value = "untitled-product" if value.empty?
  value.slice(0, 120)
end

def safe_filename(str)
  value = CGI.unescape(str.to_s)
  value = value.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
  value.gsub!(/[^\w.\-]+/, "-")
  value.gsub!(/-+/, "-")
  value.gsub!(/^-|-$/, "")
  value.empty? ? nil : value
end

def root_origin(root)
  uri = URI(root)
  scheme = uri.scheme || "https"
  host = uri.host || root.gsub(%r{\Ahttps?://}, "").split("/").first
  "#{scheme}://#{host}"
end

def absolute_uri(root, path_or_url)
  URI.join(root_origin(root), path_or_url)
end

def product_page_url(root, page)
  uri = absolute_uri(root, "/products.json")
  uri.query = URI.encode_www_form(limit: LIMIT, page: page)
  uri.to_s
end

def http_client
  Thread.current[:httpx_client] ||= HTTPX
    .with(headers: { "user-agent" => USER_AGENT })
    .with(timeout: { connect_timeout: TIMEOUT, operation_timeout: TIMEOUT, keep_alive_timeout: 60 })
    .with(max_retries: 0)
end

def request_with_retries(url)
  attempt = 0

  begin
    attempt += 1
    response = http_client.get(url)
    status = response.status

    if status >= 200 && status < 300
      response
    elsif status == 429 || status >= 500
      raise "HTTP #{status}"
    else
      log_verbose "Skipping #{url} — HTTP #{status}"
      nil
    end
  rescue => e
    if attempt <= MAX_RETRIES
      log_verbose "Retrying #{url} after #{e.message} — attempt #{attempt}/#{MAX_RETRIES}"
      sleep([2**attempt, 20].min)
      retry
    end

    log_verbose "Failed #{url} — #{e.message}"
    nil
  end
end

def fetch_products(root)
  products = []
  page = 1

  loop do
    url = product_page_url(root, page)
    log_verbose "Fetching #{url}"

    response = request_with_retries(url)
    break unless response

    json = JSON.parse(response.to_s)
    batch = json.fetch("products", [])
    break if batch.empty?

    products.concat(batch)
    page += 1
  end

  products
end

def strip_shopify_size_suffix(filename)
  ext = File.extname(filename)
  base = filename.delete_suffix(ext)
  base = base.gsub(/_(?:pico|icon|thumb|small|compact|medium|large|grande|original|master|\d+x|\d+x\d+|x\d+)$/, "")
  "#{base}#{ext}"
end

def high_res_image_url(src)
  return src if src.to_s.empty?

  uri = URI(src)
  filename = File.basename(uri.path)
  high_res_filename = strip_shopify_size_suffix(filename)
  uri.path = File.join(File.dirname(uri.path), high_res_filename) if high_res_filename != filename
  uri.to_s
rescue
  src
end

def extension_from_url(url)
  path = URI(url).path
  ext = File.extname(path).downcase
  ext.empty? ? ".jpg" : ext
rescue
  ".jpg"
end

def image_filename(product, index, url)
  path_filename = safe_filename(File.basename(URI(url).path)) rescue nil
  return path_filename if path_filename && path_filename.include?(".")

  handle = product["handle"].to_s.strip
  title = product["title"].to_s.strip
  base = parameterize(handle.empty? ? title : handle)
  "#{base}-#{index}#{extension_from_url(url)}"
end

def write_response_to_file(response, tmp_path)
  bytes = 0

  File.open(tmp_path, "wb") do |file|
    response.body.each do |chunk|
      file.write(chunk)
      bytes += chunk.bytesize
    end
  end

  bytes
end

def download_image(job)
  product, image, index, output_dir = job
  title = product["title"].to_s.strip
  handle = product["handle"].to_s.strip
  folder_name = parameterize(title.empty? ? handle : title)
  product_dir = File.join(output_dir, folder_name)
  FileUtils.mkdir_p(product_dir)

  original_src = image["src"].to_s
  return if original_src.empty?

  src = high_res_image_url(original_src)
  filename = image_filename(product, index, src)
  path = File.join(product_dir, filename)

  if File.exist?(path) && File.size?(path)
    $stats.increment(:skipped_existing_images)
    log_verbose "Already exists: #{path}"
    return
  end

  response = request_with_retries(src)

  if response.nil? && src != original_src
    log_verbose "Falling back to original image URL: #{original_src}"
    src = original_src
    filename = image_filename(product, index, src)
    path = File.join(product_dir, filename)

    if File.exist?(path) && File.size?(path)
      $stats.increment(:skipped_existing_images)
      log_verbose "Already exists: #{path}"
      return
    end

    response = request_with_retries(src)
  end

  unless response
    $stats.increment(:failed_images)
    return
  end

  tmp_path = "#{path}.tmp-#{Process.pid}-#{Thread.current.object_id}"
  bytes = write_response_to_file(response, tmp_path)
  FileUtils.mv(tmp_path, path)

  $stats.increment(:downloaded_images)
  $stats.increment(:downloaded_bytes, bytes)
  log_verbose "Saved: #{path}"
rescue => e
  $stats.increment(:failed_images)
  log_verbose "Image failed: #{defined?(src) ? src : original_src} — #{e.message}"
  FileUtils.rm_f(tmp_path) if defined?(tmp_path)
end

def close_thread_client
  client = Thread.current[:httpx_client]
  client&.close
rescue
  nil
ensure
  Thread.current[:httpx_client] = nil
end

log_state "Started"
log_verbose "Started at: #{Time.now.iso8601}"
log_verbose "Threads: #{THREADS}"
log_verbose "Output: #{File.expand_path(OUTPUT_DIR)}"

FileUtils.mkdir_p(File.expand_path(OUTPUT_DIR))
output_dir = File.expand_path(OUTPUT_DIR)

products = $stats.measure(:product_fetch) { fetch_products(ROOT_URL) }
$stats.increment(:products_found, products.size)
log_verbose "Found #{products.size} products"

jobs = Queue.new
seen_urls = {}

products.each do |product|
  product.fetch("images", []).each_with_index do |image, index|
    src = image["src"].to_s
    next if src.empty?

    high_res_src = high_res_image_url(src)
    dedupe_key = high_res_src.empty? ? src : high_res_src
    next if seen_urls[dedupe_key]

    seen_urls[dedupe_key] = true
    jobs << [product, image, index + 1, output_dir]
  end
end

$stats.increment(:unique_images, jobs.size)
log_state "Processing"
log_verbose "Found #{jobs.size} unique images"

stop_progress = false
progress_thread = Thread.new do
  until stop_progress
    sleep PROGRESS_EVERY_SECONDS
    next unless verbose?

    snap = $stats.snapshot
    counters = snap[:counters]
    done = counters[:downloaded_images] + counters[:skipped_existing_images] + counters[:failed_images]
    total = counters[:unique_images]
    next if total.zero?

    percent = (done.to_f / total * 100).clamp(0, 100)
    elapsed = $stats.format_duration(snap[:elapsed])

    puts format(
      "Progress: %d/%d images (%.1f%%) — downloaded=%d skipped=%d failed=%d elapsed=%s",
      done,
      total,
      percent,
      counters[:downloaded_images],
      counters[:skipped_existing_images],
      counters[:failed_images],
      elapsed
    )
  end
end

$stats.measure(:image_download) do
  workers = THREADS.times.map do
    Thread.new do
      begin
        loop do
          job = jobs.pop(true) rescue nil
          break unless job
          download_image(job)
        end
      ensure
        close_thread_client
      end
    end
  end

  workers.each(&:join)
end

stop_progress = true
progress_thread.join

if verbose?
  puts $stats.summary
else
  log_state $stats.compact_summary
end
