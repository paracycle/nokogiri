# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "nokogiri"

class PureXmlSchemaTest < Minitest::Test
  UPSTREAM_FILES = File.expand_path("../files", __dir__)

  def build_simple_schema(type_decl, extra = "")
    Nokogiri::XML::Schema.new(<<~XSD)
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="v" #{type_decl}/>
        #{extra}
      </xs:schema>
    XSD
  end

  def test_builtin_numeric_and_string_types
    cases = [
      ["xs:string", "hello world", true],
      ["xs:normalizedString", "hello\tworld", true],
      ["xs:token", "  hello   world  ", true],
      ["xs:language", "en-US", true],
      ["xs:language", "123456789", false],
      ["xs:NCName", "valid_Name-1.0", true],
      ["xs:NCName", "bad:colon", false],
      ["xs:NCName", "1startsWithDigit", false],
      ["xs:Name", "foo:bar", true],
      ["xs:NMTOKEN", "123-abc:def", true],
      ["xs:NMTOKEN", "bad space", false],
      ["xs:NMTOKENS", "a b c", true],
      ["xs:NMTOKENS", "", false],
      ["xs:boolean", "true", true],
      ["xs:boolean", "false", true],
      ["xs:boolean", "1", true],
      ["xs:boolean", "0", true],
      ["xs:boolean", "yes", false],
      ["xs:decimal", "-123.450", true],
      ["xs:decimal", ".5", true],
      ["xs:decimal", "1e5", false],
      ["xs:integer", "-42", true],
      ["xs:integer", "3.14", false],
      ["xs:positiveInteger", "1", true],
      ["xs:positiveInteger", "0", false],
      ["xs:nonNegativeInteger", "0", true],
      ["xs:nonNegativeInteger", "-1", false],
      ["xs:negativeInteger", "-1", true],
      ["xs:negativeInteger", "0", false],
      ["xs:nonPositiveInteger", "0", true],
      ["xs:nonPositiveInteger", "1", false],
      ["xs:byte", "127", true],
      ["xs:byte", "128", false],
      ["xs:short", "-32768", true],
      ["xs:short", "32768", false],
      ["xs:int", "2147483647", true],
      ["xs:int", "2147483648", false],
      ["xs:long", "-9223372036854775808", true],
      ["xs:unsignedByte", "255", true],
      ["xs:unsignedByte", "-1", false],
      ["xs:unsignedShort", "65535", true],
      ["xs:unsignedInt", "4294967295", true],
      ["xs:unsignedLong", "18446744073709551615", true],
      ["xs:float", "1.5e-10", true],
      ["xs:float", "INF", true],
      ["xs:float", "-INF", true],
      ["xs:float", "NaN", true],
      ["xs:float", "not-a-float", false],
      ["xs:double", "-3.14159E+2", true],
      ["xs:anyURI", "https://example.com/a%20b#frag", true],
      ["xs:anyURI", "https://example.com/#a#b", false],
      ["xs:hexBinary", "0FB7a0", true],
      ["xs:hexBinary", "0FB", false],
      ["xs:base64Binary", "SGVsbG8=", true],
      ["xs:base64Binary", "SGVsbG8", false],
    ]

    cases.each do |xsd_type, value, expected|
      schema = build_simple_schema(%(type="#{xsd_type}"))
      doc = Nokogiri::XML("<v>#{value}</v>")
      assert_equal expected, schema.valid?(doc), "Expected #{xsd_type}(#{value.inspect}) valid?=#{expected}, errors=#{schema.validate(doc).map(&:to_s)}"
    end
  end

  def test_builtin_temporal_types
    cases = [
      ["xs:date", "2024-02-29", true],
      ["xs:date", "2023-02-29", false],
      ["xs:date", "0000-01-01", false],
      ["xs:date", "2026-12-19+02:00", true],
      ["xs:dateTime", "2026-12-19T23:59:59.123Z", true],
      ["xs:dateTime", "2026-12-19T24:00:00Z", true],
      ["xs:dateTime", "2026-12-19T24:01:00Z", false],
      ["xs:time", "14:30:00-05:00", true],
      ["xs:time", "25:00:00", false],
      ["xs:gYear", "2026", true],
      ["xs:gYear", "0000", false],
      ["xs:gYearMonth", "2026-12", true],
      ["xs:gYearMonth", "2026-13", false],
      ["xs:gMonth", "--05", true],
      ["xs:gMonthDay", "--02-29", true],
      ["xs:gMonthDay", "--02-30", false],
      ["xs:gDay", "---31", true],
      ["xs:gDay", "---32", false],
      ["xs:duration", "P1Y2M3DT4H5M6.5S", true],
      ["xs:duration", "-PT30M", true],
      ["xs:duration", "P", false],
      ["xs:duration", "P1DT", false],
    ]

    cases.each do |xsd_type, value, expected|
      schema = build_simple_schema(%(type="#{xsd_type}"))
      doc = Nokogiri::XML("<v>#{value}</v>")
      assert_equal expected, schema.valid?(doc), "Expected #{xsd_type}(#{value.inspect}) valid?=#{expected}"
    end
  end

  def test_facets_list_and_union
    schema = Nokogiri::XML::Schema.new(<<~XSD)
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:simpleType name="Price">
          <xs:restriction base="xs:decimal">
            <xs:minInclusive value="0.01"/>
            <xs:maxExclusive value="1000"/>
            <xs:totalDigits value="5"/>
            <xs:fractionDigits value="2"/>
          </xs:restriction>
        </xs:simpleType>
        <xs:simpleType name="Code">
          <xs:restriction base="xs:string">
            <xs:minLength value="3"/>
            <xs:maxLength value="6"/>
            <xs:pattern value="[a-z-[d-f]]+"/>
          </xs:restriction>
        </xs:simpleType>
        <xs:simpleType name="IntList">
          <xs:restriction>
            <xs:simpleType>
              <xs:list itemType="xs:integer"/>
            </xs:simpleType>
            <xs:minLength value="2"/>
            <xs:maxLength value="4"/>
          </xs:restriction>
        </xs:simpleType>
        <xs:simpleType name="IntOrAuto">
          <xs:union memberTypes="xs:positiveInteger">
            <xs:simpleType>
              <xs:restriction base="xs:token">
                <xs:enumeration value="auto"/>
                <xs:enumeration value="inherit"/>
              </xs:restriction>
            </xs:simpleType>
          </xs:union>
        </xs:simpleType>
        <xs:element name="root">
          <xs:complexType>
            <xs:sequence>
              <xs:element name="price" type="Price"/>
              <xs:element name="code" type="Code"/>
              <xs:element name="nums" type="IntList"/>
              <xs:element name="size" type="IntOrAuto"/>
            </xs:sequence>
          </xs:complexType>
        </xs:element>
      </xs:schema>
    XSD

    good = Nokogiri::XML("<root><price>123.45</price><code>abcg</code><nums>1 2 3</nums><size>auto</size></root>")
    assert_empty schema.validate(good)

    good2 = Nokogiri::XML("<root><price>999.90</price><code>xyz</code><nums>10 20</nums><size>42</size></root>")
    assert_empty schema.validate(good2)

    bad_price_frac = Nokogiri::XML("<root><price>12.345</price><code>abc</code><nums>1 2</nums><size>auto</size></root>")
    refute schema.valid?(bad_price_frac)

    bad_code_sub = Nokogiri::XML("<root><price>12.34</price><code>ade</code><nums>1 2</nums><size>auto</size></root>")
    refute schema.valid?(bad_code_sub)

    bad_list_len = Nokogiri::XML("<root><price>12.34</price><code>abc</code><nums>1</nums><size>auto</size></root>")
    refute schema.valid?(bad_list_len)

    bad_union = Nokogiri::XML("<root><price>12.34</price><code>abc</code><nums>1 2</nums><size>none</size></root>")
    refute schema.valid?(bad_union)
  end

  def test_all_choice_sequence_any_attribute_group_prohibited_fixed
    schema = Nokogiri::XML::Schema.new(<<~XSD)
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                 targetNamespace="urn:test"
                 xmlns:t="urn:test"
                 elementFormDefault="qualified">
        <xs:attributeGroup name="CommonAttrs">
          <xs:attribute name="id" type="xs:ID" use="required"/>
          <xs:attribute name="ver" type="xs:string" fixed="1.0"/>
          <xs:attribute name="legacy" type="xs:string" use="prohibited"/>
        </xs:attributeGroup>
        <xs:complexType name="Base">
          <xs:all>
            <xs:element name="a" type="xs:string"/>
            <xs:element name="b" type="xs:integer" minOccurs="0"/>
            <xs:element name="c" type="xs:boolean"/>
          </xs:all>
          <xs:attributeGroup ref="t:CommonAttrs"/>
          <xs:anyAttribute namespace="##other" processContents="lax"/>
        </xs:complexType>
        <xs:element name="doc" type="t:Base"/>
      </xs:schema>
    XSD

    valid1 = Nokogiri::XML(%(<doc xmlns="urn:test" xmlns:ext="urn:other" id="x1" ver="1.0" ext:foo="bar"><c>true</c><a>hi</a></doc>))
    assert_empty schema.validate(valid1)

    valid2 = Nokogiri::XML(%(<doc xmlns="urn:test" id="x2"><b>7</b><c>0</c><a>hi</a></doc>))
    assert_empty schema.validate(valid2)

    missing_req_elem = Nokogiri::XML(%(<doc xmlns="urn:test" id="x3"><a>hi</a></doc>))
    refute schema.valid?(missing_req_elem)

    prohibited_attr = Nokogiri::XML(%(<doc xmlns="urn:test" id="x4" legacy="no"><a>hi</a><c>1</c></doc>))
    refute schema.valid?(prohibited_attr)

    wrong_fixed = Nokogiri::XML(%(<doc xmlns="urn:test" id="x5" ver="2.0"><a>hi</a><c>1</c></doc>))
    refute schema.valid?(wrong_fixed)
  end

  def test_substitution_group_abstract_nillable_xsi_type
    schema = Nokogiri::XML::Schema.new(<<~XSD)
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                 targetNamespace="urn:sub"
                 xmlns:s="urn:sub"
                 elementFormDefault="qualified">
        <xs:complexType name="Animal" abstract="true">
          <xs:sequence>
            <xs:element name="name" type="xs:string"/>
          </xs:sequence>
        </xs:complexType>
        <xs:complexType name="Dog">
          <xs:complexContent>
            <xs:extension base="s:Animal">
              <xs:sequence>
                <xs:element name="breed" type="xs:string"/>
              </xs:sequence>
            </xs:extension>
          </xs:complexContent>
        </xs:complexType>
        <xs:element name="pet" type="s:Animal" abstract="true"/>
        <xs:element name="dog" type="s:Dog" substitutionGroup="s:pet"/>
        <xs:element name="zoo">
          <xs:complexType>
            <xs:sequence>
              <xs:element ref="s:pet" maxOccurs="unbounded"/>
              <xs:element name="mascot" type="s:Animal" nillable="true"/>
            </xs:sequence>
          </xs:complexType>
        </xs:element>
      </xs:schema>
    XSD

    good = Nokogiri::XML(<<~XML)
      <s:zoo xmlns:s="urn:sub" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <s:dog><s:name>Rex</s:name><s:breed>Lab</s:breed></s:dog>
        <s:mascot xsi:type="s:Dog"><s:name>Max</s:name><s:breed>Pug</s:breed></s:mascot>
      </s:zoo>
    XML
    assert_empty schema.validate(good)

    good_nil = Nokogiri::XML(<<~XML)
      <s:zoo xmlns:s="urn:sub" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <s:dog><s:name>Rex</s:name><s:breed>Lab</s:breed></s:dog>
        <s:mascot xsi:type="s:Dog" xsi:nil="true"/>
      </s:zoo>
    XML
    assert_empty schema.validate(good_nil)

    bad_abstract_type = Nokogiri::XML(<<~XML)
      <s:zoo xmlns:s="urn:sub" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <s:dog><s:name>Rex</s:name><s:breed>Lab</s:breed></s:dog>
        <s:mascot xsi:nil="true"/>
      </s:zoo>
    XML
    refute schema.valid?(bad_abstract_type)

    bad_abstract = Nokogiri::XML(<<~XML)
      <s:zoo xmlns:s="urn:sub" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <s:pet><s:name>Ghost</s:name></s:pet>
        <s:mascot xsi:type="s:Dog" xsi:nil="true"/>
      </s:zoo>
    XML
    refute schema.valid?(bad_abstract)

    bad_nil_content = Nokogiri::XML(<<~XML)
      <s:zoo xmlns:s="urn:sub" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        <s:dog><s:name>Rex</s:name><s:breed>Lab</s:breed></s:dog>
        <s:mascot xsi:type="s:Dog" xsi:nil="true"><s:name>Nope</s:name></s:mascot>
      </s:zoo>
    XML
    refute schema.valid?(bad_nil_content)
  end

  def test_identity_constraints_key_keyref_unique_and_id_idref
    schema = Nokogiri::XML::Schema.new(<<~XSD)
      <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
        <xs:element name="catalog">
          <xs:complexType>
            <xs:sequence>
              <xs:element name="product" maxOccurs="unbounded">
                <xs:complexType>
                  <xs:sequence>
                    <xs:element name="code" type="xs:string"/>
                  </xs:sequence>
                  <xs:attribute name="id" type="xs:ID" use="required"/>
                  <xs:attribute name="sku" type="xs:string" use="required"/>
                </xs:complexType>
              </xs:element>
              <xs:element name="order" minOccurs="0" maxOccurs="unbounded">
                <xs:complexType>
                  <xs:attribute name="productSku" type="xs:string" use="required"/>
                  <xs:attribute name="refId" type="xs:IDREF"/>
                </xs:complexType>
              </xs:element>
            </xs:sequence>
          </xs:complexType>
          <xs:key name="ProductSkuKey">
            <xs:selector xpath="product"/>
            <xs:field xpath="@sku"/>
          </xs:key>
          <xs:unique name="ProductCodeUnique">
            <xs:selector xpath="product"/>
            <xs:field xpath="code"/>
          </xs:unique>
          <xs:keyref name="OrderProductRef" refer="ProductSkuKey">
            <xs:selector xpath="order"/>
            <xs:field xpath="@productSku"/>
          </xs:keyref>
        </xs:element>
      </xs:schema>
    XSD

    valid = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>C1</code></product>
        <product id="p2" sku="S2"><code>C2</code></product>
        <order productSku="S1" refId="p2"/>
      </catalog>
    XML
    assert_empty schema.validate(valid)

    dup_key = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>C1</code></product>
        <product id="p2" sku="S1"><code>C2</code></product>
      </catalog>
    XML
    refute schema.valid?(dup_key)

    dup_unique_elem = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>SAME</code></product>
        <product id="p2" sku="S2"><code>SAME</code></product>
      </catalog>
    XML
    refute schema.valid?(dup_unique_elem)

    bad_keyref = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>C1</code></product>
        <order productSku="MISSING"/>
      </catalog>
    XML
    refute schema.valid?(bad_keyref)

    bad_idref = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>C1</code></product>
        <order productSku="S1" refId="nope"/>
      </catalog>
    XML
    refute schema.valid?(bad_idref)

    dup_id = Nokogiri::XML(<<~XML)
      <catalog>
        <product id="p1" sku="S1"><code>C1</code></product>
        <product id="p1" sku="S2"><code>C2</code></product>
      </catalog>
    XML
    refute schema.valid?(dup_id)
  end

  def test_real_world_saml20_protocol_validation
    saml_dir = File.join(UPSTREAM_FILES, "saml")
    schema = Dir.chdir(saml_dir) do
      Nokogiri::XML::Schema(File.read("saml20protocol_schema.xsd"))
    end

    valid_authn_request = Nokogiri::XML(<<~XML)
      <samlp:AuthnRequest
          xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol"
          xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion"
          ID="_req123"
          Version="2.0"
          IssueInstant="2026-12-19T12:00:00Z"
          ForceAuthn="false"
          AssertionConsumerServiceIndex="1">
        <saml:Issuer Format="urn:oasis:names:tc:SAML:2.0:nameid-format:entity">https://sp.example.com</saml:Issuer>
        <samlp:NameIDPolicy AllowCreate="true"/>
        <samlp:RequestedAuthnContext Comparison="exact">
          <saml:AuthnContextClassRef>urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport</saml:AuthnContextClassRef>
        </samlp:RequestedAuthnContext>
      </samlp:AuthnRequest>
    XML
    assert_empty schema.validate(valid_authn_request)

    invalid_comparison = Nokogiri::XML(<<~XML)
      <samlp:AuthnRequest
          xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol"
          xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion"
          ID="_req124"
          Version="2.0"
          IssueInstant="2026-12-19T12:00:00Z">
        <samlp:RequestedAuthnContext Comparison="invalidValue">
          <saml:AuthnContextClassRef>urn:oasis:names:tc:SAML:2.0:ac:classes:Password</saml:AuthnContextClassRef>
        </samlp:RequestedAuthnContext>
      </samlp:AuthnRequest>
    XML
    refute schema.valid?(invalid_comparison)

    missing_required_id = Nokogiri::XML(<<~XML)
      <samlp:AuthnRequest
          xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol"
          Version="2.0"
          IssueInstant="2026-12-19T12:00:00Z"/>
    XML
    refute schema.valid?(missing_required_id)
  end

  def test_chameleon_include
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "part.xsd"), <<~XSD)
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                   elementFormDefault="qualified">
          <xs:complexType name="ItemType">
            <xs:sequence>
              <xs:element name="label" type="xs:string"/>
            </xs:sequence>
          </xs:complexType>
        </xs:schema>
      XSD
      main_path = File.join(dir, "main.xsd")
      File.write(main_path, <<~XSD)
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                   targetNamespace="urn:chameleon"
                   xmlns:c="urn:chameleon"
                   elementFormDefault="qualified">
          <xs:include schemaLocation="part.xsd"/>
          <xs:element name="item" type="c:ItemType"/>
        </xs:schema>
      XSD

      doc = Nokogiri::XML(File.open(main_path))
      schema = Nokogiri::XML::Schema.from_document(doc)
      assert schema.valid?(Nokogiri::XML(%(<item xmlns="urn:chameleon"><label>hello</label></item>)))
      refute schema.valid?(Nokogiri::XML(%(<item xmlns="urn:chameleon"><wrong>hello</wrong></item>)))
    end
  end
end
