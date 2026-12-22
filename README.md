# Pure-Ruby Nokogiri (鋸)

A clean-room, zero-C-extension, zero-runtime-dependency pure-Ruby port of [Nokogiri](https://github.com/sparklemotion/nokogiri), architected for Ruby's method-based **ZJIT** compiler.

## Highlights

- **100% Pure Ruby**: All native C extensions (`ext/nokogiri`), JRuby Java extensions (`ext/java`), `gumbo-parser`, `libxml2`/`libxslt` patches, `mini_portile2`, and `racc` dependencies are removed.
- **Coverage by subsystem**:
  - **XML 1.0**: DOM parser & serializer, intrusive doubly-linked `Node`/`Element`/`Text`/`Comment`/`CDATA`/`PI`/`EntityReference`, `DocumentFragment`, `NodeSet`, `ParseOptions`, `SaveOptions`, `XML::Builder`, `XML::SAX::Parser` / `PushParser`, `XML::Reader`, `XInclude`, and Exclusive/Inclusive `C14N`.
  - **HTML4**: Forgiving HTML4 DOM parser & serializer, `HTML4::SAX::Parser` / `PushParser`, `HTML4::Builder`, `ElementDescription`, named character entities.
  - **HTML5 (WHATWG)**: Pure-Ruby HTML5 tokenizer, tree builder (3,471/3,471 WHATWG `html5lib-tests` cases at native parity), fragment parsing, quirks mode, and HTML5 serializer (`Nokogiri::HTML5` / `Nokogiri::Gumbo`).
  - **Selectors & Queries**: Pure-Ruby CSS3 tokenizer/parser, direct DOM CSS matcher, `XPathVisitor`, and full W3C XPath 1.0 engine with custom Ruby handlers and `nokogiri-builtin:*` functions.
  - **Validation & Transforms**: Pure-Ruby W3C XSD (`XML::Schema`), RelaxNG (`XML::RelaxNG`), DTD validator (`XML::DTD#validate`), and W3C XSLT 1.0 + EXSLT processor (`Nokogiri::XSLT`).
  - **Compatibility & Ractor Safety**: `Nokogiri.uses_libxml? => true` (targeting `libxml2 2.15.4` / `libxslt 1.1.45` semantics while exposing `Nokogiri.pure_ruby? => true`), Ractor-safe constants and concurrent execution on Ruby 4.1+.

XML and HTML4 SAX `parse_io` and `parse_file` read incremental chunks and emit callbacks before EOF. Input buffering is O(1) in document size for bounded tokens, though a large unfinished token can require more memory. The pure suites cover 16-thread concurrent parsing and queries.

## Verification

- 6,794/6,795 runnable upstream tests (99.99%; one known native-only `ObjectSpace.memsize_of` assertion and 42 upstream skips). 189/189 local pure tests across 15 files (default and Ruby 3.2 `BinaryBuffer::Fallback`), plus 3/3 Ractor tests. 109 Ruby library files, 56,436 SLOC.
- Native parity: WHATWG `html5lib-tests` **3,714/3,714**, `libxml2` 2.15.4 + `xmlconf` **4,117/4,184** (98.40%), and `libxslt` 1.1.45 **461/462** (99.78%; no crashes or timeouts).
- 11/11 unmodified ecosystem suites with no pure regressions (9,570 runs), including Capybara 3.40.0 and Rails 8.1.4.1 ActiveSupport, ActionView and ActionText. The last 10,000-case differential fuzz run reported 0 high-priority divergences.
- Pure/native throughput geomeans across 26 workloads: **2.0554× ZJIT** (26/26 at least as fast), **1.8444× YJIT** (24/26), and **0.3061× interpreter** (3/26). All 22 uncapped ZJIT probes recorded zero steady-state exits. Cold startup and major GC are slower, even though the sampled retained DOMs use less RSS. The throughput run shared a loaded 32-logical-CPU host; these ratios are not an idle-host guarantee.

[GitHub Actions](https://github.com/paracycle/nokogiri/actions?query=branch%3Apure-ruby) checks Ruby 3.2 (interpreter), 3.3/3.4/4.0 (YJIT), and experimental Ruby HEAD (YJIT/ZJIT), plus gem packaging. CI excludes the native `test_memory_usage.rb` file; the full local sweep includes it to track the known failure.

## Running Tests

```bash
# Run the full Minitest suite (requires Ruby with --zjit or standard Ruby)
ruby --zjit -Ilib -Itest -e 'Dir.glob("test/**/test_*.rb").sort.each { |f| require File.expand_path(f) }'

# Run a specific test file
ruby --zjit -Ilib -Itest test/xml/test_node.rb

# Run upstream complexity/ReDoS benchmarks
ruby --zjit -Ilib -Itest test/css/bench_tokenizer.rb
ruby --zjit -Ilib -Itest test/html4/bench_document_encoding.rb
ruby --zjit -Ilib -Itest test/html4/bench_document_fragment.rb
ruby --zjit -Ilib -Itest test/xml/bench_document_fragment.rb
```

## Running Head-to-Head Benchmarks & Runtime Profiles (Pure-Ruby vs Native Nokogiri)

```bash
# Requires native `nokogiri` gem installed for baseline comparison
ruby scripts/run_benchmarks.rb --no-write
ruby scripts/run_runtime_profile.rb --no-write

# Official differential conformance suites (pass corpus paths via env vars or flags)
ruby scripts/run_html5lib_conformance.rb
ruby scripts/run_libxml2_conformance.rb
ruby scripts/run_libxslt_conformance.rb
```

## Building the Gem

```bash
gem build nokogiri.gemspec
```

## License

MIT — see [LICENSE.md](LICENSE.md).
