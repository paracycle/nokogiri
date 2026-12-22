# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "nokogiri"

class PureXsltConformanceTest < Minitest::Test
  def transform_str(xsl, xml, params = [], xsl_url: nil, xml_url: nil)
    opts = Nokogiri::XML::ParseOptions::DEFAULT_XSLT
    xsl_doc = Nokogiri::XML::Document.parse(xsl, xsl_url, nil, opts)
    xml_doc = Nokogiri::XML::Document.parse(xml, xml_url, nil, opts)
    sheet = Nokogiri::XSLT::Stylesheet.parse_stylesheet_doc(xsl_doc)
    result = sheet.transform(xml_doc, params)
    sheet.serialize(result)
  end

  # --- 1. P0 crash regressions: recursion caps & namespace::* axis ---

  def test_exslt_function_infinite_recursion_raises_cleanly
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:func="http://exslt.org/functions"
        xmlns:my="urn:my"
        extension-element-prefixes="func">
        <func:function name="my:loop">
          <func:result select="my:loop()"/>
        </func:function>
        <xsl:template match="/">
          <out><xsl:value-of select="my:loop()"/></out>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    err = assert_raises(RuntimeError) { transform_str(xsl, "<doc/>") }
    assert_match(/recursion|depth/i, err.message)
  end

  def test_dyn_evaluate_infinite_recursion_raises_cleanly
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:dyn="http://exslt.org/dynamic"
        extension-element-prefixes="dyn">
        <xsl:template match="/">
          <out><xsl:value-of select="dyn:evaluate(.)"/></out>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    err = assert_raises(RuntimeError) { transform_str(xsl, "<doc>dyn:evaluate(.)</doc>") }
    assert_match(/recursion|depth/i, err.message)
  end

  def test_namespace_axis_iteration_sort_and_generate_id
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/root">
          <xsl:for-each select="namespace::*">
            <xsl:sort select="name()"/>
            <xsl:value-of select="name()"/>=<xsl:value-of select="."/>|<xsl:value-of select="local-name()"/>|<xsl:value-of select="namespace-uri()"/>|<xsl:value-of select="string-length(generate-id()) > 0"/>
            <xsl:text>&#10;</xsl:text>
          </xsl:for-each>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    xml = %(<root xmlns:b="urn:b" xmlns:a="urn:a"/>)
    out = transform_str(xsl, xml)
    assert_equal(Encoding::UTF_8, out.encoding)
    assert_includes(out, "a=urn:a|a||true\n")
    assert_includes(out, "b=urn:b|b||true\n")
    assert_includes(out, "xml=http://www.w3.org/XML/1998/namespace|xml||true\n")

    # generate-id() on namespace nodes follows libxslt's id<N>ns<HEX> convention
    xsl_id = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/root">
          <xsl:value-of select="generate-id(.)"/>:<xsl:value-of select="generate-id(namespace::*[name()='a'])"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    ids = transform_str(xsl_id, xml)
    assert_match(/\Aid\d+:id\d+ns[0-9A-F]+\z/, ids)
  end

  # --- 2. XML, HTML & XHTML serialization parity ---

  def test_xml_trailing_newline_empty_doc_encoding_and_unformatted_subtree
    # Empty output document omits XML declaration
    xsl_empty = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template match="/"/>
      </xsl:stylesheet>
    XSL
    empty_out = transform_str(xsl_empty, "<doc/>")
    assert_equal("", empty_out)
    assert_equal(Encoding::UTF_8, empty_out.encoding)

    # Trailing newline on XML output + unformattedNode subtree when mixed with text
    xsl_indent = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="xml" indent="yes"/>
        <xsl:template match="/">
          <root>
            <pure><a/><b/></pure>
            <mixed>hi<inner><x/></inner></mixed>
          </root>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl_indent, "<doc/>")
    assert_equal(Encoding::UTF_8, out.encoding)
    expected = "<?xml version=\"1.0\"?>\n<root>\n  <pure>\n    <a/>\n    <b/>\n  </pure>\n  <mixed>hi<inner><x/></inner></mixed>\n</root>\n"
    assert_equal(expected, out)
  end

  def test_default_namespace_undeclaration_on_no_namespace_child
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template match="/">
          <outer xmlns="urn:default">
            <xsl:element name="inner" namespace=""/>
          </outer>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>")
    assert_equal("<?xml version=\"1.0\"?>\n<outer xmlns=\"urn:default\"><inner xmlns=\"\"/></outer>\n", out)
  end

  def test_cdata_section_elements_with_default_namespace
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns="urn:example">
        <xsl:output method="xml" cdata-section-elements="code"/>
        <xsl:template match="/">
          <root><code>&lt;a&amp;b&gt;</code></root>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>")
    assert_includes(out, "<code><![CDATA[<a&b>]]></code>")
  end

  def test_html_meta_charset_uri_escaping_and_xhtml_serialization
    xsl_html = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="html" encoding="UTF-8"/>
        <xsl:template match="/">
          <html><head><title>T</title></head><body><a href="hello world.html">go</a></body></html>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    html = transform_str(xsl_html, "<doc/>")
    assert_includes(html, '<meta charset="UTF-8">')
    assert_includes(html, 'href="hello%20world.html"')

    xsl_xhtml = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns="http://www.w3.org/1999/xhtml">
        <xsl:output method="xml"
          doctype-public="-//W3C//DTD XHTML 1.0 Strict//EN"
          doctype-system="http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd"/>
        <xsl:template match="/">
          <html><head><title>X</title></head><body><p/><br/></body></html>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    xhtml = transform_str(xsl_xhtml, "<doc/>")
    assert_includes(xhtml, '<meta http-equiv="Content-Type" content="text/html; charset=UTF-8" />')
    assert_includes(xhtml, "<p></p><br />")
  end

  # --- 3. EXSLT date:*, str:*, dyn:*, saxon:*, libxslt/xt extensions ---

  def test_exslt_date_functions
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:date="http://exslt.org/dates-and-times"
        extension-element-prefixes="date">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:value-of select="date:year('2024-02-29')"/>|
          <xsl:value-of select="date:leap-year('2024-02-29')"/>|
          <xsl:value-of select="date:month-name('2024-02-29')"/>|
          <xsl:value-of select="date:day-in-year('2024-03-01')"/>|
          <xsl:value-of select="date:day-name('2024-02-29')"/>|
          <xsl:value-of select="date:week-in-year('2000-01-01')"/>|
          <xsl:value-of select="date:add('2024-01-31', 'P1M')"/>|
          <xsl:value-of select="date:difference('2024-01-01', '2024-01-11')"/>|
          <xsl:value-of select="date:seconds('P1DT2H3M4S')"/>|
          <xsl:value-of select="date:duration(93784)"/>|
          <xsl:value-of select="date:add-duration('P1DT12H', 'PT12H')"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>").gsub(/\s+/, "")
    assert_equal("2024|true|February|61|Thursday|52|2024-02-29|P10D|93784|P1DT2H3M4S|P2D", out)
  end

  def test_exslt_strings_dynamic_saxon_and_node_set_extensions
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:str="http://exslt.org/strings"
        xmlns:dyn="http://exslt.org/dynamic"
        xmlns:saxon="http://icl.com/saxon"
        xmlns:libxslt="http://xmlsoft.org/XSLT/namespace"
        xmlns:xt="http://www.jclark.com/xt"
        extension-element-prefixes="str dyn saxon libxslt xt">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:variable name="frag"><a>1</a><a>2</a></xsl:variable>
          <xsl:value-of select="count(str:split('a,b,c', ','))"/>|
          <xsl:value-of select="str:encode-uri('a@b c/d', false())"/>|
          <xsl:value-of select="str:decode-uri('a%40b%20c')"/>|
          <xsl:value-of select="str:replace('foo-bar-foo', 'foo', 'baz')"/>|
          <xsl:value-of select="sum(dyn:map(//n, '. * 2'))"/>|
          <xsl:variable name="expr" select="saxon:expression('sum(//n) + 1')"/>
          <xsl:value-of select="saxon:eval($expr)"/>|
          <xsl:value-of select="saxon:evaluate('count(//n)')"/>|
          <xsl:value-of select="count(libxslt:node-set($frag)/a)"/>|
          <xsl:value-of select="count(xt:node-set($frag)/a)"/>|
          <xsl:value-of select="count(saxon:node-set($frag)/a)"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc><n>3</n><n>4</n></doc>").gsub(/\s+/, "")
    assert_equal("3|a@b%20c/d|a@bc|baz-bar-baz|14|8|2|2|2|2", out)
  end

  def test_xt_document_writes_secondary_output_file
    Dir.mktmpdir("pure_xslt_xt_doc") do |dir|
      Dir.mkdir(File.join(dir, "sub"))
      target = File.join(dir, "sub", "piece.xml")
      xsl = <<~XSL
        <xsl:stylesheet version="1.0"
          xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
          xmlns:xt="http://www.jclark.com/xt"
          extension-element-prefixes="xt">
          <xsl:template match="/">
            <main>ok</main>
            <xt:document href="#{target}">
              <secondary><xsl:value-of select="/doc"/></secondary>
            </xt:document>
          </xsl:template>
        </xsl:stylesheet>
      XSL
      out = transform_str(xsl, "<doc>written</doc>")
      assert_includes(out, "<main>ok</main>")
      assert(File.file?(target), "expected xt:document to create #{target}")
      assert_equal("<?xml version=\"1.0\"?>\n<secondary>written</secondary>\n", File.read(target))
    end
  end

  # --- 4. XSLT 1.0 core semantics & bug regressions ---

  def test_element_available_default_ns_and_func_result
    xsl = <<~XSL
      <stylesheet version="1.0"
        xmlns="http://www.w3.org/1999/XSL/Transform"
        xmlns:func="http://exslt.org/functions">
        <output method="text"/>
        <template match="/">
          <value-of select="element-available('apply-templates')"/>|
          <value-of select="element-available('func:result')"/>|
          <value-of select="element-available('func:function')"/>
        </template>
      </stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>").gsub(/\s+/, "")
    assert_equal("true|true|false", out)
  end

  def test_namespace_alias_preserves_stylesheet_prefix
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:axsl="http://www.w3.org/1999/XSL/TransformAlias">
        <xsl:namespace-alias stylesheet-prefix="axsl" result-prefix="xsl"/>
        <xsl:template match="/">
          <axsl:stylesheet version="1.0"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>")
    assert_includes(out, '<axsl:stylesheet xmlns:axsl="http://www.w3.org/1999/XSL/Transform" version="1.0"/>')
  end

  def test_attribute_set_precedence_and_same_precedence_overwrite
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:attribute-set name="base">
          <xsl:attribute name="a">1</xsl:attribute>
          <xsl:attribute name="b">1</xsl:attribute>
        </xsl:attribute-set>
        <xsl:attribute-set name="derived" use-attribute-sets="base">
          <xsl:attribute name="a">2</xsl:attribute>
        </xsl:attribute-set>
        <xsl:attribute-set name="same">
          <xsl:attribute name="x">1</xsl:attribute>
          <xsl:attribute name="x">2</xsl:attribute>
          <xsl:attribute name="y">1</xsl:attribute>
        </xsl:attribute-set>
        <xsl:attribute-set name="same">
          <xsl:attribute name="y">2</xsl:attribute>
        </xsl:attribute-set>
        <xsl:template match="/">
          <root>
            <e1 xsl:use-attribute-sets="derived"/>
            <e2 xsl:use-attribute-sets="same"/>
          </root>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>")
    assert_includes(out, '<e1 a="2" b="1"/>')
    assert_includes(out, '<e2 x="2" y="2"/>')
  end

  def test_number_any_on_attribute_and_unicode_digits
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:for-each select="//@k">
            <xsl:number level="any" count="node()|@*" format="1"/>,
          </xsl:for-each>
          <xsl:number value="12" format="&#x0661;"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, '<r><a k="x"/><b k="y"/></r>').gsub(/\s+/, "")
    assert_equal("3,4,\u0661\u0662", out)
  end

  def test_format_number_half_up_and_zero_handling
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:value-of select="format-number(2.5, '0')"/>|
          <xsl:value-of select="format-number(0, '#.###')"/>|
          <xsl:value-of select="format-number(-0.0001, '0.00')"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>").gsub(/\s+/, "")
    assert_equal("3|0|-0.00", out)
  end

  def test_id_lookup_internal_and_external_dtd_with_parameter_entity
    Dir.mktmpdir("pure_xslt_dtd_id") do |dir|
      File.write(File.join(dir, "attrs.mod"), "<!ATTLIST item ref ID #IMPLIED>\n")
      File.write(File.join(dir, "main.dtd"), <<~DTD)
        <!ENTITY % attrs SYSTEM "attrs.mod">
        %attrs;
      DTD
      xml_path = File.join(dir, "doc.xml")
      xml = <<~XML
        <!DOCTYPE root SYSTEM "main.dtd">
        <root><item ref="k1">found</item></root>
      XML
      xsl = <<~XSL
        <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
          <xsl:output method="text"/>
          <xsl:template match="/"><xsl:value-of select="id('k1')"/></xsl:template>
        </xsl:stylesheet>
      XSL
      assert_equal("found", transform_str(xsl, xml, xml_url: xml_path))
    end
  end

  def test_unparsed_entity_uri_resolves_relative_path
    Dir.mktmpdir("pure_xslt_unparsed") do |dir|
      xml_path = File.join(dir, "doc.xml")
      xml = <<~XML
        <!DOCTYPE root [
          <!NOTATION gif SYSTEM "gif">
          <!ENTITY pic SYSTEM "images/logo.gif" NDATA gif>
        ]>
        <root/>
      XML
      xsl = <<~XSL
        <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
          <xsl:output method="text"/>
          <xsl:template match="/"><xsl:value-of select="unparsed-entity-uri('pic')"/></xsl:template>
        </xsl:stylesheet>
      XSL
      assert_equal(File.join(dir, "images/logo.gif"), transform_str(xsl, xml, xml_url: xml_path))
    end
  end

  def test_attr_node_pattern_rtf_predicates_and_descendant_pos
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:variable name="rtf">2</xsl:variable>
          <xsl:apply-templates select="/root/@*"/>|
          <xsl:value-of select="/root/item[$rtf]"/>|
          <xsl:value-of select="/root/item[@code=$rtf]"/>|
          <xsl:value-of select="count($rtf)"/>|
          <xsl:value-of select="/root/item[1]/parent::*/descendant::*[3]"/>
        </xsl:template>
        <xsl:template match="@node()"><xsl:value-of select="name()"/>=<xsl:value-of select="."/>;</xsl:template>
      </xsl:stylesheet>
    XSL
    xml = %(<root a="1"><item code="1">one</item><item code="2">two</item><item code="3">three</item></root>)
    out = transform_str(xsl, xml).gsub(/\s+/, "")
    assert_equal("a=1;|one|two|1|three", out)
  end

  def test_builtin_template_forwards_with_param_and_cross_doc_union_is_deterministic
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:exsl="http://exslt.org/common"
        extension-element-prefixes="exsl">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:apply-templates select="/root/wrap">
            <xsl:with-param name="tag" select="'OK'"/>
          </xsl:apply-templates>|
          <xsl:variable name="a"><i>A1</i><i>A2</i></xsl:variable>
          <xsl:variable name="b"><i>B1</i><i>B2</i></xsl:variable>
          <xsl:for-each select="exsl:node-set($a)/i | exsl:node-set($b)/i">
            <xsl:value-of select="."/>,
          </xsl:for-each>
        </xsl:template>
        <xsl:template match="leaf">
          <xsl:param name="tag"/>
          <xsl:value-of select="$tag"/>:<xsl:value-of select="."/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<root><wrap><leaf>v</leaf></wrap></root>").gsub(/\s+/, "")
    assert_equal("OK:v|A1,A2,B1,B2,", out)
  end

  def test_copy_of_namespaces_and_rtf_unused_namespace_suppression
    xsl = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:my="urn:my">
        <xsl:template match="/">
          <xsl:variable name="v"><in>ok</in></xsl:variable>
          <out><xsl:copy-of select="$v"/><xsl:copy-of select="/doc/sub"/></out>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, '<doc xmlns:src="urn:src"><sub/></doc>')
    assert_equal(
      "<?xml version=\"1.0\"?>\n<out xmlns:my=\"urn:my\"><in>ok</in><sub xmlns:src=\"urn:src\"/></out>\n",
      out
    )
  end

  def test_attribute_named_xmlns_prefix_with_custom_namespace_synthesizes_prefix
    xsl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template match="/">
          <doc><xsl:attribute name="xmlns:foo" namespace="urn:custom">bar</xsl:attribute></doc>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    out = transform_str(xsl, "<doc/>")
    assert_match(%r{<doc xmlns:ns_\d+="urn:custom" ns_\d+:foo="bar"/>}, out)
  end

  def test_compile_and_runtime_error_parity
    # Duplicate template name at same import precedence
    dup_tpl = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template name="t"/>
        <xsl:template name="t"/>
      </xsl:stylesheet>
    XSL
    assert_raises(RuntimeError) { transform_str(dup_tpl, "<doc/>") }

    # Recursive attribute set
    rec_aset = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:attribute-set name="a" use-attribute-sets="b"/>
        <xsl:attribute-set name="b" use-attribute-sets="a"/>
      </xsl:stylesheet>
    XSL
    assert_raises(RuntimeError) { transform_str(rec_aset, "<doc/>") }

    # Element after func:result
    after_res = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:func="http://exslt.org/functions"
        xmlns:my="urn:my"
        extension-element-prefixes="func">
        <func:function name="my:f">
          <func:result select="1"/>
          <xsl:value-of select="2"/>
        </func:function>
      </xsl:stylesheet>
    XSL
    assert_raises(RuntimeError) { transform_str(after_res, "<doc/>") }

    # Writing directly to result tree inside func:function
    bad_out = <<~XSL
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:func="http://exslt.org/functions"
        xmlns:my="urn:my"
        extension-element-prefixes="func">
        <func:function name="my:f"><bad/></func:function>
        <xsl:template match="/"><xsl:value-of select="my:f()"/></xsl:template>
      </xsl:stylesheet>
    XSL
    assert_raises(RuntimeError) { transform_str(bad_out, "<doc/>") }

    # Forwards-compatible mode ignores unknown XSLT 2.0 elements when fallback runs
    fwd = <<~XSL
      <xsl:stylesheet version="2.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:future-element><xsl:fallback>fell-back</xsl:fallback></xsl:future-element>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    assert_equal("fell-back", transform_str(fwd, "<doc/>"))

    # xsl:message terminate="yes"
    term = <<~XSL
      <xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
        <xsl:template match="/"><xsl:message terminate="yes">boom</xsl:message></xsl:template>
      </xsl:stylesheet>
    XSL
    assert_raises(RuntimeError) { transform_str(term, "<doc/>") }
  end

  def test_ractor_isolation_with_exslt_date_and_strings
    skip "Ractor not supported" unless defined?(Ractor)
    xsl = <<~XSL.freeze
      <xsl:stylesheet version="1.0"
        xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
        xmlns:date="http://exslt.org/dates-and-times"
        xmlns:str="http://exslt.org/strings"
        extension-element-prefixes="date str">
        <xsl:output method="text"/>
        <xsl:template match="/">
          <xsl:value-of select="date:add(/d/@date, 'P1D')"/>:<xsl:value-of select="str:replace(/d, 'a', 'b')"/>
        </xsl:template>
      </xsl:stylesheet>
    XSL
    xml = '<d date="2024-02-28">aba</d>'.freeze
    r = Ractor.new(xsl, xml) do |s, x|
      sheet = Nokogiri::XSLT(s)
      sheet.serialize(sheet.transform(Nokogiri::XML(x)))
    end
    out = r.respond_to?(:value) ? r.value : r.take
    assert_equal("2024-02-29:bbb", out)
  end
end
