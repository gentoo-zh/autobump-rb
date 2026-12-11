#!/usr/bin/env ruby
# frozen_string_literal: true
# Test which keyword-masked dependencies BuildTest accepts, and the retry around them. Hermetic:
# emerge is scripted and no keyword file is written. Run: ruby test/emerge_keywords.rb
require 'stringio'
require 'tmpdir'
require_relative '../lib/autobump'

$fail = 0
def check(name, got, want)
  if got == want
    puts "ok   #{name}"
  else
    $fail += 1
    puts "FAIL #{name}\n       got  #{got.inspect}\n       want #{want.inspect}"
  end
end

def masked(atom, *versions)
  <<~OUT

    All ebuilds that could satisfy "#{atom}" have been masked.
    !!! One of the following masked packages is required to complete your request:
    #{versions.map { |cpv, why| "- #{cpv}::gentoo (masked by: #{why})" }.join("\n")}

    (dependency required by "app-misc/crush-0.105.0::gentoo-zh" [ebuild])
  OUT
end

E = Autobump::BuildTest.method(:keyword_entries)
GO = ['dev-lang/go-1.27.4', '~amd64 keyword'].freeze
GO_LIVE = ['dev-lang/go-9999', 'missing keyword'].freeze

# app-misc/crush 0.105.0, overlay run 47243170855
check 'a version masked by ~amd64 alone is accepted exactly',
      E.call(masked('>=dev-lang/go-1.27.4', GO_LIVE, GO)), ['=dev-lang/go-1.27.4 ~amd64']
check 'of several the first listed, which is the highest, is enough',
      E.call(masked('>=dev-lang/go-1.27.4', ['dev-lang/go-1.27.5', '~amd64 keyword'], GO)),
      ['=dev-lang/go-1.27.5 ~amd64']
check 'each masked atom gets its own version',
      E.call(masked('>=dev-lang/go-1.27.4', GO) + masked('dev-libs/foo', ['dev-libs/foo-1-r2', '~amd64 keyword'])),
      ['=dev-lang/go-1.27.4 ~amd64', '=dev-libs/foo-1-r2 ~amd64']
check 'a missing keyword is refused', E.call(masked('dev-lang/go', GO_LIVE)), []
check 'a live version is refused even when it is only ~amd64',
      E.call(masked('dev-libs/foo', ['dev-libs/foo-9999', '~amd64 keyword'], ['dev-libs/foo-1.2.9999-r1', '~amd64 keyword'])), []
check 'package.mask is refused', E.call(masked('dev-libs/foo', ['dev-libs/foo-1', 'package.mask'])), []
check 'a licence is refused', E.call(masked('dev-libs/foo', ['dev-libs/foo-1', 'all-rights-reserved license(s)'])), []
check 'package.mask beside ~amd64 is refused',
      E.call(masked('dev-libs/foo', ['dev-libs/foo-1', 'package.mask, ~amd64 keyword'])), []
check 'a licence beside ~amd64 is refused',
      E.call(masked('dev-libs/foo', ['dev-libs/foo-1', '~amd64 keyword, all-rights-reserved license(s)'])), []
check 'a refused version does not hide an acceptable one',
      E.call(masked('dev-libs/foo', ['dev-libs/foo-2', 'package.mask, ~amd64 keyword'], ['dev-libs/foo-1', '~amd64 keyword'])),
      ['=dev-libs/foo-1 ~amd64']
check 'a compile error accepts nothing', E.call("error: foo\n- dev-libs/foo-1::gentoo (masked by: ~amd64 keyword)\n"), []

class Probe < Autobump::BuildTest
  attr_reader :files, :runs

  # runs: the scripted [output, exit status] of each emerge, the last one repeating
  def initialize(ctx, *runs)
    super(ctx)
    @script = runs
    @runs = []
    @files = []
  end

  def install = send(:install_and_smoke)

  private

  def emerge_once(*flags)
    @runs << flags
    @script.size > 1 ? @script.shift : @script.first
  end

  def prepare_emerge = @files << :prepare
  def add_keywords(entries) = @files.concat(entries)
  def remove_keywords = @files << :remove
  def smoke_version = nil
  def qa_vdb = nil
end

def context
  cfg = Struct.new(:sudo, :op_timeout).new('', 60)
  Autobump::Context.new(cfg: cfg, pkg: 'app-misc/crush', cat: 'app-misc', pn: 'crush', newver: '0.105.0',
                        evidence: Autobump::Evidence.new('emerge-keywords'))
end

# [the probe, the context, what it raised]
def install(*runs, call: :install)
  ctx = context
  probe = Probe.new(ctx, *runs)
  raised = nil
  stdout, $stdout = $stdout, StringIO.new
  begin
    probe.public_send(call)
  rescue Autobump::Abort, Autobump::Escalate => e
    raised = e
  ensure
    $stdout = stdout
  end
  [probe, ctx, raised]
end

GO_MASKED = [masked('>=dev-lang/go-1.27.4', GO_LIVE, GO), 1].freeze
OK = ['', 0].freeze
deferred = ->(e) { e.is_a?(Autobump::Abort) }

probe, ctx, raised = install(GO_MASKED, OK)
check 'the emerge is retried with the version accepted', [probe.runs.size, raised], [2, nil]
check 'the keyword file takes the entry and is removed', probe.files, [:prepare, '=dev-lang/go-1.27.4 ~amd64', :remove]
check 'the PR notes name the version, and it is no draft reason', [ctx.info_notes, ctx.accepted_diffs],
      [['built with =dev-lang/go-1.27.4 ~amd64 in package.accept_keywords; stable users need the same'], nil]
check 'the evidence names it too', File.read(ctx.evidence.path('accepted-keywords.txt')), "=dev-lang/go-1.27.4 ~amd64\n"

_, ctx, raised = install(OK)
check 'an emerge that needed no keyword notes nothing', [ctx.info_notes, raised], [nil, nil]

probe, _, raised = install(GO_MASKED, [masked('dev-libs/foo', ['dev-libs/foo-1', '~amd64 keyword']), 1], OK)
check 'a dependency uncovered by the first is accepted in turn', [probe.runs.size, raised], [3, nil]

endless = (1..20).map { |i| [masked("dev-libs/d#{i}", ["dev-libs/d#{i}-1", '~amd64 keyword']), 1] }
probe, _, raised = install(*endless)
check 'the rounds are bounded, then it defers', [probe.runs.size, deferred.(raised)], [5, true]

probe, _, raised = install(GO_MASKED)
check 'an entry that changed nothing is not tried again', [probe.runs.size, deferred.(raised)], [2, true]

probe, ctx, raised = install([masked('dev-libs/foo', ['dev-libs/foo-1', 'package.mask']), 1])
check 'a refused mask defers at once', [probe.runs.size, ctx.accepted_keywords, deferred.(raised)], [1, nil, true]

probe, _, raised = install(GO_MASKED, ['', 124])
check 'a timeout after accepting still defers', [probe.runs.size, raised&.message],
      [2, 'emerge timed out (>60s): heavy build, not a defect. Deferring.']

probe, _, raised = install([GO_MASKED.first, 124], OK)
check 'a timeout is not retried, whatever it printed', [probe.runs.size, deferred.(raised)], [1, true]

_, _, raised = install(GO_MASKED, ["ld: error\n", 1])
check 'a build failure after accepting still escalates', raised.is_a?(Autobump::Escalate), true

# the plan is read again once a keyword is accepted: the version it lets in may pull a build
# that runs for hours
Dir.mktmpdir do |bin|
  File.write(File.join(bin, 'masked'), GO_MASKED.first)
  File.write(File.join(bin, 'emerge'), <<~SH)
    #!/bin/sh
    case "$*" in
      *--pretend*) [ ! -e "#{bin}/accepted" ] || echo '[ebuild  N     ] dev-lang/rust-1.97.0::gentoo' ;;
      *) echo "$*" >> "#{bin}/runs"; touch "#{bin}/accepted"; cat "#{bin}/masked"; exit 1 ;;
    esac
  SH
  File.chmod(0o755, File.join(bin, 'emerge'))
  path = ENV.fetch('PATH')
  ENV['PATH'] = "#{bin}:#{path}"
  begin
    Probe.send(:remove_method, :emerge_once)
    _, _, raised = install(OK)
  ensure
    ENV['PATH'] = path
  end
  check 'a heavy source build the keyword pulls in defers before it starts',
        [raised&.message.to_s[/would build \S+ from source/], File.readlines(File.join(bin, 'runs')).size],
        ['would build dev-lang/rust from source', 1]
end

puts '----'
puts "emerge_keywords: #{$fail.zero? ? 'all passed' : "#{$fail} failed"}"
exit($fail.zero? ? 0 : 1)
