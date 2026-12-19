# frozen_string_literal: true

require "minitest/autorun"
require "nokogiri"

class PureDtdValidationTest < Minitest::Test
  def test_valid_dtd_document
    xml = <<~XML
      <!DOCTYPE note [
        <!ELEMENT note (to, from, heading?, body+)>
        <!ELEMENT to (#PCDATA)>
        <!ELEMENT from (#PCDATA)>
        <!ELEMENT heading (#PCDATA)>
        <!ELEMENT body (#PCDATA | b)*>
        <!ELEMENT b (#PCDATA)>
        <!ATTLIST note
          id ID #REQUIRED
          priority (low|normal|high) "normal"
          version CDATA #FIXED "1.0"
          ref IDREF #IMPLIED>
      ]>
      <note id="n1" priority="high" version="1.0" ref="n1">
        <to>Alice</to>
        <from>Bob</from>
        <body>Hello <b>world</b></body>
      </note>
    XML

    doc = Nokogiri::XML(xml)
    assert_empty doc.internal_subset.validate(doc)
    assert_empty doc.validate
  end

  def test_invalid_dtd_cases
    xml = <<~XML
      <!DOCTYPE root [
        <!ELEMENT root (a, b)>
        <!ELEMENT a EMPTY>
        <!ELEMENT b (#PCDATA)>
        <!ATTLIST a
          id ID #REQUIRED
          kind (x|y) #IMPLIED
          ver CDATA #FIXED "2"
          target IDREF #IMPLIED>
      ]>
      <root>
        <a id="id1" kind="z" ver="1" target="missing">nope</a>
        <b/>
        <extra/>
      </root>
    XML

    doc = Nokogiri::XML(xml)
    errors = doc.internal_subset.validate(doc)
    # Expects: content model mismatch on root (extra child), EMPTY violation on a,
    # bad enum on kind, bad fixed on ver, undeclared element extra, missing IDREF target
    assert_operator errors.length, :>=, 5
    assert(errors.all? { |e| e.is_a?(Nokogiri::XML::SyntaxError) })
  end

  def test_staff_xml_matches_libxml2_45_errors
    doc = Nokogiri::XML(File.open(File.expand_path("../files/staff.xml", __dir__)))
    errors = doc.internal_subset.validate(doc)
    assert_equal 45, errors.length
  end
end
