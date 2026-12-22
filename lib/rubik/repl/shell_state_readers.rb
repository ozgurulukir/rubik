# frozen_string_literal: true

# Explicit readers for live Shell turn/UI state (issue #1094).
#
# Real REPL::Shell instances declare these readers themselves (or inherit
# them from ServiceCatalog.reader_names). Bare Lifecycle test doubles that
# extend Lifecycle without running Shell#initialize can include this module
# to expose the same state through named readers instead of forcing the
# production NoticeRouter to probe computed instance-variable names.
#
# The readers are intentionally live: they read the current ivar on every
# call so turn-local state swaps (output, active_loop, conversation_history)
# are visible immediately.
module Rubik
  module REPL
    module ShellStateReaders
      def running? = @running
      def replaying? = @replaying
      def autonomous_turn? = @autonomous_turn
      def active_loop = @active_loop
      def output = @output
      def terminal_guard = @terminal_guard
      def conversation_history = @conversation_history
      def config = @config
      def event_bus = @event_bus
      def runtime_manager = @runtime_manager

      def conversation_history=(history)
        @conversation_history = history
      end
    end
  end
end
