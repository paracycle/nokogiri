# Pure-Ruby Nokogiri (鋸)

A clean-room, zero-C-extension, zero-runtime-dependency pure-Ruby port of [Nokogiri](https://github.com/sparklemotion/nokogiri), architected for Ruby's method-based **ZJIT** compiler.

## Highlights

- **100% Pure Ruby**: All native C extensions (`ext/nokogiri`), JRuby Java extensions (`ext/java`), `gumbo-parser`, `libxml2`/`libxslt` patches, `mini_portile2`, and `racc` dependencies are removed.
- **Full Subsystem Parity**:
  - **XML 1.0**: DOM parser & serializer, intrusive doubly-linked `Node`/`Element`/`Text`/`Comment`/`CDATA`/`PI`/`EntityReference`, `DocumentFragment`, `NodeSet`, `ParseOptions`, `SaveOptions`, `XML::Builder`, `XML::SAX::Parser` / `PushParser`, `XML::Reader`, `XInclude`, and Exclusive/Inclusive `C14N`.
  - **HTML4**: Forgiving HTML4 DOM parser & serializer, `HTML4::SAX::Parser` / `PushParser`, `HTML4::Builder`, `ElementDescription`, named character entities.
  - **HTML5 (WHATWG)**: Pure-Ruby HTML5 tokenizer, tree builder (3,851/3,851 official W3C `html5lib-tests`), fragment parsing, quirks mode, and HTML5 serializer (`Nokogiri::HTML5` / `Nokogiri::Gumbo`).
  - **Selectors & Queries**: Pure-Ruby CSS3 tokenizer/parser, direct DOM CSS matcher, `XPathVisitor`, and full W3C XPath 1.0 engine with custom Ruby handlers and `nokogiri-builtin:*` functions.
  - **Validation & Transforms**: Pure-Ruby W3C XSD (`XML::Schema`), RelaxNG (`XML::RelaxNG`), DTD validator (`XML::DTD#validate`), and W3C XSLT 1.0 + EXSLT processor (`Nokogiri::XSLT`).
  - **Compatibility & Ractor Safety**: `Nokogiri.uses_libxml? => true` (targeting `libxml2 2.15.4` / `libxslt 1.1.45` semantics while exposing `Nokogiri.pure_ruby? => true`), Ractor-safe constants and concurrent execution on Ruby 4.1+.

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
