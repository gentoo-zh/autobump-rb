# frozen_string_literal: true
require 'shellwords'
module Autobump
  # Stage 8: PR. Push the branch (bail if a review PR is already open on it), open a
  # PR that cc's the package's github_account from overlay.toml, marks multi-arch
  # bumps draft, and notes GUI uncertainty and accepted differences.
  class PR
    OVERLAY_TOML = '.github/workflows/overlay.toml'
    # github_account is a login or a list of logins; Ruby has no TOML parser, python3 does.
    ACCOUNTS_PY = <<~'PY'
      import sys, tomllib
      with open(sys.argv[1], 'rb') as f:
          acct = tomllib.load(f).get(sys.argv[2], {}).get('github_account', [])
      print(' '.join('@' + a for a in ([acct] if isinstance(acct, str) else acct)))
    PY

    QUERY_TRIES = 3

    def self.workflow_push_refused?(output)
      output.match?(/refusing to allow a GitHub App to create or update workflow/)
    end

    # The PR numbers open for this head, or [nil, why] when gh could not answer. A blip in the
    # API is not worth a bump that is already built and committed, so ask again before giving up.
    def self.open_pr_for(upstream_repo, head)
      last = ''
      QUERY_TRIES.times do |attempt|
        out = IO.popen(['gh', 'pr', 'list', '--repo', upstream_repo, '--state', 'open',
                        '--head', head, '--json', 'number', '--jq', '.[].number'],
                       err: %i[child out], &:read)
        return [out, nil] if $?&.success?

        last = out.to_s.strip.lines.last.to_s.strip
        sleep(2 * (attempt + 1))
      end
      [nil, last.empty? ? 'gh failed' : last]
    end

    # A bump keyworded on an arch the PR CI does not build (amd64 and arm64 are) is opened as
    # a draft: those keywords are untested until a human says otherwise. So is one whose GUI launch probe
    # failed: reasonix-desktop merged five bumps that installed no Electron shell. So is one
    # that passed only because a rule accepted a difference it would otherwise escalate on:
    # a green build is not the review that difference needs.
    def self.create_args(repo:, head:, title:, body_file:, multiarch:, gui_failed: false, accepted: false)
      args = ['gh', 'pr', 'create', '--repo', repo, '--base', 'master',
              '--head', head, '--title', title, '--body-file', body_file]
      args << '--draft' unless draft_reasons(multiarch: multiarch, gui_failed: gui_failed, accepted: accepted).empty?
      args
    end

    # Why the PR is a draft, in the words the sweep copies into the issue's status comment
    def self.draft_reasons(multiarch:, gui_failed: false, accepted: false)
      [('only amd64 and arm64 were built' if multiarch),
       ('the GUI launch probe failed' if gui_failed),
       ('autobump accepted a difference' if accepted)].compact
    end

    PUSH_BACKOFF = [5, 15].freeze

    # GitHub failing on its side (a 5xx, a ref update that failed server-side), which the next
    # attempt can land
    def self.push_transient?(output)
      output.match?(Regexp.union(/Internal Server Error/, /fatal error in commit_refs/, /HTTP 5\d\d/,
                                 /returned error: 5\d\d/, /remote rejected[^\n]*\(failure\)/))
    end

    def initialize(ctx) = (@c = ctx)

    def run
      c = @c; cfg = c.cfg
      unless c.pr
        Log.log "committed on #{c.branch} - review, then: git push -u #{cfg.push_remote} #{c.branch} && gh pr create ..."
        return
      end
      owner = `git -C #{cfg.repo.shellescape} remote get-url #{cfg.push_remote.shellescape}`.strip
              .sub(/\.git$/, '').sub(%r{/$}, '').sub(%r{.*[:/]([^/]+)/[^/]+$}, '\1')
      head = owner == cfg.upstream_repo.split('/').first ? c.branch : "#{owner}:#{c.branch}"
      # a reviewer may have pushed fixups onto an open PR for this branch; do not clobber.
      # Ask about this branch (--head), not about the newest 30 open PRs gh lists by default.
      open, reason = PR.open_pr_for(cfg.upstream_repo, head)
      # a failed query proves nothing; pushing on it would force over the branch it was
      # supposed to protect
      raise Abort, "cannot tell whether #{c.branch} has an open PR: #{reason}; not pushing" if open.nil?
      unless open.strip.empty?
        Log.log "an open PR already exists for #{c.branch} - not pushing (would clobber review)"
        return
      end
      # plain --force, not --force-with-lease: a brand-new topic branch has no remote-tracking
      # ref, so bare --force-with-lease refuses with "stale info" and no PR is ever opened (this
      # is the common case -- every bump branch is new, and a fresh CI clone never fetched it).
      # The open-PR guard above already protects a branch under active review; a leftover branch
      # from an aborted prior attempt (no open PR) is safe to overwrite.
      # print the commit's file list before pushing. A rejected push names only the offending
      # path (GitHub's workflow-scope guard does exactly that), and the evidence dir is gone
      # with the CI container, so this is the only record of what the commit actually carried.
      puts `git -C #{cfg.repo.shellescape} show --oneline --stat HEAD`
      pushed, ok = push
      unless ok
        puts pushed
        # the App token cannot touch .github/workflows/**; no number of retries changes that
        raise Escalate.new('the bot cannot push this branch: it needs the App\'s workflows permission',
                           c.evidence.dir) if PR.workflow_push_refused?(pushed)

        raise Abort, 'push failed'
      end
      body = c.evidence.path('pr-body.md')
      File.write(body, pr_body)
      subj = `git -C #{cfg.repo.shellescape} log -1 --format=%s`.strip
      draft = { multiarch: c.multiarch, gui_failed: !c.gui_failures.to_a.empty?,
                accepted: !c.accepted_diffs.to_a.empty? }
      args = PR.create_args(repo: cfg.upstream_repo, head: head, title: subj, body_file: body, **draft)
      raise Abort, 'gh pr create failed' unless system(*args)
      reasons = PR.draft_reasons(**draft)
      Log.ok(reasons.empty? ? 'PR opened' : "PR opened (draft: #{reasons.join('; ')})")
    end

    private

    # a finished build is not thrown away for GitHub's hiccup; anything else (auth,
    # non-fast-forward, the workflows refusal) fails the same way on every attempt
    def push
      cfg = @c.cfg
      (0..PUSH_BACKOFF.size).each do |attempt|
        out = IO.popen(['git', '-C', cfg.repo, 'push', '-u', '--force', cfg.push_remote, @c.branch],
                       err: %i[child out], &:read)
        ok = $?&.success?
        return [out, ok] if ok || attempt == PUSH_BACKOFF.size || !PR.push_transient?(out)

        puts out
        Log.log "push failed on GitHub's side; retrying in #{PUSH_BACKOFF[attempt]}s"
        pause(PUSH_BACKOFF[attempt])
      end
    end

    def pause(seconds) = sleep(seconds)

    # PR body: terse checklist, English so every contributor can read it. Only the gates
    # that actually passed get a tick and only real caveats get a warning line -- no "nothing
    # changed" prose. The title is the gentoo `cat/pkg: ...` form.
    def pr_body
      c = @c
      lines = ["**`#{c.pkg}`** #{c.old_pvr} → #{c.newver} — nvchecker bump", '',
               '- [x] emerge build + install',
               '- [x] `pkgcheck scan --commits --net` clean',
               "- smoke: #{c.smoke}"]
      lines << rewrite_line if rewrite_line
      lines += diff_lines
      lines += gui_failure_lines
      lines += accepted_lines
      lines += info_lines
      meta = []
      meta << "Closes ##{c.issue}" if c.issue
      ccs = maintainer_ccs
      meta << "cc #{ccs}" unless ccs.empty?
      lines += ['', meta.join(' · ')] unless meta.empty?
      lines.join("\n") + "\n"
    end

    def gui_failure_lines
      failures = @c.gui_failures.to_a
      return [] if failures.empty?

      ['', 'Warning: the GUI launch probe failed, so this PR is a draft — launch the app before merging',
       *failures.map { |bin, outcome| "- `#{bin}`: #{outcome}" }]
    end

    # What a rule let through instead of escalating, one human-readable line each
    def accepted_lines
      accepted = @c.accepted_diffs.to_a
      return [] if accepted.empty?

      ['', 'Warning: autobump accepted these differences, so this PR is a draft — review them before merging',
       *accepted.map { |d| "- #{d}" }]
    end

    # What autobump changed or saw and the build already vouches for: information for the
    # reviewer, never a reason to open a draft
    def info_lines
      notes = @c.info_notes.to_a
      return [] if notes.empty?

      ['', 'Notes (information only, not a draft reason):', *notes.map { |n| "- #{n}" }]
    end

    # A rewritten variable is an opaque token a reviewer cannot check by eye, so the PR
    # carries where it came from and what it replaced.
    def rewrite_line
      f = @c.evidence.path('rewrite.txt')
      return nil unless File.exist?(f)
      v = File.read(f).lines.to_h { |l| l.chomp.split('=', 2) }
      "- rewrote `#{v['variable']}` #{v['old_value']} → #{v['new_value']} from #{v['source_url']}"
    end

    # The old→new diff. Both added and removed reflect the change, so show both in a collapsed
    # block (added = new files / new build options; removed = the breakage-risk side). Three
    # cases: old distfile gone -> can't compare; compared with no change; or there is a diff.
    # Version-renames and bundler content-hash asset churn are filtered out upstream -- only
    # STRUCTURAL changes reach here; the asset-churn count is noted so it is not silently hidden.
    def diff_lines
      c = @c
      return ['', "Warning: no old→new diff: upstream keeps only its latest release, so the old distfile (#{c.old_pvr}) 404s — check the payload before merging"] if c.old_distfile_missing
      return ['', "Warning: no old→new diff: `#{c.unpack_failed}` does not unpack even with the dependencies installed — check the payload before merging"] if c.unpack_failed
      kind = c.payload ? 'payload' : 'build-option surface'
      af   = c.payload ? 'tree-added-real.txt'   : 'surface-added.txt'
      rf   = c.payload ? 'tree-removed-real.txt' : 'surface-removed.txt'
      return ["- diff vs #{c.old_pvr}: #{kind} not compared (unpack needed build deps); the emerge build gate vouches"] \
        unless File.exist?(c.evidence.path(af))
      added = read_ev(af); removed = read_ev(rf)
      churn = read_ev('tree-churn-count.txt').first.to_i
      note = churn.positive? ? " · #{churn} bundled assets rebuilt" : ''
      if added.empty? && removed.empty?
        empty = c.payload ? "no structural payload changes#{note}" : 'no build-option surface changes'
        return ["- diff vs #{c.old_pvr}: #{empty}"]
      end
      cap = 120
      # removals first, then as many additions as fit: a removal is the side that can break the
      # package, so it must not sort past the cap behind a wall of additions. Removals are capped
      # too, or a release that drops thousands of files makes a body GitHub refuses (65536 chars).
      shown_removed = removed.first(cap)
      shown_added = added.first(cap - shown_removed.size)
      entries = shown_added.map { |p| [p, '+'] } + shown_removed.map { |p| [p, '-'] }
      # sort by path so related changes sit together: a rename shows -old/+new adjacent,
      # and same-directory changes cluster instead of scattering across an all-+/all-- split.
      entries.sort_by! { |p, _| p }
      diff = entries.map { |p, s| "#{s} #{p}" }
      diff << "… #{removed.size - shown_removed.size} more removals" if shown_removed.size < removed.size
      diff << "… #{added.size - shown_added.size} more additions" if shown_added.size < added.size
      ['', "**#{kind} diff vs #{c.old_pvr}** (+#{added.size}/-#{removed.size})#{note}",
       '<details><summary>show</summary>', '', '```diff', *diff, '```', '</details>']
    end

    def read_ev(name)
      p = @c.evidence.path(name)
      File.exist?(p) ? File.readlines(p).map(&:chomp).reject(&:empty?) : []
    end

    # The same people nvchecker's issue mentions: github_account in overlay.toml.
    def self.github_accounts(toml, pkg)
      return '' unless File.exist?(toml)
      out = IO.popen(['python3', '-c', ACCOUNTS_PY, toml, pkg], err: File::NULL, &:read)
      $?&.success? ? out.strip : ''
    end

    def maintainer_ccs = PR.github_accounts(File.join(@c.cfg.repo, OVERLAY_TOML), @c.pkg)
  end
end
