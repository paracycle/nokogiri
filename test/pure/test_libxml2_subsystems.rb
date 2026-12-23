# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require "nokogiri"

class PureLibxml2SubsystemsTest < Minitest::Test
  # --- 1. XPath 1.0 ---

  def test_xpath_scientific_notation_literals
    doc = Nokogiri::XML("<r/>")
    assert_in_delta(1230.0, doc.xpath("1.23e3"), 1e-9)
    assert_in_delta(0.00123, doc.xpath("1.23e-3"), 1e-12)
    # Older Ruby versions warn on the deliberate overflow/underflow in String#to_f.
    _, warnings = capture_subprocess_io do
      assert_equal(Float::INFINITY, doc.xpath("1e2147483648"))
      assert_equal(Float::INFINITY, doc.xpath("1e18446744073709551616"))
      assert_equal(0.0, doc.xpath("1e-2147483649"))
      assert_equal(0.0, doc.xpath("1e-18446744073709551616"))
    end
    assert_empty(warnings.lines.reject { |line| line.match?(/: warning: Float 1e-?\d[\d.]* out of range\s*\z/) })
  end

  def test_xpath_string_number_utf8_and_precision
    doc = Nokogiri::XML("<r/>")
    {
      "string(5)" => "5",
      "string(0.5)" => "0.5",
      "string(-0.5)" => "-0.5",
      "string(12345678901234567890)" => "1.23456789012346e+19",
      "string(-12345678901234567890)" => "-1.23456789012346e+19",
    }.each do |expr, expected|
      val = doc.xpath(expr)
      assert_equal(expected, val, "Mismatch for #{expr}")
      assert_equal(Encoding::UTF_8, val.encoding, "Expected UTF-8 for #{expr}")
    end
  end

  def test_xpath_substring_infinity_bounds
    doc = Nokogiri::XML("<r/>")
    s1 = doc.xpath('substring("12345", 3, -1 div 0)')
    s2 = doc.xpath('substring("12345", -1 div 0, 5)')
    s3 = doc.xpath('substring("12345", 1 div 0, 5)')
    s4 = doc.xpath('substring("12345", 2, 1 div 0)')
    assert_equal("", s1)
    assert_equal("", s2)
    assert_equal("", s3)
    assert_equal("2345", s4)
    assert_equal(Encoding::UTF_8, s1.encoding)
    assert_equal(Encoding::UTF_8, s2.encoding)
  end

  def test_xpath_namespace_axis_navigation_and_order
    xml = <<~XML
      <doc xmlns:ns1="urn:1">
        <before/>
        <elem xmlns:ns2="urn:2"><child xmlns="urn:def"><grandchild xmlns=""/></child></elem>
        <after/>
      </doc>
    XML
    doc = Nokogiri::XML(xml)

    assert_equal(["elem"], doc.xpath("/doc/elem/namespace::node()/..").map(&:name))
    assert_equal(3, doc.xpath("/doc/elem/namespace::*/self::node()[true()]").length)
    assert_equal(["after"], doc.xpath("/doc/elem/namespace::ns2/following::*").map(&:name))
    assert_equal(["before"], doc.xpath("/doc/elem/namespace::ns2/preceding::*").map(&:name))

    # Default namespace undeclaration xmlns="" remains visible on namespace::*
    gc_ns = doc.at_xpath("//*[local-name()='grandchild']").xpath("namespace::*").map { |n| [n.prefix, n.href] }
    assert_includes(gc_ns, [nil, ""])

    # Preserve libxml2 reverse-declaration namespace axis order
    doc_ord = Nokogiri::XML('<r xmlns="u:def" xmlns:a="u:a" xmlns:b="u:b"/>')
    assert_equal(
      [["xml", "http://www.w3.org/XML/1998/namespace"], ["b", "u:b"], ["a", "u:a"], [nil, "u:def"]],
      doc_ord.root.xpath("namespace::*").map { |n| [n.prefix, n.href] },
    )
  end

  # --- 2. C14N 1.1 ---

  def test_c14n_1_1_relative_xml_base_and_xpath_filter
    xml = <<~XML
      <doc xmlns:a="urn:a" xml:base="http://example.org/one/two/">
        <mid xml:base="sub/dir/">
          <leaf xml:base="../file"/>
        </mid>
      </doc>
    XML
    doc = Nokogiri::XML(xml)
    nodeset = doc.xpath("(//. | //@* | //namespace::*)[not(self::mid)]")
    inc_nodes = {}
    inc_ns = {}
    nodeset.each do |n|
      if n.is_a?(Nokogiri::XML::Namespace)
        inc_ns[[n.prefix, n.href]] = true
      else
        inc_nodes[n] = true
      end
    end
    out = doc.canonicalize(Nokogiri::XML::XML_C14N_1_1) do |node, parent|
      if node.is_a?(Nokogiri::XML::Namespace)
        inc_ns.key?([node.prefix, node.href]) && (!parent || inc_nodes.key?(parent))
      else
        inc_nodes.key?(node)
      end
    end
    assert_includes(out, 'xmlns:a="urn:a"')
    assert_includes(out, 'xml:base="sub/file"')

    # Purely relative + relative xml:base must NOT raise URI::BadURIError
    rel_xml = '<doc xml:base="a/b/"><mid xml:base="bar/"><leaf xml:base="foo"/></mid></doc>'
    rel_doc = Nokogiri::XML(rel_xml)
    rel_out = rel_doc.canonicalize(Nokogiri::XML::XML_C14N_1_1) do |node, _parent|
      !(node.element? && node.name == "mid")
    end
    assert_includes(rel_out, 'xml:base="bar/foo"')
  end

  # --- 3. RELAX NG ---

  def test_relaxng_cycle_detection_and_valid_element_recursion
    # Unguarded direct ref cycle (RELAX NG §4.18) must raise at compile time, never SystemStackError
    cyclic_rng = <<~RNG
      <grammar xmlns="http://relaxng.org/ns/structure/1.0">
        <start><element name="p"><ref name="inline"/></element></start>
        <define name="inline">
          <choice>
            <text/>
            <element name="bold"><ref name="inline"/></element>
          </choice>
          <optional><ref name="inline"/></optional>
        </define>
      </grammar>
    RNG
    err = assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML::RelaxNG.from_document(Nokogiri::XML(cyclic_rng))
    end
    assert_match(/cycle/i, err.message)

    # Element-guarded recursion MUST still compile and validate
    valid_recursive_rng = <<~RNG
      <grammar xmlns="http://relaxng.org/ns/structure/1.0">
        <start><element name="p"><ref name="inline"/></element></start>
        <define name="inline">
          <zeroOrMore>
            <choice>
              <text/>
              <element name="bold"><ref name="inline"/></element>
            </choice>
          </zeroOrMore>
        </define>
      </grammar>
    RNG
    rng = Nokogiri::XML::RelaxNG.from_document(Nokogiri::XML(valid_recursive_rng))
    assert(rng.valid?(Nokogiri::XML("<p>a<bold>b<bold>c</bold></bold>d</p>")))
    refute(rng.valid?(Nokogiri::XML("<p><italic>bad</italic></p>")))
  end

  def test_relaxng_static_attribute_conflict_and_content_type_checks
    # Competing attributes in group (anyName vs xml:space)
    attr_conflict_rng = <<~RNG
      <element name="example" xmlns="http://relaxng.org/ns/structure/1.0">
        <zeroOrMore><attribute><anyName/></attribute></zeroOrMore>
        <optional><attribute name="xml:space"><value>preserve</value></attribute></optional>
      </element>
    RNG
    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML::RelaxNG.from_document(Nokogiri::XML(attr_conflict_rng))
    end

    # Content-type error: <data> + <element> in group
    content_type_rng = <<~RNG
      <element name="bad" xmlns="http://relaxng.org/ns/structure/1.0">
        <data type="string"/>
        <element name="note"><text/></element>
      </element>
    RNG
    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML::RelaxNG.from_document(Nokogiri::XML(content_type_rng))
    end

    # Simple + simple inside <list> remains valid
    valid_list_rng = <<~RNG
      <element name="pair" xmlns="http://relaxng.org/ns/structure/1.0" datatypeLibrary="http://www.w3.org/2001/XMLSchema-datatypes">
        <list><data type="integer"/><data type="integer"/></list>
      </element>
    RNG
    rng = Nokogiri::XML::RelaxNG.from_document(Nokogiri::XML(valid_list_rng))
    assert(rng.valid?(Nokogiri::XML("<pair>1 2</pair>")))
  end

  # --- 4. XInclude ---

  def test_xinclude_loop_detection_never_hangs
    xml = <<~XML
      <x xmlns:xi="http://www.w3.org/2001/XInclude">
        <a><xi:include xpointer="xpointer(//b)"/></a>
        <b><xi:include xpointer="xpointer(//a)"/></b>
      </x>
    XML
    doc = Nokogiri::XML(xml)
    err = assert_raises(Nokogiri::XML::SyntaxError) { doc.do_xinclude }
    assert_match(/loop/i, err.message)
  end

  def test_xinclude_markers_noxincnode_fragments_invalid_text_and_base_fixup
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "sub.xml"), "<root><p>one</p><p>two</p></root>")
      File.binwrite(File.join(dir, "bad.txt"), "hello\x0Bworld")
      File.write(File.join(dir, "good.txt"), "plain text")

      # Default do_xinclude emits XINCLUDE_START (19) and XINCLUDE_END (20), invisible in to_xml
      main_path = File.join(dir, "main.xml")
      main_xml = <<~XML
        <doc xmlns:xi="http://www.w3.org/2001/XInclude">
          <xi:include href="sub.xml#xpointer(//p)"/>
        </doc>
      XML
      doc = Nokogiri::XML::Document.parse(main_xml, main_path)
      doc.do_xinclude
      types = doc.root.children.map(&:node_type)
      assert_includes(types, Nokogiri::XML::Node::XINCLUDE_START)
      assert_includes(types, Nokogiri::XML::Node::XINCLUDE_END)
      assert_equal(%w[one two], doc.xpath("//p").map(&:text))
      refute_includes(doc.to_xml, "xi:include")

      # NOXINCNODE suppresses markers
      doc_no_markers = Nokogiri::XML::Document.parse(main_xml, main_path)
      doc_no_markers.do_xinclude(Nokogiri::XML::ParseOptions::DEFAULT_XML | Nokogiri::XML::ParseOptions::NOXINCNODE)
      types_no = doc_no_markers.root.children.map(&:node_type)
      refute_includes(types_no, Nokogiri::XML::Node::XINCLUDE_START)
      refute_includes(types_no, Nokogiri::XML::Node::XINCLUDE_END)

      # XInclude 2003 forbids fragment identifier in href
      xi2003_xml = <<~XML
        <doc xmlns:xi="http://www.w3.org/2003/XInclude">
          <xi:include href="sub.xml#xpointer(//p)"/>
        </doc>
      XML
      doc2003 = Nokogiri::XML::Document.parse(xi2003_xml, main_path)
      assert_raises(Nokogiri::XML::SyntaxError) { doc2003.do_xinclude }

      # parse="text" rejects invalid XML 1.0 chars
      bad_text_xml = <<~XML
        <doc xmlns:xi="http://www.w3.org/2001/XInclude">
          <xi:include href="bad.txt" parse="text"/>
        </doc>
      XML
      doc_bad = Nokogiri::XML::Document.parse(bad_text_xml, main_path)
      assert_raises(Nokogiri::XML::SyntaxError) { doc_bad.do_xinclude }

      # Same-document #id fragment with namespace preservation
      ns_xml = <<~XML
        <doc xmlns:xi="http://www.w3.org/2001/XInclude">
          <xi:include href="#target"/>
          <wrap xmlns:ns="urn:foo"><ns:elem xml:id="target">ok</ns:elem></wrap>
        </doc>
      XML
      doc_ns = Nokogiri::XML::Document.parse(ns_xml, main_path)
      doc_ns.do_xinclude
      elems = doc_ns.xpath("//ns:elem", "ns" => "urn:foo")
      assert_equal(2, elems.length)
      assert_equal("urn:foo", elems.first.namespace.href)
    end
  end

  # --- 5. W3C XSD ---

  def test_xsd_compile_time_validation_checks
    # Mismatched targetNamespace on xs:include
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "inc.xsd"), <<~XSD)
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:other">
          <xs:element name="x" type="xs:string"/>
        </xs:schema>
      XSD
      main_xsd = <<~XSD
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:main">
          <xs:include schemaLocation="inc.xsd"/>
        </xs:schema>
      XSD
      sdoc = Nokogiri::XML::Document.parse(main_xsd, File.join(dir, "main.xsd"))
      assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema.from_document(sdoc) }
    end

    # Invalid attribute on xs:annotation
    bad_annot = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:annotation death="1"/>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(bad_annot) }

    # Non-deterministic UPA content model
    upa_xsd = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="root">
          <xs:complexType>
            <xs:sequence>
              <xs:element name="a" type="xs:string" minOccurs="0"/>
              <xs:element name="a" type="xs:string"/>
            </xs:sequence>
          </xs:complexType>
        </xs:element>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(upa_xsd) }

    # scc-no-xmlns and src-attribute mutually exclusive default+fixed
    xmlns_attr = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:attribute name="xmlns" type="xs:string"/>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(xmlns_attr) }

    default_fixed = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:attribute name="a" type="xs:string" default="1" fixed="2"/>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(default_fixed) }

    # Circular substitutionGroup
    circ_sub = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="e" type="xs:string" substitutionGroup="e"/>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(circ_sub) }

    # Unresolved type reference
    bad_type = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="size" type="xs:non-positive-integer"/>
      </xs:schema>
    XSD
    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Schema(bad_type) }
  end

  def test_xsd_runtime_any_attribute_derivation_and_duration_min_exclusive
    # Extension inheriting base anyAttribute + adding new attribute
    ext_xsd = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:complexType name="Base">
          <xs:attribute name="a" type="xs:string"/>
          <xs:anyAttribute namespace="##other" processContents="lax"/>
        </xs:complexType>
        <xs:complexType name="Derived">
          <xs:complexContent>
            <xs:extension base="Base">
              <xs:attribute name="b" type="xs:string"/>
            </xs:extension>
          </xs:complexContent>
        </xs:complexType>
        <xs:element name="root" type="Derived"/>
      </xs:schema>
    XSD
    schema = Nokogiri::XML::Schema(ext_xsd)
    assert(schema.valid?(Nokogiri::XML('<root xmlns:x="urn:ext" a="1" b="2" x:extra="3"/>')))
    refute(schema.valid?(Nokogiri::XML('<root a="1" b="2" forbidden="3"/>')))

    # xs:duration minExclusive using the 4 W3C reference datetimes
    dur_xsd = <<~XSD
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:simpleType name="GtOneYear">
          <xs:restriction base="xs:duration">
            <xs:minExclusive value="P1Y"/>
          </xs:restriction>
        </xs:simpleType>
        <xs:element name="d" type="GtOneYear"/>
      </xs:schema>
    XSD
    dur_schema = Nokogiri::XML::Schema(dur_xsd)
    assert(dur_schema.valid?(Nokogiri::XML("<d>P367DT23H59M59S</d>")))
    refute(dur_schema.valid?(Nokogiri::XML("<d>P365D</d>")))
  end

  # --- 6. HTML4 ---

  def test_html4_windows1252_fallback_vs_explicit_utf8
    # Unlabelled Windows-1252 bytes fall back to CP1252 (matching libxml2)
    cp1252_html = "<html><body>\xA9 \x93hello\x94 &j\xD9</body></html>".b
    doc = Nokogiri::HTML4::Document.parse(cp1252_html)
    assert_equal("© \u201Chello\u201D &jÙ", doc.at_css("body").text)

    # Explicit UTF-8 meta keeps U+FFFD replacement on invalid UTF-8 bytes
    utf8_err_html = "<html><head><meta charset=\"utf-8\"></head><body>\xFF</body></html>".b
    doc_utf8 = Nokogiri::HTML4::Document.parse(utf8_err_html)
    assert_equal("\uFFFD", doc_utf8.at_css("body").text)
    assert_includes(doc_utf8.to_html, '<meta charset="UTF-8">')
  end

  def test_html4_script_style_cdata_and_entities_and_implied_whitespace
    html = <<~HTML
      <html>
        <head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"></head>
        <body>
          <script>if (a < b && c > d) {}</script>
          <style>body > p { color: red; }</style>
          <title>&amp;</title>
          <p>&Abreve; &AMP &scaron;</p>
        </body>
      </html>
    HTML
    doc = Nokogiri::HTML4::Document.parse(html)
    assert_equal(Nokogiri::XML::Node::CDATA_SECTION_NODE, doc.at_css("script").children.first.node_type)
    assert_equal(Nokogiri::XML::Node::CDATA_SECTION_NODE, doc.at_css("style").children.first.node_type)
    assert_equal(Nokogiri::XML::Node::TEXT_NODE, doc.at_css("title").children.first.node_type)
    assert_equal("\u0102 & \u0161", doc.at_css("p").text)
    assert_includes(doc.to_html, "charset=UTF-8")

    # HTML4 named entity serialization when encoding is unset (ASCII/HTML mode, like File.binread)
    ent_doc = Nokogiri::HTML4::Document.parse('<html><body><input value="&scaron;"></body></html>'.b)
    assert_includes(ent_doc.to_html, 'value="&scaron;"')

    # Implied whitespace inside <head> (implied1.html)
    imp = Nokogiri::HTML4::Document.parse("<head>   x")
    assert_equal("   ", imp.at_css("head").children.first.content)
  end

  def test_html4_meta_charset_casing_matches_libxml2
    # 1. http-equiv Content-Type preserves caller encoding casing (libxml2 2.15.4)
    html_ct = '<!DOCTYPE html><html><head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"></head><body>hello</body></html>'
    doc_ct = Nokogiri::HTML4.parse(html_ct)
    assert_equal("UTF-8", doc_ct.encoding)
    assert_equal("utf-8", doc_ct.meta_encoding)
    assert_includes(doc_ct.to_html, 'content="text/html; charset=UTF-8"')
    assert_includes(doc_ct.to_html(encoding: "utf-8"), 'content="text/html; charset=utf-8"')
    assert_includes(doc_ct.to_html(encoding: "UTF-8"), 'content="text/html; charset=UTF-8"')
    assert_includes(doc_ct.serialize(encoding: "utf-8"), 'content="text/html; charset=utf-8"')

    iso_lower = doc_ct.to_html(encoding: "iso-8859-1")
    assert_equal(Encoding::ISO_8859_1, iso_lower.encoding)
    assert_includes(iso_lower.encode("UTF-8"), 'content="text/html; charset=iso-8859-1"')

    iso_upper = doc_ct.to_html(encoding: "ISO-8859-1")
    assert_equal(Encoding::ISO_8859_1, iso_upper.encoding)
    assert_includes(iso_upper.encode("UTF-8"), 'content="text/html; charset=ISO-8859-1"')

    io = StringIO.new
    doc_ct.write_to(io, encoding: "utf-8")
    assert_includes(io.string, 'content="text/html; charset=utf-8"')
    assert_equal("utf-8", doc_ct.meta_encoding) # DOM attribute unchanged

    # 2. <meta charset="utf-8"> with and without explicit encoding:
    html_mc = '<!DOCTYPE html><html><head><meta charset="utf-8"></head><body>hello</body></html>'
    doc_mc = Nokogiri::HTML4.parse(html_mc)
    assert_includes(doc_mc.to_html, '<meta charset="UTF-8">')
    assert_includes(doc_mc.to_html(encoding: "utf-8"), '<meta charset="utf-8">')
    assert_includes(doc_mc.to_html(encoding: "UTF-8"), '<meta charset="UTF-8">')
    assert_includes(doc_mc.to_html(encoding: "iso-8859-1").encode("UTF-8"), '<meta charset="iso-8859-1">')
    assert_includes(doc_mc.to_html(encoding: "ISO-8859-1").encode("UTF-8"), '<meta charset="ISO-8859-1">')

    # 3. Auto-injected <meta charset="..."> inside <head>
    doc_nometa = Nokogiri::HTML4.parse("<!DOCTYPE html><html><head><title>x</title></head><body>hi</body></html>")
    assert_includes(doc_nometa.to_html, '<meta charset="UTF-8">')
    assert_includes(doc_nometa.to_html(encoding: "utf-8"), '<meta charset="utf-8">')
    assert_includes(doc_nometa.to_html(encoding: "iso-8859-1").encode("UTF-8"), '<meta charset="iso-8859-1">')

    # 4. Binary (ASCII-8BIT) input with lowercase utf-8 meta canonicalizes doc.encoding to "UTF-8"
    doc_bin = Nokogiri::HTML4.parse(html_ct.b)
    assert_equal("UTF-8", doc_bin.encoding)
    assert_equal("utf-8", doc_bin.meta_encoding)
    assert_includes(doc_bin.to_html, 'content="text/html; charset=UTF-8"')
    assert_includes(doc_bin.to_html(encoding: "utf-8"), 'content="text/html; charset=utf-8"')

    # 5. meta_encoding= and doc.encoding=
    doc_ct.meta_encoding = "utf-8"
    assert_equal("utf-8", doc_ct.meta_encoding)
    assert_includes(doc_ct.to_html, 'content="text/html; charset=UTF-8"')
    assert_includes(doc_ct.to_html(encoding: "utf-8"), 'content="text/html; charset=utf-8"')

    doc_ct.encoding = "utf-8"
    assert_includes(doc_ct.to_html, 'content="text/html; charset=utf-8"')
  end

  # --- 7. Ractor Safety ---

  def test_all_six_subsystems_are_ractor_safe
    skip("Ractor not available") unless defined?(Ractor)

    ractor = Ractor.new do
      doc = Nokogiri::XML('<doc xmlns:ns="urn:test" xml:base="a/"><elem xml:base="b"/></doc>')
      x_sci = doc.xpath("1.23e3")
      x_str = doc.xpath("string(12345678901234567890)")
      x_ns = doc.xpath("/doc/elem/namespace::*/..").map(&:name)
      c14n = doc.canonicalize(Nokogiri::XML::XML_C14N_1_1)
      rng = Nokogiri::XML::RelaxNG.from_document(
        Nokogiri::XML('<element name="ok" xmlns="http://relaxng.org/ns/structure/1.0"><text/></element>'),
      )
      xsd = Nokogiri::XML::Schema.from_document(
        Nokogiri::XML('<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="ok" type="xs:string"/></xs:schema>'),
      )
      h4 = Nokogiri::HTML4::Document.parse("<script>a&b</script><p>&Abreve;</p>")
      xi = Nokogiri::XML("<ok/>")
      xi.do_xinclude
      [
        x_sci,
        x_str,
        x_str.encoding.name,
        x_ns,
        c14n.include?("urn:test"),
        rng.valid?(Nokogiri::XML("<ok>hi</ok>")),
        xsd.valid?(Nokogiri::XML("<ok>hi</ok>")),
        h4.at_css("script").children.first.cdata?,
        h4.at_css("p").text,
      ]
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    assert_equal([1230.0, "1.23456789012346e+19", "UTF-8", ["elem"], true, true, true, true, "\u0102"], result)
  end

  def test_selector_cache_without_ractor_main_predicate
    skip("Ractor not available") unless defined?(Ractor)

    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      Ractor.singleton_class.undef_method(:main?) if Ractor.respond_to?(:main?)
      raise "Ractor.main? still defined" if Ractor.respond_to?(:main?)

      require "nokogiri"

      Nokogiri::CSS::SelectorCache.clear_cache
      Nokogiri::CSS::SelectorCache["k"] = "v"
      raise "main [] failed" unless Nokogiri::CSS::SelectorCache["k"] == "v"

      xp = Nokogiri::CSS.xpath_for("div.foo > span")
      raise "xpath_for failed" unless xp == ["//div[contains(concat(' ',normalize-space(@class),' '),' foo ')]/span"]

      ractor = Ractor.new do
        Nokogiri::CSS::SelectorCache["rk"] = "rv"
        got = Nokogiri::CSS::SelectorCache["rk"]
        Nokogiri::CSS::SelectorCache.clear_cache
        after = Nokogiri::CSS::SelectorCache["rk"]
        Nokogiri::CSS::SelectorCache.clear_cache(true)
        [got, after, Nokogiri::CSS.xpath_for("p > a")]
      end
      ractor_res = ractor.respond_to?(:value) ? ractor.value : ractor.take
      raise "ractor cache failed: \#{ractor_res.inspect}" unless ractor_res == ["rv", nil, ["//p/a"]]

      Nokogiri::CSS::SelectorCache.clear_cache(true)
      raise "main clear_cache failed" unless Nokogiri::CSS::SelectorCache["k"].nil?
      print "OK"
    RUBY

    out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-W:no-experimental", "-I#{lib_dir}", "-e", script)
    assert(status.success?, "Subprocess failed: stdout=#{out.inspect} stderr=#{err.inspect}")
    assert_equal("OK", out)
    assert_equal("", err, "Expected zero -w warnings, got: #{err}")
  end
end
