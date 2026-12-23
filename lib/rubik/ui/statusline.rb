# frozen_string_literal: true

require_relative "../prompt/token_estimator"
require_relative "../storage/layout"

module Rubik
  module UI
    # Compact context strip printed above the prompt line before every read:
    # active model, estimated context-window usage, dirty buffer count and
    # sandbox state. Customizable via `ui.statusline_template` placeholders:
    #   {project} {branch} {model} {ctx} {dirty} {sandbox} {verbosity}
    module Statusline
      module_function

      def render(shell, theme)
        return nil unless Rubik::Storage::Layout.config_get(shell.config, "ui.statusline", true)

        template = Rubik::Storage::Layout.config_get(shell.config, "ui.statusline_template", default_template)
        # `!config set ui.statusline_template "{a} {b}"` can arrive parsed as
        # a YAML flow-mapping Hash; coerce any non-String back to the default.
        template = default_template unless template.is_a?(String)

        routed = current_route(shell)
        units_str = units_segment(shell)
        values = {
          "project" => Capability.strip_ansi(File.basename(shell.buffer_manager&.root_dir || Dir.pwd)),
          "branch" => Capability.strip_ansi((shell.detect_git_branch || "-").to_s),
          "model" => model_label(routed),
          "ctx" => context_usage(shell, routed),
          "dirty" => dirty_segment(shell, theme),
          "sandbox" => sandbox_segment(shell),
          "verbosity" => Rubik::Storage::Layout.config_get(shell.config, "ui.verbosity", "normal"),
          "units" => units_str
        }

        line = template.gsub(/\{(\w+)\}/) { values.fetch(::Regexp.last_match(1)) { "{#{::Regexp.last_match(1)}}" } }
        line += " · [#{units_str}]" if !template.include?("{units}") && active_units_count(shell).positive?
        theme.paint(line, :dim)
      end

      def default_template
        "{model} · ctx {ctx} · {dirty} · sandbox {sandbox}"
      end

      def current_route(shell)
        shell.router.route(task_type: :default)
      rescue StandardError => e
        # Edge-triggered warn: render runs before every prompt read, so an
        # unguarded warn would spam one line per redraw on a broken router.
        unless @route_failure_warned
          @route_failure_warned = true
          Rubik::Log.warn(:ui, "statusline route lookup failed (#{e.class}: #{e.message}); model shows '-'")
        end
        nil
      end

      # "provider/model" label shared with the banner.
      def model_label(routed)
        return "-" unless routed

        provider = routed[:spec].is_a?(Hash) ? (routed[:spec]["provider"] || routed[:spec][:provider]) : nil
        "#{provider || 'unknown'}/#{routed[:model]}"
      end

      # Estimated share of the context window consumed by the in-memory
      # dialogue history, e.g. "34%" (or "-" when the limit is unknown).
      def context_usage(shell, routed)
        limit = routed&.fetch(:context_limit, nil).to_i
        return "-" unless limit.positive?

        tokens = Rubik::Prompt::TokenEstimator.estimate_history(shell.conversation_history || [])
        pct = ((tokens.to_f / limit) * 100).round
        pct = 100 if pct > 100
        "#{pct}%"
      end

      def dirty_segment(shell, theme)
        count = shell.buffer_manager&.dirty? ? (shell.buffer_manager.dirty_files&.size || 0) : 0
        count.zero? ? "clean" : "#{count} #{theme.glyph(:dirty)}"
      end

      def sandbox_segment(shell)
        if Rubik::Storage::Layout.config_get(shell.config, "sandbox.enabled", false)
          net_str = Rubik::Storage::Layout.config_get(shell.config, "sandbox.allow_network", false) ? "network-open" : "isolated"
          "#{shell.sandbox_runner&.driver&.name || 'sandbox'}:#{net_str}"
        else
          "off"
        end
      end

      def active_units_count(shell)
        running, paused = active_units_breakdown(shell)
        running + paused
      end

      def active_units_breakdown(shell)
        if shell.respond_to?(:init) && shell.init
          # Kernel branch (translated unit states): Unit::PAUSED_STATES is
          # the single spelling. :active deliberately covers :waiting_input
          # here — the fallback branch's executing? below does not; the
          # planes disagree on that one state, on purpose.
          running = shell.init.units_by_state(:active).size
          paused = shell.init.units_by_state(*Rubik::Kernel::Unit::PAUSED_STATES).size
          [running, paused]
        elsif shell.respond_to?(:subagent_supervisor) && shell.subagent_supervisor
          insts = shell.subagent_supervisor.instances.values
          running = insts.count(&:executing?)
          paused = insts.count(&:parked?)
          [running, paused]
        else
          [0, 0]
        end
      rescue StandardError => e
        unless @units_failure_warned
          @units_failure_warned = true
          Rubik::Log.warn(:ui, "statusline unit-state lookup failed (#{e.class}: #{e.message}); showing 0 units")
        end
        [0, 0]
      end

      def units_segment(shell)
        running, paused = active_units_breakdown(shell)
        if running.positive? && paused.positive?
          "⚙️ #{running} running, ⏸️ #{paused} paused"
        elsif running.positive?
          "⚙️ #{running} units running"
        elsif paused.positive?
          "⏸️ #{paused} units paused"
        else
          "0 units"
        end
      end
    end
  end
end
