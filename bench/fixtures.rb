# frozen_string_literal: true

module BenchFixtures
  UPSTREAM_FILES_DIR = begin
    env_dir = ENV["NOKOGIRI_UPSTREAM_FILES_DIR"]
    if env_dir && !env_dir.empty?
      env_dir
    else
      local_test_files = File.expand_path("../test/files", __dir__)
      sibling_upstream = File.expand_path("../../src/nokogiri-upstream/test/files", __dir__)
      if File.directory?(local_test_files)
        local_test_files
      elsif File.directory?(sibling_upstream)
        sibling_upstream
      else
        local_test_files
      end
    end
  end

  REGIONS = %w[us-east us-west eu-central ap-northeast].freeze
  STATUSES = %w[active active backorder shipped].freeze
  PRIORITIES = %w[normal high normal urgent].freeze
  CATEGORIES = %w[electronics home apparel books sports].freeze
  CURRENCIES = %w[USD EUR GBP JPY].freeze

  # Deterministic PRNG (LCG) so native and pure-Ruby subprocesses generate byte-identical fixtures.
  class DetRand
    def initialize(seed = 42)
      @state = seed
    end

    def next_u32
      @state = ((@state * 1_664_525) + 1_013_904_223) & 0xFFFFFFFF
    end

    def slug(len)
      out = String.new(capacity: len)
      i = 0
      while i < len
        out << (97 + (next_u32 % 26))
        i += 1
      end
      out
    end

    def uuid
      format(
        "%08x-%04x-4%03x-%04x-%08x%04x",
        next_u32,
        next_u32 & 0xFFFF,
        next_u32 & 0x0FFF,
        0x8000 | (next_u32 & 0x3FFF),
        next_u32,
        next_u32 & 0xFFFF,
      )
    end
  end

  HEAVY_XSLT = <<~XSL.freeze
    <?xml version="1.0" encoding="UTF-8"?>
    <xsl:stylesheet version="1.0"
      xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
      xmlns:o="http://example.com/ns/orders">
      <xsl:output method="html" encoding="UTF-8"/>
      <xsl:template match="/">
        <html><body>
          <h1>Catalog Report (<xsl:value-of select="count(//o:order)"/> orders)</h1>
          <xsl:apply-templates select="//o:order[@priority='high' or @region='us-east']">
            <xsl:sort select="@region" order="ascending"/>
            <xsl:sort select="@id" order="descending"/>
          </xsl:apply-templates>
        </body></html>
      </xsl:template>
      <xsl:template match="o:order">
        <div class="order" id="{@id}">
          <h2><xsl:value-of select="concat(@id, ' - ', o:customer/o:name)"/></h2>
          <p>Total items: <xsl:value-of select="sum(o:items/o:item/o:quantity)"/></p>
          <ul>
            <xsl:for-each select="o:items/o:item[@status='active' or @status='shipped']">
              <xsl:sort select="number(o:price)" data-type="number" order="descending"/>
              <li>
                <xsl:choose>
                  <xsl:when test="number(o:price) &gt; 80"><strong><xsl:value-of select="o:title"/></strong></xsl:when>
                  <xsl:otherwise><xsl:value-of select="o:title"/></xsl:otherwise>
                </xsl:choose>
                (<xsl:value-of select="o:price"/> x <xsl:value-of select="o:quantity"/>)
              </li>
            </xsl:for-each>
          </ul>
        </div>
      </xsl:template>
    </xsl:stylesheet>
  XSL

  class << self
    # ~5 KB realistic XML document (namespaces, attrs, entities, comments, CDATA, PI)
    def xml_small
      @xml_small ||= generate_xml(order_count: 3).freeze
    end

    # ~50 KB structured XML document (serialization continuity fixture)
    def xml_50kb
      @xml_50kb ||= generate_xml(order_count: 36).freeze
    end

    # ~100 KB realistic XML document
    def xml_medium
      @xml_medium ||= generate_xml(order_count: 72).freeze
    end

    # ~500 KB realistic XML document
    def xml_large
      @xml_large ||= generate_xml(order_count: 365).freeze
    end

    # ~15K-node realistic XML document (~975 KB, 700 orders)
    def xml_15k
      @xml_15k ||= generate_xml(order_count: 700).freeze
    end

    # ~5 MB realistic XML document (3,650 orders)
    def xml_5mb
      @xml_5mb ||= generate_xml(order_count: 3650).freeze
    end

    # ~1 MB high-entropy XML: unique attr values, UUIDs, URLs, multibyte UTF-8 & entities (0% interning hit)
    def xml_high_entropy
      @xml_high_entropy ||= generate_high_entropy_xml(count: 2500).freeze
    end

    # ~1.8 MB real upstream slow-xpath.xml fixture
    def slow_xpath_xml
      @slow_xpath_xml ||= read_upstream_file("slow-xpath.xml")
    end

    # ~69 KB real-world HTML4 document (upstream tlm.html, with deterministic fallback)
    def html4_medium
      @html4_medium ||= begin
        upstream_tlm = File.join(UPSTREAM_FILES_DIR, "tlm.html")
        if File.exist?(upstream_tlm)
          File.read(upstream_tlm, encoding: "UTF-8").freeze
        else
          generate_html4(section_count: 240).freeze
        end
      end
    end

    # ~300 KB HTML4 document (large CSS selector benchmark without HTML5 local-name-is overhead)
    def html4_large
      @html4_large ||= generate_html4(section_count: 1050).freeze
    end

    # ~10 KB realistic HTML5 page
    def html5_small
      @html5_small ||= generate_html5(card_count: 12, table_rows: 13).freeze
    end

    # ~100 KB realistic HTML5 page
    def html5_medium
      @html5_medium ||= generate_html5(card_count: 155, table_rows: 110).freeze
    end

    # ~500 KB high-entropy HTML5 page (unique classes, IDs, tokens, multibyte UTF-8 & entities)
    def html5_high_entropy
      @html5_high_entropy ||= generate_high_entropy_html5(count: 1200).freeze
    end

    # ~15K-node HTML5 document (1,000 product cards + 500 table rows)
    def html5_15k
      @html5_15k ||= generate_html5(card_count: 1000, table_rows: 500).freeze
    end

    # ~3 MB realistic HTML5 page (4,500 cards + 3,000 table rows)
    def html5_3mb
      @html5_3mb ||= generate_html5(card_count: 4500, table_rows: 3000).freeze
    end

    # W3C XSD schema (upstream po.xsd)
    def po_xsd
      @po_xsd ||= read_upstream_file("po.xsd")
    end

    # ~100 KB Purchase Order XML valid against po.xsd (550 items)
    def po_xml_100kb
      @po_xml_100kb ||= generate_po_xml(item_count: 550).freeze
    end

    # RELAX NG schema (upstream address_book.rlx)
    def address_book_rlx
      @address_book_rlx ||= read_upstream_file("address_book.rlx")
    end

    # ~100 KB Address Book XML valid against address_book.rlx (1,350 cards)
    def address_book_xml_100kb
      @address_book_xml_100kb ||= generate_address_book_xml(card_count: 1350).freeze
    end

    # Nontrivial XSLT 1.0 stylesheet (sorting, templates, predicates, sum/concat/choose)
    def heavy_xslt
      HEAVY_XSLT
    end

    def staff_xml
      @staff_xml ||= read_upstream_file("staff.xml")
    end

    def atom_xml
      @atom_xml ||= read_upstream_file("atom.xml")
    end

    private

    def read_upstream_file(name)
      path = File.join(UPSTREAM_FILES_DIR, name)
      unless File.exist?(path)
        raise Errno::ENOENT, "Missing upstream fixture #{name} in #{UPSTREAM_FILES_DIR} (set NOKOGIRI_UPSTREAM_FILES_DIR)"
      end

      File.read(path, encoding: "UTF-8").freeze
    end

    def generate_xml(order_count:)
      buf = String.new(capacity: order_count * 1400 + 1024)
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

    def generate_high_entropy_xml(count:)
      rng = DetRand.new(1337)
      buf = String.new(capacity: count * 460 + 128)
      buf << %(<?xml version="1.0" encoding="UTF-8"?>\n<feed>)
      i = 0
      while i < count
        uid = rng.uuid
        s1 = rng.slug(10)
        s2 = rng.slug(9)
        s3 = rng.slug(6)
        price = format("%.2f", 10.0 + ((rng.next_u32 % 99_000) / 100.0))
        buf << %(\n\t<entry id="#{uid}" slug="#{s1}" code="#{s3}" url="https://cdn.example.org/#{s2}/#{uid}?a=1&amp;b=#{i}">)
        buf << %(<label lang="#{s3}">Item #{i} &amp; &lt;#{s2}&gt; &#x2014; café 日本語 €#{price}</label>)
        buf << %(<amount unit="#{s2}">#{price}</amount>)
        buf << %(<summary>Notes &quot;#{s1}&quot; naïve résumé — value #{i + 1000}</summary>)
        buf << %(</entry>)
        i += 1
      end
      buf << %(\n</feed>\n)
      buf
    end

    def generate_high_entropy_html5(count:)
      rng = DetRand.new(2026)
      buf = String.new(capacity: count * 440 + 256)
      buf << %(<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>High Entropy &mdash; Page</title></head><body><main>)
      i = 0
      while i < count
        uid = rng.uuid
        cls1 = "c-#{rng.slug(8)}"
        cls2 = "t-#{rng.slug(7)}"
        s1 = rng.slug(10)
        buf << %(<section id="s-#{uid}" class="#{cls1} #{cls2}" data-token="#{uid}" data-slug="#{s1}">)
        buf << %(<h3><a href="/item/#{uid}?x=#{i}&amp;y=#{s1}">#{s1} &mdash; 日本語 café &copy; #{i}</a></h3>)
        buf << %(<p class="p-#{rng.slug(6)}">Unique text #{uid} &nbsp; &#x1F680; &quot;#{s1}&quot; &lt;ok&gt;</p>)
        buf << %(</section>\n)
        i += 1
      end
      buf << %(</main></body></html>)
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
      buf = String.new(capacity: section_count * 310 + 1024)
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

    def generate_po_xml(item_count:)
      buf = String.new(capacity: item_count * 210 + 600)
      buf << <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <purchaseOrder orderDate="2026-12-19">
          <shipTo country="US">
            <name>Alice Smith</name>
            <street>123 Maple Street</street>
            <city>Mill Valley</city>
            <state>CA</state>
            <zip>90952</zip>
          </shipTo>
          <billTo country="US">
            <name>Robert Smith</name>
            <street>8 Oak Avenue</street>
            <city>Old Town</city>
            <state>PA</state>
            <zip>95819</zip>
          </billTo>
          <comment>Hurry, my lawn is going wild!</comment>
          <items>
      XML
      i = 0
      while i < item_count
        p1 = format("%03d", (i % 900) + 100)
        c1 = (65 + (i % 26)).chr
        c2 = (65 + ((i * 7) % 26)).chr
        qty = (i % 95) + 1
        price = format("%.2f", 12.50 + (i % 200))
        buf << %(    <item partNum="#{p1}-#{c1}#{c2}">\n)
        buf << %(      <productName>Widget Model #{i + 1}</productName>\n)
        buf << %(      <quantity>#{qty}</quantity>\n)
        buf << %(      <USPrice>#{price}</USPrice>\n)
        buf << %(      <comment>Batch #{i}</comment>\n) if (i % 3 == 0)
        buf << %(      <shipDate>2026-12-#{format("%02d", (i % 28) + 1)}</shipDate>\n) if (i % 2 == 0)
        buf << %(    </item>\n)
        i += 1
      end
      buf << "  </items>\n</purchaseOrder>\n"
      buf
    end

    def generate_address_book_xml(card_count:)
      buf = String.new(capacity: card_count * 80 + 80)
      buf << "<addressBook>\n"
      i = 0
      while i < card_count
        buf << "  <card><name>Person #{i + 1}</name><email>user#{i + 1}@example.com</email></card>\n"
        i += 1
      end
      buf << "</addressBook>\n"
      buf
    end
  end
end
