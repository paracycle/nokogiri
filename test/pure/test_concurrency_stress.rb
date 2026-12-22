# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureConcurrencyStressTest < Minitest::Test
  THREADS = 16

  SHARED_XML_SOURCE = <<~XML
    <?xml version="1.0" encoding="UTF-8"?>
    <catalog xmlns="urn:example:catalog" xmlns:meta="urn:example:meta">
      <section id="sec-alpha" data-tier="gold">
        <item id="a1" sku="SKU-001" meta:rank="1"><name>Widget Alpha</name><price currency="USD">19.99</price></item>
        <item id="a2" sku="SKU-002" meta:rank="2"><name>Gadget Beta</name><price currency="USD">29.50</price></item>
        <item id="a3" sku="SKU-003" meta:rank="3"><name>Sprocket Gamma</name><price currency="EUR">12.00</price></item>
      </section>
      <section id="sec-beta" data-tier="silver">
        <item id="b1" sku="SKU-004" meta:rank="4"><name>Module Delta</name><price currency="USD">45.00</price></item>
        <item id="b2" sku="SKU-005" meta:rank="5"><name>Adapter Epsilon</name><price currency="EUR">9.75</price></item>
      </section>
    </catalog>
  XML

  SHARED_HTML_SOURCE = <<~HTML
    <!DOCTYPE html>
    <html lang="en">
      <head><meta charset="utf-8"><title>Puma Stress Page</title></head>
      <body>
        <main id="app" data-env="prod">
          <ul class="items">
            <li class="item active" data-idx="1"><a href="/p/1" rel="noopener">First</a><span>10</span></li>
            <li class="item" data-idx="2"><a href="/p/2">Second</a><span>20</span></li>
            <li class="item active" data-idx="3"><a href="/p/3" rel="noopener">Third</a><span>30</span></li>
            <li class="item disabled" data-idx="4"><a href="/p/4">Fourth</a><span>40</span></li>
          </ul>
          <section class="summary"><p class="lead">Total: <strong>100</strong></p></section>
        </main>
      </body>
    </html>
  HTML

  XSD_SOURCE = <<~XSD
    <?xml version="1.0" encoding="UTF-8"?>
    <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
      <xs:element name="order">
        <xs:complexType>
          <xs:sequence>
            <xs:element name="id" type="xs:positiveInteger"/>
            <xs:element name="customer" type="xs:string"/>
            <xs:element name="amount" type="xs:decimal"/>
          </xs:sequence>
          <xs:attribute name="worker" type="xs:integer" use="required"/>
        </xs:complexType>
      </xs:element>
    </xs:schema>
  XSD

  RNG_SOURCE = <<~RNG
    <?xml version="1.0" encoding="UTF-8"?>
    <element name="order" xmlns="http://relaxng.org/ns/structure/1.0" datatypeLibrary="http://www.w3.org/2001/XMLSchema-datatypes">
      <attribute name="worker"><data type="integer"/></attribute>
      <element name="id"><data type="positiveInteger"/></element>
      <element name="customer"><text/></element>
      <element name="amount"><data type="decimal"/></element>
    </element>
  RNG

  DTD_SOURCE = <<~DTD
    <!ELEMENT order (id, customer, amount)>
    <!ATTLIST order worker CDATA #REQUIRED>
    <!ELEMENT id (#PCDATA)>
    <!ELEMENT customer (#PCDATA)>
    <!ELEMENT amount (#PCDATA)>
  DTD

  XSLT_SOURCE = <<~XSL
    <?xml version="1.0" encoding="UTF-8"?>
    <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
      <xsl:output method="xml" encoding="UTF-8" omit-xml-declaration="yes"/>
      <xsl:param name="worker"/>
      <xsl:param name="iter"/>
      <xsl:template match="/order">
        <receipt worker="{$worker}" iter="{$iter}" order-id="{id}">
          <buyer><xsl:value-of select="customer"/></buyer>
          <total><xsl:value-of select="amount"/></total>
        </receipt>
      </xsl:template>
    </xsl:stylesheet>
  XSL

  def run_synchronized_threads(count = THREADS)
    mutex = Mutex.new
    cv = ConditionVariable.new
    ready = 0
    go = false

    threads = Array.new(count) do |tid|
      Thread.new do
        Thread.current.report_on_exception = false
        mutex.synchronize do
          ready += 1
          cv.broadcast if ready == count
          cv.wait(mutex) until go
        end
        yield tid
      end
    end

    mutex.synchronize do
      cv.wait(mutex) until ready == count
      go = true
      cv.broadcast
    end

    threads.map(&:value)
  end

  def test_concurrent_xml_html4_html5_parse_serialize_and_builder
    results = run_synchronized_threads do |tid|
      25.times do |i|
        tag = "item_t#{tid}_#{i}"
        attr_name = "data-t#{tid}-k#{i}"
        val = "worker-#{tid}-iter-#{i}&<>"

        # XML parse + serialize
        xml_in = %(<root xmlns:ns="urn:t#{tid}"><#{tag} #{attr_name}="v#{tid}_#{i}" ns:seq="#{i}">#{val.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")}</#{tag}><!-- c#{tid}_#{i} --></root>)
        xml_doc = Nokogiri::XML(xml_in) { |c| c.strict }
        assert_empty(xml_doc.errors)
        el = xml_doc.at_xpath("/root/#{tag}")
        refute_nil(el)
        assert_equal("v#{tid}_#{i}", el[attr_name])
        assert_equal(val, el.text)
        xml_out = xml_doc.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML | Nokogiri::XML::Node::SaveOptions::NO_DECLARATION)
        assert_includes(xml_out, "<#{tag} #{attr_name}=\"v#{tid}_#{i}\"")
        assert_includes(xml_out, "<!-- c#{tid}_#{i} -->")

        # HTML4 parse + serialize
        html4_in = %(<!DOCTYPE html><html><body><div class="t#{tid}" #{attr_name}="h4_#{tid}_#{i}"><span data-i="#{i}">#{val.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")}</span><br></div></body></html>)
        html4_doc = Nokogiri::HTML4(html4_in)
        span4 = html4_doc.at_css("div.t#{tid}[#{attr_name}='h4_#{tid}_#{i}'] > span")
        refute_nil(span4)
        assert_equal(val, span4.text)
        assert_includes(html4_doc.to_html, %(#{attr_name}="h4_#{tid}_#{i}"))

        # HTML5 parse + serialize + fragments
        html5_in = %(<!DOCTYPE html><html><body><section id="s#{tid}_#{i}" #{attr_name}="h5_#{tid}_#{i}"><p>#{val.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")}</p></section></body></html>)
        html5_doc = Nokogiri::HTML5(html5_in)
        p5 = html5_doc.at_css("section#s#{tid}_#{i}[#{attr_name}='h5_#{tid}_#{i}'] p")
        refute_nil(p5)
        assert_equal(val, p5.text)
        assert_includes(html5_doc.to_html, %(#{attr_name}="h5_#{tid}_#{i}"))

        frag_xml = Nokogiri::XML::DocumentFragment.parse("<#{tag}>f#{tid}_#{i}</#{tag}>")
        assert_equal("f#{tid}_#{i}", frag_xml.at_xpath(tag).text)
        frag_h4 = Nokogiri::HTML4::DocumentFragment.parse("<div class='f#{tid}'>h4f#{i}</div>")
        assert_equal("h4f#{i}", frag_h4.at_css("div.f#{tid}").text)
        frag_h5 = Nokogiri::HTML5::DocumentFragment.parse("<div class='f#{tid}'>h5f#{i}</div>")
        assert_equal("h5f#{i}", frag_h5.at_css("div.f#{tid}").text)

        # XML::Builder with dynamic tags and attributes
        built = Nokogiri::XML::Builder.new(encoding: "UTF-8") do |xml|
          xml.envelope(worker: tid.to_s) do
            xml.send(:"dyn_tag_#{tid}_#{i}", :"dyn_attr_#{tid}_#{i}" => "b#{tid}_#{i}") do
              xml.text("payload-#{tid}-#{i}")
            end
          end
        end
        built_xml = built.to_xml
        assert_includes(built_xml, %(<dyn_tag_#{tid}_#{i} dyn_attr_#{tid}_#{i}="b#{tid}_#{i}">payload-#{tid}-#{i}</dyn_tag_#{tid}_#{i}>))

        # HTML4::Builder with dynamic classes/attributes
        built_html = Nokogiri::HTML4::Builder.new do |doc|
          doc.div(class: "w#{tid}", :"data-iter" => i.to_s) do
            doc.span("h-#{tid}-#{i}")
          end
        end
        assert_includes(built_html.to_html, %(data-iter="#{i}"))
        assert_includes(built_html.to_html, "<span>h-#{tid}-#{i}</span>")
      end

      tag_cache = Thread.current[:nokogiri_builder_tag_cache]
      attr_cache = Thread.current[:nokogiri_builder_attr_cache]
      assert_operator(tag_cache.size, :<=, Nokogiri::XML::Builder::CACHE_LIMIT) if tag_cache
      assert_operator(attr_cache.size, :<=, Nokogiri::XML::Builder::CACHE_LIMIT) if attr_cache

      :ok
    end

    assert_equal(Array.new(THREADS, :ok), results)
  end

  def test_concurrent_readonly_xpath_css_on_shared_documents
    xml_doc = Nokogiri::XML(SHARED_XML_SOURCE) { |c| c.strict }.freeze
    html4_doc = Nokogiri::HTML4(SHARED_HTML_SOURCE).freeze
    html5_doc = Nokogiri::HTML5(SHARED_HTML_SOURCE).freeze

    handler_class = Class.new do
      def match_prefix(nodes, prefix)
        nodes.find_all { |n| n.text.start_with?(prefix) }
      end
    end

    ns = { "c" => "urn:example:catalog", "m" => "urn:example:meta" }.freeze

    expected_xml = {
      names: xml_doc.xpath("//c:item[@m:rank <= 3]/c:name/text()", ns).map(&:text),
      usd_sum: xml_doc.xpath("sum(//c:price[@currency='USD'])", ns),
      var_sku: xml_doc.xpath("//c:item[@id=$target]/@sku", ns, { target: "b1" }).map(&:value),
      custom_fn: xml_doc.xpath("nokogiri:match_prefix(//c:name, 'Widget')", ns, handler_class.new).map(&:text),
      css_ids: xml_doc.css("section[data-tier='gold'] > item").map { |n| n["id"] },
      c14n: xml_doc.canonicalize(Nokogiri::XML::XML_C14N_EXCLUSIVE_1_0),
      xml_snapshot: xml_doc.to_xml,
    }.freeze

    expected_html4 = {
      active_links: html4_doc.css("ul.items > li.item.active:not(.disabled) a[rel='noopener']").map { |a| [a["href"], a.text] },
      nth_text: html4_doc.css("ul.items > li:nth-child(2n) > span").map(&:text),
      xpath_strong: html4_doc.xpath("//section[@class='summary']//strong/text()").map(&:text),
      html_snapshot: html4_doc.to_html,
    }.freeze

    expected_html5 = {
      active_links: html5_doc.css("ul.items > li.item.active:not(.disabled) a[rel='noopener']").map { |a| [a["href"], a.text] },
      has_span: html5_doc.css("li.item:has(a[href='/p/3']) > span").map(&:text),
      xpath_count: html5_doc.xpath("count(//li[contains(@class, 'item')])"),
      html_snapshot: html5_doc.to_html,
    }.freeze

    results = run_synchronized_threads do |tid|
      handler = handler_class.new
      30.times do |i|
        target_id = i.even? ? "b1" : "a2"
        expected_sku = i.even? ? ["SKU-004"] : ["SKU-002"]

        assert_equal(expected_xml[:names], xml_doc.xpath("//c:item[@m:rank <= 3]/c:name/text()", ns).map(&:text))
        assert_in_delta(expected_xml[:usd_sum], xml_doc.xpath("sum(//c:price[@currency='USD'])", ns), 0.0001)
        assert_equal(expected_sku, xml_doc.xpath("//c:item[@id=$target]/@sku", ns, { target: target_id }).map(&:value))
        assert_equal(expected_xml[:custom_fn], xml_doc.xpath("nokogiri:match_prefix(//c:name, 'Widget')", ns, handler).map(&:text))
        assert_equal(expected_xml[:css_ids], xml_doc.css("section[data-tier='gold'] > item").map { |n| n["id"] })
        if (i % 5) == 0
          assert_equal(expected_xml[:c14n], xml_doc.canonicalize(Nokogiri::XML::XML_C14N_EXCLUSIVE_1_0))
          assert_equal(expected_xml[:xml_snapshot], xml_doc.to_xml)
          assert_equal(expected_html4[:html_snapshot], html4_doc.to_html)
          assert_equal(expected_html5[:html_snapshot], html5_doc.to_html)
        end

        assert_equal(expected_html4[:active_links], html4_doc.css("ul.items > li.item.active:not(.disabled) a[rel='noopener']").map { |a| [a["href"], a.text] })
        assert_equal(expected_html4[:nth_text], html4_doc.css("ul.items > li:nth-child(2n) > span").map(&:text))
        assert_equal(expected_html4[:xpath_strong], html4_doc.xpath("//section[@class='summary']//strong/text()").map(&:text))

        assert_equal(expected_html5[:active_links], html5_doc.css("ul.items > li.item.active:not(.disabled) a[rel='noopener']").map { |a| [a["href"], a.text] })
        assert_equal(expected_html5[:has_span], html5_doc.css("li.item:has(a[href='/p/3']) > span").map(&:text))
        assert_equal(expected_html5[:xpath_count], html5_doc.xpath("count(//li[contains(@class, 'item')])"))
      end

      tid
    end

    assert_equal((0...THREADS).to_a, results)
    assert_equal(expected_html4[:html_snapshot], html4_doc.to_html)
    assert_equal(expected_html5[:html_snapshot], html5_doc.to_html)
  end

  def test_concurrent_shared_xsd_relaxng_dtd_and_xslt
    xsd = Nokogiri::XML::Schema(XSD_SOURCE).freeze
    rng = Nokogiri::XML::RelaxNG(RNG_SOURCE).freeze
    xslt = Nokogiri::XSLT(XSLT_SOURCE).freeze
    dtd_holder = Nokogiri::XML("<!DOCTYPE order [#{DTD_SOURCE}]><order worker='0'><id>1</id><customer>init</customer><amount>1.00</amount></order>").freeze
    dtd = dtd_holder.internal_subset.freeze

    assert_empty(xsd.errors)
    assert_empty(rng.errors)
    refute_nil(dtd)

    results = run_synchronized_threads do |tid|
      20.times do |i|
        order_id = (tid * 100) + i + 1
        customer = "Customer-#{tid}-#{i}"
        amount = format("%d.%02d", tid + 1, i)

        valid_doc = Nokogiri::XML(<<~XML)
          <order worker="#{tid}">
            <id>#{order_id}</id>
            <customer>#{customer}</customer>
            <amount>#{amount}</amount>
          </order>
        XML

        invalid_doc = Nokogiri::XML(<<~XML)
          <order worker="#{tid}">
            <id>not-a-number</id>
            <customer>#{customer}</customer>
            <extra>unexpected</extra>
          </order>
        XML

        assert_empty(xsd.validate(valid_doc), "XSD rejected valid doc in thread #{tid}")
        refute_empty(xsd.validate(invalid_doc), "XSD accepted invalid doc in thread #{tid}")

        assert_empty(rng.validate(valid_doc), "RelaxNG rejected valid doc in thread #{tid}")
        refute_empty(rng.validate(invalid_doc), "RelaxNG accepted invalid doc in thread #{tid}")

        dtd_valid_doc = Nokogiri::XML("<!DOCTYPE order [#{DTD_SOURCE}]><order worker='#{tid}'><id>#{order_id}</id><customer>#{customer}</customer><amount>#{amount}</amount></order>")
        dtd_invalid_doc = Nokogiri::XML("<!DOCTYPE order [#{DTD_SOURCE}]><order><id>#{order_id}</id><extra/></order>")
        assert_empty(dtd.validate(dtd_valid_doc), "DTD rejected valid doc in thread #{tid}")
        refute_empty(dtd.validate(dtd_invalid_doc), "DTD accepted invalid doc in thread #{tid}")

        out = xslt.apply_to(valid_doc, ["worker", "'w#{tid}'", "iter", "'i#{i}'"])
        out_doc = Nokogiri::XML(out)
        receipt = out_doc.root
        assert_equal("receipt", receipt.name)
        assert_equal("w#{tid}", receipt["worker"])
        assert_equal("i#{i}", receipt["iter"])
        assert_equal(order_id.to_s, receipt["order-id"])
        assert_equal(customer, receipt.at_xpath("buyer").text)
        assert_equal(amount, receipt.at_xpath("total").text)
      end

      :ok
    end

    assert_equal(Array.new(THREADS, :ok), results)
  end

  def test_concurrent_xml_reader_and_sax_parsers
    sax_collector_class = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :events

      def initialize
        @events = []
      end

      def start_element(name, attrs = [])
        @events << [:start, name, attrs]
      end

      def characters(str)
        return if str.empty?

        if @events.last && @events.last[0] == :text
          @events.last[1] += str
        else
          @events << [:text, str.dup]
        end
      end

      def end_element(name)
        @events << [:end, name]
      end
    end

    results = run_synchronized_threads do |tid|
      20.times do |i|
        tag = "rec_#{tid}_#{i}"
        xml = %(<batch worker="#{tid}"><#{tag} code="c#{i}">hello-#{tid}-#{i}</#{tag}><leaf>done</leaf></batch>)

        # 1. XML::Reader
        reader = Nokogiri::XML::Reader(xml)
        seen_elements = []
        seen_text = []
        reader.each do |node|
          if node.node_type == Nokogiri::XML::Reader::TYPE_ELEMENT
            seen_elements << [node.name, node.attributes]
          elsif node.node_type == Nokogiri::XML::Reader::TYPE_TEXT
            seen_text << node.value
          end
        end
        assert_equal(
          [["batch", { "worker" => tid.to_s }], [tag, { "code" => "c#{i}" }], ["leaf", {}]],
          seen_elements,
        )
        assert_equal(["hello-#{tid}-#{i}", "done"], seen_text)

        # 2. XML::SAX::Parser
        doc1 = sax_collector_class.new
        Nokogiri::XML::SAX::Parser.new(doc1).parse(xml)
        expected_events = [
          [:start, "batch", [["worker", tid.to_s]]],
          [:start, tag, [["code", "c#{i}"]]],
          [:text, "hello-#{tid}-#{i}"],
          [:end, tag],
          [:start, "leaf", []],
          [:text, "done"],
          [:end, "leaf"],
          [:end, "batch"],
        ]
        assert_equal(expected_events, doc1.events)

        # 3. XML::SAX::PushParser (chunked)
        doc2 = sax_collector_class.new
        push = Nokogiri::XML::SAX::PushParser.new(doc2)
        xml.scan(/.{1,7}/m).each { |chunk| push << chunk }
        push.finish
        assert_equal(expected_events, doc2.events)

        # 4. HTML4::SAX::Parser + PushParser
        html = %(<div id="d#{tid}_#{i}"><p>msg-#{tid}-#{i}</p></div>)
        hdoc1 = sax_collector_class.new
        Nokogiri::HTML4::SAX::Parser.new(hdoc1).parse(html)
        assert_includes(hdoc1.events, [:start, "div", [["id", "d#{tid}_#{i}"]]])
        assert_includes(hdoc1.events, [:text, "msg-#{tid}-#{i}"])

        hdoc2 = sax_collector_class.new
        hpush = Nokogiri::HTML4::SAX::PushParser.new(hdoc2)
        html.scan(/.{1,5}/m).each { |chunk| hpush << chunk }
        hpush.finish
        assert_equal(hdoc1.events, hdoc2.events)
      end

      :ok
    end

    assert_equal(Array.new(THREADS, :ok), results)
  end

  def test_concurrent_selector_cache_clear_and_css_contention
    html_doc = Nokogiri::HTML4(SHARED_HTML_SOURCE)
    xml_doc = Nokogiri::XML(SHARED_XML_SOURCE)

    Nokogiri::CSS::SelectorCache.clear_cache

    results = run_synchronized_threads do |tid|
      if tid < 4
        # 4 threads continually clearing SelectorCache (both in-place and new-object modes)
        80.times do |i|
          Nokogiri::CSS::SelectorCache.clear_cache(i.odd?)
          Thread.pass if (i % 4) == 0
        end
      else
        # 12 threads concurrently running static + dynamic CSS queries & xpath_for
        80.times do |i|
          active = html_doc.css("ul.items > li.item.active:not(.disabled)")
          assert_equal(2, active.size)
          assert_equal(%w[1 3], active.map { |n| n["data-idx"] })

          # Dynamic selector to drive cache inserts and evictions alongside clear_cache
          dyn_sel = "li.item[data-idx='#{(i % 4) + 1}'], div.miss_t#{tid}_#{i}"
          matched = html_doc.css(dyn_sel)
          assert_equal(1, matched.size)
          assert_equal(((i % 4) + 1).to_s, matched.first["data-idx"])

          xpath = Nokogiri::CSS.xpath_for("section.t#{tid} > item.k#{i}[id='x#{i}']")
          assert_equal(1, xpath.size)
          assert_includes(xpath.first, "item")

          gold = xml_doc.css("section[data-tier='gold'] > item")
          assert_equal(3, gold.size)
        end
      end

      :ok
    end

    assert_equal(Array.new(THREADS, :ok), results)
    sel_cache = Nokogiri::CSS::SelectorCache.instance_variable_get(:@cache)
    assert_operator(sel_cache.size, :<=, Nokogiri::CSS::SelectorCache::CACHE_LIMIT)
    Nokogiri::CSS::SelectorCache.clear_cache
  end
end
