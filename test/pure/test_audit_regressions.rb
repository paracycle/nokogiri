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

    xml = doc.to_xml(encoding: "UTF-8", save_with: Nokogiri::XML::Node::SaveOptions::AS_XML)
    assert_includes(xml, %(url="https://example.org/p?a=1&amp;b=2&amp;c=&lt;tag&gt;&amp;d=&quot;q&quot;&amp;e='apos'&#10;&#9;&#13;"))
    assert_includes(xml, %(short="a&amp;b'c&quot;d"))
    assert_includes(xml, %(>Notes "quoted" &amp; 'single' &lt;tag&gt; &gt; &#13; café 日本語 €5</item>))

    # Round-trip parse must recover exact values
    reparsed = Nokogiri::XML(xml).at_xpath("//item")
    assert_equal(el["url"], reparsed["url"])
    assert_equal(el["short"], reparsed["short"])
    assert_equal(el.content, reparsed.content)
  end

  def test_xml_serializer_ctrl_ws_attr_tracking_all_paths
    # 1. XML-parsed numeric char refs &#10; &#9; &#13;
    parsed = Nokogiri::XML(%(<r><a k="x&#10;y&#9;z&#13;w"/></r>))
    assert_includes(parsed.to_xml, %(k="x&#10;y&#9;z&#13;w"))

    # 2. External mutation after mutable assignment
    doc = Nokogiri::XML("<r><a/></r>")
    val = +"clean"
    doc.at_xpath("//a")["k"] = val
    val << "\n\t"
    assert_includes(doc.to_xml, %(k="clean&#10;&#9;"))

    # 3. Attr#value=
    doc2 = Nokogiri::XML(%(<r><a k="init"/></r>))
    doc2.at_xpath("//a").attribute("k").value = "a\nb\tc"
    assert_includes(doc2.to_xml, %(k="a&#10;b&#9;c"))

    # 4. XML::Builder
    b = Nokogiri::XML::Builder.new do |x|
      x.root { x.item(k: "one\ntwo\tthree") }
    end
    assert_includes(b.to_xml, %(k="one&#10;two&#9;three"))

    # 5. HTML4/HTML5 document serialized as XML
    h = Nokogiri::HTML5(%(<div data-x="line1\nline2\tind">hi</div>))
    assert_includes(h.to_xml, %(data-x="line1&#10;line2&#9;ind"))

    # 6. doc.dup preserves ctrl-attr flag
    dup_parsed = parsed.dup
    assert_includes(dup_parsed.to_xml, %(k="x&#10;y&#9;z&#13;w"))

    # 7. Deep nesting (> 128 depth) + non-ASCII UTF-8 tag/attr/text + namespaces
    deep = +"<root>"
    160.times { |i| deep << "<d#{i % 10} k=\"v#{i}\">" }
    deep << "東京 &lt;大阪&gt; 🚀"
    160.times { |i| deep << "</d#{(159 - i) % 10}>" }
    deep << "</root>"
    deep_doc = Nokogiri::XML(deep)
    deep_out = deep_doc.to_xml
    assert_equal(Encoding::UTF_8, deep_out.encoding)
    assert(deep_out.valid_encoding?)
    assert_equal("東京 <大阪> 🚀", Nokogiri::XML(deep_out).text.strip)

    ns_doc = Nokogiri::XML(%(<s:Env xmlns:s="urn:s" xmlns:m="urn:m"><s:Item m:id="café &amp; 日本" s:n="1">値 &lt;1&gt;</s:Item></s:Env>), nil, "UTF-8")
    ns_out = ns_doc.to_xml
    assert_equal(Encoding::UTF_8, ns_out.encoding)
    assert(ns_out.valid_encoding?)
    assert_includes(ns_out, %(m:id="café &amp; 日本"))
    assert_includes(ns_out, %(>値 &lt;1&gt;</s:Item>))
  end

  def test_c14n_inclusive_fast_path_and_utf8_parity
    xml = %(<soap:Env xmlns:soap="urn:soap" xmlns:inv="urn:inv" xml:lang="en"><soap:Body><inv:Item inv:k="a&amp;b" z="1" a="0">東京 &lt;x&gt; café</inv:Item></soap:Body></soap:Env>)
    doc = Nokogiri::XML(xml)
    c14n = doc.canonicalize
    assert_equal(Encoding::UTF_8, c14n.encoding)
    assert(c14n.valid_encoding?)
    assert_equal(
      %(<soap:Env xmlns:inv="urn:inv" xmlns:soap="urn:soap" xml:lang="en"><soap:Body><inv:Item a="0" z="1" inv:k="a&amp;b">東京 &lt;x&gt; café</inv:Item></soap:Body></soap:Env>),
      c14n,
    )
  end

  def test_html5_and_html4_serializer_nbsp_utf8_encoding
    h5 = Nokogiri::HTML5(%(<p title="a&nbsp;b &quot;c&quot;">café\u00A0日本語 &lt;1&gt;</p>))
    out5 = h5.to_html
    assert_equal(Encoding::UTF_8, out5.encoding)
    assert(out5.valid_encoding?)
    assert_includes(out5, %(title="a&nbsp;b &quot;c&quot;"))
    assert_includes(out5, %(café&nbsp;日本語 &lt;1&gt;))

    h4 = Nokogiri::HTML4(%(<div><p class="x">café 日本語 &amp; more</p><br><script>if (a < b) {}</script></div>))
    out4 = h4.to_html
    assert_equal(Encoding::UTF_8, out4.encoding)
    assert(out4.valid_encoding?)
    assert_includes(out4, "café 日本語 &amp; more")
    assert_includes(out4, "if (a < b) {}")
  end

  def test_xpath_single_step_existential_and_first_node_semantics
    doc = Nokogiri::XML(<<~XML)
      <root xmlns="urn:t">
        <item><tag>first</tag><tag>second</tag><price>10</price><price>250</price></item>
        <item><tag>only</tag><price>50</price></item>
      </root>
    XML
    # Existential comparison: '=' and '>' check ALL nodes in node-set
    assert_equal(1, doc.xpath("//xmlns:item[xmlns:tag = 'second']").length)
    assert_equal(1, doc.xpath("//xmlns:item[xmlns:price > 100]").length)
    # First-node string/number conversion: contains() and number() use FIRST node only
    assert_equal(0, doc.xpath("//xmlns:item[contains(xmlns:tag, 'second')]").length)
    assert_equal(1, doc.xpath("//xmlns:item[contains(xmlns:tag, 'first')]").length)
    assert_equal(0, doc.xpath("//xmlns:item[number(xmlns:price) > 100]").length)
  end

  def test_dtd_validator_unified_rules_and_ractor_safety
    xml = <<~XML
      <!DOCTYPE catalog [
      <!ELEMENT catalog (item+)>
      <!ELEMENT item (title)>
      <!ATTLIST item id ID #REQUIRED status (active|draft) "active">
      <!ELEMENT title (#PCDATA)>
      ]>
      <catalog>
        <item id=" a1 " status=" active "><title>OK</title></item>
        <item id="a1" status="bad"><title>Dup</title></item>
      </catalog>
    XML
    doc = Nokogiri::XML(xml)
    errs = doc.internal_subset.validate(doc)
    assert_equal(2, errs.length)
    assert(errs.any? { |e| e.message.include?("already defined") })
    assert(errs.any? { |e| e.message.include?("enumerated") })

    if defined?(Ractor.shareable_proc)
      r = Ractor.new(xml) do |src|
        d = Nokogiri::XML(src)
        [d.internal_subset.validate(d).length, d.to_xml.bytesize, d.canonicalize.bytesize]
      end
      res = r.value
      assert_equal(2, res[0])
      assert_operator(res[1], :>, 100)
      assert_operator(res[2], :>, 50)
    end
  end

  def test_binary_buffer_string_return_semantics_and_multibyte_escaping
    # Supported Rubies (>= 3.4) must use an ordinary String directly; older Rubies
    # (3.2/3.3) must use the library-private Fallback without monkey-patching String.
    buf = Nokogiri::Pure::BinaryBuffer.new(32)
    if Nokogiri::Pure::BinaryBuffer::HAS_APPEND_AS_BYTES
      assert_equal(String, buf.class)
      assert(String.method_defined?(:append_as_bytes))
    else
      assert_equal(Nokogiri::Pure::BinaryBuffer::Fallback, buf.class)
      refute(String.method_defined?(:append_as_bytes))
    end
    plain = Nokogiri::Pure::BinaryBuffer.to_utf8_string(buf)
    assert_equal(String, plain.class)
    assert_equal(Encoding::UTF_8, plain.encoding)

    # 1. XML document & element serialization with multibyte UTF-8 + escapes + CR/LF/tab
    xml_doc = Nokogiri::XML("<root xmlns:p='urn:café'><p:item attr='a &amp; &quot;café 日本語 🎉&quot;'>hello &lt;日本語&gt; &amp; café&#13;\n</p:item></root>", nil, "UTF-8")
    xml_doc.at_xpath("//p:item")["ctrl"] = "x\ty\nz\rw\u00a0é"
    xml_out = xml_doc.to_xml
    assert_equal(String, xml_out.class)
    assert_equal(Encoding::UTF_8, xml_out.encoding)
    assert(xml_out.valid_encoding?)
    assert_includes(xml_out, "café 日本語 🎉")
    assert_includes(xml_out, "hello &lt;日本語&gt; &amp; café&#13;\n")
    assert_includes(xml_out, "x&#9;y&#10;z&#13;w\u00a0é")

    elem_out = xml_doc.at_xpath("//p:item").to_xml
    assert_equal(String, elem_out.class)
    assert_equal(Encoding::UTF_8, elem_out.encoding)
    assert(elem_out.valid_encoding?)

    # 2. C14N canonicalization with multibyte UTF-8 + namespaces + escapes + CR
    c14n_doc = Nokogiri::XML("<r xmlns='urn:a' xmlns:p='urn:café' b='1&amp;&quot;日本語&quot;&#10;&#9;&#13;' a='ok'>txt &lt;café&gt; &amp; 🎉&#13;end</r>")
    c14n_out = c14n_doc.canonicalize
    assert_equal(String, c14n_out.class)
    assert_equal(Encoding::UTF_8, c14n_out.encoding)
    assert(c14n_out.valid_encoding?)
    assert_includes(c14n_out, 'b="1&amp;&quot;日本語&quot;&#xA;&#x9;&#xD;"')
    assert_includes(c14n_out, "txt &lt;café&gt; &amp; 🎉&#xD;end")

    # 3. HTML4 & XHTML serialization with multibyte UTF-8 + escapes + rawtext
    h4 = Nokogiri::HTML4::Document.parse("<html><body><p title='a &amp; &quot;café 日本語&quot;'>café &lt;日本語&gt; &amp; 🎉</p><script>if (a < b) { 'café'; }</script></body></html>")
    h4_out = h4.to_html
    assert_equal(String, h4_out.class)
    assert_equal(Encoding::UTF_8, h4_out.encoding)
    assert(h4_out.valid_encoding?)
    assert_includes(h4_out, "café &lt;日本語&gt; &amp; 🎉")
    assert_includes(h4_out, "a &amp; &quot;café 日本語&quot;")
    assert_includes(h4_out, "if (a < b) { 'café'; }")

    xh_out = h4.to_xhtml
    assert_equal(String, xh_out.class)
    assert_equal(Encoding::UTF_8, xh_out.encoding)
    assert(xh_out.valid_encoding?)
    assert_includes(xh_out, "a &amp; &quot;café 日本語&quot;")

    # 4. HTML5 serialization with multibyte UTF-8 + NBSP + escapes + rawtext
    h5 = Nokogiri::HTML5::Document.parse("<html><body><p data-x='a &amp; &quot;café\u00a0日本語&quot;'>café\u00a0&lt;日本語&gt; &amp; 🎉</p><script>a < b && '日本語'</script></body></html>")
    h5_out = h5.to_html
    assert_equal(String, h5_out.class)
    assert_equal(Encoding::UTF_8, h5_out.encoding)
    assert(h5_out.valid_encoding?)
    assert_includes(h5_out, "café&nbsp;&lt;日本語&gt; &amp; 🎉")
    assert_includes(h5_out, 'data-x="a &amp; &quot;café&nbsp;日本語&quot;"')
    assert_includes(h5_out, "a < b && '日本語'")

    # 5. DOM multi-node text / content extraction with multibyte UTF-8
    text_doc = Nokogiri::XML("<r><a>café </a><b>日本語 </b><c>🎉 &amp; end</c></r>")
    dom_text = text_doc.text
    assert_equal(String, dom_text.class)
    assert_equal(Encoding::UTF_8, dom_text.encoding)
    assert(dom_text.valid_encoding?)
    assert_equal("café 日本語 🎉 & end", dom_text)
    assert_equal("café 日本語 🎉 & end".bytes, dom_text.bytes)
  end
end
