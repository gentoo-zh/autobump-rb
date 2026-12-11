# frozen_string_literal: true
require 'etc'
require 'set'
require 'shellwords'
module Autobump
  # Stage 6: build test.
  #  - Prebuilt payload without --install: `ebuild install` (no deps) + QA gate (ignore the
  #    unresolved-soname notice that resolves once RDEPEND is installed).
  #  - Source: only build-tested with --install (surface diff otherwise).
  #  - --install: copy into the live overlay if separate, accept ~amd64 overlay-wide,
  #    and for each dependency only a ~arch keyword masks, accept that one version and retry;
  #    emerge with CI's exact elog config, gate on the elog byte-for-byte like CI,
  #    smoke the version, advisory GUI launch probe, advisory qa-vdb linked-libs check.
  #  - Payload removals ArtifactDiff left pending: accepted only after a clean install and a
  #    smoke test that ran the app (a version match or a 15s GUI launch), else escalated.
  # Defers (Abort, exit 2) on a timeout or a local dependency-resolution gap; escalates
  # (exit 3) on a real build/QA failure.
  class BuildTest
    # dependencies whose from-source build runs for hours and blows any CI op-timeout. CI aligns
    # their USE to the binhost (package.use/ci-binhost) so they normally arrive as binpkgs; this
    # pre-check fires only when the plan would STILL build one from source (no matching binpkg),
    # deferring early instead of timing out. Not exhaustive -- add packages as they surface.
    # net-libs/nodejs is deliberately NOT here: its from-source build is ~1h (moderate, not the
    # multi-hour builds above), so CI is given op-timeout headroom to build it rather than defer
    # the pnpm/npm family. Keep it off this list in step with autobump.yml's raised AUTOBUMP_OP_TIMEOUT.
    HEAVY = %w[
      dev-qt/qtwebengine dev-qt/qtwebkit net-libs/webkit-gtk
      www-client/chromium www-client/firefox mail-client/thunderbird
      dev-lang/rust dev-lang/spidermonkey dev-lang/ghc dev-lang/mono
      sys-devel/gcc sys-devel/clang sys-devel/llvm llvm-core/clang llvm-core/llvm
      app-office/libreoffice media-gfx/blender dev-db/mongodb dev-db/mariadb dev-db/mysql
    ].freeze
    GUI_MISSING_LIBRARY = /error while loading shared librar|symbol lookup error|undefined symbol|GLIBC_[0-9.]+.? not found/i
    GUI_MISSING_LIBRARY_NAME = /error while loading shared libraries: ([^:\s]+):/
    GUI_CRASH_STATUSES = [132, 134, 135, 136, 139].freeze
    GUI_STOP_STATUSES = (GUI_CRASH_STATUSES + [124]).freeze
    # Chromium refuses root with a hint at --no-sandbox; without user namespaces it aborts on
    # a chrome-sandbox that is not setuid root and names neither the flag nor the cause.
    GUI_SANDBOX_REFUSAL = /no-sandbox|SUID sandbox helper binary/
    ON_PATH = %r{\A/(?:usr/|opt/)?s?bin/[^/]+\z}
    DESKTOP_ENTRY = %r{/share/applications/[^/]+\.desktop\z}

    # Which saved elog belongs to THIS bump. A dependency the emerge pulled in writes its own
    # elog (net-libs/nodejs' postinst notice), and a sibling sharing the pn prefix in the same
    # category (dev-python/conda vs conda-libmamba-solver) or a longer version (1.2.3 vs 1.2.30)
    # would be attributed to the bump by a prefix match. Portage writes either layout:
    #   flat        elog/<cat>:<pn>-<ver>:<ts>.log
    #   split-elog  elog/<cat>/<pn>-<ver>:<ts>.log
    # linux-info writes this in any container: there are no kernel sources to read, so every
    # package that inherits it warns the same way and it says nothing about the bump.
    KERNEL_CONFIG_NOTICE = Regexp.union(
      /kernel sources/, /kernel config options/, /Linux Kernel version/, /\Aconfig:\z/,
      /configured kernel sources/, /make sure they are set/, /\A-[[:space:]]+[A-Z0-9_]+[[:space:]]+-/
    )
    # ewarn is yellow, eerror red: only those two decide the gate. An einfo in the same file
    # ("Final size of build directory") is not a defect.
    # portage's save module writes one section per class: a "WARN: setup" header and then the
    # message body. Only WARN, QA and ERROR sections decide the gate; LOG and INFO do not.
    ELOG_SECTION = /\A([A-Z]+):[[:space:]]+\S+[[:space:]]*\z/

    # What the gate decides on: a saved elog escalates unless every warning in it is the
    # kernel-config notice.
    def self.elog_is_a_defect?(elog)
      !kernel_config_notice_only?(elog)
    end

    def self.kernel_config_notice_only?(elog)
      klass = nil
      warnings = elog.lines.each_with_object([]) do |line, kept|
        if (match = line.match(ELOG_SECTION))
          klass = match[1]
          next
        end
        kept << line.strip if %w[WARN QA ERROR].include?(klass) && !line.strip.empty?
      end
      return false if warnings.empty?

      warnings.all? { |l| l.match?(KERNEL_CONFIG_NOTICE) }
    end

    def self.needs_use_change?(emerge_output)
      emerge_output.include?('The following USE changes are necessary')
    end

    # How often a refused emerge is retried with more keywords accepted: accepting one
    # dependency can uncover the next masked one.
    KEYWORD_ROUNDS = 4
    MASKED_ATOM = /^.*All ebuilds that could satisfy .* have been masked\.$/
    MASKED_VERSION = %r{^- ([^\s:]+)(?:::\S+)? \(masked by: (.*)\)$}
    LIVE_VERSION = /[-.]9{4,}(?:-r\d+)?\z/

    # The package.accept_keywords entries a refused emerge needs: for each masked atom the first
    # version (portage lists the highest first) that a ~arch keyword alone masks. package.mask, a
    # licence, a missing keyword or a second reason is a maintainer's decision, so a version
    # masked by any of those is never accepted.
    def self.keyword_entries(emerge_output)
      blocks = emerge_output.split(MASKED_ATOM).drop(1)
      blocks.filter_map do |block|
        versions = block.scan(MASKED_VERSION).reject { |cpv, _| cpv.match?(LIVE_VERSION) }
        cpv, reason = versions.find { |_, why| why.match?(/\A~\S+ keyword\z/) }
        "=#{cpv} #{reason.delete_suffix(' keyword')}" if cpv
      end.uniq
    end

    def self.own_elog?(path, cat, pn, newver)
      File.basename(path).start_with?("#{cat}:#{pn}-#{newver}:") ||
        path.include?("/#{cat}/#{pn}-#{newver}:")
    end

    def initialize(ctx) = (@c = ctx)

    def run
      c = @c
      c.smoke = 'not run (use --install)'
      if c.payload && !c.install
        prebuilt_gate
      elsif !c.install
        Log.log 'source package: not build-tested without --install (surface-diff only); --pr implies --install'
      end
      install_and_smoke if c.install
      settle_payload_removals if c.payload_pending
    end

    # What clears the removals ArtifactDiff found named nowhere: a clean install plus a smoke
    # test that really ran the app. Returns nil to accept, else the reason to escalate.
    def self.payload_verdict(install:, version_ok:, gui_launched:, gui_failures:)
      return 'not installed (--install)' unless install
      return "GUI launch probe failed: #{gui_failures.first[1]}" unless gui_failures.empty?
      return nil if version_ok || gui_launched

      'smoke inconclusive: no version output matched and no GUI launch ran 15s'
    end

    # Removals the smoke test vouches for on its own: data the app reads, not code it runs. A
    # removed script, jar, wasm or native module may only load on a path the smoke test never
    # takes, so any of those, an unknown extension, or more than DATA_REMOVALS_MAX paths still
    # drafts the PR.
    DATA_FILE = /\.(?:pak|ttf|otf|ttc|woff2?|eot|png|svg|ico|icns|jpe?g|gif|webp|bmp|xpm|html?|css|map)\z/i
    DATA_REMOVALS_MAX = 20
    # an extensionless hex hash, as a V8 compile cache names its entries
    HASH_ONLY = /\A[0-9a-f]{8,}\z/

    def self.data_only_removals?(removed, added)
      return false if removed.empty? || removed.size > DATA_REMOVALS_MAX

      removed.all? { |p| data_file?(p) || hash_replaced?(p, added) }
    end

    # JSON is data only as a locale or a file directly in resources/; elsewhere it may be the
    # package.json or config an app loads its code by.
    def self.data_file?(path)
      return true if path.match?(DATA_FILE)
      return false unless path.end_with?('.json') && File.basename(path) != 'package.json'

      dirs = File.dirname(path).split('/')
      dirs.last == 'resources' || dirs.any? { |d| %w[locales locale].include?(d) }
    end

    # A hash-named entry in a cache directory that gained another hash-named entry: a cache
    # rebuilt. Outside a cache directory a hex name may be a binary, so it stays a draft.
    def self.hash_replaced?(path, added)
      return false unless hash_only?(path) && File.dirname(path).split('/').any? { |d| d.match?(/cache/i) }

      dir = File.dirname(path)
      added.any? { |a| a != path && File.dirname(a) == dir && hash_only?(a) }
    end

    def self.hash_only?(path) = File.basename(path).match?(HASH_ONLY)

    # The new version's dependencies, for an unpack that fails without them.
    def install_dependencies
      prepare_emerge
      out, erc = emerge('--onlydeps')
      emerge_failed(out, erc) unless erc.zero?
    ensure
      remove_keywords
    end

    private

    def settle_payload_removals
      c = @c
      removed = c.payload_pending
      why = self.class.payload_verdict(install: c.install, version_ok: @version_ok,
                                       gui_launched: @gui_launched, gui_failures: c.gui_failures.to_a)
      if why
        puts removed.first(20).join("\n")
        puts "== smoke: #{c.smoke}"
        raise Escalate.new("payload layout changed (#{removed.size} removed path(s) named nowhere, but #{why})",
                           c.evidence.dir)
      end
      c.accept_payload = true
      more = removed.size > 10 ? " (+#{removed.size - 10} more)" : ''
      listed = "#{removed.first(10).join(', ')}#{more}"
      added = File.exist?(ev('tree-added.txt')) ? File.readlines(ev('tree-added.txt')).map(&:chomp) : []
      if self.class.data_only_removals?(removed, added)
        (c.info_notes ||= []) << "payload removed paths accepted (data files only): #{listed}"
      else
        (c.accepted_diffs ||= []) << "payload removed paths accepted: #{listed}"
      end
      Log.log "payload: #{removed.size} removed path(s) accepted: named nowhere, installed clean, smoke ran the app"
    end

    def ev(n) = @c.evidence.path(n)
    def neweb = File.basename(@c.new_ebuild)
    # array-form command with an optional leading sudo (dropped when empty=root), so
    # interpolated paths never go through a shell. Matches bash's "$SUDO cmd \"$path\"".
    def sudocmd(*a) = [@c.cfg.sudo, *a].reject { |x| x.nil? || x.empty? }

    # HEAVY packages the emerge plan would build FROM SOURCE (not fetch as a binpkg). The
    # target itself building from source is expected -- only a heavy dependency doing so is
    # the timeout risk. Best-effort: if pretend fails, returns [] and the real emerge runs.
    def heavy_from_source
      c = @c
      # same getbinpkg the real emerge uses (+ the CI package.use that aligns heavy-dep USE to the
      # binhost), so the plan predicts it: a heavy dep is [binary] when a USE-matching binpkg
      # exists, else [ebuild] -- and only then do we defer.
      plan = `#{c.cfg.sudo} emerge --pretend --getbinpkg =#{c.pkg}-#{c.newver} 2>/dev/null`
      self.class.heavy_in_plan(plan, c.pn, c.newver)
    end

    # pure parse of an `emerge --pretend` plan (extracted so it is testable without portage):
    # '[ebuild' = built from source, '[binary' = fetched binpkg. Return the HEAVY packages the
    # plan would build from source, excluding the bump target itself.
    def self.heavy_in_plan(plan, pn, newver)
      plan.lines.select { |l| l.include?('[ebuild') }
          .reject  { |l| l.include?("#{pn}-#{newver}") }
          .flat_map { |l| HEAVY.select { |h| l.include?(h) } }
          .uniq
    end

    # What a user starts: the package's files on PATH, and the package's own files that its
    # .desktop entries run. A payload under /opt also ships node_modules/.bin, resources/ and
    # helper scripts; launching those runs installers and build scripts, not the app.
    def self.launchers(files)
      (files.grep(ON_PATH) + desktop_programs(files)).uniq
    end

    # What the GUI probe starts. A package with .desktop entries is started the way the menu
    # starts it, so v2rayA's daemon and its xray core, on PATH beside an entry that opens a
    # browser, are not launched as windows; one without entries falls back to its PATH files.
    def self.gui_targets(files)
      files.grep(DESKTOP_ENTRY).empty? ? launchers(files) : desktop_programs(files)
    end

    # the package's own files its .desktop entries run. A bare name is looked up among the
    # package's PATH files, not the probe's PATH: cursor's entry runs `cursor`, installed as
    # /opt/bin/cursor, and the test container's PATH has no /opt/bin.
    def self.desktop_programs(files)
      owned = files.to_set
      on_path = files.grep(ON_PATH)
      execs = files.grep(DESKTOP_ENTRY).filter_map { |entry| desktop_exec(File.read(entry)) rescue nil }
      execs.filter_map do |cmd|
        next cmd if cmd.start_with?('/')

        on_path.find { |f| File.basename(f) == cmd }
      end.select { |f| owned.include?(f) }.uniq
    end

    # the program an entry's Exec= runs, past an `env VAR=value` prefix
    def self.desktop_exec(text)
      entry = text[/^\[Desktop Entry\][^\n]*\n(.*?)(?=^\[|\z)/m, 1] or return
      line = entry[/^Exec\s*=\s*(.+)$/, 1] or return
      words = begin
        line.shellsplit
      rescue ArgumentError
        line.split
      end
      words = words.drop(1).drop_while { |w| w.include?('=') } if words.first == 'env'
      words.first
    end

    # Pure classification of one GUI launch. The probe itself remains advisory: the boolean
    # chooses a truthful summary and opens the PR as a draft, never stops the bump.
    def self.gui_launch_outcome(bin, status, stderr, fallback_ran)
      name = File.basename(bin)
      fallback = fallback_ran ? ' (after --no-sandbox fallback)' : ''
      if stderr =~ GUI_MISSING_LIBRARY
        libs = stderr.scan(GUI_MISSING_LIBRARY_NAME).flatten.uniq
        named = libs.empty? ? '' : " (#{libs.join(', ')})"
        ["#{name} MISSING A LIBRARY at runtime#{named} - likely broken#{fallback}", true]
      elsif GUI_CRASH_STATUSES.include?(status)
        ["#{name} crashed on start (signal #{status - 128}) - verify (could be headless GL)#{fallback}", true]
      elsif status == 124
        ["#{name} ran 15s headless without crashing#{fallback}", false]
      elsif status == 0
        ["#{name} exited immediately (status 0) before the 15s timeout#{fallback}", false]
      else
        ["#{name} failed to launch headless (exit status #{status.inspect})#{fallback}", true]
      end
    end

    def prebuilt_gate
      c = @c
      Dir.chdir(c.pkgdir) do
        out, ok, code = c.sh('ebuild', neweb, 'clean', 'install', sudo: true, timeout: c.cfg.op_timeout)
        c.evidence.write('build.log', out)
        unless ok
          puts out.lines.last(20).join
          # 124 = the op-timeout SIGTERM on a heavy prebuilt unpack (claude-desktop /
          # adspower-global .deb/AppImage), not a defect -> defer + retry, mirroring the
          # emerge path (emerge_failed), instead of a permanent escalate to a human.
          raise Abort, "ebuild install timed out (>#{c.cfg.op_timeout}s): heavy unpack, not a defect. Deferring." if code == 124
          raise Escalate.new('build failed', c.evidence.dir)
        end
        # ignore unresolved-soname (resolves once emerge installs RDEPEND); fail on any other QA
        qa = out.lines.select { |l| l.include?('QA Notice') }.reject { |l| l.include?('Unresolved soname') }
        if qa.any?
          i = out.lines.index { |l| l.include?('QA Notice') }
          puts out.lines[i, 20].join if i
          raise Escalate.new('QA notice during install (would fail CI elog gate)', c.evidence.dir)
        end
      end
      Log.ok 'ebuild install clean (soname resolution deferred to the emerge)'
    end

    # Put the new version where emerge finds it, with its keywords accepted.
    def prepare_emerge
      c = @c; cfg = c.cfg; nul = File::NULL
      Dir.chdir(c.pkgdir) do
        if cfg.separate_overlay
          dst = "#{cfg.live_overlay}/#{c.pkg}"
          system(*sudocmd('mkdir', '-p', dst))
          files = Dir.glob('*.ebuild') + %w[Manifest metadata.xml].select { |f| File.exist?(f) }
          system(*sudocmd('cp', *files, "#{dst}/"), err: nul) unless files.empty?
          lic = File.read(neweb)[/^LICENSE="([^"]+)"/, 1]
          if lic && File.exist?("#{cfg.repo}/licenses/#{lic}")
            system(*sudocmd('cp', "#{cfg.repo}/licenses/#{lic}", "#{cfg.live_overlay}/licenses/#{lic}"))
          end
        end
      end
      # accept ~amd64 overlay-wide (build deps of overlay pkgs are often overlay pkgs)
      system(*sudocmd('mkdir', '-p', '/etc/portage/package.accept_keywords'), err: nul)
      # the overlay-wide accept must name THIS overlay's repo, not a hardcoded one
      repo_name = (File.read("#{cfg.repo}/profiles/repo_name").strip rescue 'gentoo-zh')
      remove_keywords
      add_keywords(["#{c.pkg} ~amd64", "*/*::#{repo_name} ~amd64", *c.accepted_keywords])
    end

    def keywords_file = "/etc/portage/package.accept_keywords/autobump-#{@c.pn}"

    def add_keywords(entries)
      IO.popen([*sudocmd('tee', '-a', keywords_file), { out: File::NULL }], 'w') { |io| io.puts entries }
    end

    def remove_keywords
      system(*sudocmd('rm', '-f', keywords_file), err: File::NULL)
    end

    # Emerge until it succeeds, fails for another reason than ~arch keywords, or the rounds run out.
    def emerge(*flags)
      c = @c
      rounds = 0
      loop do
        out, erc = emerge_once(*flags)
        return [out, erc] if erc.zero? || erc == 124 || rounds == KEYWORD_ROUNDS

        entries = BuildTest.keyword_entries(out) - c.accepted_keywords.to_a
        return [out, erc] if entries.empty?

        rounds += 1
        c.accepted_keywords = c.accepted_keywords.to_a + entries
        c.evidence.write('accepted-keywords.txt', c.accepted_keywords.join("\n") + "\n")
        Log.log "accepting #{entries.join(', ')} and retrying the emerge"
        add_keywords(entries)
      end
    end

    def emerge_once(*flags)
      c = @c; cfg = c.cfg
      # pretend first: if a heavy dependency would build from source (no matching binpkg on
      # the binhost), the real emerge would blow the op-timeout. Defer now, culprit named,
      # instead of burning the whole timeout on a build CI cannot finish.
      heavy = heavy_from_source
      raise Abort, "would build #{heavy.join(', ')} from source (no matching binpkg); this exceeds the CI op-timeout. Not a mechanical bump for CI -- needs a matching binpkg or the build box." unless heavy.empty?
      # emerge with CI's exact elog config so we gate the same way CI does.
      # LC_ALL=C so emerge_failed's English mask/blocker regex matches on any locale.
      cmd = ['timeout', cfg.op_timeout.to_s, cfg.sudo, 'env', 'LC_ALL=C',
             'PORTAGE_ELOG_CLASSES=qa warn error', 'PORTAGE_ELOG_SYSTEM=save',
             "PORTAGE_LOGDIR=#{ev('plog')}", 'emerge', '--oneshot', '--quiet', *flags, "=#{c.pkg}-#{c.newver}"].reject(&:empty?)
      out = IO.popen(cmd, err: [:child, :out], &:read).scrub
      erc = $?.exitstatus || (128 + ($?.termsig || 0)) # a signal-killed emerge is not nil
      c.evidence.write('emerge.log', out)
      [out, erc]
    end

    def install_and_smoke
      c = @c; cfg = c.cfg
      prepare_emerge
      out, erc = emerge
      return emerge_failed(out, erc) unless erc.zero?

      note_keywords
      # THE elog gate: a saved qa/warn/error elog from the BUMPED package fails the merge
      # (the go.mod-QA notice goes only to elog). Scope it to the package's own elog files
      # ("<cat>:<pn>-<ver>:<ts>.log") -- a dependency the emerge pulled in writes its own
      # elog (e.g. net-libs/nodejs' "source /etc/profile if you plan to use nodejs" postinst
      # notice), and gating on that would wrongly fail every bump that depends on it.
      # `-name` still catches recursive FEATURES=split-elog layouts. Anchor the VERSION too
      # ("<cat>:<pn>-<newver>*"): otherwise a sibling sharing the pn prefix in the same
      # category (dev-python/conda vs conda-libmamba-solver) is wrongly attributed to this bump.
      # match BOTH portage layouts so a split-elog host doesn't silently pass a real elog:
      #   default flat  -> elog/<cat>:<pn>-<newver>:<ts>.log   (basename carries cat:)
      #   split-elog    -> elog/<cat>/<pn>-<newver>:<ts>.log   (cat is a dir, basename has no cat:)
      found = `#{cfg.sudo} find #{ev('plog').shellescape}/elog -type f 2>/dev/null`.lines.map(&:chomp).reject(&:empty?)
      elog_files = found.select { |f| BuildTest.own_elog?(f, c.cat, c.pn, c.newver) }
      if elog_files.any?
        dump = elog_files.map { |f| `#{cfg.sudo} cat #{f.shellescape} 2>/dev/null` }.join
        puts dump.lines.first(25).join
        raise Escalate.new('emerge produced a qa/warn/error elog (fails the CI elog gate)',
                           c.evidence.dir) if BuildTest.elog_is_a_defect?(dump)

        Log.log 'elog is only the kernel-config notice a container always produces; not a defect'
      end
      smoke_version
      gui_probe if c.gui && !`command -v Xvfb 2>/dev/null`.strip.empty?
      qa_vdb
    ensure
      remove_keywords
    end

    # A user on stable keywords has to accept the same versions, so the PR names them.
    def note_keywords
      entries = @c.accepted_keywords.to_a
      return if entries.empty?

      (@c.info_notes ||= []) << "built with #{entries.join(', ')} in package.accept_keywords; stable users need the same"
    end

    def smoke_version
      c = @c
      c.smoke = 'installed; no version output matched NEWVER (verify manually)'
      # launchers first: a payload's node_modules/.bin scripts each take the full timeout per
      # flag before the real binary is reached
      (self.class.launchers(owned_files(c.pkg)) + bins(c.pkg)).uniq.each do |bin|
        %w[--version version -V].each do |vf|
          out, ok, = c.sh(bin, vf, timeout: 20)
          out = out.lines.first(3).join
          next unless out.include?(c.newver)
          line = out.lines.find { |l| l.include?(c.newver) }.to_s.strip
          c.smoke = "#{vf} ok: #{File.basename(bin)}: #{line}"
          # `app 2.0: fatal: template.dat missing` names the version but did not run the app
          @version_ok = ok
          Log.ok "emerge + smoke: #{c.smoke}"
          return
        end
      end
      Log.ok "emerge + smoke: #{c.smoke}"
    end

    def owned_files(pkg) = `qlist #{pkg.shellescape} 2>/dev/null`.lines.map(&:chomp)
    def bins(pkg) = owned_files(pkg).select { |l| l =~ %r{/s?bin/[^/]+$} }
    def gui_timeout = 15

    # ADVISORY headless GUI launch probe (never escalates): a GUI app can install
    # clean yet crash on start, so a launch under Xvfb catches a broken bump early.
    def gui_probe
      c = @c
      # own PID (not pkill Xvfb) so teardown never kills an unrelated host Xvfb
      xvfb = spawn('Xvfb', ':99', '-screen', '0', '1280x1024x24',
                   out: File::NULL, err: File::NULL)
      sleep 1
      res = 'no GUI binaries found'
      failed = false
      details = []
      self.class.gui_targets(owned_files(c.pkg)).each do |bin|
        fallback_ran = false
        perr, prc = gui_launch(bin)
        if perr =~ GUI_SANDBOX_REFUSAL
          fallback_ran = true
          perr, prc = gui_launch(bin, '--no-sandbox', '--disable-gpu')
        end
        outcome, launch_failed = self.class.gui_launch_outcome(bin, prc, perr, fallback_ran)
        details << <<~OUT
          binary: #{bin}
          exit status: #{prc.inspect}
          --no-sandbox fallback: #{fallback_ran ? 'used' : 'not used'}
          outcome: #{outcome}
          stderr tail:
          #{perr.lines.last(20).join}
        OUT
        (c.gui_failures ||= []) << [bin, outcome] if launch_failed
        @gui_launched = true if prc == 124 && !launch_failed
        res = outcome if launch_failed || !failed
        failed ||= launch_failed
        break if perr =~ GUI_MISSING_LIBRARY || GUI_STOP_STATUSES.include?(prc)
      end
      Process.kill('TERM', xvfb) rescue nil
      Process.wait(xvfb) rescue nil # synchronous teardown so display :99 is free for the next run
      detail_log = details.empty? ? "no GUI binaries found\n" : details.join("\n")
      c.evidence.write('gui-probe.log', detail_log)
      Log.log "GUI launch probe: #{res}"
      # one line per binary in the run log; the stderr tails stay in gui-probe.log so a
      # multi-binary package cannot bury the sweep's own output
      details.each { |d| Log.log "GUI launch probe: #{d.lines[0].to_s.chomp} -> #{d.lines[3].to_s.chomp}" }
      c.smoke = "#{c.smoke} | GUI launch probe: #{res}"
    end

    PROBE_USER = 'autobump-probe'

    # The CI job runs as root with HOME=/github/home owned by another uid. VS Code forks refuse
    # root, Firefox forks refuse a HOME they do not own, and Wails apps panic without a session
    # bus, so the probe drafted PRs for apps that work. Launch the app the way a desktop user
    # does: as an unprivileged user with its own home, inside a private session bus.
    def self.as_probe_user(cmd, uid:, user:, home:, session_bus: false)
      return cmd unless uid.zero? && home
      bus = session_bus ? %w[dbus-run-session --] : []
      ['runuser', '-u', user, '--', 'env', "HOME=#{home}", *bus, *cmd]
    end

    def probe_user_home
      return @probe_user_home if defined?(@probe_user_home)
      @probe_user_home = Process.uid.zero? ? create_probe_user : nil
    end

    def session_bus?
      if @session_bus.nil?
        @session_bus = !`command -v dbus-run-session 2>/dev/null`.strip.empty?
        Log.log 'GUI launch probe: dbus-run-session not found; launching without a session bus' unless @session_bus
      end
      @session_bus
    end

    def create_probe_user
      Etc.getpwnam(PROBE_USER).dir
    rescue ArgumentError
      out = begin
        IO.popen(['useradd', '-m', '-s', '/bin/sh', PROBE_USER], err: %i[child out], &:read).to_s.strip
      rescue SystemCallError => e
        e.message
      end
      begin
        Etc.getpwnam(PROBE_USER).dir
      rescue ArgumentError
        Log.log "GUI launch probe: useradd #{PROBE_USER} failed (#{out}); launching as root"
        nil
      end
    end

    # stderr only, stdout dropped; returns [stderr, exit status]
    def gui_launch(bin, *flags)
      cmd = self.class.as_probe_user(['env', 'DISPLAY=:99', 'LIBGL_ALWAYS_SOFTWARE=1', bin, *flags],
                                     uid: Process.uid, user: PROBE_USER, home: probe_user_home,
                                     session_bus: session_bus?)
      perr, _, prc = @c.sh(*cmd, timeout: gui_timeout, stderr_only: true, in: File::NULL)
      [perr.scrub, prc]
    end

    # linked-libs vs RDEPEND (source only). '>' undeclared-but-linked = missing dep
    # the bump may need -> escalate. '<' declared-but-unused = advisory, not blocking.
    def qa_vdb
      c = @c
      return Log.log('qa-vdb skipped: prebuilt payload (dlopen-heavy, RDEPEND vs NEEDED too noisy)') if c.payload
      return Log.log('qa-vdb not installed (app-portage/iwdevtools) - linked-libs/RDEPEND check skipped') \
        if `command -v qa-vdb 2>/dev/null`.strip.empty?
      out = `qa-vdb #{c.pkg.shellescape} 2>&1`.scrub.gsub(/\e\[[0-9;]*m/, '')
      c.evidence.write('qa-vdb.txt', out)
      if out =~ /(^|\s)>(\s|$)/
        puts out
        raise Escalate.new('qa-vdb: linked lib missing from RDEPEND', c.evidence.dir)
      elsif out =~ /(^|\s)<(\s|$)/
        puts out.lines.select { |l| l =~ /(^|\s)<(\s|$)/ }.join
        Log.log 'qa-vdb: droppable dep(s) above - advisory, not blocking the bump (pre-existing hygiene)'
      else
        Log.ok 'qa-vdb: RDEPEND matches linked libs'
      end
    end

    # emerge non-zero: a timeout or a local dep-resolution gap is not a defect ->
    # defer (Abort, exit 2) so the sweep/CI retries; a real compile failure escalates.
    def emerge_failed(out, erc)
      c = @c
      puts out.lines.last(20).join
      if erc == 124
        raise Abort, "emerge timed out (>#{c.cfg.op_timeout}s): heavy build, not a defect. Deferring."
      end
      # a USE change is a stable contract between the package and the profile: the same
      # emerge refuses the same way every run, so it is a maintainer's decision, not a retry
      if BuildTest.needs_use_change?(out)
        raise Escalate.new('emerge needs a USE change to resolve dependencies', c.evidence.dir)
      end
      if out =~ /have been masked|masked packages|required to complete your request|no ebuilds to satisfy|Blocked Packages|not be installed|autounmask/
        raise Abort, 'cannot smoke-test locally: dependency resolution needs a change here (overlay ~amd64 dep / PYTHON_TARGET / transitive USE). Not a bump defect; CI resolves it. Deferring.'
      end
      raise Escalate.new('emerge failed', c.evidence.dir)
    end
  end
end
