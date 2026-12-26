# frozen_string_literal: true

require_relative "../../llm/openai_compatible"
require_relative "../../llm/anthropic"
require_relative "../../ui/frame"

module Rubik
  module Connect
    class Wizard
      # Step 6 of Connect::Wizard: confirmation summary, provider spec
      # construction, atomic provider-first commit, role binding, and
      # success rendering.
      class Committer
        def initialize(config:, ui:, io:, scope:, refresh: nil, notes: [], note: nil, on_write_start: nil)
          @config = config
          @ui = ui
          @io = io
          @scope = scope
          @refresh = refresh
          @notes = notes
          @note = note
          @on_write_start = on_write_start
        end

        def confirm(plan)
          roles_desc = plan[:roles].empty? ? "—" : plan[:roles].join(", ")
          key_desc = if plan[:api_key_env]
                       "env: #{plan[:api_key_env]}"
                     elsif plan[:api_key].to_s.empty?
                       "none"
                     else
                       "stored via secret store"
                     end
          summary = [
            "#{@ui.paint('Provider', :bold)}       : #{plan[:id]} (#{plan[:type]})",
            "#{@ui.paint('Endpoint', :bold)}       : #{plan[:base_url]}"
          ]
          summary << "#{@ui.paint('Session header', :bold)} : #{plan[:session_header]}" if plan[:session_header]
          summary += [
            "#{@ui.paint('Model', :bold)}           : #{plan[:model][:name]} (#{compact_ctx(plan[:model][:context_limit])} ctx)",
            "#{@ui.paint('Roles', :bold)}           : #{roles_desc}",
            "#{@ui.paint('Key', :bold)}             : #{key_desc}",
            "#{@ui.paint('Scope', :bold)}           : #{scope_persist_label}"
          ]
          @io.puts Rubik::UI::Frame.draw(summary, theme: @ui.theme, width: 78,
                                                  title: @ui.paint("⚙ CONNECTION SUMMARY", :accent))
          @ui.yes?("Save?", default: true) == true
        end

        def commit(plan)
          @on_write_start&.call
          res = @config.set("providers.#{plan[:id]}", build_spec(plan), persist: @scope)
          unless res[:ok]
            @ui.puts @ui.paint("Could not save: #{res[:error]}", :error)
            return { ok: false, reason: :write_failed, error: res[:error], provider: plan[:id], notes: @notes }
          end

          role_failures = bind_roles(plan)
          @refresh&.call
          render_success(plan, res, role_failures)

          { ok: true, provider: plan[:id], model: plan[:model][:name], roles: plan[:roles],
            scope: @scope, notes: @notes }
        end

        def spec_endpoint(plan)
          if plan[:type] == "anthropic"
            # Issue #886: write the endpoint only when it differs from the
            # public default (the wizard never asks for one, so the base
            # is the preset/catalog api). A differing base is promoted to
            # the full Messages URL, which AnthropicProvider uses verbatim.
            base = plan[:base_url].to_s.strip.chomp("/")
            default_base = Rubik::LLM::AnthropicProvider::DEFAULT_ENDPOINT.delete_suffix("/v1/messages")
            return nil if base.empty? || base == default_base || base == Rubik::LLM::AnthropicProvider::DEFAULT_ENDPOINT
            return base if base.end_with?("/v1/messages")
            return "#{base}/messages" if base.end_with?("/v1")

            return "#{base}/v1/messages"
          end

          if plan[:type] == "openai_compatible"
            Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(plan[:base_url])
          else
            plan[:base_url]
          end
        end

        private

        # Same storage shape !provider add writes; openai_compatible endpoints
        # get the same normalization (the registry re-normalizes on build, the
        # probe stays on the raw base). Compacted: ollama carries no api_key.
        def build_spec(plan)
          # Issue #886: the catalog's per-model facts land as explicit
          # config (max_output_tokens; an explicit tool_call:false as
          # capabilities.tool_native:false) so they beat built-in profile
          # patterns deterministically. The dialect names the built-in
          # profile for providers that have one.
          model_entry = {
            "name" => plan[:model][:name],
            "context_limit" => plan[:model][:context_limit],
            "max_output_tokens" => plan[:model][:output_limit]
          }.compact
          {
            "type" => plan[:type],
            "endpoint" => spec_endpoint(plan),
            "api_key" => plan[:api_key].to_s.empty? ? nil : plan[:api_key],
            "api_key_env" => plan[:api_key_env],
            "session_header" => plan[:session_header],
            "dialect" => plan[:dialect],
            "capabilities" => ({ "tool_native" => false } if plan[:model][:tool_call] == false),
            "default_model" => plan[:model][:name],
            "models" => [model_entry]
          }.compact
        end

        # An interrupt between the provider write and a failed role write
        # leaves an inert-but-valid provider; the note carries the exact
        # repair command. Role writes are the only routing-affecting
        # mutations, so they run last.
        def bind_roles(plan)
          failures = []
          plan[:roles].each do |role|
            res = @config.set_model_spec(role, provider: plan[:id], name: plan[:model][:name],
                                               endpoint: plan[:base_url], persist: @scope)
            next if res[:ok]

            failures << role
            record_note("role write failed — complete it with `!model set #{role} #{plan[:id]}/#{plan[:model][:name]}`")
            # Attempt every role: stopping at the first failure makes
            # render_success report never-written roles as bound (#559).
          end
          failures
        end

        def render_success(plan, res, role_failures)
          bound = plan[:roles] - role_failures
          bound_desc = bound.empty? ? "—" : bound.join(", ")
          @io.puts @ui.paint("✔ #{plan[:id]}/#{plan[:model][:name]} connected · roles: #{bound_desc} " \
                             "[#{scope_persist_label}]", :success)

          info = res[:secret]
          if info
            if info[:stored]
              @io.puts "  API key stored via #{info[:backend]} secret store; the config file holds only a reference."
            elsif info[:warning]
              @io.puts "  Warning: #{info[:warning]}"
            end
          end
          @notes.each { |n| @io.puts "  Note: #{n}" }
        end

        def scope_persist_label
          @scope == :project ? "Project level (.rubik/config.yml)" : "System level (~/.rubik/config.yml)"
        end

        def compact_ctx(limit)
          return "?" if limit.nil?

          "#{(limit.to_f / 1000).round}k"
        end

        def record_note(text)
          if @note
            @note.call(text)
          else
            @notes << text
          end
        end
      end
    end
  end
end
