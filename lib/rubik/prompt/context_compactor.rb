# frozen_string_literal: true

require_relative "../llm/token_estimator"
require_relative "../text/conversation_rows"
require_relative "../llm/input_budget"
require_relative "../text/message_shapes"
require_relative "../text/content_blocks"
require_relative "../text/truncator"
require_relative "../text/full_text_pointer"

module Rubik
  module Prompt
    module ContextCompactor
      # Plan 61 D-12: single source of truth for the live conversation
      # window cap (TurnRecorder and Session::Manager both use it).
      DEFAULT_MAX_CONVERSATION_ENTRIES = 40

      DEFAULT_MAX_TOKENS_RATIO = 0.85
      DEFAULT_SAFETY_MARGIN_TOKENS = LLM::InputBudget::DEFAULT_SAFETY_MARGIN_TOKENS
      DEFAULT_MAX_OUTPUT_TOKENS = LLM::InputBudget::DEFAULT_MAX_OUTPUT_TOKENS
      DEFAULT_RESERVED_TOKENS = LLM::InputBudget::DEFAULT_RESERVED_TOKENS
      MIN_INPUT_CEILING = LLM::InputBudget::MIN_INPUT_CEILING

      module_function

      # Ceiling precedence is config > per-call > default; the hard context_limit is never configurable.
      # The MIN_INPUT_CEILING floor keeps the budget positive and may exceed a very small hard limit.
      def effective_input_ceiling(
        context_limit:, max_output_tokens: DEFAULT_MAX_OUTPUT_TOKENS,
        safety_margin: DEFAULT_SAFETY_MARGIN_TOKENS, reserved_tokens: DEFAULT_RESERVED_TOKENS
      )
        LLM::InputBudget.effective_input_ceiling(
          context_limit: context_limit,
          max_output_tokens: max_output_tokens,
          safety_margin: safety_margin,
          reserved_tokens: reserved_tokens
        )
      end

      # Explicit config values override per-call values, which override defaults.
      def resolve_budget_value(config, key, explicit, default)
        config[key] || config[key.to_sym] || explicit || default
      end
      private_class_method :resolve_budget_value

      def needs_compaction?(
        history, context_limit:, max_output_tokens: DEFAULT_MAX_OUTPUT_TOKENS,
        safety_margin: DEFAULT_SAFETY_MARGIN_TOKENS, max_tokens_ratio: DEFAULT_MAX_TOKENS_RATIO,
        config: {}, reserved_tokens: DEFAULT_RESERVED_TOKENS
      )
        return false if history.nil? || history.empty?

        ratio = resolve_budget_value(config, "max_tokens_ratio", max_tokens_ratio, DEFAULT_MAX_TOKENS_RATIO).to_f
        margin = resolve_budget_value(config, "safety_margin_tokens", safety_margin, DEFAULT_SAFETY_MARGIN_TOKENS).to_i
        max_out = resolve_budget_value(config, "max_output_tokens", max_output_tokens, DEFAULT_MAX_OUTPUT_TOKENS).to_i
        reserved = resolve_budget_value(config, "reserved_tokens", reserved_tokens, DEFAULT_RESERVED_TOKENS).to_i

        ceiling = effective_input_ceiling(
          context_limit: context_limit,
          max_output_tokens: max_out,
          safety_margin: margin,
          reserved_tokens: reserved
        )
        threshold = (ceiling * ratio).to_i
        total_tokens = LLM::TokenEstimator.estimate_history(history)
        total_tokens > threshold
      end

      # absorb: (goal-ledger planı D) duck-typed directive — nil (default)
      # iken tier atlanır ve davranış bit-bit aynıdır; verilirse dup
      # kopyaya #apply!(rows) uygulanır (prompt katmanı goal bilmez;
      # directive'i orchestrator/goal_ledger ailesi kurar).
      def compact_history(
        history, context_limit:, max_output_tokens: DEFAULT_MAX_OUTPUT_TOKENS,
        safety_margin: DEFAULT_SAFETY_MARGIN_TOKENS, max_tokens_ratio: DEFAULT_MAX_TOKENS_RATIO,
        config: {}, force: false, absorb: nil, reserved_tokens: DEFAULT_RESERVED_TOKENS, store: nil
      )
        return [] if history.nil? || history.empty?

        strategy = (config["compaction_strategy"] || config[:compaction_strategy] || "hybrid").to_s
        return history.map { |m| Text::ConversationRows.row?(m) ? m.dup : m } if strategy == "off"

        ratio = resolve_budget_value(config, "max_tokens_ratio", max_tokens_ratio, DEFAULT_MAX_TOKENS_RATIO).to_f
        tool_result_prune_chars = (config["tool_result_prune_chars"] || config[:tool_result_prune_chars] || 1500).to_i
        preserve_first_n = (config["preserve_first_n"] || config[:preserve_first_n] || 2).to_i
        preserve_last_n = (config["preserve_last_n"] || config[:preserve_last_n] || 6).to_i
        safety_margin = resolve_budget_value(config, "safety_margin_tokens", safety_margin, DEFAULT_SAFETY_MARGIN_TOKENS).to_i
        max_out = resolve_budget_value(config, "max_output_tokens", max_output_tokens, DEFAULT_MAX_OUTPUT_TOKENS).to_i
        reserved = resolve_budget_value(config, "reserved_tokens", reserved_tokens, DEFAULT_RESERVED_TOKENS).to_i

        ceiling = effective_input_ceiling(
          context_limit: context_limit,
          max_output_tokens: max_out,
          safety_margin: safety_margin,
          reserved_tokens: reserved
        )
        threshold = (ceiling * ratio).to_i

        # Return duplicate if under threshold and not forced
        if !force && LLM::TokenEstimator.estimate_history(history) <= threshold
          return history.map { |m| Text::ConversationRows.row?(m) ? m.dup : m }
        end

        compacted = history.map { |m| Text::ConversationRows.row?(m) ? m.dup : m }

        # Tier 0 (plan D): absorption — generic drop'lardan ÖNCE; absorb
        # tek başına eşiği karşıladıysa (force yoksa) generic tier'lar hiç
        # koşmaz (:72 erken-çıkış kalıbının aynası).
        if absorb
          absorb.apply!(compacted)
          return compacted if !force && LLM::TokenEstimator.estimate_history(compacted) <= threshold
        end

        # Strategy: prune_tool_results or hybrid (Phase 1: Pruning intermediate tool results)
        if ["hybrid", "prune_tool_results"].include?(strategy)
          compacted = prune_intermediate_tool_results(
            compacted,
            preserve_first_n: preserve_first_n,
            preserve_last_n: preserve_last_n,
            max_chars: tool_result_prune_chars,
            store: store
          )

          return compacted if strategy == "prune_tool_results" || (!force && LLM::TokenEstimator.estimate_history(compacted) <= threshold)
        end

        # Strategy: sliding_window or hybrid (Phase 2: Collapsing intermediate atomic units)
        if ["hybrid", "sliding_window"].include?(strategy)
          compacted = apply_sliding_window(
            compacted,
            threshold: threshold,
            preserve_first_n: preserve_first_n,
            preserve_last_n: preserve_last_n,
            force: force
          )
        end

        compacted
      end

      def prune_intermediate_tool_results(history, preserve_first_n:, preserve_last_n:, max_chars:, store: nil)
        return history if history.size <= preserve_first_n + preserve_last_n

        first_end_idx = preserve_first_n
        last_start_idx = [history.size - preserve_last_n, first_end_idx].max

        history.each_with_index do |msg, idx|
          next unless idx >= first_end_idx && idx < last_start_idx
          next unless Text::ConversationRows.row?(msg)

          role = Text::ConversationRows.role_of(msg)
          next unless ["tool", "tool_result"].include?(role)

          # A loaded skill body is the task's standing instruction payload
          # (progressive disclosure), not intermediate output — pruning it to
          # max_chars mid-task would silently amputate the agent's orders.
          # The sliding-window phase may still drop it under genuine token
          # emergency; the <skills> index lets the agent re-invoke `skill`.
          next if (msg[:tool_name] || msg["tool_name"]) == Rubik::Tools::SkillTool::NAME

          content_key = Text::ConversationRows.content_key_of(msg)
          raw = msg[content_key]
          # Issue #911: block-array content must never go through #to_s (that
          # turns it into a Ruby inspect string). This is a last-resort prune,
          # so a text projection is the honest degrade; non-text blocks are
          # dropped only when the row genuinely exceeds the budget. Size is
          # measured the way TokenEstimator measures it (inspect for arrays) so
          # a row carrying a large image/document payload is still reduced.
          content = Rubik::Text::ContentBlocks.text_of(raw)
          # A pointer-bearing row already links to the full, redacted copy
          # persisted by normalize. Re-truncating would append a second,
          # misleading pointer whose stored body is only the truncated window
          # (including the first pointer) and orphan the original note.
          next if Rubik::Text::FullTextPointer.marker?(content)
          next unless content_size(raw) > max_chars

          trunc = Rubik::Text::Truncator.truncate(content, max_chars: max_chars, strategy: :head_tail)
          pointer = Rubik::Text::FullTextPointer.attach(store: store, full_text: content, trunc: trunc, title: "compacted tool result")
          msg[content_key] = pointer ? "#{trunc[:text]}#{pointer}" : trunc[:text]
        end

        history
      end

      # Budget-facing size, matching TokenEstimator#estimate_text: arrays are
      # measured by their serialized form (so non-text payloads count), while
      # storage always uses the text projection.
      def content_size(value)
        value.is_a?(Array) ? value.inspect.length : value.to_s.length
      end

      def group_atomic_units(history)
        units = []
        i = 0
        while i < history.size
          msg = history[i]
          # Restored sessions can carry non-hash junk rows (issue #698).
          # Treat each as its own atomic unit instead of indexing it as a Hash.
          unless Text::ConversationRows.row?(msg)
            units << [msg]
            i += 1
            next
          end

          role = Text::ConversationRows.role_of(msg)
          tool_calls = Rubik::Text::MessageShapes.history_tool_calls(msg[:tool_calls] || msg["tool_calls"])

          if role == "assistant" && !tool_calls.empty?
            unit = [msg]
            j = i + 1
            while j < history.size
              next_msg = history[j]
              next_role = Text::ConversationRows.role_of(next_msg)
              break unless ["tool", "tool_result"].include?(next_role)

              unit << next_msg
              j += 1

            end
            units << unit
            i = j
          else
            units << [msg]
            i += 1
          end
        end
        units
      end

      # Hedef mesajı mı? <user_task> sarmalayıcısını yalnızca
      # ContextBuilder.format_user_task üretir — goal/plan döngülerinin görev
      # bildirgesi. Açılış+kapanış etiketi birlikte aranır: kullanıcı
      # mesajına alıntılanmış yalnızca açılış etiketi yapıştırmak mesajı
      # kalıcı olarak sabitleyip düşürülemez/devrilinemez hale getirirdi.
      # String/symbol anahtar farkı umursanmaz.
      def goal_message?(msg)
        return false unless Text::ConversationRows.row?(msg)

        role = Text::ConversationRows.role_of(msg)
        content = Rubik::Text::ContentBlocks.text_of(Text::ConversationRows.content_of(msg))
        role == "user" && content.include?("<user_task>") && content.include?("</user_task>")
      end

      # Σ satırı gramerinin tek evi: etiket adları hem render (XmlRender,
      # DriftNote) hem tanıma (ledger_message?/drift_message?) hem de pruner
      # enjeksiyon-kaçışı yüzeylerince tüketilir — önek yalnız burada doğar,
      # herkes aynı sabitten okur. Ayrı sabitler: `<goal_ledger ` ve
      # `<ledger_drift ` satırları farklı pin/pin-dışı kontratlara sahiptir.
      GOAL_LEDGER_TAG = "goal_ledger"
      LEDGER_DRIFT_TAG = "ledger_drift"

      # Yapılandırılmış goal ledger satırı mı? (goal-ledger planı A) —
      # goal_message? ile aynı alıntı-tek-etiket disiplini: açılış
      # `<goal_ledger ` + kapanış `</goal_ledger>` BİRLİKTE aranır; kullanıcı
      # mesajına yapıştırılan tek etiket mesajı pınleyemez. Role "user"
      # zorunludur (EmergencyCompactor hard tier user satırlarına dokunmaz).
      def ledger_message?(msg)
        return false unless Text::ConversationRows.row?(msg)

        role = Text::ConversationRows.role_of(msg)
        content = Rubik::Text::ContentBlocks.text_of(Text::ConversationRows.content_of(msg))
        role == "user" && content.start_with?("<#{GOAL_LEDGER_TAG} ") && content.include?("</#{GOAL_LEDGER_TAG}>")
      end

      # Drift yeniden-enjeksiyon taşıyıcısı (DriftNote) — ledger_message?
      # ile aynı alıntı-tek-etiket disiplini; etiket adı LEDGER_DRIFT_TAG.
      def drift_message?(msg)
        return false unless Text::ConversationRows.row?(msg)

        role = Text::ConversationRows.role_of(msg)
        content = Rubik::Text::ContentBlocks.text_of(Text::ConversationRows.content_of(msg))
        role == "user" && content.start_with?("<#{LEDGER_DRIFT_TAG} ") && content.include?("</#{LEDGER_DRIFT_TAG}>")
      end

      # İsim korunur (pruner rules.rb:39 çağrısı yük taşıyor): pin ailesi
      # artık hedef satırı VE güncel Σ satırını kapsar.
      def unit_pins_goal?(unit)
        unit.any? { |msg| goal_message?(msg) || ledger_message?(msg) }
      end

      def apply_sliding_window(history, threshold:, preserve_first_n:, preserve_last_n:, force: false) # rubocop:disable Lint/UnusedMethodArgument -- arayüz uyumluluğu için force korunuyor
        units = group_atomic_units(history)
        return history if units.size <= 2

        # Hedef sabitleme: <user_task> taşıyan birimler ARA birim olsa bile
        # asla düşürülemez ve trim edilemez — model hedefini koşu ortasında
        # kaybetmesin. Normal ve emergency yolların ikisi de compact_history
        # üzerinden buraya akar. Birden çok <user_task> (run yeniden girişi)
        # özgün sırasıyla sabitlenir.
        pinned = units.map { |unit| unit_pins_goal?(unit) }

        # Determine head units (covering at least preserve_first_n messages)
        head_units = []
        head_msg_count = 0
        head_idx = 0
        while head_idx < units.size && head_msg_count < preserve_first_n
          head_units << units[head_idx]
          head_msg_count += units[head_idx].size
          head_idx += 1
        end

        # Determine tail units (covering at least preserve_last_n messages)
        tail_units = []
        tail_msg_count = 0
        tail_idx = units.size - 1
        while tail_idx >= head_idx && tail_msg_count < preserve_last_n
          tail_units.unshift(units[tail_idx])
          tail_msg_count += units[tail_idx].size
          tail_idx -= 1
        end

        intermediate_indexes = (head_idx..tail_idx).to_a
        return history if intermediate_indexes.empty?

        # Sabitlenmiş birimler düşürülemeyeceğinden droppable kuyruğundan
        # çıkarılır; yalnızca kalanlar (en eskiden yeniye) düşürülür.
        droppable = intermediate_indexes.reject { |idx| pinned[idx] }
        return history if droppable.empty?

        dropped_indexes = []
        remaining = droppable.dup
        # Plan 61 D-9: drop first, THEN measure — the previous loop measured
        # the candidate before shifting, so it could drop one unit too many.
        # estimate_history is additive, so subtract each dropped unit instead
        # of re-estimating the whole window on every pass (issue #698).
        total_tokens = LLM::TokenEstimator.estimate_history(history) + LLM::TokenEstimator.estimate_message(summary_message(0))
        until remaining.empty?
          dropped = remaining.shift
          dropped_indexes << dropped
          total_tokens -= LLM::TokenEstimator.estimate_history(units[dropped])
          break if total_tokens <= threshold
        end

        result = assemble_window(units, dropped_indexes)

        # Unit dropping cannot shrink a single oversized user turn —
        # hard-trim the largest remaining plain messages if still over.
        # Sabitlenmiş aile (hedef <user_task> + Σ <goal_ledger>) bu katmandan muaftır.
        if LLM::TokenEstimator.estimate_history(result) > threshold
          pinned_indexes = result.each_index.select { |i| goal_message?(result[i]) || ledger_message?(result[i]) }
          result = trim_oversized_messages(result, threshold: threshold, pinned_indexes: pinned_indexes)
        end
        result
      end

      # Birimleri özgün sıralarında (düşürülenler hariç) birleştirir ve
      # <compacted_summary>'yi İLK düşürülen birimin konumuna yerleştirir.
      # Sabitleme yoksa ilk düşürme her zaman ilk ara birimdir → yerleşim,
      # eski "head + summary + rest" düzeniyle bire bir aynıdır.
      def assemble_window(units, dropped_indexes)
        first_drop = dropped_indexes.min
        result = []
        summary_slot = nil
        units.each_with_index do |unit, idx|
          summary_slot = result.size if idx == first_drop
          result.concat(unit) unless dropped_indexes.include?(idx)
        end
        dropped_msg_count = dropped_indexes.sum { |i| units[i].size }
        result.insert(summary_slot || result.size, summary_message(dropped_msg_count))
        result
      end

      # Plan 61 D-9: last-resort in-place shortening of the largest
      # user/assistant messages when structural dropping is not enough.
      # pinned_indexes (hedef <user_task> mesajları) bu katmandan muaftır.
      def trim_oversized_messages(history, threshold:, min_len: 2000, max_passes: 10, pinned_indexes: [])
        max_passes.times do
          break if LLM::TokenEstimator.estimate_history(history) <= threshold

          candidates = history.each_index.select { |i| Text::ConversationRows.row?(history[i]) && !pinned_indexes.include?(i) }
          eligible = candidates.select do |i|
            role = Text::ConversationRows.role_of(history[i])
            content_key = Text::ConversationRows.content_key_of(history[i])
            ["user", "assistant"].include?(role) && content_size(history[i][content_key]) > min_len
          end
          idx = eligible.max_by { |i| content_size(history[i][Text::ConversationRows.content_key_of(history[i])]) }
          break if idx.nil?

          content_key = Text::ConversationRows.content_key_of(history[idx])
          str = Rubik::Text::ContentBlocks.text_of(history[idx][content_key])
          history[idx][content_key] = if str.empty?
                                        ""
                                      else
                                        trunc = Rubik::Text::Truncator.truncate(str, max_chars: [str.length / 2, 1].max, max_lines: 10_000, strategy: :head_tail)
                                        trunc[:text]
                                      end
        end
        history
      end

      # Plan 61 D-12: token-aware rolling window for the long-lived REPL
      # conversation history. Drops the oldest entries until the estimate
      # fits the ceiling; max_entries is an absolute cap; the most recent
      # min_entries messages always survive. The window is guaranteed to
      # open with a user turn — strict providers (Anthropic) require it.
      def trim_history_to_budget(history, ceiling:, max_entries: nil, min_entries: 4)
        return history if history.nil? || history.empty?

        trimmed = history
        trimmed = trimmed.last(max_entries) if max_entries&.positive? && trimmed.size > max_entries

        limit = ceiling&.positive? ? ceiling : nil
        trimmed = trimmed.last(trimmed.size - 1) while limit && trimmed.size > min_entries && LLM::TokenEstimator.estimate_history(trimmed) > limit

        trimmed = trimmed.last(trimmed.size - 1) while trimmed.size > 1 && Text::ConversationRows.role_of(trimmed.first) != "user"
        trimmed
      end

      # Plan 61 D-9: role is "user" (not "system") — strict providers reject
      # or relocate mid-conversation system messages; the tag text is kept
      # stable for downstream recognition.
      def summary_message(dropped_count)
        {
          role: "user",
          content: "<compacted_summary count=\"#{dropped_count}\" " \
                   "message=\"#{dropped_count} intermediate conversation messages and tool execution steps were collapsed to stay within token limits.\" />"
        }
      end
    end
  end
end
