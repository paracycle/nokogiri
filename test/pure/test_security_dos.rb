# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureSecurityDosTest < Minitest::Test
  BILLION_LAUGHS_XML = <<~XML
    <!DOCTYPE lolz [
      <!ENTITY lol "lol">
      <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
      <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;">
      <!ENTITY lol4 "&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;">
      <!ENTITY lol5 "&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;">
      <!ENTITY lol6 "&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;">
      <!ENTITY lol7 "&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;">
      <!ENTITY lol8 "&lol7;&lol7;&lol7;&lol7;&lol7;&lol7;&lol7;&lol7;&lol7;&lol7;">
      <!ENTITY lol9 "&lol8;&lol8;&lol8;&lol8;&lol8;&lol8;&lol8;&lol8;&lol8;&lol8;">
    ]>
    <lolz>&lol9;</lolz>
  XML

  def test_billion_laughs_default_and_noent_bounded
    [false, true].each do |use_noent|
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      doc = Nokogiri::XML(BILLION_LAUGHS_XML) { |c| c.noent if use_noent }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

      assert_operator(elapsed, :<, 5.0, "Billion Laughs (noent=#{use_noent}) took too long: #{elapsed}s")
      assert_operator(doc.text.bytesize, :<, 2_000_000, "Billion Laughs expanded excessively")
      refute_empty(doc.errors)
      assert(
        doc.errors.any? { |e| e.message.include?("amplification") },
        "Expected amplification error, got: #{doc.errors.map(&:message).inspect}",
      )
    end
  end

  def test_deep_xml_default_depth_limit_and_huge_parity
    # Boundary: 256 succeeds, 257 halts with XML_ERR_RESOURCE_LIMIT (code 114)
    doc_256 = Nokogiri::XML("<a>" * 256 + "x" + "</a>" * 256)
    assert_empty(doc_256.errors)
    assert_equal("x", doc_256.text)

    doc_5000 = Nokogiri::XML("<a>" * 5000 + "x" + "</a>" * 5000)
    assert_equal(1, doc_5000.errors.size)
    err = doc_5000.errors.first
    assert_instance_of(Nokogiri::XML::SyntaxError, err)
    assert_equal(114, err.code)
    assert_equal(1, err.domain)
    assert_equal(3, err.level)
    assert_includes(err.to_s, "Excessive depth in document: 256, use XML_PARSE_HUGE option")
    assert_equal("", doc_5000.text)

    # Strict mode raises immediately
    strict_err = assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML("<a>" * 257 + "x" + "</a>" * 257) { |c| c.strict }
    end
    assert_equal(114, strict_err.code)

    # HUGE raises limit to 2048 (matching libxml2 2.15.4) and serializes cleanly without SystemStackError
    doc_huge_2048 = Nokogiri::XML("<a>" * 2048 + "x" + "</a>" * 2048) { |c| c.huge }
    assert_empty(doc_huge_2048.errors)
    assert_equal("x", doc_huge_2048.text)
    assert_includes(doc_huge_2048.to_xml, ">x<")

    doc_huge_5000 = Nokogiri::XML("<a>" * 5000 + "x" + "</a>" * 5000) { |c| c.huge }
    assert_equal(1, doc_huge_5000.errors.size)
    assert_equal(114, doc_huge_5000.errors.first.code)
    assert_includes(doc_huge_5000.errors.first.to_s, "Excessive depth in document: 2048, use XML_PARSE_HUGE option")
    assert_operator(doc_huge_5000.to_xml.bytesize, :>, 100_000)
    assert_equal("", doc_huge_5000.text)
    assert_equal(doc_huge_5000.to_xml, doc_huge_5000.dup.to_xml)
  end

  def test_deep_xml_5000_programmatic_serialization_text_dup_inner_html
    doc = Nokogiri::XML::Document.new
    cur = doc
    5000.times do
      el = Nokogiri::XML::Element.new("a", doc)
      cur.add_child(el)
      cur = el
    end
    cur.add_child(Nokogiri::XML::Text.new("deep-leaf", doc))

    assert_equal("deep-leaf", doc.text)
    assert_equal("deep-leaf", doc.inner_text)

    xml_fmt = doc.to_xml
    assert_includes(xml_fmt, "<a>deep-leaf</a>")
    xml_unfmt = doc.to_xml(
      save_with: Nokogiri::XML::Node::SaveOptions::AS_XML | Nokogiri::XML::Node::SaveOptions::NO_DECLARATION,
    )
    assert_equal("<a>" * 5000 + "deep-leaf" + "</a>" * 5000, xml_unfmt.chomp)
    assert_equal(xml_fmt, doc.dup.to_xml)
    assert_equal("<a>" * 4999 + "deep-leaf" + "</a>" * 4999, doc.root.inner_html)
  end

  def test_deep_xml_sax_and_reader_depth_limits
    # SAX Parser
    sax_doc = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :starts, :errors
      def initialize
        @starts = 0
        @errors = []
      end
      def start_element(_name, _attrs = [])
        @starts += 1
      end
      def error(msg)
        @errors << msg
      end
    end

    handler = sax_doc.new
    Nokogiri::XML::SAX::Parser.new(handler).parse("<a>" * 5000 + "x" + "</a>" * 5000)
    assert_equal(257, handler.starts)
    assert_equal(1, handler.errors.size)
    assert_includes(handler.errors.first, "Excessive depth in document:")

    # XML Reader default stops at 256
    reader = Nokogiri::XML::Reader("<a>" * 5000 + "x" + "</a>" * 5000)
    err = assert_raises(Nokogiri::XML::SyntaxError) do
      reader.each { nil }
    end
    assert_equal(114, err.code)
    assert_includes(err.to_s, "Excessive depth in document: 256, use XML_PARSE_HUGE option")

    # XML Reader with HUGE allows 2048
    huge_opts = Nokogiri::XML::ParseOptions::DEFAULT_XML | Nokogiri::XML::ParseOptions::HUGE
    reader_huge = Nokogiri::XML::Reader("<a>" * 2048 + "x" + "</a>" * 2048, nil, nil, huge_opts)
    count = 0
    reader_huge.each { count += 1 }
    assert_equal(4097, count)
    assert_empty(reader_huge.errors)
  end

  def test_deep_html4_5000_parse_and_serialize
    doc = Nokogiri::HTML4("<div>" * 5000 + "x" + "</div>" * 5000)
    assert_equal(1, doc.errors.size)
    assert_equal(114, doc.errors.first.code)
    assert_includes(doc.to_html, "<div>")

    doc_huge = Nokogiri::HTML4("<div>" * 5000 + "x" + "</div>" * 5000) { |c| c.huge }
    assert_equal(1, doc_huge.errors.size)
    assert_operator(doc_huge.to_html.bytesize, :>, 20_000)

    # Programmatically built 5,000-deep HTML4 tree
    prog = Nokogiri::HTML4::Document.new
    cur = prog
    5000.times do
      el = Nokogiri::XML::Element.new("div", prog)
      cur.add_child(el)
      cur = el
    end
    cur.add_child(Nokogiri::XML::Text.new("ok", prog))

    assert_equal("ok", prog.text)
    html = prog.to_html
    assert_includes(html, "<div>ok</div>")
    assert_equal(html, prog.dup.to_html)
    assert_includes(prog.to_xhtml, "<div>ok</div>")
  end

  def test_deep_html5_5000_default_limit_and_unlimited_serialization
    err = assert_raises(ArgumentError) do
      Nokogiri::HTML5("<div>" * 5000 + "x" + "</div>" * 5000)
    end
    assert_includes(err.message, "depth")

    doc = Nokogiri::HTML5("<div>" * 5000 + "x" + "</div>" * 5000, max_tree_depth: -1)
    assert_equal("x", doc.text)
    html = doc.to_html
    assert_includes(html, "<div>x</div>")
    assert_operator(html.bytesize, :>, 55_000)
    assert_equal(html, doc.dup.to_html)
    assert_includes(doc.at_css("body").inner_html, "<div>x</div>")
  end

  def test_deep_xpath_recursion_raises_syntax_error_never_system_stack_error
    doc = Nokogiri::XML("<a/>")

    # Boundary: 499 nested parens/functions/predicates succeed; 500 raise SyntaxError (code 1226)
    assert_equal(1.0, doc.xpath("(" * 499 + "1" + ")" * 499))

    [
      "(" * 500 + "1" + ")" * 500,
      "(" * 2000 + "1" + ")" * 2000,
      "not(" * 2000 + "1" + ")" * 2000,
      "a" + "[a" * 2000 + "]" * 2000,
      "1" + "+1" * 5000,
      "a" + "|a" * 5000,
      "1" + "=1" * 5000,
      "1" + "<1" * 5000,
    ].each do |expr|
      err = assert_raises(Nokogiri::XML::XPath::SyntaxError, "Expected XPath::SyntaxError for #{expr[0, 30]}") do
        doc.xpath(expr)
      end
      assert_equal(1226, err.code)
      assert_equal(12, err.domain)
      assert_equal(2, err.level)
      assert_includes(err.to_s, "Recursion limit exceeded")
    end

    # Non-recursive chains stay safe
    assert_equal(1.0, doc.xpath("-" * 2000 + "1"))
    assert_equal(1, doc.xpath("a" + "[1]" * 2000).size)
    assert_equal(1, doc.xpath("a" + "|a" * 3000).size)
  end

  def test_deep_css_1000_combinators_safe
    doc = Nokogiri::XML("<a/>")
    css = "a > " * 1000 + "a"
    result = doc.css(css)
    assert_instance_of(Nokogiri::XML::NodeSet, result)
    assert_empty(result)
  end

  def test_xslt_infinite_template_recursion_raises_runtime_error
    xsl = Nokogiri::XSLT(<<~XSL)
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template name="loop">
          <xsl:call-template name="loop"/>
        </xsl:template>
        <xsl:template match="/">
          <xsl:call-template name="loop"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL

    err = assert_raises(RuntimeError) do
      xsl.transform(Nokogiri::XML("<a/>"))
    end
    refute_instance_of(SystemStackError, err)
    assert_match(/recursion|depth/i, err.message)
  end

  def test_html5_adoption_agency_bomb
    assert_raises(ArgumentError) do
      Nokogiri::HTML5("<b><a>" * 3000)
    end

    doc = Nokogiri::HTML5("<b><a>" * 3000, max_tree_depth: -1)
    html = doc.to_html
    assert_operator(html.bytesize, :>, 60_000)
  end

  def test_xxe_file_default_not_expanded_and_http_noent_blocked_under_nonet
    # file:// under default options (no NOENT) is never expanded
    file_xxe = '<!DOCTYPE x [<!ENTITY ext SYSTEM "file:///etc/hosts">]><x>&ext;</x>'
    doc_file = Nokogiri::XML(file_xxe)
    assert_equal("", doc_file.text)
    assert_includes(doc_file.root.to_xml, "&ext;")

    # http:// with NOENT under default NONET makes zero network connections and records network attempt error
    http_xxe = '<!DOCTYPE x [<!ENTITY ext SYSTEM "http://127.0.0.1:1/x">]><x>&ext;</x>'
    doc_http = Nokogiri::XML(http_xxe) { |c| c.noent }
    assert_equal("", doc_http.text)
    assert_equal(1, doc_http.errors.size)
    err = doc_http.errors.first
    assert_equal(1543, err.code)
    assert_equal(8, err.domain)
    assert_equal(2, err.level)
    assert_includes(err.to_s, "Attempt to load network entity")

    # http:// external DTD under DTDLOAD + default NONET also blocked with error
    dtd_xxe = '<!DOCTYPE x SYSTEM "http://127.0.0.1:1/x.dtd"><x/>'
    doc_dtd = Nokogiri::XML(dtd_xxe) { |c| c.dtdload }
    assert_equal(1, doc_dtd.errors.size)
    assert_equal(1543, doc_dtd.errors.first.code)
    assert_includes(doc_dtd.errors.first.to_s, "Attempt to load network entity")
  end

  def test_builder_and_selector_thread_local_caches_stay_bounded
    Thread.current[:nokogiri_builder_tag_cache]&.clear
    Thread.current[:nokogiri_builder_attr_cache]&.clear

    Nokogiri::XML::Builder.new do |xml|
      xml.root do
        2500.times do |i|
          xml.send(:"dyn_tag_#{i}", :"dyn_attr_#{i}" => i.to_s)
        end
      end
    end

    tag_cache = Thread.current[:nokogiri_builder_tag_cache]
    attr_cache = Thread.current[:nokogiri_builder_attr_cache]
    assert_operator(tag_cache.size, :<=, Nokogiri::XML::Builder::CACHE_LIMIT)
    assert_operator(attr_cache.size, :<=, Nokogiri::XML::Builder::CACHE_LIMIT)
    assert_operator(tag_cache.size, :>, 0)
    assert_operator(attr_cache.size, :>, 0)

    # Verify SelectorCache is bounded too
    Nokogiri::CSS::SelectorCache.clear_cache
    2500.times do |i|
      Nokogiri::CSS.xpath_for("div.c#{i}")
    end
    sel_cache = Nokogiri::CSS::SelectorCache.instance_variable_get(:@cache)
    assert_operator(sel_cache.size, :<=, Nokogiri::CSS::SelectorCache::CACHE_LIMIT)
    Nokogiri::CSS::SelectorCache.clear_cache
  end
end
