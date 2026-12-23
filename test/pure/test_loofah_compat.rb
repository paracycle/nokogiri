# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureLoofahCompatTest < Minitest::Test
  module NodeMarker
    def marked_node?
      true
    end
  end

  module NodeSetMarker
    def marked_nodeset?
      true
    end
  end

  class DecoratedXmlDocument < Nokogiri::XML::Document
    def initialize(*args, &block)
      super
      decorators(Nokogiri::XML::Node) << NodeMarker
      decorators(Nokogiri::XML::NodeSet) << NodeSetMarker
    end
  end

  class DecoratedHtml4Document < Nokogiri::HTML4::Document
    def initialize(*args, &block)
      super
      decorators(Nokogiri::XML::Node) << NodeMarker
      decorators(Nokogiri::XML::NodeSet) << NodeSetMarker
    end
  end

  class DecoratedHtml5Document < Nokogiri::HTML5::Document
    def initialize(*args, &block)
      super
      decorators(Nokogiri::XML::Node) << NodeMarker
      decorators(Nokogiri::XML::NodeSet) << NodeSetMarker
    end
  end

  # --- 1. Document decorators across XML, HTML4, HTML5 parse, fragments, reparenting, dup ---

  def test_decorated_xml_document_parse_and_context_parse
    doc = DecoratedXmlDocument.parse(%(<root a="1"><!-- c --><child>hi</child></root>))
    refute_respond_to(doc, :marked_node?)
    assert_respond_to(doc.root, :marked_node?)
    assert_respond_to(doc.root.children, :marked_nodeset?)
    assert_respond_to(doc.root.first_element_child, :marked_node?)
    assert_respond_to(doc.root.first_element_child.child, :marked_node?)
    assert_respond_to(doc.root.children.first, :marked_node?) # Comment
    assert_respond_to(doc.root.attribute("a"), :marked_node?)
    assert_respond_to(doc.root.attribute("a").children.first, :marked_node?)

    ctx_nodes = doc.root.parse("<extra><span>ok</span></extra>")
    assert_respond_to(ctx_nodes, :marked_nodeset?)
    assert_respond_to(ctx_nodes.first, :marked_node?)
    assert_respond_to(ctx_nodes.first.first_element_child, :marked_node?)
    assert_respond_to(ctx_nodes.first.first_element_child.child, :marked_node?)

    doc_dup = doc.dup
    refute_respond_to(doc_dup, :marked_node?)
    assert_respond_to(doc_dup.root, :marked_node?)
    assert_respond_to(doc_dup.root.first_element_child, :marked_node?)
    assert_respond_to(doc_dup.root.first_element_child.child, :marked_node?)
  end

  def test_decorated_html4_document_and_fragment
    doc = DecoratedHtml4Document.parse("<p><span>hi</span><!-- c --></p>")
    refute_respond_to(doc, :marked_node?)
    assert_respond_to(doc.internal_subset, :marked_node?)
    assert_respond_to(doc.at_css("p"), :marked_node?)
    assert_respond_to(doc.at_css("span"), :marked_node?)
    assert_respond_to(doc.at_css("span").child, :marked_node?)
    assert_respond_to(doc.at_css("p").children, :marked_nodeset?)

    frag = Nokogiri::HTML4::DocumentFragment.new(DecoratedHtml4Document.new, "<div title='x'><b>bold</b><!-- c --></div>")
    assert_respond_to(frag, :marked_node?)
    assert_respond_to(frag.children, :marked_nodeset?)
    div = frag.at_css("div")
    assert_respond_to(div, :marked_node?)
    assert_respond_to(div.attribute("title"), :marked_node?)
    assert_respond_to(div.at_css("b"), :marked_node?)
    assert_respond_to(div.at_css("b").child, :marked_node?)
    assert_respond_to(div.children.last, :marked_node?) # Comment

    # Context fragment parse into decorated HTML4 document
    ctx_frag = Nokogiri::HTML4::DocumentFragment.new(doc, "<em>in-ctx</em>", doc.at_css("p"))
    assert_respond_to(ctx_frag, :marked_node?)
    assert_respond_to(ctx_frag.at_css("em"), :marked_node?)
    assert_respond_to(ctx_frag.at_css("em").child, :marked_node?)
  end

  def test_decorated_html5_document_and_fragment
    doc = DecoratedHtml5Document.parse("<p><span>hi</span><!-- c --></p>")
    refute_respond_to(doc, :marked_node?)
    assert_respond_to(doc.at_css("p"), :marked_node?)
    assert_respond_to(doc.at_css("span"), :marked_node?)
    assert_respond_to(doc.at_css("span").child, :marked_node?)
    assert_respond_to(doc.at_css("p").children, :marked_nodeset?)

    frag = Nokogiri::HTML5::DocumentFragment.new(DecoratedHtml5Document.new, "<div title='x'><b>bold</b><!-- c --></div>")
    assert_respond_to(frag, :marked_node?)
    assert_respond_to(frag.children, :marked_nodeset?)
    div = frag.at_css("div")
    assert_respond_to(div, :marked_node?)
    assert_respond_to(div.attribute("title"), :marked_node?)
    assert_respond_to(div.at_css("b"), :marked_node?)
    assert_respond_to(div.at_css("b").child, :marked_node?)
    assert_respond_to(div.children.last, :marked_node?) # Comment
  end

  def test_decorated_reparenting_and_mutators
    target = DecoratedXmlDocument.parse("<root/>")
    plain = Nokogiri::XML::Document.parse(%(<box k="v"><inner>text</inner></box>))
    box = plain.root
    attr = box.attribute("k") # materialize Attr before adoption
    refute_respond_to(box, :marked_node?)
    refute_respond_to(attr, :marked_node?)

    target.root.add_child(box)
    adopted = target.root.first_element_child
    assert_respond_to(adopted, :marked_node?)
    assert_respond_to(adopted.first_element_child, :marked_node?)
    assert_respond_to(adopted.first_element_child.child, :marked_node?)
    assert_respond_to(adopted.attribute("k"), :marked_node?)

    adopted.content = "updated"
    assert_respond_to(adopted.child, :marked_node?)

    adopted.native_content = "native &amp; text"
    assert_respond_to(adopted.child, :marked_node?)

    # XML::Builder text child inside decorated document
    bdoc = DecoratedXmlDocument.new
    Nokogiri::XML::Builder.with(bdoc) do |xml|
      xml.item("hello")
    end
    assert_respond_to(bdoc.root, :marked_node?)
    assert_respond_to(bdoc.root.child, :marked_node?)

    # Document#create_internal_subset / create_entity
    dtd = bdoc.create_internal_subset("item", nil, nil)
    assert_respond_to(dtd, :marked_node?)
    ent = bdoc.create_entity("foo", Nokogiri::XML::EntityDecl::INTERNAL_GENERAL, nil, nil, "bar")
    assert_respond_to(ent, :marked_node?)
  end

  # --- 2. HTML4 serializer NameCache slot collision safety ---

  def test_html4_serializer_cache_collision_does_not_corrupt_closing_tag
    # Regression: <table title="1">foo</table> previously emitted </title> when
    # boolean_attr?("title") evicted "table" in the shared 256-slot NameCache.
    frag = Nokogiri::HTML4::DocumentFragment.parse("<table title='1'>foo</table>")
    assert_equal('<table title="1">foo</table>', frag.to_html)

    empty_frag = Nokogiri::HTML4::DocumentFragment.parse("<table title='1'></table>")
    assert_equal('<table title="1"></table>', empty_frag.to_html)

    # Also force an exact hash collision across first, middle, last bytes and length
    # by constructing two 6-byte names with identical (b[0], b[3], b[5], len).
    collision_html = '<xaaxab xbaxab="1">payload</xaaxab>'
    cfrag = Nokogiri::HTML4::DocumentFragment.parse(collision_html)
    assert_equal(collision_html, cfrag.to_html)

    empty_collision = '<xaaxab xbaxab="1"></xaaxab>'
    ecfrag = Nokogiri::HTML4::DocumentFragment.parse(empty_collision)
    assert_equal(empty_collision, ecfrag.to_html)
  end

  # --- 3. HTML4 serializer attribute escaping with comments and quotes ---

  def test_html4_serializer_escapes_double_quotes_as_quot_even_with_comment_sequence
    html = %{<div name='examp<!--" unsafeattr=foo()>-->le.com'>test</div>}
    frag = Nokogiri::HTML4::DocumentFragment.parse(html)
    serialized = frag.to_html
    assert_equal('<div name="examp&lt;!--&quot; unsafeattr=foo()&gt;--&gt;le.com">test</div>', serialized)

    reparsed = Nokogiri::HTML4::DocumentFragment.parse(serialized)
    assert_equal(%{examp<!--" unsafeattr=foo()>-->le.com}, reparsed.at_css("div")["name"])
  end

  # --- 4. HTML4 serializer libxml2 FORMAT newline rules ---

  def test_html4_serializer_libxml2_format_newlines
    cases = {
      "<table><col title='1'>foo</col></table>" => "<table>\n<col title=\"1\">foo</table>",
      "<table><col title='1'><col title='2'></table>" => "<table>\n<col title=\"1\">\n<col title=\"2\">\n</table>",
      "<table><col title='1'></table>" => "<table><col title=\"1\"></table>",
      "<div><p>a</p>foo</div>" => "<div>\n<p>a</p>foo</div>",
      "<div>foo<p>a</p></div>" => "<div>foo<p>a</p>\n</div>",
      "<div>foo<p>a</p>bar</div>" => "<div>foo<p>a</p>bar</div>",
      "<div><p>a</p><span>b</span></div>" => "<div>\n<p>a</p>\n<span>b</span>\n</div>",
      "<div><span>a</span><p>b</p></div>" => "<div>\n<span>a</span><p>b</p>\n</div>",
      "<p><b>a</b><b>b</b></p>" => "<p><b>a</b><b>b</b></p>",
      "<pre><div>a</div><div>b</div></pre>" => "<pre><div>a</div><div>b</div></pre>",
      "<p>a</p><p>b</p>" => "<p>a</p><p>b</p>",
    }

    cases.each do |input, expected|
      frag = Nokogiri::HTML4::DocumentFragment.parse(input)
      assert_equal(expected, frag.to_html, "Mismatch for #{input.inspect}")
    end
  end

  # --- 5. HTML4 parser NUL byte and non-ASCII tag name parity with libxml2 2.15+ ---

  def test_html4_parser_nul_bytes_and_unicode_tag_names
    frag = Nokogiri::HTML4::DocumentFragment.parse("<scr\u0000ipt>alert(\"XSS\")</scr\u0000ipt>")
    assert_equal("<scr\uFFFDipt>alert(\"XSS\")</scr\uFFFDipt>", frag.to_html)
    assert_equal("scr\uFFFDipt", frag.first_element_child.name)

    assert_equal("<p>ab</p>", Nokogiri::HTML4::DocumentFragment.parse("<p>a\u0000b</p>").to_html)
    assert_equal("<p a\uFFFDb=\"c\uFFFDd\">x</p>", Nokogiri::HTML4::DocumentFragment.parse("<p a\u0000b=\"c\u0000d\">x</p>").to_html)
    assert_equal("<!-- a\uFFFDb -->", Nokogiri::HTML4::DocumentFragment.parse("<!-- a\u0000b -->").to_html)
    assert_equal("<script>a\uFFFDb</script>", Nokogiri::HTML4::DocumentFragment.parse("<script>a\u0000b</script>").to_html)
    assert_equal("<f\u00F6o>bar</f\u00F6o>", Nokogiri::HTML4::DocumentFragment.parse("<f\u00F6o>bar</f\u00F6o>").to_html)
  end

  # --- 6. HTML4 parser unclosed start tags at EOF ---

  def test_html4_parser_discards_unclosed_start_tags_at_eof
    [
      ["<script src=http://ha.ckers.org/scriptlet.html <", ""],
      ["<iframe src=http://ha.ckers.org/scriptlet.html\n<", ""],
      ["<div", ""],
      ["<div a=1", ""],
      ["<div id=\"abc", ""],
      ["hello <div a=1", "hello "],
      ["<div < >hi</div>", "<div <>hi</div>"],
    ].each do |input, expected|
      frag = Nokogiri::HTML4::DocumentFragment.parse(input)
      assert_equal(expected, frag.to_html, "Mismatch for #{input.inspect}")
    end

    doc = Nokogiri::HTML4::Document.parse("<div")
    assert_includes(doc.to_html, "<html><body></body></html>")
    refute_includes(doc.to_html, "<div")
  end

  # --- 7. Ractor safety of all touched paths ---

  def test_ractor_safety_of_html4_and_decorators
    skip("Ractor not available") unless defined?(Ractor)

    results = Array.new(2) do
      Ractor.new do
        f1 = Nokogiri::HTML4::DocumentFragment.parse("<table title='1'>foo</table>").to_html
        f2 = Nokogiri::HTML4::DocumentFragment.parse("<table><col title='1'>foo</col></table>").to_html
        f3 = Nokogiri::HTML4::DocumentFragment.parse("<scr\u0000ipt>x</scr\u0000ipt>").to_html
        f4 = Nokogiri::HTML4::DocumentFragment.parse("<script src=http://example.com <").to_html
        f5 = Nokogiri::HTML4::DocumentFragment.parse(%{<div name='a<!--" b-->c'>t</div>}).to_html
        d = PureLoofahCompatTest::DecoratedHtml4Document.parse("<p><span>ok</span></p>")
        [f1, f2, f3, f4, f5, d.at_css("span").respond_to?(:marked_node?)]
      end
    end.map { |ractor| ractor.respond_to?(:value) ? ractor.value : ractor.take }

    expected = [
      '<table title="1">foo</table>',
      "<table>\n<col title=\"1\">foo</table>",
      "<scr\uFFFDipt>x</scr\uFFFDipt>",
      "",
      '<div name="a&lt;!--&quot; b--&gt;c">t</div>',
      true,
    ]
    results.each { |r| assert_equal(expected, r) }
  end
end
