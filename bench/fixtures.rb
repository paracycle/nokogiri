# frozen_string_literal: true

module BenchFixtures
  UPSTREAM_FILES_DIR = ENV.fetch(
    "NOKOGIRI_UPSTREAM_FILES_DIR",
    File.expand_path("../test/files", __dir__),
  )

  REGIONS = %w[us-east us-west eu-central ap-northeast].freeze
  STATUSES = %w[active active backorder shipped].freeze
  PRIORITIES = %w[normal high normal urgent].freeze
  CATEGORIES = %w[electronics home apparel books sports].freeze
  CURRENCIES = %w[USD EUR GBP JPY].freeze

  class << self
    # ~5 KB realistic XML document (namespaces, attrs, entities, comments, CDATA, PI)
    def xml_small
      @xml_small ||= generate_xml(order_count: 3).freeze
    end

    # ~100 KB realistic XML document
    def xml_medium
      @xml_medium ||= generate_xml(order_count: 72).freeze
    end

    # ~500 KB realistic XML document
    def xml_large
      @xml_large ||= generate_xml(order_count: 365).freeze
    end

    # ~68 KB real-world HTML4 document (upstream tlm.html, with deterministic fallback)
    def html4_medium
      @html4_medium ||= begin
        upstream_tlm = File.join(UPSTREAM_FILES_DIR, "tlm.html")
        if File.exist?(upstream_tlm)
          File.read(upstream_tlm, encoding: "UTF-8").freeze
        else
          generate_html4(section_count: 65).freeze
        end
      end
    end

    # ~10 KB realistic HTML5 page
    def html5_small
      @html5_small ||= generate_html5(card_count: 12, table_rows: 13).freeze
    end

    # ~100 KB realistic HTML5 page
    def html5_medium
      @html5_medium ||= generate_html5(card_count: 155, table_rows: 110).freeze
    end

    def staff_xml
      @staff_xml ||= File.read(File.join(UPSTREAM_FILES_DIR, "staff.xml"), encoding: "UTF-8").freeze
    end

    def atom_xml
      @atom_xml ||= File.read(File.join(UPSTREAM_FILES_DIR, "atom.xml"), encoding: "UTF-8").freeze
    end

    private

    def generate_xml(order_count:)
      buf = String.new(capacity: order_count * 950)
      buf << %(<?xml version="1.0" encoding="UTF-8"?>\n)
      buf << %(<?xml-stylesheet type="text/xsl" href="orders.xsl"?>\n)
      buf << %(<catalog xmlns="http://example.com/ns/orders" xmlns:meta="http://example.com/ns/meta" xmlns:xlink="http://www.w3.org/1999/xlink" version="2.4" generated="2026-12-19T00:00:00Z">\n)
      buf << %(  <!-- Deterministic XML benchmark fixture: orders, namespaces, entities, CDATA -->\n)
      buf << %(  <meta:summary count="#{order_count}" source="nokogiri-pure-bench">\n)
      buf << %(    <meta:description>Synthetic &amp; realistic XML catalog &#x2014; UTF-8</meta:description>\n)
      buf << %(  </meta:summary>\n)

      i = 0
      while i < order_count
        region = REGIONS[i % REGIONS.length]
        priority = PRIORITIES[i % PRIORITIES.length]
        currency = CURRENCIES[i % CURRENCIES.length]
        oid = format("ORD-%05d", i + 1)

        buf << %(  <order id="#{oid}" region="#{region}" priority="#{priority}" currency="#{currency}">\n)
        buf << %(    <customer tier="#{(i % 3 == 0) ? "enterprise" : "standard"}" verified="true">\n)
        buf << %(      <name>Customer #{i + 1} &amp; Co.</name>\n)
        buf << %(      <email>buyer#{i + 1}@example.com</email>\n)
        buf << %(      <address country="US">#{100 + i} Market St, Suite &quot;#{(i % 20) + 1}&quot;</address>\n)
        buf << %(    </customer>\n)
        buf << %(    <items>\n)

        j = 0
        while j < 4
          idx = i * 4 + j
          status = STATUSES[idx % STATUSES.length]
          cat = CATEGORIES[idx % CATEGORIES.length]
          sku_prefix = (idx % 3 == 0) ? "PRO" : "STD"
          sku = format("%s-%04d", sku_prefix, idx + 1)
          price = format("%.2f", 9.99 + ((idx * 7) % 150))
          qty = (idx % 5) + 1

          buf << %(      <item sku="#{sku}" status="#{status}" category="#{cat}" xlink:href="https://example.com/items/#{sku}">\n)
          buf << %(        <title>Widget &lt;#{sku}&gt; Edition #{j + 1}</title>\n)
          buf << %(        <price currency="#{currency}">#{price}</price>\n)
          buf << %(        <quantity>#{qty}</quantity>\n)
          buf << %(      </item>\n)
          j += 1
        end

        buf << %(    </items>\n)
        if i % 5 == 0
          buf << %(    <!-- Order #{oid} note -->\n)
          buf << %(    <notes><![CDATA[Raw shipping instructions for #{oid}: deliver <before> 5pm & sign.]]></notes>\n)
        end
        buf << %(  </order>\n)
        i += 1
      end

      buf << %(</catalog>\n)
      buf
    end

    def generate_html5(card_count:, table_rows:)
      buf = String.new(capacity: card_count * 700 + table_rows * 160 + 2048)
      buf << <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Nokogiri Pure Benchmark Storefront &mdash; Catalog</title>
          <link rel="stylesheet" href="/assets/app.css">
          <style>.product-card { display: flex; } .price { font-weight: 600; }</style>
        </head>
        <body class="theme-light" data-env="bench">
          <header id="site-header" class="top-bar">
            <nav class="primary-nav" aria-label="Main">
              <ul class="nav-list">
                <li><a href="/" class="nav-link active">Home</a></li>
                <li><a href="/catalog" class="nav-link">Catalog</a></li>
                <li><a href="/pricing" class="nav-link">Pricing</a></li>
                <li><a href="/docs" class="nav-link">Docs &amp; API</a></li>
              </ul>
            </nav>
          </header>
          <main id="content" class="container">
            <!-- Hero section -->
            <section id="featured-item" class="hero featured" data-priority="high">
              <h1 class="hero-title">Pure-Ruby Nokogiri &amp; ZJIT Storefront</h1>
              <p class="lead">Deterministic HTML5 fixture with classes, IDs, tables, lists, entities &copy; 2026.</p>
            </section>
            <section class="catalog" data-section="products">
      HTML

      i = 0
      while i < card_count
        status = STATUSES[i % STATUSES.length]
        cat = CATEGORIES[i % CATEGORIES.length]
        price = format("$%.2f", 14.50 + ((i * 11) % 240))
        featured_cls = (i % 7 == 0) ? " featured" : ""

        buf << %(      <article id="card-#{i + 1}" class="product-card#{featured_cls}" data-status="#{status}" data-category="#{cat}">\n)
        buf << %(        <h2 class="card-title"><a href="/products/#{i + 1}">Product ##{i + 1} &amp; Bundle</a></h2>\n)
        buf << %(        <p class="card-desc">High-throughput #{cat} item designed for &quot;ZJIT&quot; parsing &amp; CSS queries.</p>\n)
        buf << %(        <div class="meta"><span class="sku">SKU-#{format("%04d", i + 1)}</span><span class="price">#{price}</span></div>\n)
        buf << %(        <ul class="tags"><li class="tag">#{cat}</li><li class="tag">#{status}</li><li class="tag">ruby</li></ul>\n)
        buf << %(      </article>\n)
        i += 1
      end

      buf << <<~HTML
            </section>
            <section class="ledger" data-section="summary">
              <table class="data-grid">
                <thead>
                  <tr><th>Order</th><th>Region</th><th>Status</th><th>Total</th></tr>
                </thead>
                <tbody>
      HTML

      r = 0
      while r < table_rows
        region = REGIONS[r % REGIONS.length]
        status = STATUSES[r % STATUSES.length]
        total = format("$%.2f", 49.00 + ((r * 17) % 500))
        buf << %(          <tr data-row="#{r + 1}"><td data-col="id">ORD-#{format("%04d", r + 1)}</td><td data-col="region">#{region}</td><td data-col="status">#{status}</td><td data-col="total">#{total}</td></tr>\n)
        r += 1
      end

      buf << <<~HTML
                </tbody>
              </table>
            </section>
          </main>
          <footer id="site-footer" class="footer">
            <p>&copy; 2026 nokogiri-pure benchmark fixture.</p>
            <script>window.__BENCH__ = { cards: #{card_count}, rows: #{table_rows} };</script>
          </footer>
        </body>
        </html>
      HTML
      buf
    end

    def generate_html4(section_count:)
      buf = String.new(capacity: section_count * 780 + 1024)
      buf << %(<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN" "http://www.w3.org/TR/html4/loose.dtd">\n)
      buf << %(<html><head><meta http-equiv="Content-Type" content="text/html; charset=UTF-8"><title>HTML4 Fixture</title></head><body>\n)
      buf << %(<div id="wrapper">\n)
      i = 0
      while i < section_count
        buf << %(  <div class="post" id="post-#{i + 1}"><h2><a href="/post/#{i + 1}">Entry ##{i + 1} &amp; Notes</a></h2>)
        buf << %(<p>Legacy HTML4 paragraph with <b>bold</b>, <i>italic</i>, &quot;entities&quot;, and <a href="#top">links</a>.</p>)
        buf << %(<table><tr><td>Col A-#{i}</td><td>Col B-#{i}</td><td>Col C-#{i}</td></tr></table></div>\n)
        i += 1
      end
      buf << %(</div></body></html>\n)
      buf
    end
  end
end
