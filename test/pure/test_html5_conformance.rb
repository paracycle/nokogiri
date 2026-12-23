# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureHtml5ConformanceTest < Minitest::Test
  class Collector
    attr_reader :tokens, :errors

    def initialize
      @tokens = []
      @errors = []
    end

    def stopped?
      false
    end

    def in_foreign_content?
      false
    end

    def on_doctype(name, public_id, system_id, force_quirks, _line, _col)
      @tokens << ["DOCTYPE", name, public_id, system_id, !force_quirks]
    end

    def on_start_tag(_tag_id, tag_name, self_closing, attrs, attr_len, _line, _col)
      attr_hash = {}
      i = 0
      while i < attr_len
        k = attrs[i * 2]
        v = attrs[i * 2 + 1]
        attr_hash[k] = v unless attr_hash.key?(k)
        i += 1
      end
      if self_closing
        @tokens << ["StartTag", tag_name, attr_hash, true]
      else
        @tokens << ["StartTag", tag_name, attr_hash]
      end
    end

    def on_end_tag(_tag_id, tag_name, _line, _col)
      @tokens << ["EndTag", tag_name]
    end

    def on_comment(data, _line, _col)
      @tokens << ["Comment", data.dup]
    end

    def on_characters(string, _all_ws, _line, _col)
      return if string.nil? || string.empty?

      append_char(string)
    end

    def on_null_char(_line, _col)
      append_char("\u0000")
    end

    def on_cdata(data, _line, _col)
      return if data.nil? || data.empty?

      append_char(data)
    end

    def on_eof(_line, _col)
      nil
    end

    def record_error(code, _message, line, col)
      @errors << { "code" => code, "line" => line, "col" => col }
    end

    private

    def append_char(str)
      if !@tokens.empty? && @tokens[-1][0] == "Character"
        @tokens[-1][1] = @tokens[-1][1] + str
      else
        @tokens << ["Character", +str]
      end
    end
  end

  def tokenize(input, state = Nokogiri::Pure::Html5::TokenizerHelpers::STATE_DATA)
    collector = Collector.new
    tok = Nokogiri::Pure::Html5::Tokenizer.new(input, collector, -1, true)
    tok.state = state
    tok.run
    [collector.tokens, collector.errors]
  end

  # 1. Bogus DOCTYPE at EOF & after-system-identifier must not force quirks or emit eof-in-doctype.
  def test_bogus_doctype_at_eof_preserves_quirks_and_emits_no_eof_error
    tokens, errors = tokenize("<!DOCTYPE a PUBLIC''''\u0000")
    assert_equal([["DOCTYPE", "a", "", "", true]], tokens)
    assert_equal(
      [
        "missing-whitespace-after-doctype-public-keyword",
        "missing-whitespace-between-doctype-public-and-system-identifiers",
        "unexpected-character-after-doctype-system-identifier",
        "unexpected-null-character",
      ],
      errors.map { |e| e["code"] },
    )

    tokens, errors = tokenize("<!DOCTYPE a SYSTEM''!")
    assert_equal([["DOCTYPE", "a", nil, "", true]], tokens)
    assert_equal(
      [
        "missing-whitespace-after-doctype-system-keyword",
        "unexpected-character-after-doctype-system-identifier",
      ],
      errors.map { |e| e["code"] },
    )

    tokens, errors = tokenize("<!DOCTYPE a !")
    assert_equal([["DOCTYPE", "a", nil, nil, false]], tokens)
    assert_equal(["invalid-character-sequence-after-doctype-name"], errors.map { |e| e["code"] })

    tokens, errors = tokenize("<!DOCTYPE a SYSTEM''x>")
    assert_equal([["DOCTYPE", "a", nil, "", true]], tokens)
    assert_equal(
      [
        "missing-whitespace-after-doctype-system-keyword",
        "unexpected-character-after-doctype-system-identifier",
      ],
      errors.map { |e| e["code"] },
    )
  end

  # 2. Missing DOCTYPE name emits nil (not "") while tree builder creates a valid DTD node.
  def test_missing_doctype_name_is_nil
    ["<!DOCTYPE>", "<!DOCTYPE >"].each do |input|
      tokens, errors = tokenize(input)
      assert_equal([["DOCTYPE", nil, nil, nil, false]], tokens, "input=#{input.inspect}")
      assert_equal(["missing-doctype-name"], errors.map { |e| e["code"] })
    end

    ["<!DOCTYPE", "<!DOCTYPE ", "<!DOCTYPE\t", "<!DOCTYPE\n"].each do |input|
      tokens, errors = tokenize(input)
      assert_equal([["DOCTYPE", nil, nil, nil, false]], tokens, "input=#{input.inspect}")
      assert_equal(["eof-in-doctype"], errors.map { |e| e["code"] })
    end

    tokens, errors = tokenize("<!DOCTYPE \u0000>")
    assert_equal([["DOCTYPE", "\uFFFD", nil, nil, true]], tokens)
    assert_equal(["unexpected-null-character"], errors.map { |e| e["code"] })

    doc = Nokogiri::HTML5.parse("<!DOCTYPE>", max_errors: -1)
    assert_equal("", doc.internal_subset.name)
    assert_equal(Nokogiri::HTML5::QuirksMode::QUIRKS, doc.quirks_mode)
    assert_includes(doc.errors.map(&:str1), "missing-doctype-name")
  end

  # 3. '>' inside quoted DOCTYPE public/system identifier abruptly closes DOCTYPE with force-quirks.
  def test_abrupt_gt_inside_quoted_doctype_identifiers
    tokens, errors = tokenize('<!DOCTYPE html PUBLIC ">x')
    assert_equal([["DOCTYPE", "html", "", nil, false], ["Character", "x"]], tokens)
    assert_equal([{ "code" => "abrupt-doctype-public-identifier", "line" => 1, "col" => 24 }], errors)

    tokens, errors = tokenize("<!DOCTYPE html PUBLIC '>x")
    assert_equal([["DOCTYPE", "html", "", nil, false], ["Character", "x"]], tokens)
    assert_equal([{ "code" => "abrupt-doctype-public-identifier", "line" => 1, "col" => 24 }], errors)

    tokens, errors = tokenize('<!DOCTYPE html PUBLIC "foo" ">x')
    assert_equal([["DOCTYPE", "html", "foo", "", false], ["Character", "x"]], tokens)
    assert_equal([{ "code" => "abrupt-doctype-system-identifier", "line" => 1, "col" => 30 }], errors)

    tokens, errors = tokenize("<!DOCTYPE html PUBLIC 'foo' '>x")
    assert_equal([["DOCTYPE", "html", "foo", "", false], ["Character", "x"]], tokens)
    assert_equal([{ "code" => "abrupt-doctype-system-identifier", "line" => 1, "col" => 30 }], errors)

    doc = Nokogiri::HTML5.parse('<!DOCTYPE html PUBLIC ">x', max_errors: -1)
    assert_equal("x", doc.at_css("body").text)
    assert_equal(Nokogiri::HTML5::QuirksMode::QUIRKS, doc.quirks_mode)
    abrupt = doc.errors.find { |e| e.str1 == "abrupt-doctype-public-identifier" }
    refute_nil(abrupt)
    refute_empty(abrupt.message)
  end

  # 4. Leading U+FEFF passes through Tokenizer unchanged, while Gumbo strips one leading BOM.
  def test_leading_bom_passthrough_in_tokenizer_and_strip_in_gumbo
    th = Nokogiri::Pure::Html5::TokenizerHelpers
    [th::STATE_DATA, th::STATE_RCDATA, th::STATE_RAWTEXT, th::STATE_SCRIPT_DATA].each do |st|
      tokens, errors = tokenize("\uFEFFfoo\uFEFFbar", st)
      assert_equal([["Character", "\uFEFFfoo\uFEFFbar"]], tokens)
      assert_empty(errors)
    end

    doc = Nokogiri::HTML5.parse("\uFEFF<!DOCTYPE html><p>ok</p>", max_errors: -1)
    assert_empty(doc.errors)
    assert_equal(Nokogiri::HTML5::QuirksMode::NO_QUIRKS, doc.quirks_mode)
    assert_equal("ok", doc.at_css("p").text)

    doc_double = Nokogiri::HTML5.parse("\uFEFF\uFEFFfoo")
    assert_equal("\uFEFFfoo", doc_double.at_css("body").text)

    frag = Nokogiri::HTML5.fragment("\uFEFF<b>hi</b>", max_errors: -1)
    assert_empty(frag.errors)
    assert_equal("<b>hi</b>", frag.to_html)

    frag_double = Nokogiri::HTML5.fragment("\uFEFF\uFEFFfoo")
    assert_equal("\uFEFFfoo", frag_double.text)

    utf16le = "\uFEFF<!DOCTYPE html><p>utf16</p>".encode("UTF-16LE")
    doc_u16 = Nokogiri::HTML5.parse(utf16le, max_errors: -1)
    assert_empty(doc_u16.errors)
    assert_equal("utf16", doc_u16.at_css("p").text)
  end

  # 5. Comment less-than-sign-bang-dash-dash state handles <!--<!-->, <!-- <!--, and nested comments.
  def test_comment_less_than_bang_dash_dash_states
    tokens, errors = tokenize("<!--<!-->")
    assert_equal([["Comment", "<!"]], tokens)
    assert_empty(errors)

    tokens, errors = tokenize("<!-- <!--")
    assert_equal([["Comment", " <!"]], tokens)
    assert_equal([{ "code" => "eof-in-comment", "line" => 1, "col" => 10 }], errors)

    tokens, errors = tokenize("<!-- <!--test-->")
    assert_equal([["Comment", " <!--test"]], tokens)
    assert_equal([{ "code" => "nested-comment", "line" => 1, "col" => 10 }], errors)

    tokens, errors = tokenize("<!-- <<!--test-->")
    assert_equal([["Comment", " <<!--test"]], tokens)
    assert_equal([{ "code" => "nested-comment", "line" => 1, "col" => 11 }], errors)

    tokens, errors = tokenize("<!--<!--!>")
    assert_equal([["Comment", "<!"]], tokens)
    assert_equal(["nested-comment", "incorrectly-closed-comment"], errors.map { |e| e["code"] })

    tokens, errors = tokenize("<!--<!->-->")
    assert_equal([["Comment", "<!->"]], tokens)
    assert_empty(errors)

    tokens, errors = tokenize("<!-- --!--->")
    assert_equal([["Comment", " --!-"]], tokens)
    assert_empty(errors)
  end

  # 6. CDATA section emits literal U+0000 in tokenizer, while foreign tree builder maps it to U+FFFD.
  def test_cdata_section_null_passthrough_and_foreign_replacement
    st = Nokogiri::Pure::Html5::TokenizerHelpers::STATE_CDATA_SECTION
    tokens, errors = tokenize("\u0000]]>", st)
    assert_equal([["Character", "\u0000"]], tokens)
    assert_empty(errors)

    tokens, errors = tokenize("a\u0000b]]>", st)
    assert_equal([["Character", "a\u0000b"]], tokens)
    assert_empty(errors)

    doc = Nokogiri::HTML5.parse("<!DOCTYPE html><svg><![CDATA[\u0000]]></svg>", max_errors: -1)
    assert_equal("\uFFFD", doc.at_css("svg").text)
    assert_equal(["generic-parser"], doc.errors.map(&:str1))

    doc2 = Nokogiri::HTML5.parse("<!DOCTYPE html><svg><![CDATA[a\u0000b]]></svg>", max_errors: -1)
    assert_equal("a\uFFFDb", doc2.at_css("svg").text)
    assert_equal(["generic-parser"], doc2.errors.map(&:str1))
  end

  # 7. Attribute-name parse errors: unexpected '=' before name & unexpected '"'/'''/'<' after name.
  def test_attribute_name_parse_errors
    tokens, errors = tokenize("<a =>")
    assert_equal([["StartTag", "a", { "=" => "" }]], tokens)
    assert_equal([{ "code" => "unexpected-equals-sign-before-attribute-name", "line" => 1, "col" => 4 }], errors)

    tokens, errors = tokenize("<a a=''=>")
    assert_equal([["StartTag", "a", { "a" => "", "=" => "" }]], tokens)
    assert_equal(
      [
        { "code" => "missing-whitespace-between-attributes", "line" => 1, "col" => 8 },
        { "code" => "unexpected-equals-sign-before-attribute-name", "line" => 1, "col" => 8 },
      ],
      errors,
    )

    tokens, errors = tokenize("<a/=>")
    assert_equal([["StartTag", "a", { "=" => "" }]], tokens)
    assert_equal(
      ["unexpected-solidus-in-tag", "unexpected-equals-sign-before-attribute-name"],
      errors.map { |e| e["code"] },
    )

    tokens, errors = tokenize('<h a ">')
    assert_equal([["StartTag", "h", { "a" => "", '"' => "" }]], tokens)
    assert_equal([{ "code" => "unexpected-character-in-attribute-name", "line" => 1, "col" => 6 }], errors)

    tokens, errors = tokenize("<h a '>")
    assert_equal([["StartTag", "h", { "a" => "", "'" => "" }]], tokens)
    assert_equal([{ "code" => "unexpected-character-in-attribute-name", "line" => 1, "col" => 6 }], errors)

    tokens, errors = tokenize("<a a <>")
    assert_equal([["StartTag", "a", { "a" => "", "<" => "" }]], tokens)
    assert_equal([{ "code" => "unexpected-character-in-attribute-name", "line" => 1, "col" => 6 }], errors)

    doc = Nokogiri::HTML5.parse("<a =>", max_errors: -1)
    eq_err = doc.errors.find { |e| e.str1 == "unexpected-equals-sign-before-attribute-name" }
    refute_nil(eq_err)
    refute_empty(eq_err.message)
  end

  # 8. HTML4::EncodingReader.detect_encoding scans past 4,096-byte prefixes (matching native 1.19.7).
  def test_html4_encoding_reader_detects_meta_charset_past_4kb
    payload_8k = ("<!-- " + ("x" * 8192) + " -->\n<meta charset=\"iso-8859-2\">").b
    assert_equal("iso-8859-2", Nokogiri::HTML4::EncodingReader.detect_encoding(payload_8k))

    http_equiv_8k = ("<!-- " + ("y" * 8200) + " -->\n<meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1250\">").b
    assert_equal("windows-1250", Nokogiri::HTML4::EncodingReader.detect_encoding(http_equiv_8k))

    xml_decl = '<?xml version="1.0" encoding="ISO-8859-2"?><html></html>'.b
    assert_equal("ISO-8859-2", Nokogiri::HTML4::EncodingReader.detect_encoding(xml_decl))
  end

  # 9. Ractor safety across all modified HTML5/HTML4 code paths.
  def test_ractor_safety
    skip "Ractor not defined" unless defined?(Ractor)

    ractor = Ractor.new do
      d1 = Nokogiri::HTML5.parse("\uFEFF<!DOCTYPE html><!--<!--><p>ok</p>", max_errors: -1)
      d2 = Nokogiri::HTML5.parse('<!DOCTYPE html PUBLIC ">x<a =><svg><![CDATA[' + "\u0000" + "]]></svg>", max_errors: -1)
      enc = Nokogiri::HTML4::EncodingReader.detect_encoding(("<!-- " + ("z" * 8200) + ' --><meta charset="iso-8859-2">').b)
      [
        d1.errors.length,
        d1.at_css("p").text,
        d2.errors.map(&:str1),
        d2.at_css("svg").text,
        enc,
      ]
    end
    result = ractor.respond_to?(:value) ? ractor.value : ractor.take

    assert_equal(0, result[0])
    assert_equal("ok", result[1])
    assert_includes(result[2], "abrupt-doctype-public-identifier")
    assert_includes(result[2], "unexpected-equals-sign-before-attribute-name")
    assert_equal("\uFFFD", result[3])
    assert_equal("iso-8859-2", result[4])
  end
end
