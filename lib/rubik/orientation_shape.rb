# frozen_string_literal: true

module Rubik
  # Single home for the deterministic vakanuvis orientation-message shape
  # (issue #340 generator, #1034/#1050 integrity guard). Both the generator
  # (Storage::Vakanuvis::Orientation) and the restoration escape exemption
  # (Rubik::Text::ConversationRows) read these markers and this predicate, so the
  # escaping exemption and injection detection cannot drift apart.
  module OrientationShape
    OPEN_TAG = "<vakanuvis_orientation>"
    CLOSE_TAG = "</vakanuvis_orientation>"
    TOPIC_HEADER = "Recorded topics ("
    DEPTH_HINT = "Ask `vakanuvis(action: 'recall', query: '<2-3 terms>')` for depth."

    # Anchors the generated structure in order while tolerating the topic-list
    # content between the header and the depth hint:
    #   <open>\nRecorded topics (N [of M]):\n<topic lines>\n<depth hint>\n<close>
    # Block-array content joins with "\n" (Text::ContentBlocks.text_of), which
    # can add an extra newline at a block boundary — hence \n+ between markers.
    # A row missing any structural marker (esp. the depth hint) or with markers
    # out of order is not generated. Markers are text and stay forgeable, so
    # this is only a secondary guard; the out-of-band Symbol flag below is the
    # primary trust signal.
    PATTERN = /\A#{Regexp.escape(OPEN_TAG)}\n+#{Regexp.escape(TOPIC_HEADER)}\d+(?: of \d+)?\):\n+.+?\n+#{Regexp.escape(DEPTH_HINT)}\n+#{Regexp.escape(CLOSE_TAG)}\s*\z/m

    AUTHENTICITY_FLAG = :rubik_orientation

    module_function

    def generated?(text)
      text.is_a?(String) && PATTERN.match?(text)
    end

    # Trust check: only rows this runtime builds carry the Symbol-keyed flag.
    # JSON-restored / model-authored rows are string-keyed and cannot forge a
    # Symbol even when their text copies every marker verbatim.
    def authentic?(row)
      row.is_a?(Hash) && row.key?(AUTHENTICITY_FLAG) && row[AUTHENTICITY_FLAG] == true
    end
  end
end
