# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureAuditRegressionsTest < Minitest::Test
  # --- Part A1: UTF-8 multibyte character boundary safety in attribute values ---
  def test_xml_multibyte_utf8_attr_values_at_every_byte_offset
    # Cover 2-byte ('å', 'é'), 3-byte ('€', '日'), and 4-byte ('🚀') UTF-8 characters
    # starting at every byte offset 0..16 in both double-quoted and single-quoted attributes,
    # including values ending right at / straddling the 7-byte fast-path boundary.
    multibyte_chars = ["å", "é", "€", "日", "🚀"]

    multibyte_chars.each do |ch|
      (0..16).each do |prefix_len|
        prefix = "a" * prefix_len
        ["", "z", "tail", " &amp; more", "llning"].each do |suffix|
          expected = "#{prefix}#{ch}#{suffix.gsub("&amp;", "&")}"
          raw_val = "#{prefix}#{ch}#{suffix}"

          xml_dq = %(<root><param name="#{raw_val}" other="ok"/></root>)
          doc_dq = Nokogiri::XML(xml_dq)
          assert_empty(doc_dq.errors, "Unexpected errors for dq offset=#{prefix_len} ch=#{ch}")
          param_dq = doc_dq.at_xpath("//param")
          assert_equal(expected, param_dq["name"], "dq mismatch for offset=#{prefix_len} ch=#{ch}")
          assert_equal("ok", param_dq["other"])

          xml_sq = %(<root><param name='#{raw_val}' other='ok'/></root>)
          doc_sq = Nokogiri::XML(xml_sq)
          assert_empty(doc_sq.errors, "Unexpected errors for sq offset=#{prefix_len} ch=#{ch}")
          param_sq = doc_sq.at_xpath("//param")
          assert_equal(expected, param_sq["name"], "sq mismatch for offset=#{prefix_len} ch=#{ch}")
          assert_equal("ok", param_sq["other"])
        end
      end
    end

    # Specific upstream slow-xpath.xml trigger: 2-byte 'å' straddling byte 6->7
    doc = Nokogiri::XML(%(<root><param name="Underhållning">TV4 Play när du vill</param></root>))
    assert_empty(doc.errors)
    assert_equal("Underhållning", doc.at_xpath("//param")["name"])
    assert_equal("TV4 Play när du vill", doc.at_xpath("//param").text)
  end

  # --- Part A2: XML::Reader#attributes local-name keys, broken markup, and linear scaling ---
  def test_reader_attributes_local_name_keys_match_libxml2
    xml = <<~XML
      <root xmlns="urn:def" xmlns:a="urn:a" xmlns:xlink="http://www.w3.org/1999/xlink" a:x="1" b:y="2" x="3" xml:lang="en">
        <link xlink:href="https://example.org/doc" id="42"/>
      </root>
    XML

    results = {}
    Nokogiri::XML::Reader(xml).each do |node|
      next unless node.node_type == Nokogiri::XML::Reader::TYPE_ELEMENT

      results[node.name] = {
        attributes: node.attributes,
        attribute_hash: node.attribute_hash,
        namespaces: node.namespaces,
        by_qname: node.attribute("xlink:href"),
        by_local: node.attribute("href"),
      }
    end

    assert_equal(
      { "x" => "3", "b:y" => "2", "lang" => "en" },
      results["root"][:attribute_hash],
    )
    assert_equal(
      { "xmlns" => "urn:def", "xmlns:a" => "urn:a", "xmlns:xlink" => "http://www.w3.org/1999/xlink" },
      results["root"][:namespaces],
    )
    assert_equal(
      {
        "x" => "3",
        "b:y" => "2",
        "lang" => "en",
        "xmlns" => "urn:def",
        "xmlns:a" => "urn:a",
        "xmlns:xlink" => "http://www.w3.org/1999/xlink",
      },
      results["root"][:attributes],
    )
    assert_equal({ "href" => "https://example.org/doc", "id" => "42" }, results["link"][:attributes])
    assert_equal({ "href" => "https://example.org/doc", "id" => "42" }, results["link"][:attribute_hash])
    assert_equal({}, results["link"][:namespaces])
    assert_equal("https://example.org/doc", results["link"][:by_qname])
    assert_nil(results["link"][:by_local])
  end

  def test_reader_attributes_raises_on_unterminated_element
    xml = %(<root><foo bar="asdf">#{"x" * 1024})
    reader = Nokogiri::XML::Reader(xml)
    reader.read
    reader.read
    assert_equal("foo", reader.name)
    err = assert_raises(Nokogiri::XML::SyntaxError) { reader.attributes }
    assert_includes(err.message, "Premature end of data in tag foo line 1")
  end

  def test_reader_attributes_linear_performance_on_multiline_xml
    # Regression guard against O(N^2) line counting during subtree validation.
    items = (1..2000).map { |i| "  <item id=\"i#{i}\" sku=\"SKU-#{i}\" status=\"active\">v#{i}</item>" }.join("\n")
    xml = "<catalog>\n#{items}\n</catalog>\n"

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    attr_count = 0
    Nokogiri::XML::Reader(xml).each do |node|
      if node.node_type == Nokogiri::XML::Reader::TYPE_ELEMENT
        attr_count += node.attributes.size
      end
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    assert_equal(6000, attr_count)
    assert_operator(elapsed, :<, 2.0, "XML::Reader#attributes on 2000-line doc should be linear, took #{elapsed.round(3)}s")
  end

  # --- Part A3: Internal DTD subset & unexpanded attribute entity serialization ---
  def test_internal_dtd_subset_and_entity_attr_serialization
    xml = <<~XML
      <?xml version="1.0"?>
      <!DOCTYPE staff SYSTEM "staff.dtd" [
      <!NOTATION notation1 PUBLIC "notation1File" >
      <!NOTATION notation2 SYSTEM "notation2File" >
      <!ENTITY ent1 "es">
      <!ENTITY ent2 "1900 Dallas Road">
      <!ENTITY ent4 "<entElement domestic='Yes'>Element data</entElement><?PItarget PIdata?>">
      <!ENTITY ent5 PUBLIC "entityURI" "entityFile" NDATA notation1>
      <!ENTITY ent1 "This entity should be discarded">
      <!ELEMENT br EMPTY>
      <!ATTLIST br width CDATA "0">
      ]>
      <staff>
       <employee>
        <address domestic="Yes" street="Y&ent1;">27 South Road</address>
       </employee>
      </staff>
    XML

    doc = Nokogiri::XML(xml)
    out = doc.to_xml

    assert_includes(out, '<!DOCTYPE staff SYSTEM "staff.dtd" [')
    assert_includes(out, '<!NOTATION notation1 PUBLIC "notation1File" >')
    assert_includes(out, '<!NOTATION notation2 SYSTEM "notation2File" >')
    assert_includes(out, '<!ENTITY ent1 "es">')
    refute_includes(out, "This entity should be discarded")
    assert_includes(out, %(<!ENTITY ent4 "<entElement domestic='Yes'>Element data</entElement><?PItarget PIdata?>">))
    assert_includes(out, '<!ENTITY ent5 PUBLIC "entityURI" "entityFile" NDATA notation1>')
    assert_includes(out, "<!ELEMENT br EMPTY>")
    assert_includes(out, '<!ATTLIST br width CDATA "0">')
    assert_includes(out, "]>\n")
    assert_includes(out, 'street="Y&ent1;"')

    # EntityDecl#to_xml and ElementDecl#to_xml / AttributeDecl#to_xml individually
    dtd = doc.internal_subset
    assert_equal(6, dtd.children.length)
    assert_equal(%(<!ENTITY ent1 "es">\n), dtd.entities["ent1"].to_xml)
    assert_equal("notation1", dtd.entities["ent5"].content)
    assert_nil(dtd.entities["ent5"].original_content)
    assert_equal(%(<!ENTITY ent5 PUBLIC "entityURI" "entityFile" NDATA notation1>\n), dtd.entities["ent5"].to_xml)
    assert_equal("<!ELEMENT br EMPTY>\n", dtd.elements["br"].to_xml)
  end

  # --- Part A4: Mixed-indent XML formatting & HTML4 CDATA/text-merging parity ---
  def test_mixed_indent_to_xml_preserves_unformatted_descendants
    sample = "<feed>\n\t<entry><label>hello</label></entry>\n</feed>\n"
    expected = "<?xml version=\"1.0\"?>\n<feed>\n\t<entry><label>hello</label></entry>\n</feed>\n"
    assert_equal(expected, Nokogiri::XML(sample).to_xml)
  end

  def test_html4_script_style_cdata_and_stray_end_tag_text_merge
    html = <<~HTML
      <html><head><style>body { color: red; }</style><script>if (a < b) {}</script></head>
      <body><div><span>require</span> 'meow'</p>
      </div></body></html>
    HTML

    doc = Nokogiri::HTML4(html)
    style_child = doc.at_css("style").child
    script_child = doc.at_css("script").child
    assert_equal(Nokogiri::XML::Node::CDATA_SECTION_NODE, style_child.type)
    assert_equal(Nokogiri::XML::Node::CDATA_SECTION_NODE, script_child.type)

    div = doc.at_css("div")
    # Adjacent text across ignored stray </p> must be merged into one text node
    text_children = div.children.select(&:text?)
    assert_equal(1, text_children.length)
    assert_equal(" 'meow'\n", text_children.first.content)
  end

  # --- Serializer high-entropy escaping correctness (quotes, entities, CR/LF/TAB, UTF-8) ---
  def test_xml_serializer_exact_escaping_for_text_and_attrs
    doc = Nokogiri::XML::Document.new
    root = Nokogiri::XML::Node.new("root", doc)
    doc.root = root

    el = Nokogiri::XML::Node.new("item", doc)
    el["url"] = "https://example.org/p?a=1&b=2&c=<tag>&d=\"q\"&e='apos'\n\t\r"
    el["short"] = "a&b'c\"d"
    el.content = "Notes \"quoted\" & 'single' <tag> > \r café 日本語 €5"
    root.add_child(el)

    xml = doc.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML)
    assert_includes(xml, %(url="https://example.org/p?a=1&amp;b=2&amp;c=&lt;tag&gt;&amp;d=&quot;q&quot;&amp;e='apos'&#10;&#9;&#13;"))
    assert_includes(xml, %(short="a&amp;b'c&quot;d"))
    assert_includes(xml, %(>Notes "quoted" &amp; 'single' &lt;tag&gt; &gt; &#13; café 日本語 €5</item>))

    # Round-trip parse must recover exact values
    reparsed = Nokogiri::XML(xml).at_xpath("//item")
    assert_equal(el["url"], reparsed["url"])
    assert_equal(el["short"], reparsed["short"])
    assert_equal(el.content, reparsed.content)
  end
end
