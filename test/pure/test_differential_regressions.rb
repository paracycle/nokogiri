# frozen_string_literal: true

require "minitest/autorun"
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
end
