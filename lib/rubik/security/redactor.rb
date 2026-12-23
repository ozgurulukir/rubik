# frozen_string_literal: true

module Rubik
  module Security
    module Redactor
      MASK_STRING = "***MASKED***"

      # Header and shell credential shapes that are not NAME=VALUE
      # assignments: `Authorization: Basic <base64>` (plus the Token, APIKey
      # and OAuth schemes), Digest challenge lines, cookie headers carrying a
      # session/token/auth cookie, Slack tokens and password flags on
      # mysql/sshpass (issues #673, #743).
      BASIC_AUTH_PATTERN = %r{\bAuthorization:\s*(?:Basic|Bearer|Token|APIKey|OAuth)\s+[A-Za-z0-9+/=._~-]{4,}}i
      DIGEST_AUTH_PATTERN = /\bAuthorization:\s*Digest\s+[^\n]+/i
      # Cookie headers are matched whole (pair-by-pair, name/value character
      # classes are mutually exclusive so the scan stays linear); whether a
      # header masks is decided per cookie NAME by
      # #credential_cookie_header? (issue #743).
      COOKIE_HEADER_PATTERN = /\b(Cookie:\s*)([^\s,;=]+=[^\s,;]+(?:[;,]\s*[^\s,;=]+=[^\s,;]+)*)/i
      SLACK_TOKEN_PATTERN = /\bxox[baprs]-[A-Za-z0-9-]{10,}/
      JWT_PATTERN = /\beyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/
      PRIVATE_KEY_PATTERN = /-----BEGIN [A-Za-z0-9_ -]{1,40}PRIVATE KEY-----(?:[\s\S]*?-----END [A-Za-z0-9_ -]{1,40}PRIVATE KEY-----|[\s\S]*\z)/
      # The scheme class is BOUNDED ({0,20}) so the greedy scan cannot
      # backtrack polynomially on a long run without "://" (CodeQL
      # rb/polynomial-redos); the username may be EMPTY (`redis://:pw@host`,
      # issue #743). The password class excludes only whitespace and URL
      # delimiters (/?#) so passwords containing `@` (`user:p@ss@host`) mask
      # up to the final `@` before the host (issue #1130).
      URL_PATTERN = %r{(\b[a-z][a-z0-9+.-]{0,20}://[^\s/@:]*:)([^\s/?#]+)@}i
      MYSQL_PASSWORD_PATTERN = /\bmysql\b[^\n]{0,200}?\s-p[^\s]+/i
      SSHPASS_PASSWORD_PATTERN = /\bsshpass\b\s+-p\s*[^\s]+/i

      PATTERNS = [
        /sk-ant-[a-zA-Z0-9_-]{20,}/,
        /sk-[a-zA-Z0-9_-]{20,}/,
        /AKIA[0-9A-Z]{16}/,
        /ghp_[a-zA-Z0-9]{36}/,
        /github_pat_[a-zA-Z0-9_]{22,}/,
        /AIzaSy[a-zA-Z0-9_-]{33}/,
        /\bglpat-[A-Za-z0-9_-]{10,}/,
        /\bhf_[A-Za-z0-9]{20,}/,
        /\bnpm_[A-Za-z0-9]{20,}/,
        /\bya29\.[A-Za-z0-9_-]{10,}/,
        %r{\bhooks\.slack\.com/services/[-A-Za-z0-9+/]{10,}},
        /\bbearer\s+[a-zA-Z0-9_\-.]{20,}/i,
        PRIVATE_KEY_PATTERN,
        JWT_PATTERN,
        URL_PATTERN,
        BASIC_AUTH_PATTERN,
        DIGEST_AUTH_PATTERN,
        SLACK_TOKEN_PATTERN,
        MYSQL_PASSWORD_PATTERN,
        SSHPASS_PASSWORD_PATTERN
      ].freeze

      # Generic NAME <sep> VALUE assignment. The name is normalized (camelCase
      # boundaries -> snake_case, downcase) and classified by #secret_key? at
      # match time, so `password=...`, `OPENAI_API_KEY=...`, `apiKey=...` and the
      # `--key=...` flag form all share ONE rule. The optional `--` prefix is
      # what makes provider CLI flags land here (issue #542).
      # Quotes around the name AND the value are captured and re-emitted by the
      # replacement (#masked_value), so a redacted JSON line still parses
      # (issue #743) without changing the CLI/env forms.
      ASSIGNMENT_KEY_REGEX = /(--)?(["']?)\b([A-Za-z][A-Za-z0-9_-]*)\b(["']?)([ \t]*[:=][ \t]*)(['"][^'"]*['"]|[^\s,;'"]+)/
      # Secret-named `key: unquoted multi-word value` assignments mask through
      # EOL/delimiter without letting a preceding non-secret `note: ...` eat a
      # secret key later on the same line (issue #1130). Horizontal whitespace
      # only so `password:\nusername: alice` never crosses into the next line.
      ASSIGNMENT_COLON_HEADER_REGEX = /(--)?(["']?)\b([A-Za-z][A-Za-z0-9_-]*)\b(["']?)([ \t]*+:[ \t]*+)(?!['"])/
      COLON_UNQUOTED_VALUE_REGEX = /\G([^\r\n,;'"}\]]+)/
      # Positional counterpart of `--key=...`: `!provider set <name> key <value>`
      # has no separator, so it needs its own bounded shape (no prose masking).
      CLI_POSITIONAL_KEY_REGEX = /\b(set\s+\S+\s+(?:key|api[_-]?key|secret|token|password|passwd)\s+)(['"][^'"]*['"]|[^\s,;'"]+)/i
      # `--flag value` with a SPACE separator has no `[:=]` for
      # ASSIGNMENT_KEY_REGEX to key on; a fixed credential-flag list bounds the
      # false positives, and the value never starts with `-` so a chained flag
      # (`--token --secret x`) is matched at the next flag instead (issue #743).
      CREDENTIAL_FLAG_VALUE_REGEX = /((?<!\S)--(?:password|token|api-key|secret)(?![\w-])\s+)(['"][^'"]*['"]|(?!-)[^\s,;'"]+)/i

      # PERF: Pre-compiled constants to avoid re-allocation inside hot loops.
      URL_MASK = "\\1#{MASK_STRING}@".freeze
      STATIC_PATTERNS = PATTERNS.reject { |pattern| pattern == URL_PATTERN }.freeze
      # Skip static replacement passes for assignment-only and URL-only inputs.
      STATIC_PATTERNS_COMBINED_REGEX = Regexp.union(STATIC_PATTERNS).freeze
      # One credential vocabulary drives BOTH the raw-text fast path and the
      # normalized-key decision (issue #673). Without this, `apiKey`,
      # `privateKey`, `credential` and `auth: hunter2` skipped every mask.
      # `auth`, `pass`, `pwd`, `seed` and `key` are bounded so ordinary words
      # (`author`, `bypass`, `passed`, `passport`) are not treated as secrets.
      SECRET_WORD_PATTERN = Regexp.union(
        /api.?key|auth(?:orization)?(?=\b|_)|password|passwd|passphrase/i,
        /(?:\b|_)pass(?:\b|_)|(?:\b|_)pwd(?:\b|_)|secret|credential/i,
        /mnemonic|(?:\b|_)seed(?:\b|_)|private.?key|(?:\b|_)key(?:\b|_)/i
      ).freeze

      # `key` is load-bearing: without it `--key=...` and `apiKey` take the
      # fast path and keep the credential verbatim (issue #542).
      QUICK_CHECK_REGEX = Regexp.union(
        /sk-|AKIA|ghp_|github_pat_|AIza|bearer|PRIVATE KEY|glpat-|hf_|npm_|ya29\.|digest|hooks\.slack\.com|\beyJ[A-Za-z0-9_-]+\.eyJ/i,
        %r{://[^\s/@:]*:},
        SECRET_WORD_PATTERN,
        # Raw camelCase names have no underscore for SECRET_WORD_PATTERN's
        # key token to anchor on; this only opts into the deeper key check.
        /[A-Za-z]key\b/i,
        /token/i,
        BASIC_AUTH_PATTERN,
        COOKIE_HEADER_PATTERN,
        DIGEST_AUTH_PATTERN,
        SLACK_TOKEN_PATTERN,
        MYSQL_PASSWORD_PATTERN,
        SSHPASS_PASSWORD_PATTERN
      ).freeze

      # Anahtar-maskeleme desenleri (Session::Recorder#mask_payload ile aynı
      # aile): sır görünümlü anahtarların değerleri desen eşleşmese bile
      # maskelenir. Her iki desen de NORMALİZE anahtara uygulanır; sayaç
      # istisnası tam adla eşleşir, yoksa `auth_tokens` gibi bir sır anahtarı
      # `tokens` alt dizgisi yüzünden yanlışlıkla istisna sayılırdı (#542).
      # `_token\z` covers the `-token` suffix family once #normalize_key has
      # folded `-` to `_` (`access-token`, `PRIVATE-TOKEN`); the bounded
      # `\Atoken[-_](?:key|secret|value)` covers the `token-` prefix family
      # (`token-value`) without sweeping aggregate keys like `token_usage`
      # (issues #542, #743).
      SECRET_KEY_REGEX = /(?:#{SECRET_WORD_PATTERN.source}|_token\z|\Atoken\b|\Atoken[-_](?:key|secret|value)\b)/i
      TOKEN_COUNT_REGEX = /\A(?:tokens|token_count|max_tokens)\z/i
      TOKEN_NAME_REGEX = /(?:\Atoken\b|_token\z)/i

      def self.redact(text)
        return text unless text.is_a?(String)
        return text if text.empty?

        # PERF: Fast-path for valid encoding strings: test QUICK_CHECK_REGEX
        # directly on input text before calling dup or scrub. This short-circuits
        # clean strings without allocating extra intermediate string copies or
        # running scrub/gsub passes (~2.7x speedup, ~50% fewer allocations).
        if text.valid_encoding?
          return text.dup unless text.match?(QUICK_CHECK_REGEX)

          result = text.dup
        else
          # Fall back safely for invalid UTF-8 / binary strings: scrub first so
          # match? and gsub! do not raise ArgumentError.
          result = text.scrub
          return result unless result.match?(QUICK_CHECK_REGEX)
        end

        # Keep replacement order: masking one credential can expose a word
        # boundary needed to recognize the next (for example, a bearer token).
        STATIC_PATTERNS.each { |pattern| result.gsub!(pattern, MASK_STRING) } if result.match?(STATIC_PATTERNS_COMBINED_REGEX)
        result.gsub!(URL_PATTERN, URL_MASK)

        result.gsub!(COOKIE_HEADER_PATTERN) do
          if credential_cookie_header?(Regexp.last_match(2))
            "#{Regexp.last_match(1)}#{MASK_STRING}"
          else
            Regexp.last_match(0)
          end
        end

        mask_colon_assignments(result)

        result.gsub!(ASSIGNMENT_KEY_REGEX) do
          full = Regexp.last_match(0)
          flag = Regexp.last_match(1)
          open_quote = Regexp.last_match(2)
          name = Regexp.last_match(3)
          close_quote = Regexp.last_match(4)
          sep = Regexp.last_match(5)
          value = Regexp.last_match(6)
          if maskable_assignment?(name, value)
            "#{flag}#{open_quote}#{name}#{close_quote}#{sep}#{masked_value(value)}"
          else
            full
          end
        end

        result.gsub!(CREDENTIAL_FLAG_VALUE_REGEX) do
          "#{Regexp.last_match(1)}#{masked_value(Regexp.last_match(2))}"
        end

        result.gsub!(CLI_POSITIONAL_KEY_REGEX) do
          "#{Regexp.last_match(1)}#{MASK_STRING}"
        end

        result
      end

      # Mask unquoted `secret_key: multi word value` through EOL/delimiter.
      # Scanning header-by-header avoids letting a non-secret `note: ...` on
      # the same line swallow a subsequent secret assignment (issue #1130).
      def self.mask_colon_assignments(text)
        offset = 0
        while (match = ASSIGNMENT_COLON_HEADER_REGEX.match(text, offset))
          name = match[3]
          value_start = match.end(0)
          next offset = match.end(3) unless secret_key?(name)

          value_match = COLON_UNQUOTED_VALUE_REGEX.match(text, value_start)
          next offset = value_start unless value_match && maskable_assignment?(name, value_match[0])

          text[value_start...value_match.end(0)] = MASK_STRING
          offset = value_start + MASK_STRING.length
        end
        text
      end

      # camelCase / SCREAMING_SNAKE -> lower snake_case, so one vocabulary
      # recognizes `apiKey`, `APIKey`, `OPENAI_API_KEY` and `api_key` alike;
      # `-` folds to `_` so the dashed flag family (`access-token`,
      # `PRIVATE-TOKEN`) shares it too (issue #743). Both patterns are
      # FIXED-LENGTH: the old `([A-Z]+)([A-Z][a-z])` had a repeated class
      # immediately followed by an overlapping class, which backtracks
      # polynomially on a long uppercase run (CodeQL rb/polynomial-redos).
      # Matching a single uppercase before the boundary is equivalent
      # — the preceding uppercase chars are simply copied — and linear.
      def self.normalize_key(key)
        key.to_s
           .tr("-", "_")
           .gsub(/([A-Z])([A-Z][a-z])/, '\1_\2')
           .gsub(/([a-z\d])([A-Z])/, '\1_\2')
           .downcase
      end

      # True for a secret-looking key, with counter names excluded by EXACT
      # match (so `auth_tokens` stays a secret while `max_tokens` does not).
      def self.secret_key?(key)
        normalized = normalize_key(key)
        normalized.match?(SECRET_KEY_REGEX) && !normalized.match?(TOKEN_COUNT_REGEX)
      end

      # Token-valued assignments keep a numeric value (the existing contract:
      # `token: 20` / `max_tokens: 100` are counters, not credentials).
      def self.maskable_assignment?(name, value)
        normalized = normalize_key(name)
        return false unless normalized.match?(SECRET_KEY_REGEX) && !normalized.match?(TOKEN_COUNT_REGEX)
        return false if normalized.match?(TOKEN_NAME_REGEX) && value.to_s.match?(/\A['"]?\d+['"]?\z/)

        true
      end

      # A Cookie header masks wholesale when any cookie NAME carries the
      # session/token/auth vocabulary (issue #743): the credential-bearing
      # pair is not always first (`access_token=…; session=…`).
      def self.credential_cookie_header?(pairs)
        pairs.split(/[;,]\s*/).any? do |pair|
          name = pair.to_s.split("=", 2).first.to_s
          name.match?(/session|token|auth/i)
        end
      end

      # Preserve the original quoting of a masked value: a redacted JSON line
      # must still parse (`{"apiKey":"***MASKED***"}`) and quoted CLI values
      # stay balanced (issue #743).
      def self.masked_value(value)
        first = value.to_s[0, 1]
        return MASK_STRING unless ["'", '"'].include?(first)

        "#{first}#{MASK_STRING}#{first}"
      end

      # Bir payload ağacında (Hash/Array/String) her metne redact uygular ve
      # sır görünümlü anahtarların değerlerini komple maskeler — kalıcı
      # serileştirmeden önce satır başına çağrılır (transcript sağlığı
      # paketi 2026-10-10; Session::Recorder#mask_payload ile eş davranış).
      # Girdiyi asla mutemez: her düzey yeni yapı döner. Sözleşme: satırlar
      # düz haritalardır (derinlik provider JSON parse'ında max_nesting ile
      # sınırlı) — döngü koruması JSON üretim katının (clean_utf8_deep)
      # işidir; buraya döngülü yapı verilirse StackError çağıranındır.
      def self.mask_value(payload)
        case payload
        when Hash
          payload.each_with_object({}) do |(k, v), h|
            h[k] = secret_key?(k) ? MASK_STRING : mask_value(v)
          end
        when Array
          payload.map { |v| mask_value(v) }
        when String
          redact(payload)
        else
          payload
        end
      end
    end
  end
end
