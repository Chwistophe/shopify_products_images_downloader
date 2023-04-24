# Shopify Product Image Downloader

A little Ruby script for downloading product images from Shopify stores using the public `/products.json` endpoint.

You give it a Shopify store URL and an output folder. It fetches the products, creates one folder per product, and downloads the product images into the matching folder.

It is designed to be simple enough to run from the command line, but fast enough to handle real catalogs without feeling painful.

## What it does

- Fetches products from Shopify’s public `/products.json` endpoint
- Paginates through the product catalog
- Downloads product images concurrently
- Creates one folder per product
- Parameterizes product folder names
- Skips files that already exist
- Retries temporary failures
- Uses persistent HTTP connections via `httpx`
- Streams image downloads to disk
- Shows clean output by default
- Supports `--verbose` for detailed logs and timing stats

## Install

This version uses one Ruby gem: `httpx`.

```bash
gem install httpx
```

That is the only dependency.

## Usage

```bash
ruby downloader.rb https://example-store.com ~/Downloads
```

The first argument is the Shopify store root URL.
The second argument is the output folder.

## Default output

By default, the script keeps the terminal clean.

```text
Started
Processing
Done: 84 products, 412 images, 412 downloaded, 0 skipped, 0 failed in 1m 14.22s.
```

## Verbose mode

Use `--verbose` if you want to see everything the script is doing:

```bash
ruby downloader.rb https://example-store.com ~/Downloads --verbose
```

Verbose mode shows:

- Product JSON pages being fetched
- Images being saved
- Existing files being skipped
- Retry attempts
- Fallbacks to original Shopify image URLs
- Live progress updates
- Full elapsed-time summary at the end

Example verbose summary:

```text
================= Run summary =================
Total elapsed time:      1m 14.22s
Product fetch time:      3.41s
Image download time:     1m 10.52s

Products found:          84
Unique image URLs:       412
Images downloaded:       412
Images skipped:          0
Images failed:           0

Data downloaded:         927.38 MB
Avg image throughput:    5.55 images/sec
Avg data throughput:     12.49 MB/sec
Threads used:            24
Finished at:             2026-06-08T12:34:56+01:00
===============================================
```

## Output structure

Images are grouped by product name.

```text
~/Downloads/
  black-leather-loafer/
    product-image.jpg
    product-image-2.jpg

  brown-suede-boot/
    product-image.jpg
    product-image-2.jpg
```

Folder names are automatically parameterized.

For example:

```text
Black Leather Loafer
```

becomes:

```text
black-leather-loafer
```

## Performance

The script uses concurrent downloads and persistent HTTP connections.

By default, it uses 24 worker threads:

```bash
ruby downloader.rb https://example-store.com ~/Downloads
```

You can change the number of workers with `THREADS`:

```bash
THREADS=32 ruby downloader https://example-store.com ~/Downloads
```

A higher number can be faster, but not always. At some point the bottleneck becomes your internet connection, disk speed, Shopify/CDN throttling, or remote latency.

## Environment options

You can tune the script with environment variables.

```bash
THREADS=24
RETRIES=4
TIMEOUT=30
PROGRESS_EVERY=5
USER_AGENT="Mozilla/5.0 Shopify product image downloader"
```

Example:

```bash
THREADS=32 RETRIES=5 ruby downloader.rb https://swivells.com ~/Downloads --verbose
```

## High-resolution image handling

Shopify image URLs sometimes include size suffixes such as `_600x`, `_large`, or `_master`.

The script tries to normalize those URLs to the original high-resolution filename when possible. If that request fails, it falls back to the exact image URL provided by Shopify.

So it aims for the best available version without being too aggressive or breaking downloads unnecessarily.

## How it works

The script reads products from:

```text
/products.json
```

and paginates with:

```text
/products.json?limit=250&page=1
/products.json?limit=250&page=2
/products.json?limit=250&page=3
```

For each product, it reads the image URLs in the JSON response and downloads them into that product’s folder.

## Notes

This only works for Shopify stores that expose the public `/products.json` endpoint.

Some stores may block this endpoint, limit product access, or rate-limit requests. The script retries temporary failures, but it will skip anything it cannot fetch.

You can safely run the script multiple times against the same output folder. Existing files are skipped.

## Disclaimer

Use this responsibly.

This is meant for backing up, auditing, or working with product images you are allowed to access. Please respect store owners, terms of service, and copyright rules.
