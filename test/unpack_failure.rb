#!/usr/bin/env ruby
# frozen_string_literal: true
# Test what a payload bump does when `ebuild unpack` fails. Hermetic: ebuild is a script and the
# dependencies are not really installed. Run: ruby test/unpack_failure.rb
require 'fileutils'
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

TMP = Dir.mktmpdir('unpack-failure-')
at_exit { FileUtils.rm_rf(TMP) }
BIN = File.join(TMP, 'bin')
PKGDIR = File.join(TMP, 'repo/app-text/app-bin')
FileUtils.mkdir_p([BIN, PKGDIR])

# $TMP/deps stands for the installed dependencies; $TMP/behaviour says when unpack works. The
# new tree lacks opt/gone.so, so a diff that runs finds a removal.
File.write(File.join(BIN, 'ebuild'), <<~SH)
  #!/bin/sh
  echo "$1" >> "#{TMP}/unpacked"
  ver=${1#app-bin-}; ver=${ver%.ebuild}
  case "$(cat "#{TMP}/behaviour")" in
    needs-deps) [ -e "#{TMP}/deps" ] || { seq 100; echo "Can't run java-config"; exit 1; } ;;
    new-needs-deps) [ "$ver" = 1 ] || [ -e "#{TMP}/deps" ] || exit 1 ;;
    never) echo 'bad archive'; exit 1 ;;
    new-never) [ "$ver" = 1 ] || { echo 'bad archive'; exit 1; } ;;
    hangs) sleep 60 ;;
    hangs-after-deps) if [ -e "#{TMP}/deps" ]; then sleep 60; else exit 1; fi ;;
  esac
  work="#{TMP}/portage/app-text/app-bin-$ver/work"
  mkdir -p "$work/opt"
  touch "$work/opt/app"
  [ "$ver" = 2 ] || touch "$work/opt/gone.so"
SH
File.write(File.join(BIN, 'portageq'), "#!/bin/sh\necho '#{TMP}'\n")
FileUtils.chmod(0o755, Dir.glob(File.join(BIN, '*')))
ENV['PATH'] = "#{BIN}:#{ENV.fetch('PATH')}"
%w[1 2].each { |v| File.write(File.join(PKGDIR, "app-bin-#{v}.ebuild"), "EAPI=8\n") }

$installs = 0
$install_raises = nil
module Autobump
  class BuildTest
    def install_dependencies
      $installs += 1
      raise $install_raises if $install_raises

      FileUtils.touch(File.join(TMP, 'deps'))
    end
  end

  class ArtifactDiff
    def removal_blockers_of(removed, *) = removed.map { |p| [p, 'is gone'] }
  end
end

Result = Struct.new(:ctx, :raised, :output, :installs, :unpacked)

def run(behaviour, install: true, diff_only: false, timeout: 60, install_raises: nil)
  FileUtils.rm_rf([File.join(TMP, 'deps'), File.join(TMP, 'portage'), File.join(TMP, 'unpacked')])
  File.write(File.join(TMP, 'behaviour'), behaviour)
  $installs = 0
  $install_raises = install_raises
  cfg = Struct.new(:sudo, :op_timeout).new('', timeout)
  ctx = Autobump::Context.new(
    cfg: cfg, cat: 'app-text', pn: 'app-bin', pkg: 'app-text/app-bin', pkgdir: PKGDIR,
    old_ebuild: File.join(PKGDIR, 'app-bin-1.ebuild'), new_ebuild: File.join(PKGDIR, 'app-bin-2.ebuild'),
    old_pv: '1', old_pvr: '1', newver: '2', install: install, diff_only: diff_only,
    evidence: Autobump::Evidence.new('unpack-failure')
  )
  raised = nil
  stdout, $stdout = $stdout, StringIO.new
  begin
    Autobump::ArtifactDiff.new(ctx).run
  rescue Autobump::Abort, Autobump::Escalate => e
    raised = e
  ensure
    output = $stdout.string
    $stdout = stdout
  end
  unpacked = File.readlines(File.join(TMP, 'unpacked')).map { |l| l[/-(\d)\.ebuild/, 1] }.join
  Result.new(ctx, raised, output, $installs, unpacked)
end

GONE = 'payload layout changed (opt/gone.so: is gone)'

r = run('works')
check 'an unpack that works installs nothing first', [r.installs, r.unpacked, r.raised&.message], [0, '12', GONE]

r = run('needs-deps')
check 'one that needs dependencies gets them and the diff runs', [r.installs, r.unpacked, r.raised&.message], [1, '112', GONE]
check 'the diff that ran is not called skipped', r.ctx.unpack_failed, nil
check 'the end of the failed output is printed', r.output.include?("Can't run java-config"), true
check 'and only the end', r.output.lines.include?("1\n"), false
check 'the whole output is kept as evidence', File.readlines(r.ctx.evidence.path('unpack.log')).size, 101

r = run('new-needs-deps')
check 'so does a new version that alone needs them', [r.installs, r.unpacked, r.raised&.message], [1, '1212', GONE]

r = run('never')
check 'one that fails with them too goes on to the install test', [r.installs, r.unpacked, r.raised], [1, '11', nil]
check 'and names the ebuild for the PR', r.ctx.unpack_failed, 'app-bin-1.ebuild'
r = run('new-never')
check 'so does a new version that never unpacks', [r.ctx.unpack_failed, r.raised], ['app-bin-2.ebuild', nil]

r = run('never', install: false)
check 'without --install nothing vouches for it, so it defers',
      [r.installs, r.raised.class, r.raised&.message], [0, Autobump::Abort, 'unpack of app-bin-1.ebuild failed']
r = run('needs-deps', diff_only: true)
check '--diff-only installs nothing', [r.installs, r.raised.class], [0, Autobump::Abort]

r = run('needs-deps', install_raises: Autobump::Escalate.new('emerge failed'))
check 'dependencies that do not install decide the bump', [r.raised&.message, r.unpacked], ['emerge failed', '1']

timed_out = 'unpack of app-bin-1.ebuild timed out (>1s): not a defect. Deferring.'
r = run('hangs', timeout: 1)
check 'a timeout defers and installs nothing', [r.installs, r.raised&.message], [0, timed_out]
r = run('hangs-after-deps', timeout: 1)
check 'a timeout of the second try defers too', [r.installs, r.raised.class, r.raised&.message], [1, Autobump::Abort, timed_out]

puts '----'
puts "unpack_failure: #{$fail.zero? ? 'all passed' : "#{$fail} failed"}"
exit($fail.zero? ? 0 : 1)
