# frozen_string_literal: true

require_relative "../test_helper"

class TestDiagnosticsParser < Minitest::Test
  def test_parse_ruby_syntax_error
    stderr = "lib/foo.rb:12: syntax error, unexpected end-of-input"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :ruby)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "lib/foo.rb", e.file
    assert_equal 12, e.line
    assert_equal :syntax, e.category
  end

  def test_parse_ruby_syntax_error_with_windows_drive_path
    stderr = "C:/src/foo.rb:12: syntax error, unexpected end-of-input"

    entries = Rubik::Diagnostics::Parser.parse(stderr, :ruby)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "C:/src/foo.rb", e.file, "the drive qualifier must stay in the file path"
    assert_equal 12, e.line
    assert_equal :syntax, e.category
    assert_includes e.message, "unexpected end-of-input"
  end

  def test_parse_ruby_syntax_error_with_non_ascii_path
    stderr = "café/src/foo.rb:12: syntax error, unexpected end-of-input"

    entries = Rubik::Diagnostics::Parser.parse(stderr, :ruby)

    assert_equal 1, entries.size
    assert_equal "café/src/foo.rb", entries.first.file
    assert_equal 12, entries.first.line
    assert_equal :syntax, entries.first.category
  end

  def test_parse_ruby_syntax_error_survives_repeated_location_fragments
    line = "a#{':9: syntax error, unexpected ' * 5_000}end-of-input"

    entries = Rubik::Diagnostics::Parser.parse(line, :ruby)

    assert_equal 1, entries.size
    assert_equal "a", entries.first.file
    assert_equal 9, entries.first.line
    assert_includes entries.first.message, "end-of-input"
  end

  def test_parse_go_undefined_error
    stderr = "main.go:10:5: undefined: my_var"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :go)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "main.go", e.file
    assert_equal 10, e.line
    assert_equal 5, e.col
    assert_equal :undefined_ref, e.category
  end

  def test_parse_go_filename_containing_colons
    stderr = "weird:name:file.go:10:5: undefined: my_var"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :go)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "weird:name:file.go", e.file
    assert_equal 10, e.line
    assert_equal 5, e.col
    assert_equal :undefined_ref, e.category
  end

  def test_parse_go_ignores_location_inside_message
    stderr = "foo.go:10:5: error: see bar.go:20:3: details"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :go)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "foo.go", e.file
    assert_equal 10, e.line
    assert_equal 5, e.col
  end

  def test_parse_go_windows_drive_path
    stderr = "C:\\src\\main.go:10:5: undefined: my_var"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :go)

    assert_equal 1, entries.size
    assert_equal "C:\\src\\main.go", entries.first.file
    assert_equal 10, entries.first.line
  end

  def test_parse_rust_error
    stderr = "error[E0382]: use of moved value: `x` \n  --> src/main.rs:15:9"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :rust)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "src/main.rs", e.file
    assert_equal 15, e.line
    assert_equal 9, e.col
    assert_equal "E0382", e.code
    assert_equal :type, e.category
  end

  def test_parse_rust_header_only_errors_are_kept_and_merged_with_later_location
    stderr = "error: could not compile `x`\nerror[E0308]: mismatched types\n  --> src/main.rs:7:12\n"

    entries = Rubik::Diagnostics::Parser.parse(stderr, :rust)

    assert_equal 2, entries.size, "neither the summary header nor the coded error may be lost"
    summary, coded = entries
    assert_nil summary.file, "a header with no location stays location-less"
    assert_equal "could not compile `x`", summary.message
    assert_equal :error, summary.severity
    assert_equal :type, summary.category
    assert_equal "src/main.rs", coded.file, "the following location line must merge into the coded error"
    assert_equal 7, coded.line
    assert_equal 12, coded.col
    assert_equal "E0308", coded.code
    assert_equal "mismatched types", coded.message
  end

  def test_parse_rust_survives_repetition_flood_in_location_line
    flood = "-->!" * 5_000
    stderr = "error[E0382]: boom\n#{flood}\n  --> src/main.rs:15:9"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :rust)

    assert_equal 1, entries.size
    assert_equal "src/main.rs", entries.first.file
  end

  def test_parse_rust_many_header_location_pairs
    count = 5_000
    stderr = (1..count).map { |i| "error[E000#{i}]: boom\n  --> src/mod#{i}.rs:#{i}:1\n" }.join

    entries = Rubik::Diagnostics::Parser.parse(stderr, :rust)

    assert_equal count, entries.size
    assert_equal "src/mod#{count}.rs", entries.last.file
    assert_equal count, entries.last.line
  end

  def test_parse_ts_js_survives_digit_flood_in_error_line
    line = "a!:9:9 error #{'99' * 2_500}"
    entries = Rubik::Diagnostics::Parser.parse(line, :ts)

    assert_equal 1, entries.size
    assert_equal "a!", entries.first.file
  end

  def test_parse_cpp_error
    stderr = "main.cpp:10:5: error: use of undeclared identifier 'my_var'"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :cpp)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "main.cpp", e.file
    assert_equal 10, e.line
    assert_equal 5, e.col
    assert_equal :undefined_ref, e.category
  end

  def test_parse_python_traceback
    stderr = "Traceback (most recent call last):\n  File \"app.py\", line 12, in <module>\n    print(x)\nNameError: name 'x' is not defined"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :python)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "app.py", e.file
    assert_equal 12, e.line
    assert_equal "NameError: name 'x' is not defined", e.message
    assert_equal :type, e.category
  end

  def test_parse_python_indentation_error
    stderr = "  File \"app.py\", line 4\n    return x\nIndentationError: unexpected indent"
    entries = Rubik::Diagnostics::Parser.parse(stderr, :python)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "app.py", e.file
    assert_equal 4, e.line
    assert_equal "IndentationError: unexpected indent", e.message
    assert_equal :syntax, e.category
  end

  def test_parse_ts_js_tsc_error
    stderr = "src/app.ts(12,5): error TS2304: Cannot find name 'foo'."
    entries = Rubik::Diagnostics::Parser.parse(stderr, :typescript)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "src/app.ts", e.file
    assert_equal 12, e.line
    assert_equal 5, e.col
    assert_equal "TS2304", e.code
    assert_equal "Cannot find name 'foo'.", e.message
    assert_equal :syntax, e.category
  end

  def test_parse_ts_js_tsc_error_windows_path
    stderr = "C:\\src\\app.ts(12,5): error TS2304: Cannot find name 'foo'."
    entries = Rubik::Diagnostics::Parser.parse(stderr, :typescript)

    assert_equal 1, entries.size
    e = entries.first
    assert_equal "C:\\src\\app.ts", e.file
    assert_equal 12, e.line
    assert_equal 5, e.col
    assert_equal "TS2304", e.code
    assert_equal "Cannot find name 'foo'.", e.message
    assert_equal :syntax, e.category
  end

  def test_resilience_to_garbage_input
    garbage = "Random build failure system crash without file references\n"
    entries = Rubik::Diagnostics::Parser.parse(garbage, :c)

    refute_empty entries
    assert_equal :unknown, entries.first.category
  end
end
