# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "nokogiri"

class PureDifferentialRegressionsTest < Minitest::Test
  class ChunkedIO
    def initialize(chunks)
      @chunks = chunks.dup
    end

    def read(len = nil, outbuf = nil)
      if @chunks.empty?
        if len
          outbuf&.clear
          return nil
        end
        return outbuf ? outbuf.clear : +""
      end

      chunk = @chunks.shift
      if len && chunk.bytesize > len
        @chunks.unshift(chunk.byteslice(len..-1))
        chunk = chunk.byteslice(0, len)
      end

      outbuf ? outbuf.replace(chunk) : chunk
    end
  end

  class XmlSaxCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors

    def initialize
      super
      @events = []
      @errors = []
    end

    def start_element_namespace(name, attrs = [], prefix = nil, uri = nil, ns = [])
      @events << [:se, name, attrs.map { |a| [a.localname, a.prefix, a.uri, a.value] }, prefix, uri, ns]
    end

    def end_element_namespace(name, prefix = nil, uri = nil)
      @events << [:ee, name, prefix, uri]
    end

    def characters(str)
      if !@events.empty? && @events.last[0] == :ch
        @events.last[1] = @events.last[1] + str
      else
        @events << [:ch, +str]
      end
    end

    def processing_instruction(name, content)
      @events << [:pi, name, content]
    end

    def error(msg)
      @errors << msg
    end
  end

  class Html4SaxCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors

    def initialize
      super
      @events = []
      @errors = []
    end

    def start_element(name, attrs = [])
      @events << [:se, name, attrs]
    end

    def end_element(name)
      @events << [:ee, name]
    end

    def characters(str)
      if !@events.empty? && @events.last[0] == :ch
        @events.last[1] = @events.last[1] + str
      else
        @events << [:ch, +str]
      end
    end

    def cdata_block(str)
      if !@events.empty? && @events.last[0] == :cd
        @events.last[1] = @events.last[1] + str
      else
        @events << [:cd, +str]
      end
    end

    def error(msg)
      @errors << msg
    end
  end

  # --- Batch A: Ractor Safety ---

  def test_ractor_text_merge_dup_css_and_xpath_isolation
    skip("Ractor not available") unless defined?(Ractor)
    skip("Native Nokogiri C extension is not Ractor-safe") unless Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?

    ractors = Array.new(2) do
      Ractor.new do
        doc = Nokogiri::XML("<root><a id='1'>hello</a><b class='beta'>world</b></root>")
        a = doc.at_xpath("//a")
        t1 = doc.create_text_node(" ")
        t2 = doc.create_text_node("there")
        a.add_child(t1)
        a.add_child(t2)
        dup_node = a.dup(1)
        css_hits = doc.css(".beta:nth-last-of-type(1)").map(&:name)
        xpath_hits = doc.xpath("//*[self::a or self::b]").map(&:name)
        [a.text, dup_node.text, t2.pointer_id == a.children.first.pointer_id, css_hits, xpath_hits]
      end
    end

    results = ractors.map { |r| r.respond_to?(:value) ? r.value : r.take }
    results.each do |res|
      assert_equal("hello there", res[0])
      assert_equal("hello there", res[1])
      assert_equal(true, res[2])
      assert_equal(["b"], res[3])
      assert_equal(%w[a b], res[4])
    end
  end

  # --- Batch B: HTML5 Parser & Fragment ---

  def test_html5_doctype_and_malformed_attr_name_utf8_encoding
    doc = Nokogiri::HTML5::Document.parse("<!DOCTYPE")
    dtd = doc.internal_subset
    refute_nil(dtd)
    assert_equal("", dtd.name)
    assert_equal(Encoding::UTF_8, dtd.name.encoding)

    frag = Nokogiri::HTML5::DocumentFragment.parse('<i =""5><')
    attr = frag.children.first.attribute_nodes.first
    refute_nil(attr)
    assert_equal('=""5', attr.name)
    assert_equal(Encoding::UTF_8, attr.name.encoding)
  end

  def test_html5_eof_comment_trailing_dash
    assert_equal("i", Nokogiri::HTML5::DocumentFragment.parse("<!--i-").children.first.content)
    assert_equal(" ", Nokogiri::HTML5::DocumentFragment.parse("<!-- -").children.first.content)
    assert_equal("", Nokogiri::HTML5::DocumentFragment.parse("<!---").children.first.content)
    assert_equal("i", Nokogiri::HTML5::DocumentFragment.parse("<!--i--").children.first.content)
    assert_equal("i", Nokogiri::HTML5::DocumentFragment.parse("<!--i--!").children.first.content)
  end

  def test_html5_fragment_attaches_foreign_namespaces_only_where_used
    frag1 = Nokogiri::HTML5::DocumentFragment.parse("<span></span><svg />")
    assert_empty(frag1.children[0].namespace_definitions)
    assert_equal([["svg", "http://www.w3.org/2000/svg"]], frag1.children[1].namespace_definitions.map { |n| [n.prefix, n.href] })

    frag2 = Nokogiri::HTML5::DocumentFragment.parse("<div><svg/></div><span></span>")
    assert_equal([["svg", "http://www.w3.org/2000/svg"]], frag2.children[0].namespace_definitions.map { |n| [n.prefix, n.href] })
    assert_empty(frag2.children[1].namespace_definitions)
  end

  def test_html5_option_and_optgroup_reconstruct_active_formatting_elements
    frag1 = Nokogiri::HTML5::DocumentFragment.parse("<option <i>v<i>valu</option><option>")
    assert_equal('<option <i="">v<i>valu</i></option><i><option></option></i>', frag1.to_html)

    frag2 = Nokogiri::HTML5::DocumentFragment.parse("<optgroup>a<optgroup>b")
    assert_equal("<optgroup>a<optgroup>b</optgroup></optgroup>", frag2.to_html)

    frag3 = Nokogiri::HTML5::DocumentFragment.parse("<optgroup><i>a</optgroup><optgroup>b")
    assert_equal("<optgroup><i>a</i></optgroup><i><optgroup>b</optgroup></i>", frag3.to_html)
  end

  # --- Batch C: XPath 1.0 & CSS 3 ---

  def test_xpath_descendant_child_and_non_element_predicates_document_order
    doc_h5 = Nokogiri::HTML5("<!DOCTYPE html><html><head></head><body><li class=\"c\">4</li>\n</body></html>")
    assert_equal(
      [["li", "4"], ["body", "\n"]],
      doc_h5.xpath("//node()/descendant::text()[last()]").map { |n| [n.parent.name, n.content] },
    )
    assert_equal(
      [["html", "4\n"], ["body", "4\n"], ["text", "4"], ["text", "\n"]],
      doc_h5.xpath("//child::node()[last()]").map { |n| [n.name, n.content] },
    )

    doc_xml = Nokogiri::XML("<root><item><name>Dave</name><score>NaN</score></item>\n</root>")
    assert_equal(
      [[1, "score"], [3, "text"]],
      doc_xml.xpath("//node()[position() > 1]").map { |n| [n.type, n.name] },
    )
  end

  def test_xpath_floor_and_ceiling_preserve_negative_zero
    doc = Nokogiri::XML("<root/>")
    fl = doc.xpath("floor(-0)")
    cl = doc.xpath("ceiling(-0)")
    cl_half = doc.xpath("ceiling(-0.5)")
    assert_equal(-Float::INFINITY, 1.0 / fl)
    assert_equal(-Float::INFINITY, 1.0 / cl)
    assert_equal(-Float::INFINITY, 1.0 / cl_half)
  end

  def test_xpath_string_functions_return_utf8_encoding
    doc = Nokogiri::XML("<root><a>hello world</a></root>")
    s1 = doc.xpath("concat(string((//*)[2]), '-', 'end')")
    s2 = doc.xpath("translate(string((//*)[2]), 'aeiou ', 'AEIOU_')")
    s3 = doc.xpath("normalize-space(string((//*)[2]))")
    assert_equal(Encoding::UTF_8, s1.encoding)
    assert_equal(Encoding::UTF_8, s2.encoding)
    assert_equal(Encoding::UTF_8, s3.encoding)
    assert_equal("hello world-end", s1)
    assert_equal("hEllO_wOrld", s2)
    assert_equal("hello world", s3)
  end

  def test_xpath_namespace_axis_multiplicity_and_order
    doc_h5 = Nokogiri::HTML5("<!DOCTYPE html><html><head></head><body></body></html>")
    ns_h5 = doc_h5.xpath("//*/namespace::*").map { |n| [n.prefix, n.href] }
    assert_equal(3, ns_h5.length)
    assert_equal([["xml", "http://www.w3.org/XML/1998/namespace"]] * 3, ns_h5)

    doc_xml = Nokogiri::XML('<r xmlns="u:def" xmlns:a="u:a" xmlns:b="u:b"><c xmlns:a="u:a2" xmlns:d="u:d"/></r>')
    assert_equal(
      [["xml", "http://www.w3.org/XML/1998/namespace"], ["b", "u:b"], ["a", "u:a"], [nil, "u:def"]],
      doc_xml.root.xpath("namespace::*").map { |n| [n.prefix, n.href] },
    )
    assert_equal(
      [["xml", "http://www.w3.org/XML/1998/namespace"], ["b", "u:b"], [nil, "u:def"], ["d", "u:d"], ["a", "u:a2"]],
      doc_xml.root.children.first.xpath("namespace::*").map { |n| [n.prefix, n.href] },
    )
  end

  def test_xpath_undefined_prefix_on_later_step_and_short_circuit
    doc = Nokogiri::XML('<root xmlns:a="urn:a"><a:item/></root>')
    assert_raises(Nokogiri::XML::XPath::SyntaxError) do
      doc.xpath("/self::a:item/d:score")
    end
    assert_raises(Nokogiri::XML::XPath::SyntaxError) do
      doc.xpath("/preceding::a:item/d:score")
    end
    assert_equal(false, doc.xpath("false() and //d:score"))
  end

  def test_css_last_of_type_document_order_and_wildcard_namespace_syntax_error
    doc = Nokogiri::HTML5("<!DOCTYPE html><html><head></head><body><article><h2>A</h2><p>B</p></article><li>4</li></body></html>")
    assert_equal(%w[html body p li], doc.css(":last-of-type").map(&:name))
    assert_equal(%w[html body p li], doc.css(":last-of-type:not(:empty)").map(&:name))
    assert_equal(%w[body p li], doc.css(":nth-of-type(even)").map(&:name))

    assert_raises(Nokogiri::CSS::SyntaxError) { Nokogiri::CSS.xpath_for("*|item") }
  end

  # --- Batch D: Streaming Parsers (XML::Reader, XML SAX PushParser, HTML4 SAX PushParser) ---

  def test_xml_reader_io_chunk_boundaries_and_shift_jis
    xml = '<root><item er="">t</item></root>'
    io = ChunkedIO.new(xml.scan(/.{1,2}/m))
    rows = Nokogiri::XML::Reader.from_io(io).map { |n| [n.node_type, n.name, n.value, n.attribute_hash] }
    assert_equal(
      [
        [1, "root", nil, {}],
        [1, "item", nil, { "er" => "" }],
        [3, "#text", "t", {}],
        [15, "item", nil, { "er" => "" }],
        [15, "root", nil, {}],
      ],
      rows,
    )

    sjis = "<?xml version=\"1.0\" encoding=\"Shift_JIS\"?>\n<root>\x82\xB1\x82\xBF\x82\xCD</root>".b
    io_sjis = ChunkedIO.new(sjis.bytes.map { |b| [b].pack("C") })
    texts = []
    Nokogiri::XML::Reader.from_io(io_sjis).each { |n| texts << n.value if n.node_type == Nokogiri::XML::Reader::TYPE_TEXT }
    assert_equal(["こちは"], texts)
  end

  def test_xml_reader_empty_pi_entity_ref_and_truncated_doctype
    rows = Nokogiri::XML::Reader("<root><?pi?><?pi   ?></root>").map { |n| [n.node_type, n.name, n.value] }
    assert_equal([[1, "root", nil], [7, "pi", nil], [7, "pi", ""], [15, "root", nil]], rows)

    dtd_xml = '<!DOCTYPE ro [<!ENTITY e "aaaaa">]><root><item>  &e;</item></root>'
    r_def = Nokogiri::XML::Reader(dtd_xml).map { |n| [n.node_type, n.name, n.value] }
    assert_equal(
      [
        [10, "ro", nil],
        [1, "root", nil],
        [1, "item", nil],
        [14, "#text", "  "],
        [5, "e", nil],
        [15, "item", nil],
        [15, "root", nil],
      ],
      r_def,
    )

    r_noent = Nokogiri::XML::Reader(
      dtd_xml, nil, nil,
      Nokogiri::XML::ParseOptions::DEFAULT_XML | Nokogiri::XML::ParseOptions::NOENT,
    ).map { |n| [n.node_type, n.name, n.value] }
    assert_equal(3, r_noent[3][0])
    assert_equal("  aaaaa", r_noent[3][2])

    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML::Reader.from_io(ChunkedIO.new(["<!DOC", "TYPE"])).each {}
    end
  end

  def test_xml_sax_push_shift_jis_pi_attlist_entity_markup_and_billion_laughs
    # 1. 1-byte chunked Shift_JIS
    sjis = "<?xml version=\"1.0\" encoding=\"Shift_JIS\"?>\n<root>\x82\xB1\x82\xBF\x82\xCD</root>\n".b
    col1 = XmlSaxCollector.new
    p1 = Nokogiri::XML::SAX::PushParser.new(col1)
    sjis.bytes.each { |b| p1 << [b].pack("C") }
    p1.finish
    assert_equal([[:se, "root", [], nil, nil, []], [:ch, "こちは"], [:ee, "root", nil, nil]], col1.events)

    # 2. Empty PI nil vs "" and CR normalization
    col2 = XmlSaxCollector.new
    p2 = Nokogiri::XML::SAX::PushParser.new(col2)
    "<r><?pi?><?pi   ?><?pi aa\r?></r>".bytes.each { |b| p2 << [b].pack("C") }
    p2.finish
    pis = col2.events.select { |e| e[0] == :pi }
    assert_equal([[:pi, "pi", nil], [:pi, "pi", ""], [:pi, "pi", "aa\n"]], pis)

    # 3. ATTLIST default attr + xmlns:* fixed default not duplicated as regular attr + entity markup
    dtd_xml = <<~XML
      <!DOCTYPE root [
        <!ENTITY ent "<sub k='1'>ok</sub>">
        <!ATTLIST item status CDATA "open" xmlns:xenc CDATA #FIXED "http://example.org/xenc">
      ]>
      <root><item>&ent;</item></root>
    XML
    col3 = XmlSaxCollector.new
    p3 = Nokogiri::XML::SAX::PushParser.new(col3)
    dtd_xml.bytes.each { |b| p3 << [b].pack("C") }
    p3.finish
    item_se = col3.events.find { |e| e[0] == :se && e[1] == "item" }
    assert_equal([["status", nil, nil, "open"]], item_se[2])
    sub_se = col3.events.find { |e| e[0] == :se && e[1] == "sub" }
    assert_equal([:se, "sub", [["k", nil, nil, "1"]], nil, nil, []], sub_se)

    # 4. Billion Laughs fails fast with SyntaxError (never hangs)
    bomb = <<~XML
      <!DOCTYPE lolz [
        <!ENTITY lol "lol">
        <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;">
        <!ENTITY lol4 "&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;">
        <!ENTITY lol5 "&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;&lol4;">
        <!ENTITY lol6 "&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;&lol5;">
        <!ENTITY lol7 "&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;&lol6;">
      ]>
      <lolz>&lol7;</lolz>
    XML
    col4 = XmlSaxCollector.new
    p4 = Nokogiri::XML::SAX::PushParser.new(col4)
    assert_raises(Nokogiri::XML::SyntaxError) do
      p4 << bomb
      p4.finish
    end
  end

  def test_html4_sax_push_split_multibyte_and_eof_edge_cases
    # 1. Split 4-byte emoji + trailing '&a' must not raise IndexError or corrupt emoji
    raw = "<!DOCTYPE html><html><body><p>aaaaaaaaaaaaaaaaaaaa\xF0\x9F\x9A\x80 &a".b
    col1 = Html4SaxCollector.new
    p1 = Nokogiri::HTML4::SAX::PushParser.new(col1)
    pos = 0
    [6, 2, 1, 11, 11, 11, 1, 10, 20].each do |sz|
      break if pos >= raw.bytesize
      p1 << raw.byteslice(pos, sz)
      pos += sz
    end
    p1.finish
    ch = col1.events.find { |e| e[0] == :ch }
    assert_equal("aaaaaaaaaaaaaaaaaaaa🚀 &a", ch[1])

    # 2. Unclosed start tag at EOF discarded without start_element("h")
    col2 = Html4SaxCollector.new
    p2 = Nokogiri::HTML4::SAX::PushParser.new(col2)
    p2 << "<h"
    p2.finish
    assert_equal([[:se, "html", []], [:se, "body", []], [:ee, "body"], [:ee, "html"]], col2.events)

    # 3. Closed unexpected end tag raises SyntaxError; unclosed </o at EOF does not
    col3 = Html4SaxCollector.new
    p3 = Nokogiri::HTML4::SAX::PushParser.new(col3)
    assert_raises(Nokogiri::XML::SyntaxError) do
      p3 << "</n>"
      p3.finish
    end

    col4 = Html4SaxCollector.new
    p4 = Nokogiri::HTML4::SAX::PushParser.new(col4)
    p4 << "</o"
    p4.finish
    assert_empty(col4.events)

    # 4. Semicolon-less HTML4 entity in 1-byte push chunks + <script> emits cdata_block
    col5 = Html4SaxCollector.new
    p5 = Nokogiri::HTML4::SAX::PushParser.new(col5)
    "&amp".bytes.each { |b| p5 << [b].pack("C") }
    p5.finish
    assert_equal("&", col5.events.find { |e| e[0] == :ch }[1])

    col6 = Html4SaxCollector.new
    p6 = Nokogiri::HTML4::SAX::PushParser.new(col6)
    "<script>var x=1;</script>".bytes.each { |b| p6 << [b].pack("C") }
    p6.finish
    assert_includes(col6.events, [:cd, "var x=1;"])
  end

  # --- Batch E: XML Parser, Serializer & C14N ---

  def test_xml_malformed_colon_attr_and_invalid_encoding_decl_no_crash
    doc1 = Nokogiri::XML('<rt ns="t":="')
    assert_equal("rt", doc1.root.name)
    assert_equal("t", doc1.root["ns"])

    doc2 = Nokogiri::XML("<?xml encoding=\"-\xC38\"?>".b.force_encoding(Encoding::UTF_8))
    refute_nil(doc2)

    doc3 = Nokogiri::XML("<?xml encoding=\"UNKNOWN-1\"?>\n<a\xE9/>".b.force_encoding(Encoding::UTF_8))
    refute_nil(doc3)

    frag_dt = Nokogiri::XML::DocumentFragment.parse("<!DOCTYPEo")
    refute_nil(frag_dt)

    assert_equal("<?xml version=\"1.0\"?>\n", Nokogiri::XML("").to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XHTML))
  end

  def test_xml_strict_rejects_invalid_control_char_in_pcdata
    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML::Document.parse("<root><item>aaa\x01</item></root>", nil, nil, Nokogiri::XML::ParseOptions::STRICT)
    end
  end

  def test_xml_pi_spacing_non_ascii_escaping_cdata_split_and_c14n_entity_ref
    d_nosp = Nokogiri::XML("<r><?pi?></r>")
    d_sp   = Nokogiri::XML("<r><?pi ?></r>")
    assert_equal("", d_nosp.at_xpath("//processing-instruction()").content)
    assert_equal("", d_sp.at_xpath("//processing-instruction()").content)
    assert_includes(d_nosp.to_xml, "<?pi?>")
    assert_includes(d_sp.to_xml, "<?pi ?>")

    # Encoding == nil escapes non-ASCII text & attrs as uppercase hex; explicit UTF-8 keeps UTF-8
    d_nil = Nokogiri::XML('<r a="å">€🚀</r>')
    assert_nil(d_nil.encoding)
    assert_equal("<?xml version=\"1.0\"?>\n<r a=\"&#xE5;\">&#x20AC;&#x1F680;</r>\n", d_nil.to_xml)
    assert_equal("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<r a=\"å\">€🚀</r>\n", d_nil.to_xml(encoding: "UTF-8"))
    assert_equal("&#xFF;", Nokogiri::XML::DocumentFragment.parse("&#xFF;").to_xml)

    # CDATA containing ']]>' splits into valid XML
    d_cd = Nokogiri::XML("<r/>")
    d_cd.root.add_child(d_cd.create_cdata("a]]>b"))
    assert_equal("<?xml version=\"1.0\"?>\n<r><![CDATA[a]]]]><![CDATA[>b]]></r>\n", d_cd.to_xml)

    # C14N fails cleanly on unexpanded/undefined entity reference
    assert_raises(RuntimeError) { Nokogiri::XML("<m>&g;</m>").canonicalize }
  end

  # --- Batch F: HTML4 Parser & Serializer ---

  def test_html4_to_html_format_no_xml_decl_and_meta_charset
    doc = Nokogiri::HTML4("h")
    out = doc.to_html(save_with: Nokogiri::XML::Node::SaveOptions::FORMAT)
    refute_match(/\A<\?xml/, out)
    assert_includes(out, "<html><body>h</body></html>")

    head_out = Nokogiri::HTML4("<head>").to_html
    assert_includes(head_out, '<head><meta charset="UTF-8"></head>')

    frag_meta = Nokogiri::HTML4.fragment('<meta charset="x">').to_html
    assert_equal('<meta charset="UTF-8">', frag_meta)
  end

  def test_html4_leading_ws_entities_end_slash_doctype_and_rcdata_cr
    assert_equal("H", Nokogiri::HTML4(" H").at_css("body").text)
    assert_equal(" H", Nokogiri::HTML4("<html><body> H</body></html>").at_css("body").text)
    assert_equal(" H", Nokogiri::HTML4.fragment(" H").text)

    assert_equal("© ©x ©=1 & & < > \" \u00A0", Nokogiri::HTML4.fragment("&copy &copyx &copy=1 &amp &amp; &lt &gt &quot &nbsp").text)
    assert_equal("a&copy=1&amp=2©", Nokogiri::HTML4.fragment('<a href="a&copy=1&amp=2&copy">x</a>').at_css("a")["href"])
    assert_equal("\uFFFD\uFFFD\uFFFD\uFFFD", Nokogiri::HTML4.fragment("&#0&#x0;&#xD800;&#x110000;").text)

    assert_equal("</", Nokogiri::HTML4.fragment("</").text)
    assert_equal("k</", Nokogiri::HTML4.fragment("<a>k</").at_css("a").text)
    assert_empty(Nokogiri::HTML4.fragment("</>").children)
    cmt = Nokogiri::HTML4.fragment("</3").children.first
    assert_predicate(cmt, :comment?)
    assert_equal("3", cmt.content)

    dtd_upper = Nokogiri::HTML4('<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01//EN" "http://www.w3.org/TR/html4/strict.dtd"><html><body>x</body></html>')
    assert_equal("HTML", dtd_upper.internal_subset.name)
    dtd_bare = Nokogiri::HTML4("<!DOCTYPE")
    assert_nil(dtd_bare.internal_subset.name)

    assert_equal("\n", Nokogiri::HTML4("<title>\r").at_css("title").text)
    assert_equal("\n", Nokogiri::HTML4.fragment("<!\r").children.first.content)
    assert_equal("", Nokogiri::HTML4.fragment("<!---").children.first.content)
  end

  def test_html4_serializer_uri_attrs_void_children_and_to_xhtml
    # URI attrs preserve leading ASCII ws and percent-encode subsequent control/space/non-ASCII without escaping '<'
    out = Nokogiri::HTML4('<a href="h b" title="a<b>c">x</a><a href="http://ex.com/å">y</a><p href="a<==3">z</p><a href="m' + "\x01" + '">w</a><a href="' + "\n" + '#foo">l</a><a href=" #foo ">s</a>').to_html
    assert_includes(out, 'href="h%20b" title="a&lt;b&gt;c"')
    assert_includes(out, 'href="http://ex.com/%C3%A5"')
    assert_includes(out, 'href="a<==3"')
    assert_includes(out, 'href="m%01"')
    assert_includes(out, "href=\"\n#foo\"")
    assert_includes(out, 'href=" #foo%20"')

    # Void element with DOM-added child still serializes as void tag without closing tag
    doc = Nokogiri::HTML4("<html><body><br></body></html>")
    doc.at_css("br").add_child(doc.create_element("x"))
    assert_includes(doc.to_html, "<body><br></body>")

    # to_xhtml self-closes empty elements without XHTML DTD, suppresses indent in mixed content, escapes ctrl chars & CDATA ']]>'
    assert_includes(Nokogiri::HTML4("<b").to_xhtml, "<body/>")
    assert_equal("<div></div><br /><p></p>", Nokogiri::HTML4.fragment("<div></div><br><p></p>").to_xhtml)
    assert_includes(Nokogiri::HTML4("><t><r><td>1").to_xhtml, "<body>&gt;<t><r><td>1</td></r></t></body>")
    assert_includes(Nokogiri::HTML4("\v").to_xhtml, "<body>&#xFFFD;</body>")
    assert_includes(Nokogiri::HTML4("><v da=\x01ml>").to_xhtml, 'da="&#xFFFD;ml"')
    assert_includes(Nokogiri::HTML4("<script>]]>").to_xhtml, "<![CDATA[]]]]><![CDATA[>]]>")
  end

  # --- Batch G: Stateful DOM Mutations & Namespace Reconciliation ---

  def test_dom_reparenting_validation_and_decl_guards
    doc = Nokogiri::XML('<!DOCTYPE root [<!ENTITY ent "v"><!ATTLIST item d CDATA "def">]><root><a>text</a><!-- c --><![CDATA[cd]]><?pi hi?></root>')
    dtd = doc.internal_subset
    ent_decl = dtd.children[0]
    attr_decl = dtd.children[1]
    txt = doc.at_xpath("//a").children[0]
    cmt = doc.root.children[1]
    cd  = doc.root.children[2]
    pi  = doc.root.children[3]

    [dtd, ent_decl, attr_decl, txt, cmt, cd, pi].each do |target|
      assert_raises(ArgumentError, "Expected ArgumentError adding child to #{target.class}") do
        target.add_child(doc.create_element("x"))
      end
    end

    [dtd, ent_decl, attr_decl].each do |child|
      assert_raises(ArgumentError, "Expected ArgumentError reparenting #{child.class} into Element") do
        doc.root.add_child(child)
      end
    end

    assert_raises(RuntimeError) { ent_decl.before("<x/>") }
    assert_raises(RuntimeError) { attr_decl.replace("<x/>") }
  end

  def test_dom_xmlns_attr_dup_levels_add_ns_def_content_eq_and_ns_hoist
    # 1. []= with xmlns / xmlns:z sets plain attributes, not namespace_definitions
    d1 = Nokogiri::XML("<root><a/></root>")
    a = d1.at_xpath("//a")
    a["xmlns:z"] = "1"
    a["xmlns"] = "urn:x"
    assert_empty(a.namespace_definitions)
    assert_equal([["xmlns:z", "1"], ["xmlns", "urn:x"]], a.attribute_nodes.map { |x| [x.name, x.value] })

    # 2. dup(0) vs dup(1) vs dup(2)
    d2 = Nokogiri::XML('<root xmlns:a="urn:a"><a:item id="1">hi</a:item></root>')
    item = d2.root.children.first
    c0 = item.dup(0)
    assert_nil(c0.namespace)
    assert_empty(c0.namespace_definitions)
    assert_empty(c0.attribute_nodes)
    assert_empty(c0.children)

    c2 = item.dup(2)
    assert_equal("a", c2.namespace.prefix)
    assert_equal(["id"], c2.attribute_nodes.map(&:name))
    assert_empty(c2.children)

    c1 = item.dup(1)
    assert_equal("a", c1.namespace.prefix)
    assert_equal([["a", "urn:a"]], c1.namespace_definitions.map { |n| [n.prefix, n.href] })
    assert_equal(["id"], c1.attribute_nodes.map(&:name))
    assert_equal(1, c1.children.length)

    # 3. add_namespace_definition reuses in-scope prefix and sets element namespace for nil prefix
    d3 = Nokogiri::XML('<root xmlns="urn:def" xmlns:a="urn:a"><a:child/></root>')
    ns_root = d3.root.add_namespace_definition(nil, "urn:new")
    assert_equal("urn:def", ns_root.href)
    a_child = d3.root.children.first
    ns_child = a_child.add_namespace_definition(nil, "urn:sub")
    assert_equal("urn:def", ns_child.href)
    assert_empty(a_child.namespace_definitions)
    assert_nil(a_child.namespace.prefix)
    assert_equal("urn:def", a_child.namespace.href)

    # 4. Comment/PI content= escapes XML special chars; DTD content= clears without adding Text
    d4 = Nokogiri::XML('<!DOCTYPE root [<!ENTITY e "v">]><root><!-- c --><?pi hi?><![CDATA[cd]]>txt</root>')
    d4.root.children[0].content = "a & b < c > d"
    d4.root.children[1].content = "a & b < c > d"
    d4.root.children[2].content = "a & b < c > d"
    d4.root.children[3].content = "a & b < c > d"
    assert_equal("a &amp; b &lt; c &gt; d", d4.root.children[0].content)
    assert_equal("a &amp; b &lt; c &gt; d", d4.root.children[1].content)
    assert_equal("a & b < c > d", d4.root.children[2].content)
    assert_equal("a & b < c > d", d4.root.children[3].content)
    d4.internal_subset.content = "ignored"
    assert_empty(d4.internal_subset.children)

    # 5. Cross-document adoption: EntityRef content reset & namespace hoisting onto subtree root
    src = Nokogiri::XML('<!DOCTYPE d [<!ENTITY ent "val&amp;1">]><d xmlns:a="urn:a"><wrap><a:sub/>&ent;</wrap></d>')
    dst = Nokogiri::XML("<root/>")
    dst.root.add_child(src.root.children.first)
    wrap = dst.root.children.first
    assert_equal([["a", "urn:a"]], wrap.namespace_definitions.map { |n| [n.prefix, n.href] })
    assert_empty(wrap.children[0].namespace_definitions)
    assert_equal("", wrap.children[1].content)

    # 6. Empty default namespace xmlns="" inheritance on add_child
    d6 = Nokogiri::XML('<root xmlns="urn:def"><sub xmlns=""/></root>')
    sub = d6.root.children.first
    sub.add_child(d6.create_element("added"))
    assert_equal("", sub.children.first.namespace.href)

    # 7. HTML4 element with non-nil namespace suppresses HTML non-inline formatting newlines
    dh = Nokogiri::HTML4("<!DOCTYPE html><html><body><div><p>a</p></div></body></html>")
    dh.at_css("body").add_namespace_definition(nil, "urn:p")
    assert_equal("<!DOCTYPE html>\n<html><body xmlns=\"urn:p\"><div><p>a</p></div></body></html>\n", dh.to_html)
  end

  # --- Phase 1 & 10K-Sweep Differential Regressions ---

  def test_css_multi_step_leading_combinators_and_fragment_at_css
    doc = Nokogiri::HTML5.parse(<<~HTML)
      <div id="root">
        <section class="a">
          <p class="p1"><span><b>one</b></span><i>two</i></p>
          <p class="p2"><em>three</em></p>
        </section>
        <article class="b">
          <h2>title</h2>
          <p class="p3"><b>four</b></p>
        </article>
        <aside class="c"><p class="p4"><i>five</i></p></aside>
      </div>
    HTML

    root = doc.at_css("#root")
    sec = doc.at_css("section.a")
    art = doc.at_css("article.b")

    # Multi-step leading `>` combinators on Element context
    assert_equal(["one"], root.css("> section b").map(&:text))
    assert_equal("one", root.at_css("> section b")&.text)
    assert_equal(["one"], root.css("> section > p > span > b").map(&:text))
    assert_equal(["three"], sec.css("> p.p1 + p em").map(&:text))
    assert_equal("three", sec.at_css("> p.p1 + p em")&.text)
    assert_equal(["four"], root.css("> section + article b").map(&:text))
    assert_equal(["five"], root.css("> section ~ aside i").map(&:text))

    # Multi-step leading `+` and `~` combinators on Element context
    assert_equal(["four"], sec.css("+ article b").map(&:text))
    assert_equal("four", sec.at_css("+ article b")&.text)
    assert_equal(["title"], sec.css("+ article > h2").map(&:text))
    assert_equal(["four", "five"], sec.css("~ * p").map(&:text))
    assert_equal(["five"], sec.css("~ aside > p i").map(&:text))
    assert_equal(["five"], art.css("+ aside i").map(&:text))

    # Comma-mixed leading combinator first, normal selector second
    assert_equal(["one", "title"], root.css("> section b, h2").map(&:text))

    # Multi-step relative selectors inside :has(...)
    assert_equal(["root"], doc.css("div:has(> section b)").map { |n| n["id"] })
    assert_equal(["a"], doc.css("section:has(+ article b)").map { |n| n["class"] })
    assert_equal(["a"], doc.css("section:has(~ aside i)").map { |n| n["class"] })
    assert_equal(["p1"], doc.css("p:has(+ p em)").map { |n| n["class"] })

    # Leading combinator after comma raises SyntaxError (matches upstream parser.y)
    assert_raises(Nokogiri::CSS::SyntaxError) { doc.css("p, > a") }
    assert_raises(Nokogiri::CSS::SyntaxError) { doc.css("> p, + a") }
    assert_raises(Nokogiri::CSS::SyntaxError) { doc.css("div:has(a, > b)") }

    # DocumentFragment#at_css delegates to children.at_css (matches native)
    frag = Nokogiri::HTML4.fragment("<div><span>ok</span></div>")
    assert_equal("span", frag.at_css("span")&.name)
    assert_equal("span", frag.at_css("> span")&.name)
    frag_top = Nokogiri::HTML4.fragment("<span>top</span>")
    assert_nil(frag_top.at_css("> span"))
    assert_equal("span", frag_top.at_css("span")&.name)
  end

  def test_invalid_utf8_in_html4_fragment_and_html5
    # HTML4::DocumentFragment.parse raises ArgumentError on invalid UTF-8 (matches native)
    [
      "Ships in 2 days \xFF",
      "  <body>hi \xFF</body>",
      "<div a=\"x\xFFy\">ok</div>",
      "<!-- \xFE --><p>hi</p>",
    ].each do |raw|
      str = raw.dup.force_encoding(Encoding::UTF_8)
      assert_raises(ArgumentError) { Nokogiri::HTML4.fragment(str) }
    end

    # HTML5.fragment and HTML5.parse scrub invalid UTF-8 bytes to U+FFFD
    [
      "\x80",
      "\xC0\xAF",
      "\xE2\x82",
      "\xED\xA0\x80",
      "\xF0\x9F\x98",
      "\xFE",
      "\xFF",
    ].each do |bad|
      str = ("<p>a" + bad + "b</p>").force_encoding(Encoding::UTF_8)
      frag = Nokogiri::HTML5.fragment(str)
      assert(frag.to_html.valid_encoding?)
      assert_includes(frag.text, "\uFFFD")

      doc = Nokogiri::HTML5.parse(str)
      assert(doc.to_html.valid_encoding?)
      assert_includes(doc.at_css("p").text, "\uFFFD")
    end
  end

  def test_html4_read_memory_meta_encoding_casing_and_head_node_to_html
    html = '<html><head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"><title>T</title></head><body><p>one</p><p>two</p></body></html>'
    doc = Nokogiri::HTML4::Document.read_memory(html.b, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal("utf-8", doc.encoding)
    assert_equal("utf-8", doc.meta_encoding)
    assert_includes(doc.to_html, "charset=utf-8")

    # Attached <head>.to_html injects <meta charset=...> and trailing newline
    html_no_meta = "<html><head><title>T</title></head><body><p>one</p><p>two</p></body></html>"
    doc2 = Nokogiri::HTML4.parse(html_no_meta)
    assert_equal("UTF-8", doc2.encoding)
    assert_includes(doc2.to_html, 'charset="UTF-8"')
    assert_includes(doc2.to_html(encoding: "utf-8"), 'charset="utf-8"')
    assert_equal("<head>\n<meta charset=\"UTF-8\">\n<title>T</title>\n</head>\n", doc2.at_css("head").to_html)
    assert_equal("<p>one</p>\n", doc2.css("p")[0].to_html)
    assert_equal("<p>two</p>", doc2.css("p")[1].to_html)

    # Moved <head> inside <p> does NOT inject <meta charset>
    doc3 = Nokogiri::HTML4.parse('<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01//EN" "http://www.w3.org/TR/html4/strict.dtd"><html><head><title>A</title></head><body><p>1</p></body></html>')
    doc3.at_css("p").add_child(doc3.at_css("head"))
    refute_includes(doc3.to_html, "<meta")

    # ASCII-only read_memory preserves nil encoding; high bytes without meta fall back to windows-1252
    ascii_doc = Nokogiri::HTML4::Document.read_memory("<p>hi</p>".b, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_nil(ascii_doc.encoding)
    hi_doc = Nokogiri::HTML4::Document.read_memory("<p>\xE9</p>".b, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal("windows-1252", hi_doc.encoding)
    assert_equal("é", hi_doc.at_css("p").text)

    # Meta ISO-8859-1 decodes 0x80 as Euro (Windows-1252), while explicit ISO-8859-1 keeps U+0080
    meta_iso = Nokogiri::HTML4::Document.read_memory('<meta charset="ISO-8859-1"><p>\x80'.sub('\x80', "\x80".b).b, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal("ISO-8859-1", meta_iso.encoding)
    assert_equal("€", meta_iso.at_css("p").text)
    exp_iso = Nokogiri::HTML4::Document.read_memory("<p>\x80".b, nil, "ISO-8859-1", Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal("\u0080", exp_iso.at_css("p").text)
  end

  def test_html4_encoding_bom_us_ascii_and_meta_rewrite_regressions
    # US-ASCII input still yields UTF-8 DOM strings & meta_encoding
    us_xml = Nokogiri::XML.parse("<pl/>".encode("US-ASCII"))
    assert_equal(Encoding::UTF_8, us_xml.root.name.encoding)
    us_html = Nokogiri::HTML4::Document.read_memory('<meta charset="U">'.encode("US-ASCII"), nil, "UTF-8", Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal(Encoding::UTF_8, us_html.meta_encoding.encoding)

    # UTF-16BE / UTF-16LE strings do not raise CompatibilityError in HTML4 read_memory
    u16 = "\x00".dup.force_encoding("UTF-16BE")
    d_u16 = Nokogiri::HTML4::Document.read_memory(u16, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_nil(d_u16.encoding)

    # Explicit encoding does not strip mismatched BOMs
    d_iso_utf8bom = Nokogiri::HTML4::Document.read_memory("\xEF\xBB\xBF".b, nil, "ISO-8859-1", Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal("ï»¿", d_iso_utf8bom.text)
    d_utf8_u16bom = Nokogiri::HTML4.parse("\xFE\xFF".b, nil, "UTF-8")
    assert_equal("\uFFFD\uFFFD", d_utf8_u16bom.text)
    d_iso_u16bom = Nokogiri::HTML4.parse("\xFF\xFE".b, nil, "iso-8859-1")
    assert_equal("ÿþ", d_iso_u16bom.text)

    # Per-byte U+FFFD replacement matching libxml2
    assert_equal([0xFFFD, 0xFFFD], Nokogiri::HTML4.parse("\xE2\x82".b, nil, "UTF-8").text.codepoints)
    assert_equal([0xFFFD, 0xFFFD], Nokogiri::HTML4.fragment("\xF0\x98".b).text.codepoints)

    # Explicit US-ASCII truncates at first non-ASCII byte
    assert_empty(Nokogiri::HTML4.parse("\xFF".dup.force_encoding("US-ASCII")).css("body"))
    assert_equal("a", Nokogiri::HTML4.parse("a\xFFb".dup.force_encoding("US-ASCII")).text)

    # HTML4 nil-encoding <meta charset> rewrite to "HTML" & non-ASCII comment entity escaping
    d_meta = Nokogiri::HTML4::Document.read_memory("<html><head><meta charset></head><body>x</body></html>".b, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_includes(d_meta.to_html, '<meta charset="HTML">')
    u16_cmt = "\xFF\xFE".b + "<!-- café -->".encode("UTF-16LE").b
    d_cmt = Nokogiri::HTML4::Document.read_memory(u16_cmt, nil, nil, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_includes(d_cmt.to_html, "<!-- caf&eacute; -->")

    # Unknown Ruby encoding name in meta raises ArgumentError on to_html (matches upstream Node#serialize)
    d_latin1 = Nokogiri::HTML4.parse('<meta charset="latin1">'.b)
    assert_equal("latin1", d_latin1.encoding)
    assert_raises(ArgumentError) { d_latin1.to_html }

    # HTML5.parse(StringIO, nil, enc) matches upstream read(encoding:) TypeError
    assert_raises(TypeError) { Nokogiri::HTML5.parse(StringIO.new("<p>hi</p>".b), nil, "Windows-1252") }
  end

  def test_html4_parser_and_sax_push_parser_10k_fuzz_regressions
    # Tag names accept non-WS/non-'/'/non-'>' bytes per libxml2 htmlParseHTMLName
    assert_equal("u;", Nokogiri::HTML4.fragment("<u;>").children.first.name)
    assert_equal("t[", Nokogiri::HTML4.fragment("<t[>").children.first.name)
    assert_equal("d<", Nokogiri::HTML4.fragment("<d<>").children.first.name)
    assert_equal(["body"], Nokogiri::HTML4.parse("<head<").at_css("html").children.map(&:name))

    # DOCTYPE name scans with MASK_WS_GT and ignores DOCTYPE after body opened
    assert_equal("/", Nokogiri::HTML4.parse("<!DOCTYPE/").internal_subset.name)
    d_late_dtd = Nokogiri::HTML4::Document.read_memory("\xBF<!DOCTYPE".b, nil, "ISO-8859-1", Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    assert_equal(14, d_late_dtd.children.first.type)
    assert_equal("¿", d_late_dtd.at_css("body").text)

    # Auto-close & raw-text EOF & unknown tags in <head> & empty </> merge & NOBLANKS entity chunks
    d_pli = Nokogiri::HTML4.parse("<p><li>")
    assert_empty(d_pli.at_css("p").children)
    assert_equal(["p", "li"], d_pli.at_css("body").children.map(&:name))

    d_puli = Nokogiri::HTML4.parse("<p><u><li>")
    assert_equal(["li"], d_puli.at_css("u").children.map(&:name))

    assert_equal("Tt</title", Nokogiri::HTML4.parse("<title>Tt</title").at_css("title").text)
    assert_equal(["head"], Nokogiri::HTML4.parse("<html><head><m").at_css("html").children.map(&:name))

    f_merge = Nokogiri::HTML4.fragment("<n>o</>o")
    assert_equal(1, f_merge.children.first.children.length)
    assert_equal("oo", f_merge.children.first.text)

    assert_equal("<", Nokogiri::HTML4::Document.parse("&lt ", nil, nil, 2401).text)
    assert_equal("∓", Nokogiri::HTML4::Document.parse("&mp; ", nil, nil, 2401).text)
    assert_equal("© \u00A0", Nokogiri::HTML4::Document.parse("&copy &nbsp", nil, nil, 2401).text)

    # HTML4 SAX PushParser regressions: NUL, CR, unclosed tags, </, <!--
    run_push = lambda do |input, chunk_size = 1|
      h = Html4SaxCollector.new
      p = Nokogiri::HTML4::SAX::PushParser.new(h)
      i = 0
      while i < input.bytesize
        p << input.byteslice(i, chunk_size)
        i += chunk_size
      end
      p.finish
      h.events
    end

    assert_empty(run_push.call("\x00", 2))
    assert_includes(run_push.call("<l\x00>", 2), [:se, "l\uFFFD", []])
    assert_includes(run_push.call("a\r", 2), [:ch, "a\n"])
    assert_equal([[:se, "html", []], [:se, "body", []], [:ee, "body"], [:ee, "html"]], run_push.call("<t< < ", 1))
    assert_equal([[:se, "html", []], [:se, "head", []], [:ee, "head"], [:ee, "html"]], run_push.call("<head><t<", 1))
    assert_includes(run_push.call("</", 2), [:ch, "</"])
  end

  def test_xml_parser_fragment_and_dom_10k_fuzz_regressions
    # UTF-16 BOM without <?xml encoding> keeps doc.encoding == nil; invalid decl without version= ignored
    assert_nil(Nokogiri::XML.parse("\xFF\xFE".b + "<a/>".encode("UTF-16LE").b).encoding)
    assert_nil(Nokogiri::XML.parse('<?xml " encoding="iso-8859-1"?>'.encode("UTF-16LE").b).encoding)
    assert_equal("UTF-16LE", Nokogiri::XML.parse("\xFF\xFE".b + '<?xml version="1.0" encoding="UTF-8"?><a/>'.encode("UTF-16LE").b).encoding)
    assert_equal("UTF-8", Nokogiri::XML.parse("\xEF\xBB\xBF".b + '<?xml version="" encoding="ISO-8859-1"?').encoding)

    # Explicit UTF-8 encoding is not overridden by <?xml encoding="ISO-8859-1"?>
    d_exp = Nokogiri::XML.parse('<?xml version="1.0" encoding="ISO-8859-1"?><r>café</r>', nil, "UTF-8")
    assert_equal("UTF-8", d_exp.encoding)
    assert_equal("café", d_exp.root.text)

    # Leading NUL in XML.parse raises SyntaxError; NUL in XML.fragment is dropped
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML.parse("\x00".b) }
    assert_empty(Nokogiri::XML.fragment("\x00".b).children)
    assert_equal("p", Nokogiri::XML.fragment("<\x00p".b).text)

    # XML.fragment treats raw bytes as UTF-8, replaces per-byte invalid UTF-8, preserves BOM, rejects UTF-16BE
    assert_equal([0xFFFD], Nokogiri::XML.fragment("\xE9".dup.force_encoding("ISO-8859-1")).text.codepoints)
    assert_equal([0xFFFD, 0xFFFD], Nokogiri::XML.fragment("\xF0\x9F".b).text.codepoints)
    assert_equal([0xFEFF], Nokogiri::XML.fragment("\xEF\xBB\xBF".b).text.codepoints)
    assert_raises(Encoding::CompatibilityError) { Nokogiri::XML.fragment("\x00".dup.force_encoding("UTF-16BE")) }

    # Unterminated comment/PI, invalid UTF-8 after <, malformed prolog/end tags
    assert_empty(Nokogiri::XML.fragment("<!--").children)
    assert_empty(Nokogiri::XML.parse("<?x", nil, "UTF-8").children)
    assert_empty(Nokogiri::XML.parse("><p").children)
    assert_equal(["d"], Nokogiri::XML.parse("<?xml ><d", nil, "UTF-8").children.map(&:name))
    assert_empty(Nokogiri::XML.parse("<?xml ></p><d", nil, "UTF-8").children)
    assert_empty(Nokogiri::XML.parse("<xml t><</p><d", nil, "UTF-8").root.children)
    assert_equal([Nokogiri::XML::Node::TEXT_NODE], Nokogiri::XML.fragment("<\xC3".dup.force_encoding("UTF-8")).children.map(&:type))
    assert_equal([Nokogiri::XML::Node::ELEMENT_NODE, Nokogiri::XML::Node::TEXT_NODE], Nokogiri::XML.fragment("<d\xC3".dup.force_encoding("UTF-8")).children.map(&:type))

    # XML Serializer preserves explicit redundant xmlns declarations matching libxml2
    d_ns = Nokogiri::XML('<root xmlns:a="urn:a"><child xmlns:a="urn:a"/></root>')
    assert_includes(d_ns.to_xml, '<child xmlns:a="urn:a"/>')

    # Cross-doc adoption preserves donor default ns & hoists descendant namespaces onto subtree root in order
    d_base = Nokogiri::XML('<root><title xmlns="urn:sub"><a/></title></root>')
    d_donor = Nokogiri::XML('<root xmlns="urn:def" xmlns:a="urn:a" xmlns:b="urn:b"><b:box><title/><a:el/></b:box></root>')
    d_base.at_xpath("//*[local-name()='title']").add_child(d_donor.root.children.first)
    box = d_base.at_xpath("//*[local-name()='box']")
    assert_equal([["b", "urn:b"], [nil, "urn:def"], ["a", "urn:a"]], box.namespace_definitions.map { |n| [n.prefix, n.href] })

    # dup(1) copies inherited attribute namespaces and attach reconciles xmlns=""
    d_dup = Nokogiri::XML('<root xmlns:a="urn:a"><title a:title="x" xmlns=""/></root>')
    cloned = d_dup.at_xpath("//title").dup(1)
    assert_equal([[nil, ""], ["a", "urn:a"]], cloned.namespace_definitions.map { |n| [n.prefix, n.href] })
    d_dup.root.add_child(cloned)
    assert_equal("", cloned.namespace.href)

    # DTD with unlinked declarations still emits empty internal subset brackets `[\n]`
    d_dtd = Nokogiri::XML('<!DOCTYPE root [<!ENTITY a "1">]><root/>')
    d_dtd.internal_subset.children.each(&:unlink)
    assert_includes(d_dtd.to_xml, "<!DOCTYPE root [\n]>")
  end
end
