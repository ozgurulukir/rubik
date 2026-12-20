# frozen_string_literal: true

require_relative "../test_helper"

class TestWriteFilePathValidation < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    @manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @tool = Rubik::Tools::WriteFileTool.new(@manager)
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  # =====================
  #  Direct PathValidator unit tests
  # =====================

  def test_valid_simple_filename
    assert Rubik::Buffer::PathValidator.valid?("Gemfile")
    assert Rubik::Buffer::PathValidator.valid?("Dockerfile")
    assert Rubik::Buffer::PathValidator.valid?("LICENSE")
    assert Rubik::Buffer::PathValidator.valid?("README")
    assert Rubik::Buffer::PathValidator.valid?("Makefile")
    assert Rubik::Buffer::PathValidator.valid?("CHANGELOG")
    assert Rubik::Buffer::PathValidator.valid?("TODO")
    assert Rubik::Buffer::PathValidator.valid?("Vagrantfile")
    assert Rubik::Buffer::PathValidator.valid?("Procfile")
  end

  def test_valid_dotted_file
    assert Rubik::Buffer::PathValidator.valid?("lib/app.rb")
    assert Rubik::Buffer::PathValidator.valid?("src/main.go")
    assert Rubik::Buffer::PathValidator.valid?("README.md")
    assert Rubik::Buffer::PathValidator.valid?("log.2024")
    assert Rubik::Buffer::PathValidator.valid?("data.1")
    assert Rubik::Buffer::PathValidator.valid?(".ruby-version")
  end

  def test_valid_path_with_separator
    assert Rubik::Buffer::PathValidator.valid?("config/application.rb")
    assert Rubik::Buffer::PathValidator.valid?("a/b/c")
    assert Rubik::Buffer::PathValidator.valid?("a\\b\\c")
  end

  def test_rejects_nil_or_empty
    refute Rubik::Buffer::PathValidator.valid?(nil)
    refute Rubik::Buffer::PathValidator.valid?("")
    refute Rubik::Buffer::PathValidator.valid?("   ")
  end

  def test_rejects_invalid_chars
    refute Rubik::Buffer::PathValidator.valid?("*.rb")
    refute Rubik::Buffer::PathValidator.valid?("<file>.rb")
    refute Rubik::Buffer::PathValidator.valid?('file".rb')
    refute Rubik::Buffer::PathValidator.valid?("file|.rb")
  end

  def test_rejects_trailing_comma
    refute Rubik::Buffer::PathValidator.valid?("RubyAdapter.new,")
    refute Rubik::Buffer::PathValidator.valid?("0.75,")
    refute Rubik::Buffer::PathValidator.valid?("some_method,")
  end

  def test_rejects_leading_question_mark
    refute Rubik::Buffer::PathValidator.valid?("?error")
    refute Rubik::Buffer::PathValidator.valid?("?error,")
  end

  def test_validator_rejects_path_with_question_mark
    refute Rubik::Buffer::PathValidator.valid?("file?.rb")
  end

  def test_contained_relative_rejects_absolute_and_traversal_paths
    ["/etc/passwd", "../secret.rb", "lib/../../secret.rb", "C:\\Windows\\system.ini", "~/secret.rb", ".."].each do |path|
      refute Rubik::Buffer::PathValidator.contained_relative?(path), "#{path.inspect} must be shape-invalid"
    end
    assert Rubik::Buffer::PathValidator.contained_relative?("lib/app.rb")
    # The narrow garbage filter still accepts absolute paths for allowed roots.
    assert Rubik::Buffer::PathValidator.valid?("/tmp/allowed/root/file.rb")
  end

  # Shape validity never implies an authorization decision.
  def test_shape_gate_boundaries_do_not_authorize_paths
    ["../", "C:/tmp/x.rb", "C:\\tmp\\x.rb", "/tmp/allowed/root/file.rb"].each do |path|
      assert Rubik::Buffer::PathValidator.valid?(path), "#{path.inspect} is shape-valid by design"
    end

    refute Rubik::Buffer::PathValidator.valid?("..")
    refute Rubik::Buffer::PathValidator.valid?(".")
    refute Rubik::Buffer::PathValidator.contained_relative?("..")
    refute Rubik::Buffer::PathValidator.contained_relative?("../secret.rb")
    refute Rubik::Buffer::PathValidator.contained_relative?("C:/tmp/x.rb")
    assert Rubik::Buffer::PathValidator.contained_relative?("lib/app.rb")
  end

  def test_validator_rejects_null_byte
    refute Rubik::Buffer::PathValidator.valid?("file\0.rb")
  end

  def test_validator_rejects_rubik_virtual_uri_scheme
    # Both the raw URI and its filesystem-normalised rubik:/ form are virtual.
    ["rubik://storage/kilim/note/id", "RUBIK://storage/index", "rubik://goal/state",
     "rubik:/storage/kilim/note/id", "RUBIK:/storage/index", "rubik:",
     "C:rubik:/storage/x", " rubik://storage/x"].each do |uri|
      refute Rubik::Buffer::PathValidator.valid?(uri), "#{uri.inspect} is a virtual URI, not a path"
    end
  end

  # =====================
  #  Geçerli yollar
  # =====================

  def test_valid_ruby_file_path
    result = @tool.execute("path" => "lib/app.rb", "content" => "puts 1")
    assert_includes result, "Successfully wrote"
    assert_equal "puts 1", @manager.read("lib/app.rb")
  end

  def test_write_does_not_retry_failed_write_with_same_arguments
    spy = Class.new do
      attr_reader :calls

      def initialize
        @calls = 0
      end

      def write(_path, _content)
        @calls += 1
        raise ArgumentError, "boom"
      end
    end.new
    tool = Rubik::Tools::WriteFileTool.new(spy)

    assert_raises(ArgumentError) { tool.execute("path" => "lib/app.rb", "content" => "puts 1") }
    assert_equal 1, spy.calls, "a failed write must not be blindly retried with the same arguments"
  end

  def test_write_renders_io_error_when_buffer_baseline_hits_a_deleted_file
    # TOCTOU: the buffer checks File.file? then reads the baseline via
    # File.binread — a concurrently deleted file raises Errno::ENOENT inside
    # the write span. It must render as an io error, not escape as a crash.
    # (ArgumentError stays loud: the no-retry contract above pins it.)
    spy = Class.new do
      def write(_path, _content)
        raise Errno::ENOENT, "lib/app.rb"
      end
    end.new
    tool = Rubik::Tools::WriteFileTool.new(spy)

    res = tool.execute("path" => "lib/app.rb", "content" => "puts 1")
    assert_includes res.to_s, "FILE ACCESS ERROR"
    assert_includes res.to_s, "I could not write `lib/app.rb`"
    assert_includes res.to_s, "Errno::ENOENT"
  end

  def test_write_keeps_permission_denied_rendering_ahead_of_the_io_error_arm
    spy = Class.new do
      def write(_path, _content)
        raise Errno::EACCES, "lib/app.rb"
      end
    end.new
    tool = Rubik::Tools::WriteFileTool.new(spy)

    res = tool.execute("path" => "lib/app.rb", "content" => "puts 1")
    assert_includes res.to_s, "PERMISSION DENIED"
    refute_includes res.to_s, "FILE ACCESS ERROR", "EACCES must keep its dedicated rendering"
  end

  def test_valid_nested_path
    result = @tool.execute("path" => "src/main.go", "content" => "package main")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_special_filename_gemfile
    result = @tool.execute("path" => "Gemfile", "content" => 'source "https://rubygems.org"')
    assert_includes result, "Successfully wrote"
  end

  def test_valid_special_filename_dockerfile
    result = @tool.execute("path" => "Dockerfile", "content" => "FROM ruby:3.2")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_special_filename_license
    result = @tool.execute("path" => "LICENSE", "content" => "MIT License")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_special_filename_vagrantfile
    result = @tool.execute("path" => "Vagrantfile", "content" => "Vagrant.configure")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_markdown_file
    result = @tool.execute("path" => "README.md", "content" => "# Hello")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_config_file
    result = @tool.execute("path" => "config/application.rb", "content" => "module Config; end")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_numeric_versioned_file
    # data.1, log.2024 gibi dosyalar geçerli sayılmalıdır
    result = @tool.execute("path" => "log.2024", "content" => "log data")
    assert_includes result, "Successfully wrote"
  end

  def test_valid_dotfile
    result = @tool.execute("path" => ".ruby-version", "content" => "3.2")
    assert_includes result, "Successfully wrote"
  end

  # =====================
  #  Schema / Tool metadata
  # =====================

  def test_schema_includes_path_description
    schema = @tool.params_schema
    path_schema = schema.dig("properties", "path") || schema.dig(:properties, :path)
    refute_nil path_schema, "path property should exist in schema"
    desc = path_schema["description"] || path_schema[:description]
    assert desc&.include?("relative to the project root"),
           "path description should guide the LLM: #{desc.inspect}"
  end

  # =====================
  #  Geçersiz yollar (garbage)
  # =====================

  def test_rejects_ruby_code_fragment
    result = @tool.execute("path" => "RubyAdapter.new,", "content" => "x")
    assert_includes result, "Error"
    refute_includes result, "Successfully wrote"
    # Tampon temiz kalmalı
    refute @manager.dirty?
  end

  def test_rejects_numeric_fragment
    result = @tool.execute("path" => "0.75,", "content" => "x")
    assert_includes result, "Error"
    refute @manager.dirty?
  end

  def test_rejects_error_symbol_fragment
    result = @tool.execute("path" => "?error,", "content" => "x")
    assert_includes result, "Error"
    refute @manager.dirty?
  end

  def test_rejects_empty_path
    result = @tool.execute("path" => "", "content" => "x")
    assert_includes result, "Error"
  end

  def test_rejects_nil_path
    result = @tool.execute("path" => nil, "content" => "x")
    assert_includes result, "Error"
  end

  def test_rejects_comma_terminated_fragment
    result = @tool.execute("path" => "some_method,", "content" => "x")
    assert_includes result, "Error"
  end

  def test_rejects_path_with_question_mark
    result = @tool.execute("path" => "file?.rb", "content" => "x")
    assert_includes result, "Error"
  end

  def test_rejects_path_with_asterisk
    result = @tool.execute("path" => "*.rb", "content" => "x")
    assert_includes result, "Error"
  end

  def test_rejects_path_with_angle_bracket
    result = @tool.execute("path" => "<file>.rb", "content" => "x")
    assert_includes result, "Error"
  end

  def test_write_file_rejects_rubik_uri_without_polluting_worktree
    uri = "rubik://storage/kilim-87ea65af2fe5/note/d1-d2-verification-notes"
    result = @tool.execute("path" => uri, "content" => "# verifier notes")

    assert_includes result, "rubik:// virtual URI"
    assert_includes result, "`storage` tool"
    refute_includes result, "Successfully wrote"
    refute @manager.dirty?, "a virtual URI must never enter the buffer"

    @manager.apply!
    refute File.exist?(File.join(@temp_dir, "rubik:")), "apply! must not create a literal rubik: directory"
  end

  def test_write_file_rejects_normalised_rubik_path_too
    result = @tool.execute("path" => "rubik:/storage/kilim/note/id", "content" => "x")

    assert_includes result, "rubik:// virtual URI"
    refute @manager.dirty?
  end

  def test_write_file_rejects_prefixed_rubik_uri_forms
    ["rubik://storage/kilim/note/id", "./rubik://storage/kilim/note/id",
     "file://rubik://storage/kilim/note/id"].each do |path|
      result = @tool.execute("path" => path, "content" => "x")
      assert_includes result, "rubik:// virtual URI", "rejected spelling: #{path}"
      refute @manager.dirty?, "#{path} must never enter the buffer"
    end

    @manager.apply!
    refute File.exist?(File.join(@temp_dir, "rubik:")), "no literal rubik: directory"
    refute File.exist?(File.join(@temp_dir, "file:")), "no literal file: directory"
  end

  def test_write_file_error_does_not_echo_a_prefixed_uri_as_read_hint
    result = @tool.execute("path" => "file://rubik://storage/x", "content" => "x")

    assert_includes result, "bare rubik:// address"
    refute_includes result, "read_file(path: 'file://"
  end

  def test_replace_file_content_rejects_rubik_uri
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)
    result = tool.execute("path" => "rubik://storage/kilim/note/id",
                          "target_content" => "a", "replacement_content" => "b")

    assert_includes result, "rubik:// virtual URI"
    refute @manager.dirty?
  end

  # =====================
  #  apply! garbage atlama
  # =====================

  def test_apply_skips_garbage_paths
    # NOTE: Manager#write does NOT validate paths — it stores everything in the
    # buffer. Only Manager#apply! validates via PathValidator and skips garbage.
    # This is intentional: the buffer holds pending writes, and validation at
    # apply-time provides a safety net even if garbage was written earlier.
    @manager.write("lib/valid.rb", "content")
    @manager.write("garbage,", "should_not_write")

    applied = @manager.apply!
    assert_includes applied, "lib/valid.rb"
    refute_includes applied, "garbage,"
    refute File.exist?(File.join(@temp_dir, "garbage,"))
  end

  def test_buffer_write_rejects_rubik_uri_before_it_can_be_staged
    error = assert_raises(Rubik::Buffer::InvalidPathError) do
      @manager.write("rubik://storage/kilim/note/id", "payload")
    end
    assert_includes error.message, "rubik:// addresses are virtual"

    @manager.write("lib/valid.rb", "ok")
    @manager.apply!
    refute File.exist?(File.join(@temp_dir, "rubik:"))
  end

  def test_buffer_write_rejects_bare_and_prefixed_virtual_uris
    ["rubik:", "C:rubik:/storage/x", " rubik://storage/kilim/note/id"].each do |path|
      error = assert_raises(Rubik::Buffer::InvalidPathError) { @manager.write(path, "payload") }
      assert_includes error.message, "rubik:// addresses are virtual"
    end
    refute @manager.dirty?, "none of the virtual spellings may enter the buffer"
  end

  def test_apply_does_not_skip_valid_paths
    @manager.write("lib/app.rb", "puts 1")
    @manager.write("Gemfile", 'source "https://rubygems.org"')

    applied = @manager.apply!
    assert_includes applied, "lib/app.rb"
    assert_includes applied, "Gemfile"
    assert File.exist?(File.join(@temp_dir, "lib/app.rb"))
    assert File.exist?(File.join(@temp_dir, "Gemfile"))
  end

  def test_apply_emits_event_for_garbage_path
    events = []
    bus = Object.new
    bus.define_singleton_method(:emit) { |event, **payload| events << [event, payload] }
    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: bus)

    manager.write("valid.rb", "ok")
    manager.write("bad,,", "no")
    manager.apply!

    garbage_events = events.select { |item| item.first == :buffer_garbage_skipped }
    assert_equal 1, garbage_events.size
    assert_equal "bad,,", garbage_events.first[1][:path]
  end

  def test_apply_with_target_paths_skips_garbage
    @manager.write("lib/valid.rb", "content")
    @manager.write("garbage,", "should_not_write")

    # Sadece belirli bir path'i apply et
    applied = @manager.apply!(["lib/valid.rb"])
    assert_includes applied, "lib/valid.rb"
    refute File.exist?(File.join(@temp_dir, "garbage,"))
    # garbage hala dirty
    assert @manager.dirty?
  end

  # =====================
  #  Symlink containment (H3) + apply-time TOCTOU (H4)
  # =====================

  def test_write_blocks_symlink_escape_to_outside_root
    outside = Dir.mktmpdir
    begin
      link = File.join(@temp_dir, "escape")
      try_symlink(outside, link)

      error = assert_raises(Rubik::Buffer::InvalidPathError) { @manager.write("escape/evil.rb", "x") }
      assert_includes error.message, "Path traversal attempt blocked"
    ensure
      remove_temp_dir(outside)
    end
  end

  def test_write_allows_symlink_pointing_inside_root
    real = File.join(@temp_dir, "realdir")
    Dir.mkdir(real)
    link = File.join(@temp_dir, "link")
    try_symlink(real, link)

    @manager.write("link/file.rb", "ok")
    @manager.apply!

    assert File.exist?(File.join(real, "file.rb"))
  end

  def test_write_allows_new_file_whose_tail_does_not_exist
    @manager.write("brand/new/file.rb", "ok")
    @manager.apply!

    assert File.exist?(File.join(@temp_dir, "brand", "new", "file.rb"))
  end

  def test_apply_blocks_symlink_swap_after_buffer_write
    outside = Dir.mktmpdir
    begin
      sub = File.join(@temp_dir, "sub")
      Dir.mkdir(sub)
      @manager.write("sub/a.txt", "payload")

      # TOCTOU: swap the directory for a symlink pointing outside root
      # AFTER the write-time sanitize already approved the path.
      File.rename(sub, File.join(@temp_dir, "sub.real"))
      try_symlink(outside, sub)

      error = assert_raises(Rubik::Buffer::ApplyFailedError) { @manager.apply! }
      assert_equal :containment_blocked, error.kind
      assert_equal "sub/a.txt", error.failed
      assert_includes error.message, "apply time"
      refute File.exist?(File.join(outside, "a.txt")), "nothing may be written through the swap"
      assert @manager.dirty?("sub/a.txt"), "entry stays dirty for retry after remediation"
    ensure
      remove_temp_dir(outside)
    end
  end
end
