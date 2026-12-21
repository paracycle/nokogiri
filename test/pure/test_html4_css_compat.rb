# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureHtml4CssCompatTest < Minitest::Test
  # 1. Empty element #content (and single-text/leaf #content) must return a mutable UTF-8 string.
  def test_empty_element_content_is_not_frozen
    html5_empty = Nokogiri::HTML5.parse("<p></p>").at_css("p").content
    html4_empty = Nokogiri::HTML4.parse("<p></p>").at_css("p").content
    xml_empty = Nokogiri::XML.parse("<p/>").root.content

    assert_equal("", html5_empty)
    refute_predicate(html5_empty, :frozen?)
    assert_equal(Encoding::UTF_8, html5_empty.encoding)

    assert_equal("", html4_empty)
    refute_predicate(html4_empty, :frozen?)
    assert_equal(Encoding::UTF_8, html4_empty.encoding)

    assert_equal("", xml_empty)
    refute_predicate(xml_empty, :frozen?)
    assert_equal(Encoding::UTF_8, xml_empty.encoding)

    # Single-child elements whose text node may be a pre-interned string (e.g. "\n", "&nbsp;")
    nbsp_content = Nokogiri::HTML4.parse("<p>&nbsp;</p>").at_css("p").content
    assert_equal("\u00A0", nbsp_content)
    refute_predicate(nbsp_content, :frozen?)

    nl_content = Nokogiri::XML.parse("<p>\n</p>").root.content
    assert_equal("\n", nl_content)
    refute_predicate(nl_content, :frozen?)

    # Leaf nodes constructed with empty frozen string literals
    doc = Nokogiri::XML::Document.new
    refute_predicate(Nokogiri::XML::Text.new("", doc).content, :frozen?)
    refute_predicate(Nokogiri::XML::Comment.new(doc, "").content, :frozen?)
    refute_predicate(Nokogiri::XML::CDATA.new(doc, "").content, :frozen?)
    refute_predicate(Nokogiri::XML::ProcessingInstruction.new(doc, "pi", "").content, :frozen?)
  end

  # 2. Nokogiri::CSS::Parser rejects CSS3 ::double-colon pseudo-elements.
  def test_css_parser_rejects_double_colon_pseudo_element
    ["div::before", "div::after", "div::first-line", "::before", "div:not(::before)"].each do |sel|
      err = assert_raises(Nokogiri::CSS::SyntaxError, "Expected SyntaxError for #{sel.inspect}") do
        Nokogiri::CSS::Parser.new.parse(sel)
      end
      assert_match(/unexpected ':' after ':'/, err.message)
    end

    # Single-colon pseudo-classes and escaped colons remain valid.
    refute_empty(Nokogiri::CSS::Parser.new.parse("div:before"))
    refute_empty(Nokogiri::CSS::Parser.new.parse('div[a="::before"]'))
  end

  # 3. HTML4 parser enforces XML_PARSER_MAX_DEPTH (256) by default without HUGE.
  def test_html4_fragment_enforces_libxml2_max_depth_256
    depth = 300
    deep_html = "#{"<div>" * depth}marker#{"</div>" * depth}"
    frag = Nokogiri::HTML4.fragment(deep_html)
    refute_includes(frag.to_html, "marker")
    assert_equal(254, frag.css("div").length)
    assert_equal(1, frag.errors.length)
    assert_equal(114, frag.errors.first.code)
    assert_match(/Excessive depth in document: 256/, frag.errors.first.message)

    # Boundary: 254 nested divs inside implicit html/body (= depth 256) succeeds; 255 fails.
    ok_html = "#{"<div>" * 254}marker#{"</div>" * 254}"
    ok_frag = Nokogiri::HTML4.fragment(ok_html)
    assert_includes(ok_frag.to_html, "marker")
    assert_empty(ok_frag.errors)

    over_html = "#{"<div>" * 255}marker#{"</div>" * 255}"
    over_frag = Nokogiri::HTML4.fragment(over_html)
    refute_includes(over_frag.to_html, "marker")
    assert_equal(1, over_frag.errors.length)

    # ParseOptions::HUGE raises the limit to 2048.
    huge_frag = Nokogiri::HTML4.fragment(deep_html, &:huge)
    assert_includes(huge_frag.to_html, "marker")
    assert_empty(huge_frag.errors)

    # Strict mode (norecover) raises XML::SyntaxError on excessive depth.
    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::HTML4.parse(deep_html, &:strict)
    end
  end

  # 4. HTML4 trailing elements after </html> attach under a second <html>, not a new <body>.
  def test_html4_parse_trailing_content_after_closing_html_does_not_imply_body
    html = <<~HTML
      <!doctype html>
      <html>
        <head><style>body > table { display: none !important; }</style></head>
        <body><p>Customized notification</p></body>
      </html>
      <style>.x { color: red; }</style>
      <table data-footer="true"><tr><td>Footer</td></tr></table>
    HTML
    doc = Nokogiri::HTML4.parse(html)
    assert_equal(0, doc.css("body > table").length)
    assert_equal("html", doc.at_css("table").parent.name)
    assert_equal("html", doc.css("style").last.parent.name)

    # When <body> was never opened before </html>, trailing content still implies <body>.
    doc_no_body = Nokogiri::HTML4.parse("<html><head></head></html><p>after</p>")
    assert_equal("body", doc_no_body.at_css("p").parent.name)

    # Trailing text after </html> when <body> was already seen attaches directly to <html>.
    doc_text = Nokogiri::HTML4.parse("<html><body><p>a</p></body></html>trailing")
    assert_equal(1, doc_text.css("body").length)
    assert_equal("trailing", doc_text.children.last.text)
    assert_equal("html", doc_text.children.last.name)

    # HTML4 SAX matches the same implicit-structure rules.
    events = []
    handler_cls = Class.new(Nokogiri::XML::SAX::Document) do
      define_method(:start_element) { |name, _| events << [:start, name] }
      define_method(:end_element) { |name| events << [:end, name] }
    end
    Nokogiri::HTML4::SAX::Parser.new(handler_cls.new).parse(
      "<!doctype html><html><head><style>a</style></head><body><p>b</p></body></html><style>c</style><table><tr><td>d</td></tr></table>",
    )
    assert_equal(
      [
        [:start, "html"], [:start, "head"], [:start, "style"], [:end, "style"], [:end, "head"],
        [:start, "body"], [:start, "p"], [:end, "p"], [:end, "body"], [:end, "html"],
        [:start, "html"], [:start, "style"], [:end, "style"], [:start, "table"], [:start, "tr"],
        [:start, "td"], [:end, "td"], [:end, "tr"], [:end, "table"], [:end, "html"],
      ],
      events,
    )
  end

  # 5. Node#encode_special_chars encodes double quotes as &quot; (and &, <, >, \r, invalid C0).
  def test_encode_special_chars_encodes_double_quote
    xml_node = Nokogiri::XML.parse("<a/>").root
    html4_node = Nokogiri::HTML4.fragment("&quot;").children.first
    html5_node = Nokogiri::HTML5.fragment("&quot;").children.first

    [xml_node, html4_node, html5_node].each do |node|
      assert_equal("&quot;", node.encode_special_chars('"'))
      assert_equal(
        "foo &amp; &lt;bar&gt; &quot;baz&quot; 'qux'&#13;\n\t",
        node.encode_special_chars("foo & <bar> \"baz\" 'qux'\r\n\t"),
      )
      assert_equal("&#xFFFD;&#xFFFD;", node.encode_special_chars("\x01\x1F"))
      plain = node.encode_special_chars("plain")
      assert_equal("plain", plain)
      refute_predicate(plain, :frozen?)
      assert_equal(Encoding::UTF_8, plain.encoding)
      assert_raises(ArgumentError) { node.encode_special_chars("a\x00b") }
    end
  end

  # 6. HTML4 invalid numeric character references & Windows-1252 C1 table match libxml2 2.15.4.
  def test_html4_fragment_numeric_entities_libxml2_215
    input = "&#0; &#1; &#xD800; &#x110000; &#99999999999; &#; &#x; &#xg; &#a;"
    assert_equal("\uFFFD \u0001 \uFFFD \uFFFD \uFFFD &#; &#x; &#xg; &#a;", Nokogiri::HTML4.fragment(input).text)

    # Single-entity fast path (0-alloc REPLACEMENT_CHAR & WIN1252_C1)
    assert_equal("\uFFFD", Nokogiri::HTML4.fragment("&#0;").text)
    assert_equal("\uFFFD", Nokogiri::HTML4.fragment("&#xD800;").text)
    assert_equal("\uFFFD", Nokogiri::HTML4.fragment("&#x110000;").text)
    assert_equal("\uFFFD", Nokogiri::HTML4.fragment("&#99999999999;").text)
    assert_equal("\u20AC", Nokogiri::HTML4.fragment("&#128;").text)
    assert_equal("\u0178", Nokogiri::HTML4.fragment("&#159;").text)
    assert_equal("\u20AC\u2014\u2122", Nokogiri::HTML4.fragment("&#128;&#151;&#153;").text)

    # Attributes use the same decoder
    frag = Nokogiri::HTML4.fragment('<a title="&#0; &#xD800; &#x110000; &#128; &#a;"></a>')
    assert_equal("\uFFFD \uFFFD \uFFFD \u20AC &#a;", frag.at_css("a")["title"])
  end

  # 7. HTML4 <dl> does not auto-close <dd> on another <dd> (or <dt> on another <dt>).
  def test_html4_fragment_definition_list_dd_nesting
    fragment = Nokogiri::HTML4.fragment("<dl><dt>term<dd>one<dd>two<dt>other</dl>")
    assert_equal(["onetwo"], fragment.css("dl > dd").map(&:text))
    assert_equal(["term", "other"], fragment.css("dl > dt").map(&:text))

    # Nested <dt> inside <dt> and <p> auto-closed by <dt>/<dd>
    f2 = Nokogiri::HTML4.fragment("<dl><dt>t1<dt>t2<dd>d1<dd>d2</dl>")
    assert_equal(["t1t2"], f2.css("dl > dt").map(&:text))
    assert_equal(["d1d2"], f2.css("dl > dd").map(&:text))

    f3 = Nokogiri::HTML4.fragment("<dl><dt>t1<p>p1<dd>d1<p>p2<dd>d2</dl>")
    assert_equal(["t1p1"], f3.css("dl > dt").map(&:text))
    assert_equal(["d1p2d2"], f3.css("dl > dd").map(&:text))

    # Intermediate inline/block container blocks <dt>/<dd> auto-closing
    f4 = Nokogiri::HTML4.fragment("<dl><dt>t1<span>s<dd>d1</dl>")
    assert_equal("span", f4.at_css("dd").parent.name)
  end

  # 8. libxml2 >= 2.14 / 2.15.4 HTML4 tokenizer parity checks (HTML5-compliant tokenizer).
  def test_html4_libxml2_215_html5_tokenizer_parity
    # Unclosed comment is auto-closed at EOF
    assert_equal("<!-- -->", Nokogiri::HTML4.fragment("<!-- ").to_s)

    # <source> and <wbr> are void elements in libxml2 >= 2.14
    assert_equal("<source foo=\"bar\">   \u00A0 ", Nokogiri::HTML4.fragment("<SOURCE foo='bar'>   &nbsp; </SoUrCe  >").to_html)
    assert_equal("e<wbr>f", Nokogiri::HTML4.fragment("e<wbr>f").to_html)

    # <?...?> becomes a bogus comment in libxml2 >= 2.14
    pi_frag = Nokogiri::HTML4.fragment("Board <?php echo 1; ?> Specs")
    assert_equal("Board <!--?php echo 1; ?--> Specs", pi_frag.to_html)
    assert_equal(Nokogiri::XML::Node::COMMENT_NODE, pi_frag.children[1].type)

    # Line endings normalized to \n
    assert_equal(
      "line one\nline two\nline three\nline four",
      Nokogiri::HTML4.fragment("line one\nline two\r\nline three\rline four").text,
    )

    # \f and C0 controls preserved, NUL stripped in text
    assert_equal("a\tb\fc", Nokogiri::HTML4.fragment("a\tb\fc").text)
    assert_equal("ab\u0001c\vd\u001Fe\uFFFEf", Nokogiri::HTML4.fragment("a\u0000b\u0001c\vd\u001Fe\uFFFEf").text)

    # Malformed closing tags with space/digit become bogus comments
    assert_equal("a  c ", Nokogiri::HTML4.fragment("a </ b> c </3 d").text)

    # <textarea> is RCDATA (TEXT_NODE), <xmp>/<noembed>/<plaintext> are RAWTEXT (CDATA_SECTION_NODE)
    ta = Nokogiri::HTML4.fragment("<textarea>t &amp; <b>u</b></textarea>v").at_css("textarea")
    assert_equal([[Nokogiri::XML::Node::TEXT_NODE, "t & <b>u</b>"]], ta.children.map { |c| [c.type, c.text] })
    xmp = Nokogiri::HTML4.fragment("<xmp>a<b>b</b></xmp><noembed>e<i>x</i></noembed>")
    assert_equal([[Nokogiri::XML::Node::CDATA_SECTION_NODE, "a<b>b</b>"]], xmp.at_css("xmp").children.map { |c| [c.type, c.text] })
    assert_equal([[Nokogiri::XML::Node::CDATA_SECTION_NODE, "e<i>x</i>"]], xmp.at_css("noembed").children.map { |c| [c.type, c.text] })
    pt = Nokogiri::HTML4.fragment("a<plaintext>b &amp; <i>c</i>").at_css("plaintext")
    assert_equal([[Nokogiri::XML::Node::CDATA_SECTION_NODE, "b &amp; <i>c</i>"]], pt.children.map { |c| [c.type, c.text] })
  end
end
