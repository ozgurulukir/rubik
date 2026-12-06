# frozen_string_literal: true

module Rubik
  module REPL
    module Commands
      # Session-scoped log of operator-approval requests filed by the agent
      # via !request-dir (issue #806). Filing NEVER grants access: the entry
      # is inert bookkeeping for the operator (surface: !requests), who then
      # decides with !allow-dir. Purely in-memory (one instance per Shell,
      # owned by Shell#pending_path_requests) — no persistence, no config or
      # buffer-manager mutation anywhere on this path.
      class PathRequestLog
        # Structured request: {path, scope, requested_by, at, status}.
        # `status` starts "pending" and stays there until an operator acts;
        # nothing on the agent path may transition it.
        Entry = Struct.new(:path, :scope, :requested_by, :at, :status, keyword_init: true)

        def initialize
          @entries = []
        end

        # Files one request and returns the entry. Purely additive; callers
        # must not mutate manager root sets or config around this call.
        def file!(path:, scope:, requested_by:, at:)
          entry = Entry.new(path: path, scope: scope, requested_by: requested_by,
                            at: at, status: "pending")
          @entries << entry
          entry
        end

        def entries
          @entries.dup
        end

        def pending
          @entries.select { |e| e.status == "pending" }
        end

        def empty?
          @entries.empty?
        end
      end
    end
  end
end
