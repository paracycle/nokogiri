# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "timeout"
require "tmpdir"
require "nokogiri"

class PureSaxStreamingTest < Minitest::Test
  # Collector recording all XML/HTML4 SAX callbacks, with helper to coalesce adjacent characters
  class EventCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors, :warnings

    def initialize
      @events   = []
      @errors   = []
      @warnings = []
    end

    def xmldecl(version, encoding, standalone)
      @events << [:xmldecl, version, encoding, standalone]
    end

    def start_document
      @events << [:start_document]
    end

    def end_document
      @events << [:end_document]
    end

    def start_element_namespace(name, attrs = [], prefix = nil, uri = nil, ns = [])
      attr_tuples = attrs.map { |a| [a.localname, a.prefix, a.uri, a.value] }
      @events << [:start_ns, name, attr_tuples, prefix, uri, ns]
    end

    def end_element_namespace(name, prefix = nil, uri = nil)
      @events << [:end_ns, name, prefix, uri]
    end

    def characters(string)
      @events << [:chars, string]
    end

    def comment(string)
      @events << [:comment, string]
    end

    def cdata_block(string)
      @events << [:cdata, string]
    end

    def processing_instruction(name, content)
      @events << [:pi, name, content]
    end

    def reference(name, content)
      @events << [:ref, name, content]
    end

    def error(string)
      @errors << string
    end

    def warning(string)
      @warnings << string
    end

    def normalized_events
      out = []
      @events.each do |ev|
        if ev[0] == :chars && out.last && out.last[0] == :chars
          out[-1] = [:chars, out.last[1] + ev[1]]
        elsif ev[0] == :cdata && out.last && out.last[0] == :cdata
          out[-1] = [:cdata, out.last[1] + ev[1]]
        else
          out << ev
        end
      end
      out
    end
  end

  class Html4EventCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :errors

    def initialize
      @events = []
      @errors = []
    end

    def start_document
      @events << [:start_document]
    end

    def end_document
      @events << [:end_document]
    end

    def start_element(name, attrs = [])
      @events << [:start, name, attrs]
    end

    def end_element(name)
      @events << [:end, name]
    end

    def characters(string)
      @events << [:chars, string]
    end

    def comment(string)
      @events << [:comment, string]
    end

    def cdata_block(string)
      @events << [:cdata, string]
    end

    def processing_instruction(name, content)
      @events << [:pi, name, content]
    end

    def error(string)
      @errors << string
    end

    def normalized_events
      out = []
      @events.each do |ev|
        if ev[0] == :chars && out.last && out.last[0] == :chars
          out[-1] = [:chars, out.last[1] + ev[1]]
        elsif ev[0] == :cdata && out.last && out.last[0] == :cdata
          out[-1] = [:cdata, out.last[1] + ev[1]]
        else
          out << ev
        end
      end
      out
    end
  end

  # Custom IO that yields fixed-size chunks from raw bytes without readpartial
  class ChunkedIO
    attr_reader :reads

    def initialize(bytes, chunk_size)
      @bytes      = bytes.b
      @chunk_size = chunk_size
      @offset     = 0
      @reads      = 0
    end

    def read(maxlen = nil)
      return nil if @offset >= @bytes.bytesize

      @reads += 1
      step = maxlen ? [@chunk_size, maxlen].min : @chunk_size
      slice = @bytes.byteslice(@offset, step)
      @offset += slice.bytesize
      slice
    end
  end

  # Custom O(1)-memory synthetic streaming IO that NEVER materializes the full document
  # and tracks mid-stream peak VmRSS to prove O(1) live memory during parsing.
  class SyntheticStreamIO
    attr_reader :bytes_yielded, :chunks_yielded, :peak_rss_kb

    def initialize(header, repeat_unit, repeat_count, footer)
      @header         = header.b
      @repeat_unit    = repeat_unit.b
      @repeat_count   = repeat_count
      @footer         = footer.b
      @state          = :header
      @emitted_units  = 0
      @bytes_yielded  = 0
      @chunks_yielded = 0
      @peak_rss_kb    = 0
    end

    def read(maxlen = 16384)
      if (@chunks_yielded & 63) == 0 && File.readable?("/proc/self/status")
        File.foreach("/proc/self/status") do |line|
          if line.start_with?("VmRSS:")
            rss = line.split[1].to_i
            @peak_rss_kb = rss if rss > @peak_rss_kb
            break
          end
        end
      end

      case @state
      when :header
        @state = :body
        @bytes_yielded += @header.bytesize
        @chunks_yielded += 1
        @header
      when :body
        if @emitted_units >= @repeat_count
          @state = :footer
          return read(maxlen)
        end
        target = maxlen && maxlen > 0 ? maxlen : 16384
        per_chunk = [target / @repeat_unit.bytesize, 1].max
        take = [@repeat_count - @emitted_units, per_chunk].min
        @emitted_units += take
        chunk = @repeat_unit * take
        @bytes_yielded += chunk.bytesize
        @chunks_yielded += 1
        chunk
      when :footer
        @state = :eof
        @bytes_yielded += @footer.bytesize
        @chunks_yielded += 1
        @footer
      else
        nil
      end
    end
  end

  def current_rss_kb
    return nil unless File.readable?("/proc/self/status")

    File.foreach("/proc/self/status") do |line|
      if line.start_with?("VmRSS:")
        return line.split[1].to_i
      end
    end
    nil
  end

  # --- 1. Live IO.pipe Pre-EOF Streaming Proofs ---

  def test_xml_sax_parse_io_streams_live_io_pipe_before_eof
    r, w = IO.pipe
    q = Queue.new
    all_events = []

    handler = Class.new(Nokogiri::XML::SAX::Document) do
      define_method(:start_document) { q << [:start_doc]; all_events << [:start_doc] }
      define_method(:start_element)  { |n, a = []| q << [:start, n, a]; all_events << [:start, n, a] }
      define_method(:characters)     { |s| q << [:chars, s]; all_events << [:chars, s] }
      define_method(:end_element)    { |n| q << [:end, n]; all_events << [:end, n] }
      define_method(:end_document)   { q << [:end_doc]; all_events << [:end_doc] }
    end.new

    parser_thread = Thread.new do
      Nokogiri::XML::SAX::Parser.new(handler).parse_io(r)
    end

    begin
      # Wave 1: send partial document WITHOUT closing pipe
      w.write('<root><item id="1">a</item>')
      w.flush

      wave1 = []
      Timeout.timeout(5) do
        5.times { wave1 << q.pop }
      end
      assert_equal(
        [
          [:start_doc],
          [:start, "root", []],
          [:start, "item", [["id", "1"]]],
          [:chars, "a"],
          [:end, "item"],
        ],
        wave1,
        "XML SAX callbacks MUST fire before EOF on a live IO.pipe",
      )
      refute(w.closed?, "Writer pipe must still be open when wave 1 callbacks arrive")

      # Wave 2: send a second item still BEFORE EOF
      w.write("<item>b</item>")
      w.flush

      wave2 = []
      Timeout.timeout(5) do
        3.times { wave2 << q.pop }
      end
      assert_equal(
        [[:start, "item", []], [:chars, "b"], [:end, "item"]],
        wave2,
      )

      # Wave 3: close root and pipe -> end_element("root") + end_document
      w.write("</root>")
      w.close

      wave3 = []
      Timeout.timeout(5) do
        2.times { wave3 << q.pop }
      end
      assert_equal([[:end, "root"], [:end_doc]], wave3)
      Timeout.timeout(5) { parser_thread.join }
    ensure
      w.close unless w.closed?
      r.close unless r.closed?
      parser_thread.join(2)
    end
  end

  def test_xml_sax_parse_io_streams_tiny_3_byte_tag_before_eof
    r, w = IO.pipe
    q = Queue.new

    handler = Class.new(Nokogiri::XML::SAX::Document) do
      define_method(:start_element) { |n, _a = []| q << [:start, n] }
      define_method(:end_document)  { q << [:end_doc] }
    end.new

    t = Thread.new { Nokogiri::XML::SAX::Parser.new(handler).parse(r) }
    begin
      w.write("<a>")
      w.flush

      ev = Timeout.timeout(5) { q.pop }
      assert_equal([:start, "a"], ev)

      w.write("</a>")
      w.close
      assert_equal([:end_doc], Timeout.timeout(5) { q.pop })
      Timeout.timeout(5) { t.join }
    ensure
      w.close unless w.closed?
      r.close unless r.closed?
      t.join(2)
    end
  end

  def test_html4_sax_parse_io_streams_live_io_pipe_before_eof
    r, w = IO.pipe
    q = Queue.new

    handler = Class.new(Nokogiri::XML::SAX::Document) do
      define_method(:start_document) { q << [:start_doc] }
      define_method(:start_element)  { |n, a = []| q << [:start, n, a] }
      define_method(:characters)     { |s| q << [:chars, s] }
      define_method(:end_element)    { |n| q << [:end, n] }
      define_method(:end_document)   { q << [:end_doc] }
    end.new

    parser_thread = Thread.new do
      Nokogiri::HTML4::SAX::Parser.new(handler).parse_io(r)
    end

    begin
      # Wave 1: write partial HTML WITHOUT closing pipe
      w.write('<html><body><p class="hi">hello</p>')
      w.flush

      wave1 = []
      Timeout.timeout(5) do
        6.times { wave1 << q.pop }
      end
      assert_equal(
        [
          [:start_doc],
          [:start, "html", []],
          [:start, "body", []],
          [:start, "p", [["class", "hi"]]],
          [:chars, "hello"],
          [:end, "p"],
        ],
        wave1,
        "HTML4 SAX callbacks MUST fire before EOF on a live IO.pipe",
      )
      refute(w.closed?, "Writer pipe must still be open when wave 1 callbacks arrive")

      # Wave 2: another element before EOF
      w.write("<div>world</div>")
      w.flush

      wave2 = []
      Timeout.timeout(5) do
        3.times { wave2 << q.pop }
      end
      assert_equal(
        [[:start, "div", []], [:chars, "world"], [:end, "div"]],
        wave2,
      )

      # Wave 3: finish document and close
      w.write("</body></html>")
      w.close

      wave3 = []
      Timeout.timeout(5) do
        3.times { wave3 << q.pop }
      end
      assert_equal([[:end, "body"], [:end, "html"], [:end_doc]], wave3)
      Timeout.timeout(5) { parser_thread.join }
    ensure
      w.close unless w.closed?
      r.close unless r.closed?
      parser_thread.join(2)
    end
  end

  # --- 2. O(1) Memory Streaming Proofs (20 MB XML & 10 MB HTML4) ---

  def test_xml_sax_parse_io_20mb_o1_memory_streaming
    # 96-byte record x 220,000 = ~21.12 MB total XML streamed without ever materializing full string
    unit = '<rec id="42"><name>alpha &amp; beta</name><val>0123456789abcdef0123456789abcdef01234</val></rec>'
    assert_equal(96, unit.bytesize)

    counter_class = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :starts, :ends, :char_bytes, :errors

      def initialize
        @starts     = 0
        @ends       = 0
        @char_bytes = 0
        @errors     = []
      end

      def start_element(_name, _attrs = [])
        @starts += 1
      end

      def end_element(_name)
        @ends += 1
      end

      def characters(str)
        @char_bytes += str.bytesize
      end

      def error(msg)
        @errors << msg
      end
    end

    # Warm up JIT & Ruby heap on a small stream first so RSS delta reflects streaming memory only
    warm_io = SyntheticStreamIO.new("<root>", unit, 2000, "</root>")
    Nokogiri::XML::SAX::Parser.new(counter_class.new).parse_io(warm_io)

    GC.start
    rss_before = current_rss_kb

    count = 220_000 # ~21.12 MB
    stream_io = SyntheticStreamIO.new("<root>", unit, count, "</root>")
    handler = counter_class.new
    Nokogiri::XML::SAX::Parser.new(handler).parse_io(stream_io)

    rss_after = current_rss_kb

    assert_operator(stream_io.bytes_yielded, :>, 20 * 1024 * 1024, "Expected > 20 MB streamed")
    assert_operator(stream_io.chunks_yielded, :>, 1000, "Expected > 1000 bounded chunks")
    assert_empty(handler.errors)
    # 1 root + 3 elements (rec, name, val) per record
    assert_equal(1 + count * 3, handler.starts)
    assert_equal(1 + count * 3, handler.ends)
    # "alpha & beta" (12 bytes) + 37-byte val = 49 bytes per record
    assert_equal(count * 49, handler.char_bytes)

    if rss_before && rss_after
      peak_rss = [rss_after, stream_io.peak_rss_kb].max
      rss_delta_kb = peak_rss - rss_before
      assert_operator(
        rss_delta_kb, :<, 10 * 1024,
        "20 MB XML SAX stream peak RSS grew by #{rss_delta_kb} KB (expected O(1) << 20 MB)",
      )
    end
  end

  def test_html4_sax_parse_io_10mb_o1_memory_streaming
    # 96-byte HTML item x 110,000 = ~10.56 MB total HTML4 streamed without materializing full string
    unit = '<div class="row"><span>alpha &amp; beta</span><p>0123456789abcdef0123456789abcdef01234</p></div>'
    assert_equal(96, unit.bytesize)

    counter_class = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :starts, :ends, :char_bytes

      def initialize
        @starts     = 0
        @ends       = 0
        @char_bytes = 0
      end

      def start_element(_name, _attrs = [])
        @starts += 1
      end

      def end_element(_name)
        @ends += 1
      end

      def characters(str)
        @char_bytes += str.bytesize
      end
    end

    # Warm up JIT & Ruby heap first
    warm_io = SyntheticStreamIO.new("<html><body>", unit, 2000, "</body></html>")
    Nokogiri::HTML4::SAX::Parser.new(counter_class.new).parse_io(warm_io)

    GC.start
    rss_before = current_rss_kb

    count = 110_000 # ~10.56 MB
    stream_io = SyntheticStreamIO.new("<html><body>", unit, count, "</body></html>")
    handler = counter_class.new
    Nokogiri::HTML4::SAX::Parser.new(handler).parse_io(stream_io)

    rss_after = current_rss_kb

    assert_operator(stream_io.bytes_yielded, :>, 10 * 1024 * 1024, "Expected > 10 MB streamed")
    assert_operator(stream_io.chunks_yielded, :>, 500, "Expected > 500 bounded chunks")
    # html + body + 3 elements (div, span, p) per unit
    assert_equal(2 + count * 3, handler.starts)
    assert_equal(2 + count * 3, handler.ends)
    assert_equal(count * 49, handler.char_bytes)

    if rss_before && rss_after
      peak_rss = [rss_after, stream_io.peak_rss_kb].max
      rss_delta_kb = peak_rss - rss_before
      assert_operator(
        rss_delta_kb, :<, 8 * 1024,
        "10 MB HTML4 SAX stream peak RSS grew by #{rss_delta_kb} KB (expected O(1) << 10 MB)",
      )
    end
  end

  # --- 3. Torture Chunk-Boundary Parity (1, 3, 7, 64 bytes) ---

  def test_xml_sax_torture_chunk_boundaries_utf8_constructs_and_entities
    long_attr = "x" * 120 + " > &amp; " + "日本語😀" * 15 + " > end"
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <!DOCTYPE root [
        <!-- comment inside DTD -->
        <!ENTITY greet "Hello &amp; &#x1F600;">
        <!ATTLIST item kind CDATA "default-kind">
      ]>
      <?app-pi key="val" target="stream"?>
      <!-- leading comment with - hyphen and 😀 emoji -->
      <root xmlns="urn:default" xmlns:ns="urn:ns">
        <ns:item attr="#{long_attr}" single='a &lt; b &gt; c'>
          Text with emoji 😀🚀🎉, CJK 日本語中文한국어, accented café &amp; &#65; &#x42; &greet;
          Line1\r\nLine2\rLine3
        </ns:item>
        <box><![CDATA[raw <tag> &amp; ] ]] not-end ]]>after</box>
        <empty ns:flag="1"/>
        <日本語>漢字テキスト</日本語>
      </root>
    XML

    [false, true].each do |replace_entities|
      mem_col = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(mem_col).parse_memory(xml) do |ctx|
        ctx.replace_entities = replace_entities
      end
      assert_empty(mem_col.errors)

      [1, 3, 7, 64].each do |chunk_size|
        io_col = EventCollector.new
        Nokogiri::XML::SAX::Parser.new(io_col).parse_io(ChunkedIO.new(xml, chunk_size)) do |ctx|
          ctx.replace_entities = replace_entities
        end
        assert_empty(io_col.errors, "Unexpected errors at chunk_size=#{chunk_size}, replace_entities=#{replace_entities}")
        assert_equal(
          mem_col.normalized_events,
          io_col.normalized_events,
          "XML SAX parity mismatch at chunk_size=#{chunk_size}, replace_entities=#{replace_entities}",
        )
      end
    end
  end

  def test_xml_sax_torture_boms_utf16_iso8859_and_explicit_overrides
    utf8_core = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<root><t>café 😀 日本語</t></root>"
    utf16_core = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n<root><t>café 😀 日本語</t></root>"
    iso_core = "<?xml version='1.0' encoding='ISO-8859-1'?>\n<root><t>B\xF6hnhardt</t></root>".b
    broken_utf8_marked_iso = "<?xml version='1.0' encoding='ISO-8859-1'?>\n<root><t>B\xC3\xB6hnhardt</t></root>".b
    broken_iso_marked_utf8 = "<?xml version='1.0' encoding='UTF-8'?>\n<root><t>B\xF6hnhardt</t></root>".b

    cases = [
      ["utf8_bom", "\xEF\xBB\xBF".b + utf8_core.b, nil],
      ["utf16le_bom", "\xFF\xFE".b + utf16_core.encode(Encoding::UTF_16LE).b, nil],
      ["utf16be_bom", "\xFE\xFF".b + utf16_core.encode(Encoding::UTF_16BE).b, nil],
      ["utf16le_nobom", utf16_core.encode(Encoding::UTF_16LE).b, nil],
      ["utf16be_nobom", utf16_core.encode(Encoding::UTF_16BE).b, nil],
      ["iso8859_autodetect", iso_core, nil],
      ["explicit_utf8_over_iso", broken_utf8_marked_iso, "UTF-8"],
      ["explicit_iso_over_utf8", broken_iso_marked_utf8, "ISO-8859-1"],
    ]

    cases.each do |label, bytes, explicit_enc|
      mem_col = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(mem_col).parse_memory(bytes, explicit_enc)
      assert_empty(mem_col.errors, "Memory errors for #{label}: #{mem_col.errors.inspect}")

      [1, 3, 7, 64].each do |chunk_size|
        io_col = EventCollector.new
        Nokogiri::XML::SAX::Parser.new(io_col).parse_io(ChunkedIO.new(bytes, chunk_size), explicit_enc)
        assert_empty(io_col.errors, "IO errors for #{label} at chunk_size=#{chunk_size}: #{io_col.errors.inspect}")
        assert_equal(
          mem_col.normalized_events,
          io_col.normalized_events,
          "Encoding parity mismatch for #{label} at chunk_size=#{chunk_size}",
        )
      end
    end
  end

  def test_html4_sax_torture_chunk_boundaries_and_encodings
    long_attr = "val_" + ("a" * 120) + " &amp; 日本語😀"
    html = <<~HTML
      <!DOCTYPE html>
      <html>
        <head>
          <title>Title &amp; &#x1F600; 日本語</title>
          <style>body { color: red; }</style>
        </head>
        <body>
          <!-- comment with - dash & 😀 -->
          <div data-long="#{long_attr}" disabled unquoted=foo123>
            Hello 😀🚀 日本語 café &amp; &lt;tag&gt; &#65;
            Line1\r\nLine2\rLine3
          </div>
          <script>var a = 1 < 2; var s = "</notscript>";</script   >
          <?custom-pi data="1"?>
          <p>First<p>Second
        </body>
      </html>
    HTML

    mem_col = Html4EventCollector.new
    Nokogiri::HTML4::SAX::Parser.new(mem_col).parse_memory(html)

    [1, 3, 7, 64].each do |chunk_size|
      io_col = Html4EventCollector.new
      Nokogiri::HTML4::SAX::Parser.new(io_col).parse_io(ChunkedIO.new(html, chunk_size))
      assert_equal(
        mem_col.normalized_events,
        io_col.normalized_events,
        "HTML4 SAX parity mismatch at chunk_size=#{chunk_size}",
      )
    end

    # BOMs, <meta charset>, <meta http-equiv>, and explicit encoding overrides across 1/3/7/64-byte chunks
    utf8_html = "<html><body><p>café 😀 日本語</p></body></html>"
    meta_iso = "<html><head><meta charset=\"ISO-8859-1\"></head><body><p>B\xF6hnhardt</p></body></html>".b
    meta_http_equiv = "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=ISO-8859-1\"></head><body><p>B\xF6hnhardt</p></body></html>".b
    broken_utf8_marked_iso = "<html><meta charset=\"ISO-8859-1\"><body>B\xC3\xB6hnhardt</body></html>".b
    broken_iso_marked_utf8 = "<html><meta charset=\"UTF-8\"><body>B\xF6hnhardt</body></html>".b

    enc_cases = [
      ["html4_utf8_bom", "\xEF\xBB\xBF".b + utf8_html.b, nil],
      ["html4_utf16le_bom", "\xFF\xFE".b + utf8_html.encode(Encoding::UTF_16LE).b, nil],
      ["html4_utf16be_bom", "\xFE\xFF".b + utf8_html.encode(Encoding::UTF_16BE).b, nil],
      ["html4_meta_iso", meta_iso, nil],
      ["html4_meta_http_equiv", meta_http_equiv, nil],
      ["html4_explicit_utf8_over_iso", broken_utf8_marked_iso, "UTF-8"],
      ["html4_explicit_iso_over_utf8", broken_iso_marked_utf8, "ISO-8859-1"],
    ]

    enc_cases.each do |label, bytes, explicit_enc|
      mcol = Html4EventCollector.new
      Nokogiri::HTML4::SAX::Parser.new(mcol).parse_memory(bytes, explicit_enc)

      [1, 3, 7, 64].each do |chunk_size|
        icol = Html4EventCollector.new
        Nokogiri::HTML4::SAX::Parser.new(icol).parse_io(ChunkedIO.new(bytes, chunk_size), explicit_enc)
        assert_equal(
          mcol.normalized_events,
          icol.normalized_events,
          "HTML4 encoding parity mismatch for #{label} at chunk_size=#{chunk_size}",
        )
      end
    end

    # Special torture: split right inside <meta charset="ISO-8859-1"> with \xF6 in the SAME chunk as closing >
    two_chunk_io = Object.new
    parts = [
      "<html><head><meta charset=\"ISO-".b,
      "8859-1\"></head><body><p>B\xF6hnhardt</p></body></html>".b,
    ]
    two_chunk_io.define_singleton_method(:read) { |_len = nil| parts.shift }
    split_col = Html4EventCollector.new
    Nokogiri::HTML4::SAX::Parser.new(split_col).parse_io(two_chunk_io)
    assert_empty(split_col.errors)
    assert_includes(split_col.normalized_events, [:chars, "Böhnhardt"])

    # Truncated attribute value at EOF in HTML4 PushParser matches libxml2 (does not emit unclosed tag)
    trunc_col = Html4EventCollector.new
    push = Nokogiri::HTML4::SAX::PushParser.new(trunc_col)
    push << "<i"
    push << " s="
    push.finish
    assert_equal(
      [[:start_document], [:start, "html", []], [:start, "body", []], [:end, "body"], [:end, "html"], [:end_document]],
      trunc_col.normalized_events,
    )
  end

  # libxml2's htmlCharEncCheckAsciiCompatible ignores a <meta> naming an encoding that garbles ASCII.
  def test_html4_sax_ignores_meta_charset_that_is_not_ascii_compatible
    %w[UTF-16 UTF-16LE UTF-16BE UTF-32 UTF-32LE UTF-7].each do |label|
      html = "<meta charset=\"#{label}\"><p>hi</p>"
      assert_equal(label, Nokogiri::HTML4::EncodingReader.detect_encoding(html), label)

      parses = {
        parse_memory: ->(doc) { Nokogiri::HTML4::SAX::Parser.new(doc).parse_memory(html) },
        parse_io: ->(doc) { Nokogiri::HTML4::SAX::Parser.new(doc).parse_io(StringIO.new(html)) },
      }
      parses.each do |name, parse|
        doc = Class.new(Nokogiri::XML::SAX::Document) do
          def events = (@events ||= [])
          def start_element(tag, _attrs = []) = events << tag
          def characters(text) = events << text
        end.new
        parse.call(doc)
        assert_equal(["html", "head", "meta", "body", "p", "hi"], doc.events, "#{label} via #{name}")
      end
    end

    # ISO-2022-JP is not Encoding#ascii_compatible?, but it leaves ASCII intact, so it still applies.
    jp = "<meta charset=\"ISO-2022-JP\"><p>".b + "\u65E5\u672C".encode("ISO-2022-JP").b + "</p>".b
    doc = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :text

      def characters(text) = (@text = "#{@text}#{text}")
    end.new
    Nokogiri::HTML4::SAX::Parser.new(doc).parse_memory(jp)
    assert_equal("\u65E5\u672C", doc.text)
  end

  # libxml2's xmlDetectEncoding: HTML honours UTF-8/UTF-16 BOMs but does not guess UTF-16 from a bare "<".
  def test_html4_sax_does_not_guess_utf16_without_a_bom
    html = "<meta charset=\"ISO-8859-1\"><p>x</p>"
    %w[UTF-16LE UTF-16BE].each do |encoding|
      raw = html.encode(encoding).b
      with_bom = "\uFEFF#{html}".encode(encoding).b
      assert_nil(Nokogiri::HTML4::EncodingReader.detect_encoding(raw), encoding)
      assert_nil(Nokogiri::HTML4::EncodingReader.detect_encoding(with_bom), encoding)
      assert_nil(Nokogiri::HTML4::Document.parse(raw).encoding, encoding)

      { raw => ["html", "body"], with_bom => ["html", "head", "meta", "body", "p"] }.each do |bytes, expected|
        [:parse_memory, :parse_io].each do |entry|
          doc = Class.new(Nokogiri::XML::SAX::Document) do
            def tags = (@tags ||= [])
            def start_element(tag, _attrs = []) = tags << tag
          end.new
          Nokogiri::HTML4::SAX::Parser.new(doc).public_send(entry, entry == :parse_io ? StringIO.new(bytes) : bytes)
          assert_equal(expected, doc.tags, "#{encoding} via #{entry}")
        end
      end
    end
  end

  def test_xml_sax_line_and_column_numbers_parity_across_chunks
    xml = <<~XML
      <hello>

      world
      <inter>
          <net>
          </net>
      </inter>

      </hello>
    XML

    counter_cls = Class.new(Nokogiri::XML::SAX::Document) do
      attr_accessor :context
      attr_reader :positions

      def initialize
        @positions = []
      end

      def start_element(name, _attrs = [])
        @positions << [name, @context.line, @context.column]
      end
    end

    mem_h = counter_cls.new
    Nokogiri::XML::SAX::Parser.new(mem_h).parse_memory(xml) { |ctx| mem_h.context = ctx }

    [1, 3, 7, 64].each do |chunk_size|
      io_h = counter_cls.new
      Nokogiri::XML::SAX::Parser.new(io_h).parse_io(ChunkedIO.new(xml, chunk_size)) { |ctx| io_h.context = ctx }
      assert_equal(mem_h.positions, io_h.positions, "line/column mismatch at chunk_size=#{chunk_size}")
    end
  end

  def test_custom_io_arity0_and_stringio_subclass_override_and_empty_io
    # Arity-0 custom IO (both XML and HTML4)
    arity0_xml = Object.new
    arity0_xml.define_singleton_method(:read) { "<root><x>ok</x></root>" }
    xcol = EventCollector.new
    Nokogiri::XML::SAX::Parser.new(xcol).parse_io(arity0_xml)
    assert_empty(xcol.errors)
    assert_includes(xcol.normalized_events, [:chars, "ok"])

    arity0_html = Object.new
    arity0_html.define_singleton_method(:read) { "<html><body><p>ok</p></body></html>" }
    hcol = Html4EventCollector.new
    Nokogiri::HTML4::SAX::Parser.new(hcol).parse_io(arity0_html)
    assert_includes(hcol.normalized_events, [:chars, "ok"])

    # StringIO subclass overriding only #read must still invoke overridden #read
    overridden_calls = 0
    sub_cls = Class.new(StringIO) do
      define_method(:read) do |*args|
        overridden_calls += 1
        super(*args)
      end
    end
    scol = EventCollector.new
    Nokogiri::XML::SAX::Parser.new(scol).parse_io(sub_cls.new("<root><a/></root>"))
    assert_operator(overridden_calls, :>, 0, "Expected overridden StringIO#read to be called")
    assert_empty(scol.errors)

    # Empty IO handling
    empty_xml = EventCollector.new
    Nokogiri::XML::SAX::Parser.new(empty_xml).parse_io(StringIO.new(""))
    assert_equal([[:start_document], [:end_document]], empty_xml.events)
    assert(empty_xml.errors.any? { |e| e.include?("Document is empty") })

    empty_html = Html4EventCollector.new
    Nokogiri::HTML4::SAX::Parser.new(empty_html).parse_io(StringIO.new(""))
    assert_equal([[:start_document], [:end_document]], empty_html.events)
    assert_empty(empty_html.errors)
  end

  # --- 4. parse_file Streaming + 256 Depth Limit on Streamed XML ---

  def test_parse_file_streaming_xml_and_html4_and_external_entity_base_url
    Dir.mktmpdir do |dir|
      # External entity file relative to XML file path
      File.write(File.join(dir, "ext.txt"), "external-payload")
      xml_path = File.join(dir, "sample.xml")
      xml = <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE doc [<!ENTITY ext SYSTEM "ext.txt">]>
        <doc>
          #{"<item>café 😀 &amp; ok</item>\n" * 500}
          <ref>&ext;</ref>
        </doc>
      XML
      File.binwrite(xml_path, xml)

      mem_col = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(mem_col).parse_memory(xml) { |c| c.replace_entities = false }

      file_col = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(file_col).parse_file(xml_path) { |c| c.replace_entities = false }
      assert_empty(file_col.errors)
      assert_equal(mem_col.normalized_events, file_col.normalized_events)

      # With replace_entities = true, parse_file resolves local external entity relative to file's directory
      ent_col = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(ent_col).parse_file(xml_path) { |c| c.replace_entities = true }
      assert_empty(ent_col.errors)
      assert_includes(ent_col.normalized_events, [:chars, "external-payload"])

      # HTML4 parse_file streaming
      html_path = File.join(dir, "sample.html")
      html = "<html><head><meta charset=\"ISO-8859-1\"></head><body>" +
             ("<p>B\xF6hnhardt &amp; item</p>\n".b * 500) +
             "</body></html>".b
      File.binwrite(html_path, html)

      hmem = Html4EventCollector.new
      Nokogiri::HTML4::SAX::Parser.new(hmem).parse_memory(html)
      hfile = Html4EventCollector.new
      Nokogiri::HTML4::SAX::Parser.new(hfile).parse_file(html_path)
      assert_equal(hmem.normalized_events, hfile.normalized_events)

      # Empty XML & HTML4 files
      empty_path = File.join(dir, "empty.xml")
      File.binwrite(empty_path, "")
      ex = EventCollector.new
      Nokogiri::XML::SAX::Parser.new(ex).parse_file(empty_path)
      assert_equal([[:start_document], [:end_document]], ex.events)
      assert(ex.errors.any? { |e| e.include?("Document is empty") })

      eh = Html4EventCollector.new
      Nokogiri::HTML4::SAX::Parser.new(eh).parse_file(empty_path)
      assert_equal([[:start_document], [:end_document]], eh.events)

      # Missing file & directory errors preserved
      assert_raises(Errno::ENOENT) { Nokogiri::XML::SAX::Parser.new(EventCollector.new).parse_file(File.join(dir, "nope.xml")) }
      assert_raises(Errno::EISDIR) { Nokogiri::XML::SAX::Parser.new(EventCollector.new).parse_file(dir) }
      assert_raises(Errno::ENOENT) { Nokogiri::HTML4::SAX::Parser.new(Html4EventCollector.new).parse_file(File.join(dir, "nope.html")) }
      assert_raises(Errno::EISDIR) { Nokogiri::HTML4::SAX::Parser.new(Html4EventCollector.new).parse_file(dir) }
    end
  end

  def test_xml_sax_streaming_enforces_256_depth_cap_and_stops_early
    deep_xml = ("<a>" * 5000) + "x" + ("</a>" * 5000)

    sax_doc_cls = Class.new(Nokogiri::XML::SAX::Document) do
      attr_reader :starts, :errors, :ended

      def initialize
        @starts = 0
        @errors = []
        @ended  = false
      end

      def start_element(_name, _attrs = [])
        @starts += 1
      end

      def error(msg)
        @errors << msg
      end

      def end_document
        @ended = true
      end
    end

    # Streamed via 7-byte chunked IO: must hit 256 cap, stop early (far before reading all 35 KB), and call end_document
    io = ChunkedIO.new(deep_xml, 7)
    h1 = sax_doc_cls.new
    Nokogiri::XML::SAX::Parser.new(h1).parse_io(io)
    assert_equal(257, h1.starts)
    assert_equal(1, h1.errors.size)
    assert_includes(h1.errors.first, "Excessive depth in document:")
    assert(h1.ended, "end_document must fire after depth cap halts streaming")
    assert_operator(io.reads, :<, 200, "Streaming parser should stop reading once depth cap triggers (reads=#{io.reads})")

    # Streamed via parse_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "deep.xml")
      File.binwrite(path, deep_xml)
      h2 = sax_doc_cls.new
      Nokogiri::XML::SAX::Parser.new(h2).parse_file(path)
      assert_equal(257, h2.starts)
      assert_equal(1, h2.errors.size)
      assert_includes(h2.errors.first, "Excessive depth in document:")
      assert(h2.ended)
    end
  end
end
