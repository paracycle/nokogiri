# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureEcosystemCompatTest < Minitest::Test
  class CollectingSaxDoc < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors

    def initialize
      super
      @events = []
      @errors = []
    end

    def comment(string)
      @events << [:comment, string]
    end

    def cdata_block(string)
      @events << [:cdata, string]
    end

    def characters(string)
      @events << [:chars, string]
    end

    def error(string)
      @errors << string
    end
  end

  # --- 1. HTML4 CDATA sections parsed as bogus comments (libxml2 >= 2.14 / rails-html-sanitizer) ---

  def test_html4_fragment_cdata_parsed_as_bogus_comment
    frag = Nokogiri::HTML4.fragment("<![CDATA[<span>section</span>]]>")
    assert_equal("<!--[CDATA[<span-->section]]&gt;", frag.to_html)
    assert_equal(2, frag.children.length)
    assert_predicate(frag.children[0], :comment?)
    assert_equal("[CDATA[<span", frag.children[0].content)
    assert_predicate(frag.children[1], :text?)
    assert_equal("section]]>", frag.children[1].content)
  end

  def test_html4_fragment_unterminated_and_unclosed_cdata
    unterminated = Nokogiri::HTML4.fragment("<![CDATA[<span>neverending...")
    assert_equal("<!--[CDATA[<span-->neverending...", unterminated.to_html)

    unclosed = Nokogiri::HTML4.fragment("This has an unclosed <![CDATA[<section>]] here...")
    assert_equal("This has an unclosed <!--[CDATA[<section-->]] here...", unclosed.to_html)
    assert_equal(3, unclosed.children.length)
    assert_predicate(unclosed.children[0], :text?)
    assert_predicate(unclosed.children[1], :comment?)
    assert_equal("[CDATA[<section", unclosed.children[1].content)
    assert_predicate(unclosed.children[2], :text?)
    assert_equal("]] here...", unclosed.children[2].content)
  end

  def test_html4_fragment_cdata_inside_element_and_raw_text_elements
    div_frag = Nokogiri::HTML4.fragment("<div><![CDATA[hello <b>world</b>]]></div>")
    assert_equal("<div>\n<!--[CDATA[hello <b-->world]]&gt;</div>", div_frag.to_html)

    script_frag = Nokogiri::HTML4.fragment("<script><![CDATA[var x = 1;]]></script>")
    assert_equal("<script><![CDATA[var x = 1;]]></script>", script_frag.to_html)

    style_frag = Nokogiri::HTML4.fragment("<style><![CDATA[body { color: red; }]]></style>")
    assert_equal("<style><![CDATA[body { color: red; }]]></style>", style_frag.to_html)
  end

  def test_html4_fragment_cdata_with_nul_byte
    frag = Nokogiri::HTML4.fragment("<![CDATA[abc\0def]]>")
    assert_equal("<!--[CDATA[abc\uFFFDdef]]-->", frag.to_html)
    assert_predicate(frag.children.first, :comment?)
  end

  def test_html4_document_cdata_places_comment_before_html_and_text_in_body
    doc = Nokogiri::HTML4::Document.parse("<![CDATA[<span>section</span>]]>")
    comment = doc.children.find(&:comment?)
    refute_nil(comment)
    assert_equal("[CDATA[<span", comment.content)
    assert_equal("section]]&gt;", doc.at("body").inner_html)
  end

  def test_html4_sax_cdata_bogus_comments_and_doctype
    doc = CollectingSaxDoc.new
    Nokogiri::HTML4::SAX::Parser.new(doc).parse("<![CDATA[<span>section</span>]]>")
    assert_equal([[:comment, "[CDATA[<span"], [:chars, "section"], [:chars, "]]>"]], doc.events)

    doc2 = CollectingSaxDoc.new
    Nokogiri::HTML4::SAX::Parser.new(doc2).parse("<!><!a><!DOCTYPE html><p>ok</p>")
    assert_equal([[:comment, ""], [:comment, "a"], [:chars, "ok"]], doc2.events)
  end

  def test_html4_sax_push_parser_split_doctype_and_bogus_comments
    doc = CollectingSaxDoc.new
    parser = Nokogiri::HTML4::SAX::PushParser.new(doc)
    ["<!DOC", "TYPE html><", "![CDATA[hi", "]]><!", ">"].each { |chunk| parser << chunk }
    parser.finish

    assert_includes(doc.events, [:comment, "[CDATA[hi]]"])
    assert_includes(doc.events, [:comment, ""])
    refute(doc.events.any? { |ev| ev[0] == :comment && ev[1].downcase.include?("doctype") })
  end

  # --- 2. Invalid encoding errors match libxml2 2.15.4 (mechanize) ---

  def test_html4_invalid_utf8_reports_libxml2_encoding_error
    sjis_bytes = "<title>\x83\x65\x83\x58\x83\x67</title>".b
    doc = Nokogiri::HTML4.parse(sjis_bytes, nil, "UTF-8")

    refute_empty(doc.errors)
    err = doc.errors.first
    assert_instance_of(Nokogiri::XML::SyntaxError, err)
    assert_equal(81, err.code)
    assert_equal(5, err.domain)
    assert_equal(2, err.level)
    assert_match(/ERROR: Invalid bytes in character encoding/, err.message)
  end

  def test_html4_invalid_shift_jis_reports_libxml2_encoding_error
    utf8_bytes = "<title>テスト</title>\n<meta http-equiv=\"Content-Type\" content=\"text/html; charset=Shift_JIS\">\n".b
    doc = Nokogiri::HTML4.parse(utf8_bytes, nil, "Shift_JIS")

    refute_empty(doc.errors)
    err = doc.errors.first
    assert_instance_of(Nokogiri::XML::SyntaxError, err)
    assert_equal(81, err.code)
    assert_equal(8, err.domain)
    assert_equal(3, err.level)
    assert_match(/FATAL: Invalid bytes in character encoding/, err.message)

    valid_doc = Nokogiri::HTML4.parse(utf8_bytes, nil, "UTF-8")
    assert_empty(valid_doc.errors)
    assert_equal("テスト", valid_doc.at("title").text)
  end

  def test_html4_strict_raises_on_invalid_encoding
    utf8_bytes = "<title>テスト</title>".b
    err = assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::HTML4.parse(utf8_bytes, nil, "Shift_JIS") { |c| c.strict }
    end
    assert_match(/Invalid bytes in character encoding/, err.message)
  end

  def test_xml_invalid_encoding_reports_libxml2_encoding_error
    bad_utf8 = "<root>\x83\x65</root>".b
    doc_utf8 = Nokogiri::XML.parse(bad_utf8, nil, "UTF-8")
    refute_empty(doc_utf8.errors)
    err1 = doc_utf8.errors.first
    assert_equal(81, err1.code)
    assert_equal(8, err1.domain)
    assert_equal(3, err1.level)
    assert_match(/FATAL: Invalid bytes in character encoding/, err1.message)

    bad_sjis = "<root>テスト</root>".b
    doc_sjis = Nokogiri::XML.parse(bad_sjis, nil, "Shift_JIS")
    refute_empty(doc_sjis.errors)
    err2 = doc_sjis.errors.first
    assert_equal(81, err2.code)
    assert_equal(8, err2.domain)
    assert_equal(3, err2.level)
    assert_match(/FATAL: Invalid bytes in character encoding/, err2.message)
  end

  def test_sax_invalid_encoding_error_message
    html_doc = CollectingSaxDoc.new
    Nokogiri::HTML4::SAX::Parser.new(html_doc, "UTF-8").parse("<p>\x83\x65</p>".b)
    assert(html_doc.errors.any? { |e| e.include?("Invalid bytes in character encoding") })

    xml_doc = CollectingSaxDoc.new
    Nokogiri::XML::SAX::Parser.new(xml_doc).parse("<root>\x83\x65</root>".b)
    assert(xml_doc.errors.any? { |e| e.include?("Invalid bytes in character encoding") })
  end

  def test_mechanize_style_encoding_fallback_detection
    sjis_body = "<title>\x83\x65\x83\x58\x83\x67</title>\n<meta http-equiv=\"Content-Type\" content=\"text/html; charset=UTF-8\">\n".b
    chosen = nil
    %w[SHIFT_JIS UTF-8].reverse_each do |enc|
      doc = Nokogiri::HTML4.parse(sjis_body.dup, "http://example", enc.b)
      chosen = doc
      break unless doc.errors.any? { |e| e.message =~ /(indicate encoding)|(Invalid bytes)|(Invalid char)|(input conversion failed)/ }
    end
    assert_equal("SHIFT_JIS", chosen.encoding)
    assert_equal(Encoding::UTF_8, chosen.encoding.encoding)
    assert_equal("テスト", chosen.at("title").text)
  end

  # --- 3. Document#encoding and EncodingReader.detect_encoding always return UTF-8 Strings ---

  def test_document_encoding_always_utf8_string_encoding
    d1 = Nokogiri::HTML4.parse("<p>hi</p>".b, nil, "Shift_JIS".b)
    assert_equal("Shift_JIS", d1.encoding)
    assert_equal(Encoding::UTF_8, d1.encoding.encoding)

    d2 = Nokogiri::HTML4.parse("<meta charset='Shift_JIS'><p>hi</p>".b)
    assert_equal("Shift_JIS", d2.encoding)
    assert_equal(Encoding::UTF_8, d2.encoding.encoding)

    d3 = Nokogiri::HTML4.parse("<?xml version='1.0' encoding='Shift_JIS'?><p>hi</p>".b)
    assert_equal("Shift_JIS", d3.encoding)
    assert_equal(Encoding::UTF_8, d3.encoding.encoding)

    d4 = Nokogiri::XML.parse("<root/>".b, nil, "ISO-8859-1".b)
    assert_equal("ISO-8859-1", d4.encoding)
    assert_equal(Encoding::UTF_8, d4.encoding.encoding)

    d5 = Nokogiri::XML::Document.new
    d5.encoding = "Shift_JIS".b
    assert_equal("Shift_JIS", d5.encoding)
    assert_equal(Encoding::UTF_8, d5.encoding.encoding)

    d5.encoding = "ISO-8859-1".encode(Encoding::US_ASCII)
    assert_equal("ISO-8859-1", d5.encoding)
    assert_equal(Encoding::UTF_8, d5.encoding.encoding)

    detected = Nokogiri::HTML4::EncodingReader.detect_encoding("<?xml version=\"1.0\" encoding=\"Shift_JIS\"?>".b)
    assert_equal("Shift_JIS", detected)
    assert_equal(Encoding::UTF_8, detected.encoding)
  end
end
