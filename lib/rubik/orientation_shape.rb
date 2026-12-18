# frozen_string_literal: true

module Rubik
  # Single home for the deterministic vakanuvis orientation-message shape
  # (issue #340 generator, #1034/#1050 integrity guard). Both the generator
  # (Storage::Vakanuvis::Orientation) and the restoration escape exemption
  # (Prompt::ConversationRows) read these markers and this predicate, so the
  # escaping exemption and injection detection cannot drift apart.
  module OrientationShape
    OPEN_TAG = "<vakanuvis_orientation>"
    CLOSE_TAG = "</vakanuvis_orientation>"
    TOPIC_HEADER = "Recorded topics ("
    DEPTH_HINT = "Ask `vakanuvis(action: 'recall', query: '<2-3 terms>')` for depth."

    # Anchors the generated structure in order while tolerating the topic-list
    # content between the header and the depth hint:
    #   <open>\nRecorded topics (N [of M]):\n<topic lines>\n<depth hint>\n<close>
    # Block-array content joins with "\n" (LLM::ContentBlocks.text_of), which
    # can add an extra newline at a block boundary — hence \n+ between markers.
    # A row missing any structural marker (esp. the depth hint) or with markers
    # out of order is not genuine. The markers are text, so a row that copies
    # all of them remains forgeable; a non-content authenticity signal is out
    # of scope here.
    PATTERN = /\A#{Regexp.escape(OPEN_TAG)}\n+#{Regexp.escape(TOPIC_HEADER)}\d+(?: of \d+)?\):\n+.+?\n+#{Regexp.escape(DEPTH_HINT)}\n+#{Regexp.escape(CLOSE_TAG)}\s*\z/m

    module_function

    def generated?(text)
      text.is_a?(String) && PATTERN.match?(text)
    end
  end
end
