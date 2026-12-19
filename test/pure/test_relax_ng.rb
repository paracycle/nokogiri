# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "nokogiri"

class PureRelaxNGTest < Minitest::Test
  def test_grammar_define_ref_parent_ref_and_recursion
    rng = Nokogiri::XML::RelaxNG.new(<<~RNG)
      <grammar xmlns="http://relaxng.org/ns/structure/1.0">
        <start>
          <ref name="section"/>
        </start>
        <define name="section">
          <element name="section">
            <attribute name="title"/>
            <zeroOrMore>
              <choice>
                <element name="p"><text/></element>
                <ref name="section"/>
                <ref name="note"/>
              </choice>
            </zeroOrMore>
          </element>
        </define>
        <define name="note">
          <grammar>
            <start>
              <element name="note">
                <parentRef name="inline"/>
              </element>
            </start>
          </grammar>
        </define>
        <define name="inline">
          <mixed>
            <zeroOrMore>
              <element name="em"><text/></element>
            </zeroOrMore>
          </mixed>
        </define>
      </grammar>
    RNG

    valid = Nokogiri::XML(<<~XML)
      <section title="Root">
        <p>Intro</p>
        <note>Hello <em>world</em>!</note>
        <section title="Child">
          <p>Deep</p>
        </section>
      </section>
    XML
    assert_empty rng.validate(valid)

    missing_attr = Nokogiri::XML("<section><p>No title</p></section>")
    refute rng.valid?(missing_attr)

    bad_child = Nokogiri::XML(%(<section title="Bad"><bogus/></section>))
    refute rng.valid?(bad_child)
  end

  def test_interleave_optional_attributes_and_order_independence
    rng = Nokogiri::XML::RelaxNG.new(<<~RNG)
      <element name="person" xmlns="http://relaxng.org/ns/structure/1.0">
        <attribute name="id"/>
        <optional>
          <attribute name="role"/>
        </optional>
        <interleave>
          <element name="first"><text/></element>
          <element name="last"><text/></element>
          <zeroOrMore>
            <element name="tag"><text/></element>
          </zeroOrMore>
        </interleave>
      </element>
    RNG

    assert rng.valid?(Nokogiri::XML(%(<person role="dev" id="1"><tag>a</tag><last>Smith</last><tag>b</tag><first>Ada</first></person>)))
    assert rng.valid?(Nokogiri::XML(%(<person id="2"><first>Ada</first><last>Smith</last></person>)))
    refute rng.valid?(Nokogiri::XML(%(<person id="3"><first>Ada</first></person>)))
    refute rng.valid?(Nokogiri::XML(%(<person id="4" extra="x"><first>Ada</first><last>Smith</last></person>)))
  end

  def test_name_classes_and_ns_inheritance
    rng = Nokogiri::XML::RelaxNG.new(<<~RNG)
      <element name="envelope" ns="urn:env" xmlns="http://relaxng.org/ns/structure/1.0">
        <attribute name="version"/>
        <optional>
          <attribute name="xml:lang"/>
        </optional>
        <element name="header">
          <zeroOrMore>
            <element>
              <anyName>
                <except>
                  <nsName/>
                  <name ns="">forbidden</name>
                </except>
              </anyName>
              <text/>
            </element>
          </zeroOrMore>
        </element>
        <element name="body">
          <zeroOrMore>
            <element>
              <choice>
                <name>item</name>
                <nsName ns="urn:payload"/>
              </choice>
              <empty/>
            </element>
          </zeroOrMore>
        </element>
      </element>
    RNG

    good = Nokogiri::XML(<<~XML)
      <envelope xmlns="urn:env" xmlns:x="urn:ext" xmlns:p="urn:payload" version="1" xml:lang="en">
        <header><x:meta>ok</x:meta><other xmlns="">ok</other></header>
        <body><item/><p:data/></body>
      </envelope>
    XML
    assert_empty rng.validate(good)

    bad_except_ns = Nokogiri::XML(<<~XML)
      <envelope xmlns="urn:env" version="1">
        <header><disallowed>no</disallowed></header>
        <body/>
      </envelope>
    XML
    refute rng.valid?(bad_except_ns)

    bad_except_name = Nokogiri::XML(<<~XML)
      <envelope xmlns="urn:env" version="1">
        <header><forbidden xmlns="">no</forbidden></header>
        <body/>
      </envelope>
    XML
    refute rng.valid?(bad_except_name)
  end

  def test_xsd_datatypes_params_except_value_and_list
    rng = Nokogiri::XML::RelaxNG.new(<<~RNG)
      <element name="config"
               xmlns="http://relaxng.org/ns/structure/1.0"
               datatypeLibrary="http://www.w3.org/2001/XMLSchema-datatypes">
        <element name="port">
          <data type="integer">
            <param name="minInclusive">1</param>
            <param name="maxInclusive">65535</param>
            <except>
              <value type="integer">22</value>
            </except>
          </data>
        </element>
        <element name="mode">
          <choice>
            <value>fast</value>
            <value>safe</value>
          </choice>
        </element>
        <element name="coords">
          <list>
            <data type="decimal"/>
            <data type="decimal"/>
          </list>
        </element>
        <element name="ratio">
          <value type="decimal">1.5</value>
        </element>
      </element>
    RNG

    good = Nokogiri::XML("<config><port>8080</port><mode> fast </mode><coords>10.5 -20.25</coords><ratio>1.50</ratio></config>")
    assert_empty rng.validate(good)

    bad_except = Nokogiri::XML("<config><port>22</port><mode>fast</mode><coords>1 2</coords><ratio>1.5</ratio></config>")
    refute rng.valid?(bad_except)

    bad_range = Nokogiri::XML("<config><port>70000</port><mode>fast</mode><coords>1 2</coords><ratio>1.5</ratio></config>")
    refute rng.valid?(bad_range)

    bad_list = Nokogiri::XML("<config><port>80</port><mode>fast</mode><coords>1 2 3</coords><ratio>1.5</ratio></config>")
    refute rng.valid?(bad_list)

    bad_value = Nokogiri::XML("<config><port>80</port><mode>fast</mode><coords>1 2</coords><ratio>2.0</ratio></config>")
    refute rng.valid?(bad_value)
  end

  def test_include_overrides_external_ref_and_combine
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "base.rng"), <<~RNG)
        <grammar xmlns="http://relaxng.org/ns/structure/1.0">
          <start>
            <element name="doc">
              <ref name="body"/>
            </element>
          </start>
          <define name="body">
            <element name="old"><text/></element>
          </define>
        </grammar>
      RNG

      File.write(File.join(dir, "leaf.rng"), <<~RNG)
        <element name="leaf" xmlns="http://relaxng.org/ns/structure/1.0"><text/></element>
      RNG

      main_path = File.join(dir, "main.rng")
      File.write(main_path, <<~RNG)
        <grammar xmlns="http://relaxng.org/ns/structure/1.0">
          <include href="base.rng">
            <define name="body">
              <choice>
                <element name="new"><text/></element>
                <externalRef href="leaf.rng"/>
              </choice>
            </define>
          </include>
          <define name="extra" combine="choice">
            <element name="a"><empty/></element>
          </define>
          <define name="extra" combine="choice">
            <element name="b"><empty/></element>
          </define>
        </grammar>
      RNG

      doc = Nokogiri::XML(File.open(main_path))
      rng = Nokogiri::XML::RelaxNG.from_document(doc)
      assert rng.valid?(Nokogiri::XML("<doc><new>hi</new></doc>"))
      assert rng.valid?(Nokogiri::XML("<doc><leaf>hi</leaf></doc>"))
      refute rng.valid?(Nokogiri::XML("<doc><old>hi</old></doc>"))
    end
  end

  def test_not_allowed_and_validate_file
    rng = Nokogiri::XML::RelaxNG.new(<<~RNG)
      <element name="root" xmlns="http://relaxng.org/ns/structure/1.0">
        <choice>
          <element name="ok"><empty/></element>
          <notAllowed/>
        </choice>
      </element>
    RNG

    Dir.mktmpdir do |dir|
      good_f = File.join(dir, "good.xml")
      bad_f  = File.join(dir, "bad.xml")
      File.write(good_f, "<root><ok/></root>")
      File.write(bad_f, "<root><bad/></root>")

      assert_empty rng.validate(good_f)
      refute_empty rng.validate(bad_f)
      assert rng.valid?(good_f)
      refute rng.valid?(bad_f)
    end
  end
end
