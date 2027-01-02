# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/reline_adapter"

# Issue #1374: the single boundary over Reline's public and private APIs.
# White-box assertions on third-party internals live here instead of in UI- or
# REPL-flow files; one test pins the installed Reline surface.
class TestRelineAdapter < Minitest::Test
  UNSET = Object.new.freeze

  def fake_impl(**singletons)
    Object.new.tap do |impl|
      singletons.each { |name, callable| impl.define_singleton_method(name, &callable) }
    end
  end

  def fake_gate(output_buf: UNSET, input_buf: UNSET, hsg: UNSET)
    Object.new.tap do |io|
      io.instance_variable_set(:@output_buf, output_buf) unless output_buf.equal?(UNSET)
      io.instance_variable_set(:@input_buf, input_buf) unless input_buf.equal?(UNSET)
      io.instance_variable_set(:@hsg, hsg) unless hsg.equal?(UNSET)
    end
  end

  def impl_with(editor: nil, gate: nil, history: nil)
    Module.new.tap do |mod|
      mod.define_singleton_method(:line_editor) { editor }
      mod.define_singleton_method(:encoding_system) { Encoding::UTF_8 }
      mod.const_set(:IOGate, gate) if gate
      mod.const_set(:HISTORY, history) if history
    end
  end

  def install_adapter(*, **)
    previous = Rubik::UI::InterruptHandler.console_adapter
    Rubik::UI::InterruptHandler.console_adapter = Rubik::REPL::RelineAdapter.new(*, **)
    yield
  ensure
    Rubik::UI::InterruptHandler.console_adapter = previous
  end

  # --- Composition-root registration (shell-less connect path) ---

  def test_register_if_unset_is_idempotent_and_never_clobbers_an_existing_adapter
    previous = Rubik::UI::InterruptHandler.console_adapter
    begin
      Rubik::UI::InterruptHandler.console_adapter = nil
      resets = 0
      le = fake_impl(reset_line: -> { resets += 1 })
      impl = impl_with(editor: le)
      adapter = Rubik::REPL::RelineAdapter.register_if_unset(impl)
      assert_instance_of Rubik::REPL::RelineAdapter, adapter
      assert_same adapter, Rubik::UI::InterruptHandler.console_adapter

      # Second call must not replace the registered adapter.
      assert_same adapter, Rubik::REPL::RelineAdapter.register_if_unset(Object.new)
      Rubik::UI::InterruptHandler.restore_console_after_interrupt
      assert_equal 1, resets

      # A shell-registered adapter wins even if the connect helper runs later.
      shell_adapter = Rubik::REPL::RelineAdapter.new(Object.new)
      Rubik::UI::InterruptHandler.console_adapter = shell_adapter
      assert_same shell_adapter, Rubik::REPL::RelineAdapter.register_if_unset(impl)
    ensure
      Rubik::UI::InterruptHandler.console_adapter = previous
    end
  end

  # --- Contract delegation ---

  def test_wrap_returns_existing_adapter_and_wraps_raw_impl
    adapter = Rubik::REPL::RelineAdapter.new(Object.new)
    assert_same adapter, Rubik::REPL::RelineAdapter.wrap(adapter)

    raw = Object.new
    wrapped = Rubik::REPL::RelineAdapter.wrap(raw)
    assert_instance_of Rubik::REPL::RelineAdapter, wrapped
    assert_same raw, wrapped.impl
  end

  def test_read_line_delegates_arguments_and_propagates_interrupt
    calls = []
    impl = fake_impl(readline: lambda { |prompt, add_history|
      calls << [prompt, add_history]
      "ok"
    })
    adapter = Rubik::REPL::RelineAdapter.new(impl)

    assert_equal "ok", adapter.read_line("rubik> ", false)
    assert_equal [["rubik> ", false]], calls

    interrupt_impl = fake_impl(readline: ->(*_args) { raise Rubik::REPL::WakeSignal })
    assert_raises(Rubik::REPL::WakeSignal) { Rubik::REPL::RelineAdapter.new(interrupt_impl).read_line("> ", false) }
  end

  def test_read_restored_line_supplies_confirmation_block
    observed = {}
    impl = fake_impl(readmultiline: lambda { |prompt, confirm, &block|
      observed[:args] = [prompt, confirm]
      observed[:confirm] = block.call("yes")
      "restored"
    })

    assert_equal "restored", Rubik::REPL::RelineAdapter.new(impl).read_restored_line("> ")
    assert_equal ["> ", false], observed[:args]
    assert_equal true, observed[:confirm]
  end

  def test_line_buffer_reports_unsupported_without_raising
    unsupported = Rubik::REPL::RelineAdapter.new(Object.new)
    refute unsupported.line_buffer_supported?
    assert_nil unsupported.line_buffer

    supported = Rubik::REPL::RelineAdapter.new(fake_impl(line_buffer: -> { "draft" }))
    assert supported.line_buffer_supported?
    assert_equal "draft", supported.line_buffer
  end

  def test_with_prefill_chains_and_restores_hook_even_on_error
    previous_calls = []
    inserted = []
    previous = -> { previous_calls << :previous }
    impl = fake_impl(
      pre_input_hook: -> { @hook },
      insert_text: ->(text) { inserted << text }
    )
    impl.define_singleton_method(:pre_input_hook=) { |hook| @hook = hook }
    impl.instance_variable_set(:@hook, previous)
    adapter = Rubik::REPL::RelineAdapter.new(impl)

    adapter.with_prefill("draft") { impl.pre_input_hook.call }
    assert_equal ["draft"], inserted
    assert_equal [:previous], previous_calls
    assert_same previous, impl.pre_input_hook

    assert_raises(RuntimeError) do
      adapter.with_prefill("draft2") { raise "cancelled" }
    end
    assert_same previous, impl.pre_input_hook
  end

  def test_with_prefill_restore_error_does_not_mask_in_flight_signal_or_error
    logged = []
    impl = fake_impl(
      pre_input_hook: -> {},
      insert_text: ->(_text) {}
    )
    broken_setter = ->(hook) { raise "hook restore failed" if hook.nil? }
    impl.define_singleton_method(:pre_input_hook=) { |hook| broken_setter.call(hook) }
    adapter = Rubik::REPL::RelineAdapter.new(impl)
    log_stub = ->(key, error) { logged << [key, error.message] }
    Rubik::REPL::ConsoleIoErrors.stub(:log_once, log_stub) do
      assert_raises(Rubik::REPL::WakeSignal) do
        adapter.with_prefill("draft") { raise Rubik::REPL::WakeSignal }
      end
      assert_raises(Interrupt) do
        adapter.with_prefill("draft") { raise Interrupt }
      end
      assert_raises(RuntimeError) do
        adapter.with_prefill("draft") { raise "block failed" }
      end
    end
    assert_equal [[:restored_prompt_dispose, "hook restore failed"]] * 3, logged
  end

  def test_read_line_propagates_plain_interrupt_untouched
    impl = fake_impl(readline: ->(*_args) { raise Interrupt })
    assert_raises(Interrupt) { Rubik::REPL::RelineAdapter.new(impl).read_line("> ", false) }
  end

  def test_redisplay_cleanly_clears_private_cache_and_redraws
    calls = []
    le = Object.new
    le.define_singleton_method(:clear_rendered_screen_cache) { calls << :clear_cache }
    impl = fake_impl(line_editor: -> { le }, redisplay: -> { calls << :redisplay })

    Rubik::REPL::RelineAdapter.new(impl).redisplay_cleanly
    assert_equal [:clear_cache, :redisplay], calls

    quiet = Rubik::REPL::RelineAdapter.new(Object.new)
    assert_nil quiet.redisplay
    assert_nil quiet.redisplay_cleanly
  end

  def test_pasting_duck_types_gate
    gate = Object.new
    gate.define_singleton_method(:in_pasting?) { true }
    assert_equal true, Rubik::REPL::RelineAdapter.new(impl_with(gate: gate)).pasting?

    gate.define_singleton_method(:in_pasting?) { false }
    assert_equal false, Rubik::REPL::RelineAdapter.new(impl_with(gate: gate)).pasting?

    refute Rubik::REPL::RelineAdapter.new(impl_with).pasting?
    refute Rubik::REPL::RelineAdapter.new(impl_with(gate: Object.new)).pasting?
    refute Rubik::REPL::RelineAdapter.new(Object.new).pasting?
  end

  def test_history_exposes_const_and_clears
    history = ["one", "two"]
    impl = impl_with(history: history)
    adapter = Rubik::REPL::RelineAdapter.new(impl)

    assert_same history, adapter.history
    adapter.clear_history
    assert_empty history
    assert_nil Rubik::REPL::RelineAdapter.new(Object.new).history
    assert_nil Rubik::REPL::RelineAdapter.new(Object.new).clear_history
  end

  # --- Interrupt restore (version-agnostic fallbacks + private buffers) ---

  def test_reset_after_interrupt_tries_encoding_kwarg_first
    calls = []
    le = fake_impl(reset: lambda { |prompt = "", encoding: nil|
      calls << [prompt, encoding]
    })
    adapter = Rubik::REPL::RelineAdapter.new(impl_with(editor: le))
    adapter.reset_after_interrupt

    assert_equal [["", Encoding::UTF_8]], calls
  end

  def test_reset_after_interrupt_falls_back_to_positional_string_then_no_args
    positional = []
    le = fake_impl(reset: lambda { |*args, **kwargs|
      raise ArgumentError, "unknown keyword" if kwargs.any?

      positional << args
    })
    Rubik::REPL::RelineAdapter.new(impl_with(editor: le)).reset_after_interrupt
    assert_equal [[""]], positional

    no_args = []
    le2 = fake_impl(reset: lambda { |*args, **kwargs|
      raise ArgumentError, "wrong arity" if kwargs.any? || args.any?

      no_args << :reset
    })
    Rubik::REPL::RelineAdapter.new(impl_with(editor: le2)).reset_after_interrupt
    assert_equal [:reset], no_args
  end

  def test_reset_after_interrupt_falls_back_to_reset_line
    calls = []
    le = fake_impl(reset_line: -> { calls << :reset_line })
    Rubik::REPL::RelineAdapter.new(impl_with(editor: le)).reset_after_interrupt
    assert_equal [:reset_line], calls
  end

  def test_reset_after_interrupt_survives_editor_errors_and_purges_gate_buffers
    le = fake_impl(reset: ->(*_args, **_kwargs) { raise StandardError, "editor crash" })
    gate = fake_gate(output_buf: [3, 13], input_buf: [65, 66], hsg: 55_296)
    adapter = Rubik::REPL::RelineAdapter.new(impl_with(editor: le, gate: gate))

    install_adapter(adapter.impl) do
      Rubik::UI::InterruptHandler.restore_console_after_interrupt
    end

    assert_empty gate.instance_variable_get(:@output_buf)
    assert_empty gate.instance_variable_get(:@input_buf)
    assert_nil gate.instance_variable_get(:@hsg)
  end

  def test_reset_after_interrupt_tolerates_non_array_buffers_and_missing_impl
    gate = fake_gate(output_buf: "not an array", input_buf: nil)
    adapter = Rubik::REPL::RelineAdapter.new(impl_with(gate: gate))
    assert_nil adapter.reset_after_interrupt
    assert_nil Rubik::REPL::RelineAdapter.new(nil).reset_after_interrupt
  end

  # --- Shell registration lifecycle ---

  def test_shell_dispose_clears_console_adapter_only_if_it_still_owns_it
    require "rubik/repl/shell"
    previous = Rubik::UI::InterruptHandler.console_adapter
    temp_dir = Dir.mktmpdir("rubik_adapter_shell")
    temp_home = Dir.mktmpdir("rubik_adapter_home")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    build_shell = lambda do
      Rubik::REPL::Shell.new(config: config, output: StringIO.new, input: StringIO.new,
                             reline: fake_impl(reset_line: -> {}), root_dir: temp_dir)
    end

    shell_a = build_shell.call
    adapter_a = shell_a.instance_variable_get(:@reline_adapter)
    assert_same adapter_a, Rubik::UI::InterruptHandler.console_adapter

    shell_b = build_shell.call
    adapter_b = shell_b.instance_variable_get(:@reline_adapter)
    refute_same adapter_a, adapter_b
    assert_same adapter_b, Rubik::UI::InterruptHandler.console_adapter, "last Shell adapter wins at init"

    shell_b.dispose
    assert_nil Rubik::UI::InterruptHandler.console_adapter
    shell_a.dispose
    assert_nil Rubik::UI::InterruptHandler.console_adapter
    assert_nil Rubik::UI::InterruptHandler.restore_console_after_interrupt
  ensure
    Rubik::UI::InterruptHandler.console_adapter = previous if defined?(previous)
    remove_temp_dir(temp_dir) if defined?(temp_dir) && temp_dir
    remove_temp_dir(temp_home) if defined?(temp_home) && temp_home
  end

  # --- Installed-Reline contract pin ---

  def test_contract_against_installed_reline
    adapter = Rubik::REPL::RelineAdapter.new(Reline)

    assert_equal true, adapter.line_buffer_supported?
    assert_kind_of Array, adapter.history
    assert_includes [true, false], adapter.pasting?
    adapter.redisplay_cleanly
    assert_nil adapter.reset_after_interrupt

    le = Reline.line_editor
    skip "Reline.line_editor is nil in this process" if le.nil?

    probes = []
    le.define_singleton_method(:reset) do |*args, **kwargs, &blk|
      super(*args, **kwargs, &blk)
      probes << nil
    rescue StandardError => e
      probes << "#{e.class}: #{e.message}"
      raise
    end
    begin
      adapter.reset_after_interrupt
      assert probes.any?, "real LineEditor#reset should have been invoked"
      assert probes.any?(&:nil?), "every LineEditor#reset probe raised: #{probes.compact.join(' | ')}"
    ensure
      begin
        le.singleton_class.remove_method(:reset)
      rescue StandardError
        nil
      end
    end
  end
end
