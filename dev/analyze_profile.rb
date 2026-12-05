# frozen_string_literal: true

# One-off analysis of _report/unit_profile.csv: dedupe repeated measurements
# (profiler resume appends), report true serial total, and check whether
# SLOW_UNIT_FILES (dev/slow_unit_files.rb) still matches the >15s set.
# Usage: ruby dev/analyze_profile.rb [path/to/unit_profile.csv]

require_relative "slow_unit_files"

module AnalyzeProfile
  module_function

  def load_rows(path)
    File.readlines(path, chomp: true).filter_map do |line|
      time, status, file = line.split(",", 4)
      next if file.nil? || file.empty?

      { t: time.to_f, s: status, f: file }
    end
  end

  def unique_rows(rows)
    rows.to_h { |row| [row[:f], row] }
  end

  def measured_slow(uniq, threshold: 15.0)
    uniq.values.select { |row| row[:t] > threshold }.map { |row| row[:f] }.sort
  end

  def sync_diff(measured, current = SLOW_UNIT_FILES)
    {
      stale: (current - measured).sort,
      missing: (measured - current).sort
    }
  end

  def run(path)
    rows = load_rows(path)
    uniq = unique_rows(rows)

    total = uniq.values.sum { |row| row[:t] }
    puts format("unique=%<uniq>d rows=%<rows>d total_serial=%<total>.1fs (%<mins>.1f min) avg=%<avg>.1fs",
                uniq: uniq.size, rows: rows.size, total: total, mins: total / 60, avg: total / uniq.size)
    counts = uniq.values.group_by { |row| row[:s] }.map { |key, value| "#{key}=#{value.size}" }
    puts "status counts: #{counts.join(' ')}"

    slow = measured_slow(uniq)
    puts "--- measured >15s (#{slow.size})"
    slow.each do |file|
      row = uniq[file]
      puts format("  %<t>7.2fs %<s>-8s %<f>s", t: row[:t], s: row[:s], f: file)
    end

    diff = sync_diff(slow)
    puts "--- in dev/slow_unit_files.rb but NOT >15s now (#{diff[:stale].size}): #{diff[:stale].inspect}"
    puts "--- >15s but NOT in dev/slow_unit_files.rb (#{diff[:missing].size}): #{diff[:missing].inspect}"

    boot_est = 8.5 * uniq.size
    puts format("--- boot estimate: %<boot>.0fs of serial total; test bodies ~%<bodies>.0fs",
                boot: boot_est, bodies: total - boot_est)
  end
end

AnalyzeProfile.run(ARGV[0] || "_report/unit_profile.csv") if $PROGRAM_NAME == __FILE__
