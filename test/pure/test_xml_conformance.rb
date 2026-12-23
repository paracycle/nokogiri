# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "nokogiri"

class PureXmlConformanceTest < Minitest::Test
  def parse_strict(xml, url = nil, &blk)
    Nokogiri::XML::Document.parse(xml, url) do |c|
      c.strict.nonet
      blk&.call(c)
    end
  end

  def parse_recover(xml, url = nil, &blk)
    Nokogiri::XML::Document.parse(xml, url) do |c|
      c.recover.nonet
      blk&.call(c)
    end
  end

  def test_multibyte_numeric_character_references
    doc = Nokogiri::XML('<r>a&#233;&#x20ac;&#x1f642;&#33;z</r>')
    assert_equal("a\u00e9\u20ac\u{1f642}!z", doc.root.text)
  end

  # --- 1. P0 Entity Recursion, Amplification, & External Entities ---

  def test_p0_circular_external_entity_does_not_stack_overflow
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "001.ent"), "&e;")
      xml_path = File.join(dir, "001.xml")
      xml = "<!DOCTYPE doc [<!ENTITY e SYSTEM \"001.ent\">]><doc>&e;</doc>"
      File.write(xml_path, xml)

      err = assert_raises(Nokogiri::XML::SyntaxError) do
        parse_strict(xml, xml_path) { |c| c.dtdload.noent }
      end
      assert_match(/entity reference loop/i, err.message)

      doc = parse_recover(xml, xml_path) { |c| c.dtdload.noent }
      assert(doc.errors.any? { |e| e.message =~ /entity reference loop/i })
    end
  end

  def test_p0_circular_parameter_entity_loop_rejected
    xml = <<~XML
      <!DOCTYPE doc [
        <!ENTITY % z '&#37;z; &#37;z;'>
        %z;
      ]>
      <doc/>
    XML
    err = assert_raises(Nokogiri::XML::SyntaxError) { parse_strict(xml) }
    assert_match(/entity reference loop/i, err.message)
  end

  def test_p0_quadratic_default_attribute_amplification_guard
    decls = (0...300).map { |i| format("a%03d (0) '0'", i) }.join(" ")
    elems = "<e/>" * 285
    xml = "<!DOCTYPE doc [<!ELEMENT doc (e*)><!ELEMENT e EMPTY><!ATTLIST e #{decls}>]><doc>#{elems}</doc>"

    err = assert_raises(Nokogiri::XML::SyntaxError) { parse_strict(xml) }
    assert_match(/amplification/i, err.message)
  end

  def test_external_entity_expansion_preserves_surrounding_text
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "world.txt"), "world")
      xml_path = File.join(dir, "example.xml")
      xml = <<~XML
        <!DOCTYPE doc [
          <!ENTITY ent1 "Hello">
          <!ENTITY ent2 SYSTEM "world.txt">
        ]>
        <doc>
           &ent1;, &ent2;!
        </doc>
      XML
      File.write(xml_path, xml)

      doc = parse_recover(xml, xml_path) { |c| c.dtdload.dtdattr.noent }
      assert_equal("\n   Hello, world!\n", doc.root.text)
    end
  end

  def test_long_entity_name_over_64_bytes
    long_name = "very_big_entity_name_" + ("0123456789" * 15)
    xml = "<!DOCTYPE doc [<!ENTITY #{long_name} '\"Yes\"'>]><doc>He said &#x26; / &" + long_name + ";</doc>"
    doc = parse_strict(xml) { |c| c.noent }
    assert_equal('He said & / "Yes"', doc.root.text)
    assert_empty(doc.errors)

    col = SaxCollector.new
    Nokogiri::XML::SAX::Parser.new(col).parse_memory(xml)
    assert_empty(col.errors)
    chars = col.events.select { |e| e[0] == :ch }.map { |e| e[1] }.join
    assert_equal('He said & / "Yes"', chars)
  end

  def test_entity_charref_replacement_and_cr_normalization
    # ent11: &#13; in entity value becomes \r, then EOL-normalized to \n on expansion
    ent11 = "<?xml version=\"1.0\"?>\n<!DOCTYPE doc [<!ENTITY newl \"&#13;\">]>\n<doc>&newl;</doc>"
    d11 = parse_strict(ent11) { |c| c.noent }
    assert_equal("\n", d11.root.text)

    # xml1: double-escaped char ref in entity replacement text
    xml1 = <<~XML
      <?xml version="1.0"?>
      <!DOCTYPE test [
      <!ENTITY example "<p>An ampersand (&#38;#38;) and (&#38;#38;#38;) and (&amp;amp;).</p>">
      ]>
      <test>&example;</test>
    XML
    d1 = parse_strict(xml1) { |c| c.noent }
    assert_equal("An ampersand (&) and (&#38;) and (&amp;).", d1.root.at_xpath("p").text)

    # xml2: PE expanding another PE defining a general entity
    xml2 = <<~XML
      <?xml version='1.0'?>
      <!DOCTYPE test [
      <!ELEMENT test (#PCDATA)>
      <!ENTITY % xx '&#37;zz;'>
      <!ENTITY % zz '&#60;!ENTITY tricky "error-prone" >'>
      %xx;
      ]>
      <test>This sample shows a &tricky; method.</test>
    XML
    d2 = parse_strict(xml2) { |c| c.noent }
    assert_equal("This sample shows a error-prone method.", d2.root.text)
  end

  def test_undeclared_entity_with_external_dtd_warns_not_fatal
    xml = <<~XML
      <!DOCTYPE doc SYSTEM "nonexistent.dtd">
      <doc>
        <elem attr="&undeclared;"/>
        <elem>&undeclared;</elem>
      </doc>
    XML
    doc = parse_strict(xml)
    assert(doc.errors.all?(&:warning?))
  end

  # --- 2. High-Leverage to_xml & Serializer Parity ---

  def test_standalone_preserved_in_xml_decl
    d_yes = parse_strict('<?xml version="1.0" standalone="yes"?><a/>')
    assert_equal("<?xml version=\"1.0\" standalone=\"yes\"?>\n<a/>\n", d_yes.to_xml)

    d_no = parse_strict('<?xml version="1.0" encoding="UTF-8" standalone="no"?><a/>')
    assert_equal("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\"?>\n<a/>\n", d_no.to_xml)

    d_none = parse_strict('<?xml version="1.0"?><a/>')
    assert_equal("<?xml version=\"1.0\"?>\n<a/>\n", d_none.to_xml)
  end

  def test_utf16_to_xml_emits_little_endian_bom
    utf16_in = ("\xFE\xFF".b + '<?xml version="1.0" encoding="UTF-16"?><doc>hi</doc>'.encode(Encoding::UTF_16BE).b)
    doc = parse_strict(utf16_in)
    out = doc.to_xml
    assert_equal(Encoding::UTF_16, out.encoding)
    assert_equal("\xFF\xFE".b, out.b[0, 2])
    assert_includes(out.encode(Encoding::UTF_8), "<doc>hi</doc>")
  end

  def test_xhtml1_strict_serialization_parity
    xhtml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd">
      <html xml:lang="en" lang="en">
        <head>
          <title>T</title>
        </head>
        <body>
          <img src="a.gif" alt="a"/>
          <p/>
          <p lang="fr">a</p>
          <p name="frag">b</p>
          <dl compact=""/>
        </body>
      </html>
    XML
    doc = parse_strict(xhtml)
    out = doc.to_xml
    assert_includes(out, '<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en" lang="en">')
    assert_includes(out, '<head><meta http-equiv="Content-Type" content="text/html; charset=UTF-8" />')
    assert_includes(out, '<img src="a.gif" alt="a" />')
    assert_includes(out, "<p></p>")
    assert_includes(out, '<p lang="fr" xml:lang="fr">a</p>')
    assert_includes(out, '<p name="frag" id="frag">b</p>')
    assert_includes(out, '<dl compact="compact"></dl>')
  end

  def test_dtd_canonical_to_xml_formatting
    xml = <<~XML
      <!DOCTYPE doc [
      <!ELEMENT doc ((a | b)+ , c ,  d)*>
      <!ELEMENT x (test*)>
      <!ATTLIST doc a1 NMTOKENS " 1   2       " a2 (yes|no) "yes">
      <!-- comment inside dtd -->
      ]>
      <doc/>
    XML
    doc = parse_strict(xml)
    out = doc.to_xml
    assert_includes(out, "<!ELEMENT doc ((a | b)+ , c , d)*>\n")
    assert_includes(out, "<!ELEMENT x (test)*>\n")
    assert_includes(out, "<!ATTLIST doc a1 NMTOKENS \"1 2\">\n")
    assert_includes(out, "<!ATTLIST doc a2 (yes | no) \"yes\">\n")
    assert_includes(out, "<!-- comment inside dtd -->]>")
  end

  # --- 3. Strict XML 1.0 Well-Formedness & OLD10 ---

  def test_unicode_name_validation_5th_ed_and_old10
    # U+00D7 (multiplication sign) is never a NameStartChar
    assert_raises(Nokogiri::XML::SyntaxError) { parse_strict("<!DOCTYPE a [<?\u00D7 pi?>]><a/>") }
    # U+02FF is valid NameStartChar in XML 1.0 5th ed, invalid in OLD10 (4th ed)
    assert_empty(parse_strict("<!DOCTYPE a [<?_\u02FF pi?>]><a/>").errors)
    assert_raises(Nokogiri::XML::SyntaxError) { parse_strict("<!DOCTYPE a [<?_\u02FF pi?>]><a/>") { |c| c.old10 } }
    # Version 1.7 allowed in 5th ed, rejected in OLD10
    assert_empty(parse_strict('<?xml version="1.7"?><a/>').errors)
    assert_raises(Nokogiri::XML::SyntaxError) { parse_strict('<?xml version="1.7"?><a/>') { |c| c.old10 } }
  end

  def test_strict_prolog_text_attr_and_dtd_grammar_errors
    not_wf_cases = [
      '<?xml encoding="UTF-8"?><a/>',                         # missing version
      '<?xml version="1.0" standalone="maybe"?><a/>',         # bad standalone
      '<?xml version="1.0" encoding="123bad"?><a/>',          # bad encoding name
      '<?XML version="1.0"?><a/>',                            # uppercase XML PI
      " <a/><b/>",                                            # extra root
      "<doc>a]]>b</doc>",                                     # ]]> in text
      '<doc a="x<y"/>',                                       # unescaped < in attr
      "<doc><!-- bad ---></doc>",                             # trailing - in comment
      "<![CDATA[x]]><doc/>",                                  # CDATA outside root
      "<doc>\uFFFE</doc>",                                    # non-char U+FFFE
      "<!DOCTYPEdoc><doc/>",                                  # missing ws after DOCTYPE
      "<!DOCTYPE doc [<!ELEMENT doc (a, b | c)>]><doc/>",     # mixed , and |
      "<!DOCTYPE doc [<!ELEMENT doc (#PCDATA | a)>]><doc/>",  # missing * in Mixed
      "<!DOCTYPE doc [<!ELEMENT doc (#PCDATA)?>]><doc/>",     # ? on #PCDATA
      "<!DOCTYPE doc [<!ELEMENT doc ()>]><doc/>",             # empty content group
      "<!DOCTYPE doc [<!ATTLIST doc a BADTYPE #IMPLIED>]><doc/>",
      "<!DOCTYPE doc [<!ATTLIST doc a (x|y) #FIXED>]><doc/>",
      "<!DOCTYPE doc [<!ENTITY e 'a % b'>]><doc/>",          # bare % in EntityValue
      "<!DOCTYPE doc [<!ENTITY % p 'EMPTY'><!ELEMENT doc %p;>]><doc/>", # PE inside internal subset decl
      "<!DOCTYPE doc [<![INCLUDE[<!ELEMENT doc EMPTY>]]> ]><doc/>",      # conditional section in internal subset
      "<!DOCTYPE doc [<!ENTITY e SYSTEM 'foo#frag'>]><doc/>", # URI fragment in entity system_id
      "<!DOCTYPE doc [<!ENTITY e '</foo><foo>'>]><doc><foo>&e;</foo></doc>", # unbalanced entity without noent
    ]
    not_wf_cases.each do |xml|
      assert_raises(Nokogiri::XML::SyntaxError, "Expected SyntaxError for: #{xml.inspect}") do
        parse_strict(xml)
      end
    end
  end

  # --- 4. XML Namespaces 1.0 Semantics ---

  def test_namespaces_1_0_fatal_vs_non_fatal_and_qnames
    # Non-fatal NS errors (level 2): DO NOT raise under strict, populate doc.errors
    non_fatal = [
      '<foo xmlns:="http://example.com/"/>',
      "<:/>",
      "<:foo/>",
      '<f: xmlns:f="http://example.com/foo"/>',
      '<f:a: xmlns:f="http://example.com/foo"/>',
      '<f:a:b xmlns:f="http://example.com/foo"/>',
      "<f:foo/>",
      '<tst xmlns:xml="http://example.com/"/>',
      '<tst xmlns:a="http://example.com/" xmlns:b="http://example.com/" a:err="1" b:err="2"/>',
      '<doc xmlns:a=""/>',
      '<doc xmlns:xmlns="http://example.com/"/>',
      '<doc xmlns="http://www.w3.org/2000/xmlns/"/>',
      '<doc xmlns="http://www.w3.org/XML/1998/namespace"/>',
      "<?a:b data?><doc/>",
    ]
    non_fatal.each do |xml|
      doc = parse_strict(xml)
      refute_empty(doc.errors, "Expected NS error for: #{xml}")
      assert(doc.errors.all? { |e| e.level == 2 }, "Expected level 2 error for: #{xml}")
    end

    # Malformed QNames preserve full name
    assert_equal("f:", parse_strict('<f: xmlns:f="http://example.com/foo"/>').root.name)
    assert_equal("f:a:b", parse_strict('<f:a:b xmlns:f="http://example.com/foo"/>').root.name)
    assert_empty(parse_strict('<tst xmlns:xml="http://example.com/"/>').root.namespace_definitions)

    # Duplicate xmlns / xmlns:a are FATAL (level 3)
    assert_raises(Nokogiri::XML::SyntaxError) do
      parse_strict('<tst xmlns="http://example.com/" xmlns="http://example.com/"/>')
    end
    assert_raises(Nokogiri::XML::SyntaxError) do
      parse_strict('<tst xmlns:a="http://example.com/" xmlns:a="http://example.com/"/>')
    end
  end

  # --- 5. DTDATTR, Defaulted xmlns, Non-CDATA Normalization, & OPT_DTDVALID ---

  def test_defaulted_xmlns_and_non_cdata_normalization
    defattr = <<~XML
      <!DOCTYPE doc [
        <!ELEMENT doc EMPTY>
        <!ATTLIST doc xmlns CDATA #FIXED "http://www.example.com/" a NMTOKENS #IMPLIED>
      ]>
      <doc a="  one   two  "/>
    XML
    doc = parse_strict(defattr)
    assert_equal("http://www.example.com/", doc.root.namespace.href)
    assert_equal("one two", doc.root["a"])

    # Non-CDATA entity normalization differs cleanly between noent=false and noent=true (att11)
    att11 = <<~XML
      <!DOCTYPE doc [
        <!ATTLIST doc n NMTOKEN #IMPLIED>
        <!ENTITY ent " entityreference ">
      ]>
      <doc n=" &ent;   &ent; "/>
    XML
    d_raw = parse_strict(att11)
    assert_equal(" entityreference   entityreference ", d_raw.root["n"])
    d_noent = parse_strict(att11) { |c| c.noent }
    assert_equal("entityreference entityreference", d_noent.root["n"])
  end

  def test_parse_time_dtdvalid_checks
    # No DTD -> validation error without raising under strict
    d_nodtd = parse_strict("<doc/>") { |c| c.dtdvalid }
    assert(d_nodtd.errors.any? { |e| e.message =~ /no DTD found/i })

    # Non-deterministic content model (VC/ElementValid8)
    nondet = <<~XML
      <!DOCTYPE doc [
        <!ELEMENT doc ((a, b) | (a, c))>
        <!ELEMENT a EMPTY>
        <!ELEMENT b EMPTY>
        <!ELEMENT c EMPTY>
      ]>
      <doc><a/><b/></doc>
    XML
    d_nd = parse_strict(nondet) { |c| c.dtdvalid }
    assert(d_nd.errors.any? { |e| e.message =~ /not deterministic/i })

    # NMTOKENS with tab charref &#x9; (VC/AttributeNmtokens, XML 1.0 2e E20)
    nmtok = <<~XML
      <!DOCTYPE test [
        <!ELEMENT test EMPTY>
        <!ATTLIST test attr1 NMTOKENS #IMPLIED>
      ]>
      <test attr1=" a&#x9;b "/>
    XML
    d_nm = parse_strict(nmtok) { |c| c.dtdvalid }
    refute_empty(d_nm.errors)

    # EMPTY element containing comment is invalid
    empty_cm = "<!DOCTYPE e [<!ELEMENT e EMPTY>]><e><!-- c --></e>"
    d_ec = parse_strict(empty_cm) { |c| c.dtdvalid }
    refute_empty(d_ec.errors)

    # External DTD + standalone="yes" VCs + valid external DTD
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "ext.dtd"), <<~DTD)
        <!ELEMENT root (child)>
        <!ELEMENT child EMPTY>
        <!ATTLIST child a NMTOKEN "def">
      DTD
      xml_path = File.join(dir, "doc.xml")

      valid_xml = '<?xml version="1.0"?><!DOCTYPE root SYSTEM "ext.dtd"><root><child/></root>'
      d_ok = parse_strict(valid_xml, xml_path) { |c| c.dtdload.dtdvalid }
      assert_empty(d_ok.errors)
      assert_equal("def", d_ok.root.at_xpath("child")["a"])

      sa_xml = '<?xml version="1.0" standalone="yes"?><!DOCTYPE root SYSTEM "ext.dtd"><root>  <child/>  </root>'
      d_sa = parse_strict(sa_xml, xml_path) { |c| c.dtdload.dtdvalid }
      refute_empty(d_sa.errors)
    end
  end

  # --- 6. Streaming SAX, PushParser, & XML::Reader Parity ---

  class SaxCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors

    def initialize
      super
      @events = []
      @errors = []
    end

    def xmldecl(v, e, s); @events << [:xd, v, e, s]; end
    def start_element_namespace(n, a = [], p = nil, u = nil, ns = [])
      @events << [:se, n, a.map { |x| [x.localname, x.prefix, x.uri, x.value] }, p, u, ns]
    end
    def characters(s); @events << [:ch, s]; end
    def comment(s); @events << [:cm, s]; end
    def processing_instruction(t, d); @events << [:pi, t, d]; end
    def error(m); @errors << m; end
  end

  def test_sax_push_chunked_utf16_with_and_without_bom
    xml_utf8 = '<?xml version="1.0" encoding="UTF-16"?><root><item>hello</item></root>'
    [
      "\xFF\xFE".b + xml_utf8.encode(Encoding::UTF_16LE).b,
      "\xFE\xFF".b + xml_utf8.encode(Encoding::UTF_16BE).b,
      xml_utf8.encode(Encoding::UTF_16LE).b,
      xml_utf8.encode(Encoding::UTF_16BE).b,
    ].each do |raw|
      col = SaxCollector.new
      parser = Nokogiri::XML::SAX::PushParser.new(col)
      # Feed tiny odd-sized chunks (1, 3, 5, 7 bytes) to stress BOM/XMLDecl boundaries
      pos = 0
      sizes = [1, 3, 7, 2, 5, 13]
      idx = 0
      while pos < raw.bytesize
        sz = sizes[idx % sizes.length]
        parser << raw.byteslice(pos, sz)
        pos += sz
        idx += 1
      end
      parser.finish
      assert_empty(col.errors)
      assert(col.events.any? { |e| e[0] == :se && e[1] == "item" })
      chars = col.events.select { |e| e[0] == :ch }.map { |e| e[1] }.join
      assert_equal("hello", chars)
    end
  end

  def test_streaming_boundaries1_entity_in_ns_uri_and_reader_utf16le
    boundaries = <<~XML
      <?xml version="1.0"?>
      <!DOCTYPE d [
        <!ENTITY a "]>">
        <!--> ]> -->
      ]>
      <?pi p1?>
      <d a=">">ok</d>
    XML

    col = SaxCollector.new
    Nokogiri::XML::SAX::Parser.new(col).parse_memory(boundaries)
    assert_empty(col.errors)
    assert_equal([:xd, "1.0", nil, nil], col.events[0])
    assert_equal([:cm, "> ]> "], col.events[1])
    assert_equal([:pi, "pi", "p1"], col.events[2])
    assert_equal(:se, col.events[3][0])

    reader = Nokogiri::XML::Reader.from_memory(boundaries)
    types = []
    reader.each { |n| types << [n.node_type, n.name] }
    assert_includes(types, [Nokogiri::XML::Reader::TYPE_PROCESSING_INSTRUCTION, "pi"])
    assert_includes(types, [Nokogiri::XML::Reader::TYPE_ELEMENT, "d"])

    # Entity inside xmlns URI in SAX
    ent_ns = '<!DOCTYPE d [<!ENTITY e "-">]><d xmlns="foo:x&#38;x&e;x"/>'
    col2 = SaxCollector.new
    Nokogiri::XML::SAX::Parser.new(col2).parse_memory(ent_ns)
    se = col2.events.find { |e| e[0] == :se }
    assert_equal("foo:x&x-x", se[4])

    # UTF-16LE without BOM in XML::Reader
    utf16_no_bom = '<?xml version="1.0" encoding="UTF-16LE"?><root id="1"/>'.encode(Encoding::UTF_16LE).b
    r2 = Nokogiri::XML::Reader.from_memory(utf16_no_bom)
    nodes = []
    r2.each { |n| nodes << [n.name, n.attribute_hash] }
    assert_equal([["root", { "id" => "1" }]], nodes)
  end
end
