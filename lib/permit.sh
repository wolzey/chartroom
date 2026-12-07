# shellcheck shell=bash
# permit.sh - the permission broker: Claude approvals and agy pre-tool calls become cards.
#
# Every Claude worker chartroom launches carries three hooks (claude_settings_file):
#   PreToolUse        `hook <id> pre-tool`    guards (deny), grants and always rules (allow); a call
#                                             the commander must see is sent to a prompt ("ask"),
#                                             or, for a headless worker that has no prompt, held here
#   PermissionRequest `hook <id> permission`  a prompt Claude would show: the policy answers it, or
#                                             it becomes a card the hook waits on (CHARTROOM_PERMIT_WAIT
#                                             seconds, 900), then denies
#   PermissionDenied  `hook <id> denied`      auto mode's classifier refused a call: recorded, and a
#                                             card offers the commander to allow a retry
# agy uses one catch-all PreToolUse (agy_permit_hooks): it normalizes the payload and
# holds commander calls here directly; it has no PermissionRequest callback.
# The policy is lib/permit.jq, the one place its rules live. Its record sits under
# $CR_HOME/permits/<task>/, outside every directory the worker is given:
#   grants.json          the task's grants (push-branch, open-pr, merge-auto, comment-pr, prod-read)
#   <p-id>.json          a card: the call, why, the rule that sent it, the "always" pattern
#   <p-id>.answer.json   its answer, written once (noclobber): the first answer wins
#   <p-id>.late.json     an answer given after the card expired (a one-time pre-approval)
#   always.ndjson        "Always for this task" patterns
#   pre/<sig>            one-time pre-approvals of an exact call, by its signature
# Every outcome is a `permit:` line in the task's events.log, so the trail says who allowed what.
# close moves the directory into the task's record (tasks/<id>/permits), where nothing trusts it.

PERMIT_GRANTS='push-branch|open-pr|merge-auto|comment-pr|prod-read'
PERMIT_ANSWERS='once|always|deny'

permit_root() { printf '%s/permits' "$CR_HOME"; }
permit_wait_text() { if (( CR_PERMIT_WAIT % 60 == 0 )); then printf '%sm' "$((CR_PERMIT_WAIT / 60))"; else printf '%ss' "$CR_PERMIT_WAIT"; fi; }
permit_tdir() { printf '%s/permits/%s' "$CR_HOME" "$1"; }
permit_rulings_file() { printf '%s/rulings.ndjson' "$(permit_root)"; }
permit_rulings_cache() { printf '%s/.live-ruling-rules.json' "$(permit_root)"; }
permit_rulings_invalidate() { rm -f "$(permit_rulings_cache)" 2>/dev/null || true; }

# Content fingerprint of rulings.log + permits/rulings.ndjson so a concurrent retire/supersede
# can never leave a stale cache trusted (even within the same second or across a racing rebuild).
permit_rulings_fingerprint() {
  local lf rf s1="none" s2="none"
  lf="$(rules_file)"; rf="$(permit_rulings_file)"
  [[ -f "$lf" ]] && s1="$(cksum "$lf" 2>/dev/null | awk '{print $1 ":" $2}' || echo err)"
  [[ -f "$rf" ]] && s2="$(cksum "$rf" 2>/dev/null | awk '{print $1 ":" $2}' || echo err)"
  printf '%s|%s' "$s1" "$s2"
}

# Live ruling-backed permit rules (Stage 1): latest non-removed spec per ruling in
# $CR_HOME/permits/rulings.ndjson whose ruling id is still live in rulings.log.
# Cached under permits/ (which guard:store protects) with a content fingerprint inside the cache.
permit_ruling_rules_json() {
  local rf cache fp1 fp2 cached_fp live out payload
  rf="$(permit_rulings_file)"
  [[ -s "$rf" ]] || { echo '[]'; return 0; }
  cache="$(permit_rulings_cache)"
  fp1="$(permit_rulings_fingerprint)"
  if [[ -f "$cache" ]]; then
    cached_fp="$(jq -r '.fp // ""' "$cache" 2>/dev/null || true)"
    if [[ -n "$cached_fp" && "$cached_fp" == "$fp1" ]]; then
      jq -c '.rules // []' "$cache" 2>/dev/null && return 0
    fi
  fi
  live="$(rules_live_json 2>/dev/null || echo '[]')"
  out="$(jq -R -s -c --argjson live "$live" '
    ([$live[].id] | map({key: ., value: true}) | from_entries) as $ok
    | [split("\n")[] | fromjson? | select(type == "object" and (.ruling | type) == "string")]
    | reduce .[] as $r ({}; .[$r.ruling] = $r)
    | [.[] | select((.removed != true) and ($ok[.ruling] == true) and (.match | type) == "object")]' "$rf" 2>/dev/null)" || out='[]'
  fp2="$(permit_rulings_fingerprint)"
  if [[ "$fp1" == "$fp2" ]]; then
    mkdir -p "$(permit_root)"
    payload="$(jq -cn --arg fp "$fp1" --argjson rules "$out" '{fp: $fp, rules: $rules}')"
    local ctmp
    ctmp="$(mktemp "$cache.tmp.XXXXXX" 2>/dev/null || true)"
    if [[ -n "$ctmp" ]]; then
      if printf '%s\n' "$payload" >"$ctmp" 2>/dev/null; then
        mv "$ctmp" "$cache" 2>/dev/null || rm -f "$ctmp" 2>/dev/null
      else
        rm -f "$ctmp" 2>/dev/null
      fi
    fi
  fi
  printf '%s' "$out"
}

permit_grants_json() { # <id>
  local f; f="$(permit_tdir "$1")/grants.json"
  if [[ -s "$f" ]]; then jq -c 'if type == "array" then . else [] end' "$f" 2>/dev/null || echo '[]'; else echo '[]'; fi
}
permit_always_json() { # <id>
  local f; f="$(permit_tdir "$1")/always.ndjson"
  if [[ -s "$f" ]]; then jq -s -c '[.[] | select(type == "object")]' "$f" 2>/dev/null || echo '[]'; else echo '[]'; fi
}

# A call's signature: the tool and its input, less the parts that do not change what it does.
permit_sig() { # <tool> <input json>
  jq -cS --arg t "$1" '{t: $t, i: (. | if type == "object" then del(.description, .timeout, .run_in_background, .dangerouslyDisableSandbox) else . end)}' <<<"$2" | text_sig
}

# 8 hex digits at random: a worker on a device (or in another home) makes its cards' ids where this
# home's cannot be seen, and they come here under its task. Not an id any card here ever had, a
# closed task's included: the app keeps what it told the commander of by id.
permit_new_id() {
  local t
  while :; do
    t="p-$(rand_hex4)$(rand_hex4)"
    compgen -G "$(permit_root)/*/$t.json" >/dev/null || compgen -G "$CR_HOME/tasks/*/permits/$t.json" >/dev/null || { printf '%s' "$t"; return; }
  done
}
# A card by its id, or <task>/<p-id> (the task's id or short id), into PR_TASK and PR_ID. An id two
# tasks have is the one card of them still open; with none or several open it is refused, never
# guessed: an answer lets a call run. 1, with the reason in PR_ERR, for no card or no telling.
permit_ref() { # <p-id | task/p-id>
  local ref="$1" t f st hits=() open=()
  PR_TASK=""; PR_ID="${ref##*/}"; PR_ERR="no such permission card: $ref"
  [[ "$PR_ID" =~ ^p-[0-9a-f]{4,16}$ ]] || return 1
  if [[ "$ref" == */* ]]; then
    t="${ref%/*}"
    [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    [[ -f "$(permit_tdir "$t")/$PR_ID.json" ]] || t="$(cmd_resolve "$t" 2>/dev/null)" || { PR_ERR="no such task: ${ref%/*} (or more than one); chartroom permit ls shows each card's task"; return 1; }
    [[ -n "$t" && -f "$(permit_tdir "$t")/$PR_ID.json" ]] || return 1
    PR_TASK="$t"; return 0
  fi
  for f in "$(permit_root)"/*/"$PR_ID.json"; do
    [[ -f "$f" ]] || continue
    f="${f%/*}"; hits+=("${f##*/}")
  done
  (( ${#hits[@]} > 0 )) || return 1
  if (( ${#hits[@]} == 1 )); then PR_TASK="${hits[0]}"; return 0; fi
  PR_ERR="${#hits[@]} tasks have a permission card $PR_ID; name one:"
  for t in "${hits[@]}"; do
    st="$(permit_rows "$t" 1 | jq -r --arg p "$PR_ID" 'select(.id == $p) | .state')"
    [[ "$st" == open ]] && open+=("$t")
    PR_ERR+=" $t/$PR_ID ($st)"
  done
  (( ${#open[@]} == 1 )) || return 1
  PR_TASK="${open[0]}"
}

# 0 when $1 is a permission card on disk. 1 when no card has this id and a task does:
# a one-letter title slugifies to p-, so the id looks like a card. 2 otherwise.
permit_id_kind() { # <id>
  [[ "$1" =~ ^p-[0-9a-f]{4,16}$ ]] || return 2
  permit_ref "$1" && return 0
  task_exists "$1" && return 1
  return 2
}
# Close, accept and todo done refuse this id as a permission card only when a card
# has it (return 0). A task with this id and no card is the task (return 1). No card
# and no task (return 2) is the same refusal as any other missing task.
permit_answer_not_close() { # <id>
  local k=0
  [[ "$1" =~ ^p-[0-9a-f]{4,16}$ ]] || return 1
  permit_id_kind "$1" || k=$?
  case "$k" in
    0) return 0 ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
}

# The decision a permission card stands in for: the task's last event, and only when that
# event is a decision. An earlier decision the task has moved on from is not one.
# `permit:` lines are already left out of that event (status_rows).
permit_open_decision() { # <task id>
  local last
  last="$(status_rows --id "$1" | jq -r 'select(type == "object") | .last_event // .last // empty')" || true
  [[ "$last" == "decision: "* ]] || return 0
  printf '%s\n' "${last#decision: }"
}

# The call as one short phrase for events and cards: Bash "<command>", Edit <path>, or the tool.
permit_desc() { # <tool> <input json>
  jq -r --arg t "$1" '
    def cap(n): gsub("[[:space:]]+"; " ") | if length > n then .[0:n] + "..." else . end;
    if $t == "Bash" then "Bash \"\(.command // "" | cap(160))\""
    elif (.file_path // .notebook_path // .path // "") != "" then "\($t) \(.file_path // .notebook_path // .path)"
    elif (.url // "") != "" then "\($t) \(.url | cap(120))"
    else $t end' <<<"$2" 2>/dev/null || printf '%s' "$1"
}

# Inspect any nested (or external) git repository that a Bash command may enter or stage, any
# gitlinked submodule in the worktree's index/.gitmodules/modules, any npm --prefix with an
# etc/npmrc, or any write destination resolving through a symlink into .git or etc/npmrc, without
# running git itself (which would execute core.fsmonitor, core.pager, diff.external, etc.).
# Prints a short reason when:
# - cwd or a cd/git target is inside a nested repo with a non-inert config key, unreadable config,
#   active hook, or unsafe gitlink (for ANY command, since tools like `go build` run git VCS stamping);
# - a git/hub command runs in the worktree while a gitlink in .git/index (mode 160000), .gitmodules,
#   or .git/modules has an unsafe config or active hook (no directory-count cap on plain git status);
# - a git add/stage/update-index --add command stages a nested repo as a gitlink;
# - an npm/npx --prefix / -C target contains etc/npmrc (or is created earlier on the same line);
# - a redirect or copy/move/write/link destination resolves through a symlink into .git or etc/npmrc;
# - a git/hub or git-running tool enters a nested-repo or missing target after an earlier real command.
# Prints nothing otherwise.
permit_nested_git_config() { # <wt> <cwd> <cmd> [project]
  local wt="$1" cwd="$2" cmd="$3" proj="${4:-}" eval_secs
  [[ -n "$cwd" ]] || cwd="$wt"
  # Fast path (provably sound): ONLY when cwd is the worktree root AND the raw command contains NO
  # quotes, backslashes, expansions, braces, globs, output redirects, tildes, or newlines (so words
  # cannot be disguised like g\it, c''d, -"C", ~+/ev, or split across lines) AND no git/hub,
  # git-running tool, directory-changing, or write command appears.
  if [[ "$cmd" != *[\'\"\\\$\`\{\*\?\[\>\~$'\n']* ]] && [[ "$cwd" == "$wt" ]]; then
    if [[ ! "$cmd" =~ (^|[^A-Za-z0-9_-])(-C|(git|hub|gh|jj|tig|lazygit|go|npm|npx|pnpm|pnpx|yarn|bun|bunx|cargo|pip|pip3|uv|poetry|hatch|pdm|flit|python|python3|pytest|tox|pre-commit|lefthook|husky|cd|pushd|--chdir|--git-dir|--work-tree|GIT_DIR|GIT_WORK_TREE|--prefix|--cwd|--directory|--dir|cp|mv|ln|install|rsync|tee|touch|dd|chmod|chown|truncate|sed|perl|sort|patch)([^A-Za-z0-9_]|$)) ]]; then
      return 0
    fi
  fi
  permit_eval_secs eval_secs
  PERMIT_NG_WT="$wt" PERMIT_NG_CWD="$cwd" PERMIT_NG_CMD="$cmd" PERMIT_NG_PROJ="$proj" PERMIT_NG_TIMEOUT="$eval_secs" perl -MCwd=realpath -MPOSIX -e '
    use strict;
    use warnings;
    my $child_pid;
    $SIG{ALRM} = sub {
      kill "TERM", $child_pid if defined $child_pid;
      exit 142;
    };
    POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), POSIX::SigSet->new(POSIX::SIGALRM()));
    my $ng_timeout = $ENV{PERMIT_NG_TIMEOUT} // 20;
    $ng_timeout = 20 unless $ng_timeout =~ /^[1-9][0-9]*$/ && $ng_timeout <= 30;
    alarm($ng_timeout);

    my $wt   = $ENV{PERMIT_NG_WT} // "";
    my $cwd  = $ENV{PERMIT_NG_CWD} // $wt;
    my $cmd  = $ENV{PERMIT_NG_CMD} // "";
    my $proj = $ENV{PERMIT_NG_PROJ} // "";
    my $home = $ENV{HOME} // "";

    my %inert = map { $_ => 1 } qw(
      core.repositoryformatversion core.filemode core.bare core.logallrefupdates
      core.ignorecase core.precomposeunicode core.worktree core.symlinks
      core.autocrlf core.safecrlf core.eol core.quotepath core.longpaths
      core.protecthfs core.protectntfs core.fscache core.untrackedcache
      core.splitindex core.sparsecheckout core.sparsecheckoutcone core.commitgraph
      core.abbrev core.excludesfile
      user.name user.email user.signingkey
      init.defaultbranch
      branch.remote branch.merge branch.rebase branch.description
      branch.autosetupmerge branch.autosetuprebase branch.vscode-merge-base branch.gh-merge-base
      remote.url remote.fetch remote.pushurl remote.tagopt remote.mirror remote.prune remote.prunetags
      fetch.prune fetch.prunetags fetch.recursesubmodules
      pull.rebase pull.ff
      push.default push.autosetupremote
      merge.ff merge.conflictstyle
      rebase.autosquash rebase.autostash
      status.showuntrackedfiles status.submodulesummary
      log.date log.decorate log.abbrevcommit
      format.pretty
      extensions.objectformat extensions.refstorage
      submodule.active submodule.url submodule.branch submodule.ignore submodule.recurse
    );

    sub norm_rel {
      my ($base, $p) = @_;
      return "" if !defined($p) || $p eq "";
      if ($p eq "~") { $p = $home; }
      elsif ($p =~ m{^~/(.*)$}) { $p = "$home/$1"; }
      return $p if $p =~ m{^/};
      return "$base/$p";
    }

    sub gitdir_of_root {
      my ($dir) = @_;
      if (-e "$dir/.git" || -l "$dir/.git") {
        if (-d "$dir/.git") {
          my $r = realpath("$dir/.git");
          return defined($r) ? $r : "__UNREADABLE__";
        }
        if (-f "$dir/.git") {
          open my $fh, "<", "$dir/.git" or return "__UNREADABLE__";
          my $line = <$fh>;
          close $fh;
          return "__UNREADABLE__" unless defined($line) && $line =~ /^gitdir:\s*(.+?)\s*$/;
          my $t = norm_rel($dir, $1);
          my $r = realpath($t);
          return defined($r) ? $r : "__UNREADABLE__";
        }
        return "__UNREADABLE__";
      }
      if (-f "$dir/HEAD" && -f "$dir/config" && -d "$dir/objects") {
        my $r = realpath($dir);
        return defined($r) ? $r : "__UNREADABLE__";
      }
      return undef;
    }

    sub commondir_of {
      my ($gd) = @_;
      return undef unless defined($gd) && $gd ne "__UNREADABLE__";
      if (-e "$gd/commondir" || -l "$gd/commondir") {
        return "__UNREADABLE__" unless -f "$gd/commondir";
        open my $fh, "<", "$gd/commondir" or return "__UNREADABLE__";
        my $c = <$fh>;
        close $fh;
        return "__UNREADABLE__" unless defined $c;
        $c =~ s/^\s+|\s+$//g;
        my $r = realpath(norm_rel($gd, $c));
        return defined($r) ? $r : "__UNREADABLE__";
      }
      return $gd;
    }

    my $wt_real     = ($wt ne "" && -d $wt) ? realpath($wt) : undef;
    my $wt_gd       = defined($wt_real) ? gitdir_of_root($wt_real) : undef;
    my $wt_common   = commondir_of($wt_gd);
    my $proj_real   = ($proj ne "" && -d $proj) ? realpath($proj) : undef;
    my $proj_gd     = defined($proj_real) ? gitdir_of_root($proj_real) : undef;
    my $proj_common = commondir_of($proj_gd);

    # Round-5 P2-2: verify the worktree own `.git` pointer has not been repointed (e.g. by
    # `tar xf` writing `.git` containing `gitdir: eg`).
    sub check_wt_gitdir {
      return undef unless defined($wt_real) && (-e "$wt_real/.git" || -l "$wt_real/.git");
      return "worktree .git pointer is unreadable" if !defined($wt_gd) || $wt_gd eq "__UNREADABLE__";
      if (defined($proj_real) && $wt_real ne $proj_real) {
        if ($wt_gd eq $wt_real || index($wt_gd, "$wt_real/") == 0) {
          return "worktree .git pointer points inside worktree: $wt_gd";
        }
        if (defined($proj_common) && $proj_common ne "__UNREADABLE__"
            && index($wt_gd, "$proj_common/worktrees/") != 0) {
          return "worktree .git pointer does not match project gitdir: $wt_gd";
        }
      } elsif (-f "$wt_real/.git" && ($wt_gd eq $wt_real || index($wt_gd, "$wt_real/") == 0)) {
        return "worktree .git pointer points inside worktree: $wt_gd";
      }
      return undef;
    }

    # Scan a git config value (or continuation line) using git config.c rules:
    # - unquoted # or ; starts a comment that ALWAYS ends at the newline (trailing \ inside a
    #   comment is NEVER a line continuation)
    # - trailing \ outside a comment (whether inside or outside double quotes) continues the line
    # - fail closed on unterminated double quote or unrecognized escape
    sub scan_cfg_val {
      my ($s, $in_q) = @_;
      my $len = length($s);
      my $i = 0;
      while ($i < $len) {
        my $ch = substr($s, $i, 1);
        if ($in_q) {
          if ($ch eq "\\") {
            return (1, 1, undef) if $i == $len - 1;
            my $nx = substr($s, $i + 1, 1);
            return (0, 0, "bad escape") unless $nx =~ /^["\\ntb]$/;
            $i += 2;
            next;
          }
          if ($ch eq "\"") { $in_q = 0; }
          $i++;
        } else {
          if ($ch eq "#" || $ch eq ";") {
            return (0, 0, undef);
          }
          if ($ch eq "\\") {
            return (1, 0, undef) if $i == $len - 1;
            my $nx = substr($s, $i + 1, 1);
            return (0, 0, "bad escape") unless $nx =~ /^["\\ntb]$/;
            $i += 2;
            next;
          }
          if ($ch eq "\"") { $in_q = 1; }
          $i++;
        }
      }
      return (0, 0, "unterminated quote") if $in_q;
      return (0, 0, undef);
    }

    sub check_cfg_file {
      my ($cfg) = @_;
      return undef unless -e $cfg || -l $cfg;
      return "$cfg: not a regular file" unless -f $cfg;
      open my $fh, "<", $cfg or return "$cfg: unreadable";
      my ($sec, $cont, $in_q) = ("", 0, 0);
      while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        if ($cont) {
          my $err;
          ($cont, $in_q, $err) = scan_cfg_val($line, $in_q);
          if (defined $err) { close $fh; return "$cfg: $err"; }
          next;
        }
        $line =~ s/^\s+//;
        next if $line eq "" || $line =~ /^[#;]/;
        while ($line =~ /^\[/) {
          if ($line =~ s/^\[([A-Za-z0-9.-]+)(?:\s+"(?:[^"\\]|\\.)*")?\s*\]\s*//) {
            $sec = lc($1);
            $sec =~ s/\..*$//;
          } else {
            close $fh;
            return "$cfg: unparseable section";
          }
        }
        next if $line eq "" || $line =~ /^[#;]/;
        if ($line =~ /^([A-Za-z][A-Za-z0-9-]*)\s*(?:=(.*)|([#;].*)?)$/) {
          my $key = lc($1);
          my $rhs = defined($2) ? $2 : "";
          my $full = "$sec.$key";
          unless ($inert{$full} || $sec eq "color" || $sec eq "advice") {
            close $fh;
            return "$cfg: $full";
          }
          if (defined $2) {
            my $err;
            ($cont, $in_q, $err) = scan_cfg_val($rhs, 0);
            if (defined $err) { close $fh; return "$cfg: $err"; }
          }
        } else {
          close $fh;
          return "$cfg: unparseable line";
        }
      }
      close $fh;
      return "$cfg: unterminated continuation" if $cont || $in_q;
      return undef;
    }

    my %visited_gd;
    sub check_modules_dir {
      my ($mdir) = @_;
      return undef unless -d $mdir;
      my @mq = ($mdir);
      my $mcount = 0;
      while (@mq) {
        my $md = shift @mq;
        return "$mdir: too many directories" if ++$mcount > 500;
        if (-f "$md/HEAD" && -f "$md/config") {
          my $mgd = realpath($md);
          my $r = check_gitdir(defined($mgd) ? $mgd : "__UNREADABLE__", undef);
          return $r if defined $r;
          next;
        }
        opendir my $dh, $md or return "$md: unreadable";
        while (my $e = readdir($dh)) {
          next if $e eq "." || $e eq "..";
          my $sub = "$md/$e";
          push @mq, $sub if -d $sub && !-l $sub;
        }
        closedir $dh;
      }
      return undef;
    }

    # Parse a git binary index file (versions 2, 3, and 4; SHA-1 or SHA-256) and return all
    # mode-160000 (gitlink) paths without walking the worktree or invoking git.
    sub hash_len_of {
      my ($gd) = @_;
      return 20 unless defined($gd) && $gd ne "__UNREADABLE__";
      my @cfgs = ("$gd/config");
      my $cd = commondir_of($gd);
      push @cfgs, "$cd/config" if defined($cd) && $cd ne "__UNREADABLE__" && $cd ne $gd;
      for my $cf (@cfgs) {
        next unless -f $cf;
        if (open my $fh, "<", $cf) {
          while (my $l = <$fh>) {
            if ($l =~ /^\s*objectformat\s*=\s*sha256\b/i) { close $fh; return 32; }
          }
          close $fh;
        }
      }
      return 20;
    }

    sub parse_index_gitlinks {
      my ($idx, $hash_len) = @_;
      return ([], undef) unless -e $idx || -l $idx;
      return ([], "$idx: not a regular file") unless -f $idx;
      open my $fh, "<:raw", $idx or return ([], "$idx: unreadable");
      local $/;
      my $buf = <$fh>;
      close $fh;
      return ([], "$idx: unreadable") unless defined $buf;
      my $len = length($buf);
      return ([], "$idx: truncated header") if $len < 12;
      my ($sig, $ver, $count) = unpack("a4NN", substr($buf, 0, 12));
      return ([], "$idx: bad signature") unless $sig eq "DIRC";
      return ([], "$idx: unsupported index version $ver") unless $ver == 2 || $ver == 3 || $ver == 4;
      my $pos = 12;
      my $prev = "";
      my @links;
      for (my $i = 0; $i < $count; $i++) {
        my $start = $pos;
        my $hdr_len = 40 + $hash_len + 2;
        return ([], "$idx: truncated entry") if $pos + $hdr_len > $len;
        my $mode = unpack("N", substr($buf, $pos + 24, 4));
        my $flags = unpack("n", substr($buf, $pos + 40 + $hash_len, 2));
        $pos += $hdr_len;
        if ($ver >= 3 && ($flags & 0x4000)) {
          return ([], "$idx: truncated extended flags") if $pos + 2 > $len;
          $pos += 2;
        }
        my $path;
        if ($ver == 4) {
          return ([], "$idx: truncated v4 varint") if $pos >= $len;
          my $b = ord(substr($buf, $pos++, 1));
          my $strip = $b & 0x7f;
          while ($b & 0x80) {
            return ([], "$idx: truncated v4 varint") if $pos >= $len;
            $b = ord(substr($buf, $pos++, 1));
            $strip = (($strip + 1) << 7) | ($b & 0x7f);
          }
          my $nul = index($buf, "\0", $pos);
          return ([], "$idx: unterminated v4 name") if $nul < 0;
          my $suf = substr($buf, $pos, $nul - $pos);
          my $keep = length($prev) - $strip;
          return ([], "$idx: bad v4 prefix") if $keep < 0;
          $path = substr($prev, 0, $keep) . $suf;
          $prev = $path;
          $pos = $nul + 1;
        } else {
          my $nlen = $flags & 0x0fff;
          my $nul;
          if ($nlen < 0x0fff && $pos + $nlen < $len && substr($buf, $pos + $nlen, 1) eq "\0") {
            $nul = $pos + $nlen;
          } else {
            $nul = index($buf, "\0", $pos);
          }
          return ([], "$idx: unterminated name") if $nul < 0;
          $path = substr($buf, $pos, $nul - $pos);
          my $raw_len = ($nul - $start) + 1;
          $pos = $start + (($raw_len + 7) & ~7);
        }
        if (($mode & 0170000) == 0160000) {
          push @links, $path;
        }
      }
      return (\@links, undef);
    }

    sub gitmodules_paths {
      my ($root) = @_;
      my @paths;
      return @paths unless defined($root) && -f "$root/.gitmodules";
      if (open my $fh, "<", "$root/.gitmodules") {
        while (my $line = <$fh>) {
          $line =~ s/\r?\n$//;
          if ($line =~ /^\s*path\s*=\s*(.+?)\s*$/) {
            my $p = $1;
            $p =~ s/\s*[#;].*$// unless $p =~ /^"/;
            if ($p =~ /^"(.*)"$/) { $p = $1; }
            push @paths, $p if $p ne "";
          }
        }
        close $fh;
      }
      return @paths;
    }

    # Inspect ONLY gitlinked submodules of a repository: <gitdir>/modules, <commondir>/modules,
    # mode-160000 entries in <gitdir>/index (and sharedindex.*), and paths in <root>/.gitmodules.
    # Never walks arbitrary worktree directories or fails closed on a directory count.
    sub check_repo_gitlinks {
      my ($gd, $repo_root) = @_;
      return undef if !defined($gd) || $gd eq "__UNREADABLE__";
      my $cd = commondir_of($gd);
      for my $md ("$gd/modules", (defined($cd) && $cd ne "__UNREADABLE__" && $cd ne $gd ? "$cd/modules" : ())) {
        my $mr = check_modules_dir($md);
        return $mr if defined $mr;
      }
      return undef unless defined($repo_root) && -d $repo_root;
      my $hlen = hash_len_of($gd);
      my @idx_files = ("$gd/index");
      for my $dir ($gd, (defined($cd) && $cd ne "__UNREADABLE__" && $cd ne $gd ? $cd : ())) {
        if (opendir my $dh, $dir) {
          while (my $e = readdir($dh)) {
            push @idx_files, "$dir/$e" if $e =~ /^sharedindex\.[0-9a-fA-F]+$/;
          }
          closedir $dh;
        }
      }
      my %gl_seen;
      my @gl_paths;
      for my $ix (@idx_files) {
        next unless -e $ix || -l $ix;
        my ($links, $err) = parse_index_gitlinks($ix, $hlen);
        return $err if defined $err;
        for my $rel (@$links) {
          push @gl_paths, $rel unless $gl_seen{$rel}++;
        }
      }
      if ((-e "$repo_root/.gitmodules" || -l "$repo_root/.gitmodules") && !-f "$repo_root/.gitmodules") {
        return "$repo_root/.gitmodules: not a regular file";
      }
      for my $rel (gitmodules_paths($repo_root)) {
        push @gl_paths, $rel unless $gl_seen{$rel}++;
      }
      for my $rel (@gl_paths) {
        my $sub = "$repo_root/$rel";
        next unless -d $sub && !-l $sub;
        my $cgd = gitdir_of_root($sub);
        if (defined $cgd && (!defined($wt_gd) || $cgd ne $wt_gd)) {
          my $r = check_gitdir($cgd, $sub);
          return $r if defined $r;
        }
      }
      return undef;
    }

    sub check_gitdir {
      my ($gd, $repo_root) = @_;
      return "unreadable gitdir" if !defined($gd) || $gd eq "__UNREADABLE__";
      return undef if $visited_gd{$gd}++;
      for my $cf ("$gd/config", "$gd/config.worktree") {
        my $r = check_cfg_file($cf);
        return $r if defined $r;
      }
      if (-f "$gd/commondir") {
        my $cd = commondir_of($gd);
        return "$gd/commondir: unreadable" if !defined($cd) || $cd eq "__UNREADABLE__";
        if ((!defined($wt_common) || $cd ne $wt_common) && (!defined($wt_gd) || $cd ne $wt_gd)) {
          my $r = check_cfg_file("$cd/config");
          return $r if defined $r;
        }
      }
      my $hooks = "$gd/hooks";
      if (-l $hooks) { return "$hooks: symlink"; }
      if (-d $hooks) {
        opendir my $dh, $hooks or return "$hooks: unreadable";
        while (my $e = readdir($dh)) {
          next if $e eq "." || $e eq ".." || $e =~ /\.sample$/;
          closedir $dh;
          return "$hooks/$e";
        }
        closedir $dh;
      }
      return check_repo_gitlinks($gd, $repo_root);
    }

    sub check_dir {
      my ($d) = @_;
      return undef if !defined($d) || $d eq "" || !-e $d;
      if (-f $d) {
        $d =~ s|/[^/]+$||;
        $d = "/" if $d eq "";
      }
      my $p = realpath($d);
      return undef unless defined $p;
      while (1) {
        return undef if defined($wt_real) && $p eq $wt_real;
        my $gd = gitdir_of_root($p);
        if (defined $gd) {
          return undef if defined($wt_gd) && $gd eq $wt_gd;
          return check_gitdir($gd, $p);
        }
        last if $p eq "/";
        $p =~ s|/[^/]+$||;
        $p = "/" if $p eq "";
      }
      return undef;
    }

    sub is_nested_repo_dir {
      my ($d) = @_;
      return 0 if !defined($d) || $d eq "" || !-e $d;
      if (-f $d) {
        $d =~ s|/[^/]+$||;
        $d = "/" if $d eq "";
      }
      my $p = realpath($d);
      return 0 unless defined $p;
      while (1) {
        return 0 if defined($wt_real) && $p eq $wt_real;
        my $gd = gitdir_of_root($p);
        if (defined $gd) {
          return 0 if defined($wt_gd) && $gd eq $wt_gd;
          return 1;
        }
        last if $p eq "/";
        $p =~ s|/[^/]+$||;
        $p = "/" if $p eq "";
      }
      return 0;
    }

    sub in_worktree_repo {
      my ($d) = @_;
      return 0 unless defined($wt_real) && defined($d) && $d ne "" && -e $d;
      if (-f $d) {
        $d =~ s|/[^/]+$||;
        $d = "/" if $d eq "";
      }
      my $p = realpath($d);
      return 0 unless defined $p;
      while (1) {
        return 1 if $p eq $wt_real;
        my $gd = gitdir_of_root($p);
        if (defined $gd) {
          return (defined($wt_gd) && $gd eq $wt_gd) ? 1 : 0;
        }
        last if $p eq "/";
        $p =~ s|/[^/]+$||;
        $p = "/" if $p eq "";
      }
      return 0;
    }

    # Resolve a write destination through symlinks (including dangling final symlinks) so writing
    # through `ln -s sub_clean/.git gl; cp stage/config gl/` is caught before hitting disk.
    sub resolve_write_path {
      my ($p) = @_;
      return undef if !defined($p) || $p eq "";
      $p =~ s|/+|/|g;
      $p =~ s|/$|| if length($p) > 1;
      my @tail;
      my $cur = $p;
      my $hops = 0;
      while ($hops < 16) {
        if (-l $cur) {
          my $link = readlink($cur);
          return undef unless defined $link;
          my $parent = $cur;
          $parent =~ s|/[^/]+$||;
          $parent = "/" if $parent eq "";
          $cur = norm_rel($parent, $link);
          $cur =~ s|/+|/|g;
          $cur =~ s|/$|| if length($cur) > 1;
          $hops++;
          next;
        }
        if (-e $cur) {
          my $r = realpath($cur);
          return undef unless defined $r;
          return @tail ? "$r/" . join("/", @tail) : $r;
        }
        last if $cur eq "/" || $cur !~ m|/|;
        $cur =~ s|/([^/]+)$||;
        unshift @tail, $1;
        $cur = "/" if $cur eq "";
      }
      return undef;
    }

    sub is_resolved_git_control {
      my ($rp) = @_;
      return 0 unless defined($rp) && $rp ne "";
      return 1 if $rp =~ m{/\.git(?:/(?:config|config\.worktree|hooks(?:/|$)|worktrees/[^/]+/(?:config|config\.worktree|hooks(?:/|$))|modules(?:/|$))|$)}i;
      return 1 if $rp =~ m{(?:^|/)etc/npmrc$}i;
      return 1 if defined($wt_gd) && $wt_gd ne "__UNREADABLE__" && ($rp eq $wt_gd || index($rp, "$wt_gd/") == 0);
      return 1 if -f "$rp/HEAD" && -d "$rp/objects";
      if ($rp =~ m{^(.*)/(?:config|config\.worktree|hooks)(?:/|$)}i) {
        my $par = $1 || "/";
        return 1 if -f "$par/HEAD" && -d "$par/objects";
      }
      return 0;
    }

    sub tokenize {
      my ($s) = @_;
      my @toks;
      while ($s =~ /\G(?:[ \t\r]+|(#[^\n]*)|(\d*>&\d+|\d*>&-|\d*<&[\d-]+)|(&&|\|\||[;|&()\n])|(\d*(?:>>|>\||<>|>)|&>>|&>)|((?:[^\s;&|()>\n'\''"\\]|\\.|'\''[^'\'']*'\''|"(?:[^"\\]|\\.)*")+)|(\S+))/gc) {
        if (defined $1 || defined $2) { next; }
        elsif (defined $3) { push @toks, $3; }
        elsif (defined $4) { push @toks, $4; }
        elsif (defined $5) { push @toks, $5; }
        elsif (defined $6) { push @toks, $6; }
      }
      return @toks;
    }

    sub unq {
      my ($t) = @_;
      my $out = "";
      while ($t =~ /\G(?:'\''([^'\'']*)'\''|"((?:[^"\\]|\\.)*)"|\\(.)|([^'\''"\\]+))/gcs) {
        if (defined $1) { $out .= $1; }
        elsif (defined $2) { my $x = $2; $x =~ s/\\(["\$`\\])/$1/g; $out .= $x; }
        elsif (defined $3) { $out .= $3; }
        else { $out .= $4; }
      }
      return $out;
    }

    my @cands;
    my @git_bases;
    my @post_cmd_cands;
    my @add_targets;
    my @write_dests;
    my @npm_prefixes;
    my @npm_cwds;
    my $has_git = 0;
    my $has_git_or_runner = 0;
    my $has_git_add = 0;
    my $git_add_force = 0;
    my $git_after_add = 0;
    my $has_dir_op = 0;
    my $unresolved = 0;
    my $fail_unresolved_dir = 0;
    my $had_subst_write = 0;
    my %vars = (HOME => $home, PWD => $cwd);
    my %tainted_vars;
    my %var_assigned;
    my $all_vars_tainted = 0;

    sub taint_var {
      my ($k) = @_;
      return unless defined($k) && $k =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
      delete $vars{$k};
      $tainted_vars{$k} = 1;
    }

    sub taint_all_vars {
      %vars = ();
      $all_vars_tainted = 1;
    }

    # Round-4 P1-1 + Round-6 P1-2: a directory target with a glob, expansion, or ~+ / ~- / ~user
    # tilde form cannot be statically resolved to an on-disk path.
    sub is_unresolved_dir_tok {
      my ($d) = @_;
      return 1 if !defined($d) || $d eq "";
      return 1 if $d =~ /[\$`*?\[\{]/;
      return 1 if $d =~ m{^~(?:\+|-|[^/])};
      return 0;
    }

    # Round-4 P2-2: inspect a project or user .npmrc file for program-running npm config keys
    # (call, script-shell, shell, git, init-module, node-gyp, editor, userconfig, globalconfig,
    # prefix, and code-loading node-options). Harmless keys (registry, auth tokens, loglevel,
    # save-exact, node-options=--max-old-space-size=...) stay quiet.
    sub check_npmrc_file {
      my ($f) = @_;
      return undef unless defined($f) && (-e $f || -l $f);
      return "$f: not a regular file" unless -f $f;
      open my $fh, "<", $f or return "$f: unreadable";
      while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        $line =~ s/^\s+//;
        next if $line eq "" || $line =~ /^[#;]/;
        if ($line =~ /^([A-Za-z0-9_.-]+)\s*(?:=(.*))?$/) {
          my $k = lc($1);
          $k =~ tr/_/-/;
          my $v = defined($2) ? $2 : "";
          if ($k =~ /^(?:call|script-shell|shell|git|init[-.]module|node-gyp|editor|userconfig|globalconfig|prefix)$/) {
            close $fh;
            return "$f: $k";
          }
          if ($k eq "node-options") {
            if (!defined($2) || $v =~ /(?:^|\s)(?:-r|--require|--import|--loader|--experimental-loader)(?:[\s=]|$)|[\$`]/) {
              close $fh;
              return "$f: node-options";
            }
          }
        }
      }
      close $fh;
      return undef;
    }

    sub check_npmrc_chain {
      my ($start_dir) = @_;
      my %nc_seen;
      if (defined($start_dir) && $start_dir ne "" && -d $start_dir) {
        my $p = realpath($start_dir);
        if (defined $p) {
          my $steps = 0;
          while ($steps++ < 16) {
            my $f = "$p/.npmrc";
            if (!$nc_seen{$f}++) {
              my $r = check_npmrc_file($f);
              return $r if defined $r;
            }
            last if defined($wt_real) && $p eq $wt_real;
            last if $p eq "/";
            $p =~ s|/[^/]+$||;
            $p = "/" if $p eq "";
          }
        }
      }
      if (defined($wt_real) && !$nc_seen{"$wt_real/.npmrc"}++) {
        my $r = check_npmrc_file("$wt_real/.npmrc");
        return $r if defined $r;
      }
      if ($home ne "" && !$nc_seen{"$home/.npmrc"}++) {
        my $r = check_npmrc_file("$home/.npmrc");
        return $r if defined $r;
      }
      return undef;
    }

    sub expand_v {
      my ($v) = @_;
      $v =~ s/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/exists($vars{$1}) ? $vars{$1} : "\${$1}"/ge;
      $v =~ s/\$([A-Za-z_][A-Za-z0-9_]*)/exists($vars{$1}) ? $vars{$1} : "\$$1"/ge;
      return $v;
    }

    sub collect_seg_writes {
      my ($head, $base, $args_ref) = @_;
      return unless defined($head) && $head ne "";
      my @a = @$args_ref;
      if ($head =~ /^(?:cp|mv|ln|install|rsync)$/) {
        my (@pos, @td);
        my ($sk, $dd) = (0, 0);
        for my $w (@a) {
          if ($sk) { $sk = 0; push @td, $w; next; }
          if ($dd) { push @pos, $w; next; }
          if ($w eq "--") { $dd = 1; next; }
          if ($w eq "-t" || $w eq "--target-directory") { $sk = 1; next; }
          if ($w =~ /^--target-directory=(.+)$/) { push @td, $1; next; }
          if ($w =~ /^-t(.+)$/) { push @td, $1; next; }
          next if $w =~ /^-/;
          push @pos, $w;
        }
        my @dests = @td ? @td : (@pos >= 2 ? ($pos[-1]) : @pos);
        for my $d (@dests) {
          my $ep = expand_v($d);
          if ($ep =~ /\$\(|`/) { $had_subst_write = 1; }
          elsif ($ep !~ /[\$`*?\[\{]/) { push @write_dests, norm_rel($base, $ep); }
        }
        # Also block creating a symlink or hardlink whose target points into .git control paths
        # (e.g. `ln -s sub_clean/.git gl` or `ln -s .git/config glc && cp evil glc`).
        if ($head eq "ln" && @pos >= 2) {
          my $link_dir = $base;
          if (@td) { $link_dir = norm_rel($base, expand_v($td[0])) unless $td[0] =~ /[\$`*?\[\{]/; }
          elsif ($pos[-1] =~ m{/}) {
            my $lp = expand_v($pos[-1]);
            unless ($lp =~ /[\$`*?\[\{]/) {
              my $full = norm_rel($base, $lp);
              if (-d $full) { $link_dir = $full; }
              else { $full =~ s|/[^/]+$||; $link_dir = $full || "/"; }
            }
          }
          my @srcs = @td ? @pos : @pos[0 .. $#pos - 1];
          for my $s (@srcs) {
            my $ep = expand_v($s);
            next if $ep =~ /[\$`*?\[\{]/;
            push @write_dests, norm_rel($link_dir, $ep), norm_rel($base, $ep);
          }
        }
      } elsif ($head =~ /^(?:tee|touch|chmod|chown|truncate|patch)$/) {
        my $dd = 0;
        for my $w (@a) {
          if (!$dd && $w eq "--") { $dd = 1; next; }
          next if !$dd && $w =~ /^-/;
          my $ep = expand_v($w);
          push @write_dests, norm_rel($base, $ep) unless $ep =~ /[\$`*?\[\{]/;
        }
      } elsif ($head eq "dd") {
        for my $w (@a) {
          if ($w =~ /^of=(.+)$/) {
            my $ep = expand_v($1);
            push @write_dests, norm_rel($base, $ep) unless $ep =~ /[\$`*?\[\{]/;
          }
        }
      } elsif ($head eq "sort") {
        my $sk = 0;
        for my $w (@a) {
          if ($sk) {
            $sk = 0;
            my $ep = expand_v($w);
            push @write_dests, norm_rel($base, $ep) unless $ep =~ /[\$`*?\[\{]/;
            next;
          }
          if ($w eq "-o" || $w eq "--output") { $sk = 1; next; }
          if ($w =~ /^--output=(.+)$/ || $w =~ /^-o(.+)$/) {
            my $ep = expand_v($1);
            push @write_dests, norm_rel($base, $ep) unless $ep =~ /[\$`*?\[\{]/;
          }
        }
      } elsif (($head eq "sed" && grep { /^-[a-zA-Z]*i|^--in-place/ } @a)
            || ($head eq "perl" && grep { /^-[a-zA-Z]*i/ } @a)) {
        my $dd = 0;
        for my $w (@a) {
          if (!$dd && $w eq "--") { $dd = 1; next; }
          next if !$dd && $w =~ /^-/;
          my $ep = expand_v($w);
          push @write_dests, norm_rel($base, $ep) unless $ep =~ /[\$`*?\[\{]/;
        }
      }
    }

    sub scan_cmd {
      my ($text, $depth) = @_;
      return if $depth > 4;
      my @toks = tokenize($text);
      my $cur = $cwd;
      my $seg_cwd = $cur;
      my $git_base = $cur;
      my $had_planter_cmd = 0;
      my $cur_dirty = 0;
      my $cur_unresolved = 0;
      my $seg_unresolved_dir = 0;
      my $saw_git_add = 0;
      my $seg_head = "";
      my @seg_args;
      my @seg_git_dirs;
      my $seg_has_redir = 0;
      my $seg_decl_special = 0;
      my $in_git = 0;
      my $git_sub = "";
      my $in_npm = 0;
      my $in_git_add = 0;
      my $in_git_ui = 0;
      my $ui_has_add = 0;
      my @ui_args;
      my $add_dd = 0;
      my $git_sub_seen = 0;
      my $git_skip_val = 0;

      # Commands that can execute git or read git config in their cwd (P2-1: pure tools like
      # `ls` or `make` in a newly created directory like `npm run build && cd dist && ls` do not).
      my $git_runner_re = qr/^(?:git|hub|gh|jj|tig|lazygit|go|npm|npx|pnpm|pnpx|yarn|bun|bunx|cargo|pip|pip3|uv|poetry|hatch|pdm|flit|python|python3|pytest|tox|pre-commit|lefthook|husky)$/;
      my $wrapper_head_re = qr/^(?:env|command|builtin|exec|nohup|nice|time|timeout|gtimeout|sudo|doas|setsid|caffeinate|stdbuf|xargs|npx|npm|pnpm|pnpx|yarn|bun|bunx|uv|mise|rtx|nix|direnv|dotenv|dotenvx|corepack)$/;
      my $shell_kw_re = qr/^(?:if|then|elif|else|do|while|until|!|\{|\}|time|noglob|nocorrect)$/;

      my $flush_seg = sub {
        collect_seg_writes($seg_head, $seg_cwd, \@seg_args);
        # Round-6 P1-2: taint variables written by non-literal binders (`for`, `select`, `read`,
        # `printf -v`, `print -v`, `mapfile`, `readarray`, `unset`, `declare`/`typeset`/`local`,
        # `wait -p`, `eval`, `source`, `.`, `let`, `getopts`) so `%vars` (including HOME and PWD)
        # can never shadow a runtime value.
        if ($seg_head eq "for" || $seg_head eq "select") {
          for my $a (@seg_args) {
            last if $a eq "in";
            if ($a =~ /[\$`]/) { taint_all_vars(); last; }
            taint_var($1) if $a =~ /^([A-Za-z_][A-Za-z0-9_]*)$/;
          }
        } elsif ($seg_head eq "read") {
          my $saw_name = 0;
          for my $a (@seg_args) {
            if ($a =~ /[\$`]/) { taint_all_vars(); last; }
            next if $a =~ /^-/;
            if ($a =~ /^([A-Za-z_][A-Za-z0-9_]*)(?:\[|$)/) {
              taint_var($1);
              $saw_name = 1;
            }
          }
          taint_var("REPLY") unless $saw_name;
        } elsif ($seg_head eq "printf" || $seg_head eq "print") {
          for (my $k = 0; $k < @seg_args; $k++) {
            my $a = $seg_args[$k];
            last if $a eq "--" || $a !~ /^-/;
            my $t;
            if ($a =~ /^-[A-Za-z]*v$/) { $t = ($k + 1 < @seg_args) ? $seg_args[++$k] : ""; }
            elsif ($a =~ /^-[A-Za-z]*v(.+)$/) { $t = $1; }
            next unless defined $t;
            if ($t =~ /[\$`]/) { taint_all_vars(); last; }
            taint_var($1) if $t =~ /^([A-Za-z_][A-Za-z0-9_]*)/;
          }
        } elsif ($seg_head eq "mapfile" || $seg_head eq "readarray") {
          my $saw_name = 0;
          for my $a (@seg_args) {
            if ($a =~ /[\$`]/) { taint_all_vars(); last; }
            next if $a =~ /^-/;
            if ($a =~ /^([A-Za-z_][A-Za-z0-9_]*)$/) {
              taint_var($1);
              $saw_name = 1;
            }
          }
          taint_var("MAPFILE") unless $saw_name;
        } elsif ($seg_head eq "unset") {
          for my $a (@seg_args) {
            if ($a =~ /[\$`]/) { taint_all_vars(); last; }
            next if $a =~ /^-/;
            taint_var($1) if $a =~ /^([A-Za-z_][A-Za-z0-9_]*)(?:\[|$)/;
          }
        } elsif ($seg_head =~ /^(?:export|declare|typeset|local|readonly)$/) {
          for my $a (@seg_args) {
            next if $a =~ /^-/;
            my ($lhs) = split /=/, $a, 2;
            if (defined($lhs) && $lhs =~ /[\$`]/) { taint_all_vars(); last; }
            if ($a !~ /=/ && $seg_head =~ /^(?:declare|typeset|local)$/ && $a =~ /^([A-Za-z_][A-Za-z0-9_]*)$/) {
              taint_var($1);
            }
          }
        } elsif ($seg_head eq "wait") {
          for (my $k = 0; $k < @seg_args; $k++) {
            my $a = $seg_args[$k];
            last if $a eq "--" || $a !~ /^-/;
            my $t;
            if ($a =~ /^-[A-Za-z]*p$/) { $t = ($k + 1 < @seg_args) ? $seg_args[++$k] : ""; }
            elsif ($a =~ /^-[A-Za-z]*p(.+)$/) { $t = $1; }
            next unless defined $t;
            if ($t =~ /[\$`]/) { taint_all_vars(); last; }
            taint_var($1) if $t =~ /^([A-Za-z_][A-Za-z0-9_]*)/;
          }
        } elsif ($seg_head =~ /^(?:eval|source|\.|let|getopts)$/) {
          taint_all_vars();
        }
        # Round-5 P1-2: only earlier commands that can plant files without running project code
        # (tar, unzip, cp, mv, rsync, ln, install, mkdir, tee, dd, patch, touch, truncate,
        # sed/perl -i, git clone/init/apply/checkout/read-tree/..., or file redirects) mark
        # `$had_planter_cmd`. Commands that already run project code (npm, go, pytest, make, cargo)
        # do not, so `cd web && npm ci && npm test` and its go/pytest twins keep main verdicts.
        my $is_planter_cmd = (
          $seg_has_redir
          || $seg_head =~ /^(?:tar|unzip|cp|mv|rsync|ln|install|mkdir|tee|dd|patch|touch|truncate)$/
          || ($seg_head eq "sed" && grep { /^-[a-zA-Z]*i|^--in-place/ } @seg_args)
          || ($seg_head eq "perl" && grep { /^-[a-zA-Z]*i/ } @seg_args)
          || ($in_git && $git_sub =~ /^(?:clone|init|apply|checkout|switch|read-tree|restore|reset|submodule|worktree|config)$/)
        ) ? 1 : 0;
        my $is_git_or_runner = ($in_git || $seg_head =~ $git_runner_re) ? 1 : 0;
        $has_git_or_runner = 1 if $is_git_or_runner;
        if ($is_git_or_runner && ($cur_unresolved || $seg_unresolved_dir)) {
          $fail_unresolved_dir = 1;
        }
        if ($saw_git_add && $is_git_or_runner) {
          $git_after_add = 1;
        }
        if ($in_npm) {
          push @npm_cwds, $seg_cwd;
        }
        if ($in_git) {
          push @git_bases, $git_base;
          if ($had_planter_cmd || $cur_dirty) {
            push @post_cmd_cands, $git_base, @seg_git_dirs;
          }
          if ($in_git_add) {
            $saw_git_add = 1;
          }
          if ($in_git_ui && $ui_has_add) {
            $has_git_add = 1;
            $saw_git_add = 1;
            $has_dir_op = 1;
            for my $ua (@ui_args) {
              my $ap = expand_v($ua);
              if (is_unresolved_dir_tok($ap) || $ap =~ /^:/) { $unresolved = 1; }
              else {
                my $r = norm_rel($git_base, $ap);
                push @add_targets, $r;
                push @post_cmd_cands, $r if $had_planter_cmd || $cur_dirty;
              }
            }
          }
        } elsif ($seg_head =~ $git_runner_re) {
          if ($had_planter_cmd || $cur_dirty) {
            push @post_cmd_cands, $seg_cwd, @seg_git_dirs;
          }
        }
        $had_planter_cmd = 1 if $is_planter_cmd;
        $seg_cwd = $cur;
        $git_base = $cur;
        $seg_head = "";
        @seg_args = ();
        @seg_git_dirs = ();
        $seg_has_redir = 0;
        $seg_decl_special = 0;
        $seg_unresolved_dir = 0;
        $in_git = 0;
        $git_sub = "";
        $in_npm = 0;
        $in_git_add = 0;
        $in_git_ui = 0;
        $ui_has_add = 0;
        @ui_args = ();
        $add_dd = 0;
        $git_sub_seen = 0;
        $git_skip_val = 0;
      };

      for (my $i = 0; $i < @toks; $i++) {
        my $raw = $toks[$i];
        if ($raw =~ /^(?:&&|\|\||[;|&()\n])$/) {
          $flush_seg->();
          next;
        }
        if ($raw =~ /^(?:\d*(?:>>|>\||<>|>)|&>>|&>)$/) {
          if ($i + 1 < @toks && $toks[$i + 1] !~ /^(?:&&|\|\||[;|&()\n])$/) {
            my $rt = expand_v(unq($toks[++$i]));
            if ($rt ne "/dev/null" && $seg_head !~ /^(?:\[|\[\[|test)$/) {
              $seg_has_redir = 1;
              if ($rt =~ /\$\(|`/) { $had_subst_write = 1; }
              elsif ($rt !~ /[\$`*?\[\{]/) { push @write_dests, norm_rel($cur, $rt); }
            }
          }
          next;
        }
        my $w = unq($raw);
        # Round-6 P1-2: parameter-expansion assignment `${NAME:=...}` or `${NAME=...}` mutates NAME.
        if ($raw !~ /^'\''[^'\'']*'\''$/) {
          if ($raw =~ /\$\{(?:![A-Za-z_][A-Za-z0-9_]*|\([^)]*P[^)]*\)[A-Za-z_][A-Za-z0-9_]*):?=/) {
            taint_all_vars();
          } else {
            while ($raw =~ /\$\{([A-Za-z_][A-Za-z0-9_]*):?=/g) {
              taint_var($1);
            }
          }
        }
        # Round-5 P2-1: shell control prefixes (`if`, `!`, `{`, `then`, ...) precede a command
        # without becoming its head, so `if git status; then :; fi`, `! git status`, `{ git status; }`
        # recognize `git` cleanly.
        if ($seg_head eq "" && $w =~ $shell_kw_re) {
          next;
        }
        # Round-6 P1-1: unwrap transparent `builtin` / `command` prefixes (in any repeat, with `-p`
        # or `--`) so `builtin cd fsm`, `command cd fsm`, `command builtin cd fsm`, `builtin read d`,
        # `builtin printf -v d ...` expose the real command as `$seg_head`.
        if ($seg_head eq "" && ($w eq "builtin" || $w eq "command")) {
          my $is_cmd_builtin = ($w eq "command") ? 1 : 0;
          my $j = $i + 1;
          my $is_query = 0;
          while ($j < @toks && $toks[$j] !~ /^(?:&&|\|\||[;|&()\n])$/) {
            my $fw = unq($toks[$j]);
            if ($fw eq "--") { $j++; last; }
            if ($is_cmd_builtin && $fw =~ /^-[pvV]+$/) {
              $is_query = 1 if $fw =~ /[vV]/;
              $j++;
              next;
            }
            last;
          }
          if (!$is_query) {
            $i = $j - 1;
            next;
          }
        }
        if ($seg_head eq "" && $w !~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=/) {
          $seg_head = $w;
          $seg_head =~ s|^.*/||;
          $seg_cwd = $cur;
        } elsif ($seg_head ne "") {
          push @seg_args, $w;
          if ($seg_head =~ /^(?:declare|typeset|local)$/ && $w =~ /^-[A-Za-z]+$/) {
            if ($w =~ /n/) { taint_all_vars(); $seg_decl_special = 1; }
            elsif ($w =~ /[aAilu]/) { $seg_decl_special = 1; }
          }
        }
        my $base_w = $w;
        $base_w =~ s|^.*/||;
        if (!$in_npm && ($base_w eq "npm" || $base_w eq "npx" || $base_w =~ /^(?:npm|npx)-cli\.js$/)
            && ($seg_head eq $base_w || $seg_head eq "node" || $seg_head =~ $wrapper_head_re)) {
          $in_npm = 1;
        }
        if (!$in_git && ($base_w eq "git" || $base_w eq "hub")
            && ($seg_head eq $base_w || $seg_head =~ $wrapper_head_re)) {
          $has_git = 1;
          $in_git = 1;
        } elsif ($in_git) {
          # Track `git add` / `git stage` / `git update-index --add` targets (D-1 + P1-1).
          if ($in_git_add) {
            if (!$add_dd && $w eq "--") {
              $add_dd = 1;
            } elsif (!$add_dd && ($w eq "--all" || $w =~ /^-[A-Za-z]*A[A-Za-z]*$/)) {
              push @add_targets, $git_base;
              $git_add_force = 1 if $w =~ /^-[A-Za-z]*f[A-Za-z]*$/;
            } elsif (!$add_dd && ($w eq "--force" || $w =~ /^-[A-Za-z]*f[A-Za-z]*$/)) {
              $git_add_force = 1;
            } elsif (!$add_dd && ($w eq "--pathspec-from-file" || $w =~ /^--pathspec-from-file=/)) {
              $unresolved = 1;
            } elsif (!$add_dd && $w =~ /^-/) {
              # other git add flag
            } else {
              my $ap = expand_v($w);
              if (is_unresolved_dir_tok($ap) || $ap =~ /^:/) { $unresolved = 1; }
              else {
                my $r = norm_rel($git_base, $ap);
                push @add_targets, $r;
                push @post_cmd_cands, $r if $had_planter_cmd || $cur_dirty;
              }
            }
          } elsif ($in_git_ui) {
            if (!$add_dd && $w eq "--") {
              $add_dd = 1;
            } elsif (!$add_dd && $w eq "--add") {
              $ui_has_add = 1;
            } elsif (!$add_dd && ($w eq "--stdin" || $w eq "--index-info")) {
              $has_git_add = 1;
              $saw_git_add = 1;
              $unresolved = 1;
            } elsif (!$add_dd && $w =~ /^-/) {
              # other update-index flag
            } else {
              push @ui_args, $w;
            }
          } elsif (!$git_sub_seen) {
            if ($git_skip_val) { $git_skip_val = 0; }
            # (-C, --git-dir, --work-tree consume their own value via ++$i below)
            elsif ($w =~ /^(?:-c|--namespace|--attr-source|--config-env)$/) { $git_skip_val = 1; }
            elsif ($w =~ /^-/) { }
            else {
              $git_sub_seen = 1;
              $git_sub = $w;
              if ($w eq "add" || $w eq "stage") {
                $in_git_add = 1;
                $has_git_add = 1;
                $has_dir_op = 1;
              } elsif ($w eq "update-index") {
                $in_git_ui = 1;
              }
            }
          }
        }
        # Track copy/move/rsync source directories so `cp -R prepared sub && git -C sub status`
        # is inspected even when `sub` already existed on disk.
        if (($seg_head eq "cp" || $seg_head eq "mv" || $seg_head eq "rsync") && $w ne $seg_head && $w !~ /^-/) {
          my $sp = expand_v($w);
          push @cands, norm_rel($cur, $sp) unless is_unresolved_dir_tok($sp);
        }
        if (($seg_head eq "" || $seg_head =~ /^(?:export|declare|typeset|local|readonly|env)$/)
            && $w =~ /^([A-Za-z_][A-Za-z0-9_]*)(\+?=)(.*)$/s && $1 ne "GIT_DIR" && $1 ne "GIT_WORK_TREE") {
          my ($k, $op, $raw_v) = ($1, $2, $3);
          my $v = expand_v($raw_v);
          if ($all_vars_tainted || $seg_decl_special || $op eq "+=" || $k eq "HOME" || $k eq "PWD"
              || $v =~ /[\$`]/ || $tainted_vars{$k} || ($var_assigned{$k} && (!exists($vars{$k}) || $vars{$k} ne $v))) {
            taint_var($k);
          } else {
            $vars{$k} = $v;
            $var_assigned{$k} = 1;
          }
          next;
        }
        # Round-5 P2-1 + Round-6 P1-1: `cd`/`pushd`/`popd` at command position (including after
        # unwrapped `builtin`/`command`, never `echo cd /tmp; git status`).
        if ($w eq "popd" && $seg_head eq "popd") {
          $has_dir_op = 1;
          $unresolved = 1;
          $cur_unresolved = 1;
          taint_var("PWD");
          next;
        }
        if (($w eq "cd" || $w eq "pushd") && $seg_head eq $w) {
          $has_dir_op = 1;
          my $j = $i + 1;
          while ($j < @toks && unq($toks[$j]) =~ /^-(?:[LPep@]+|-)$/) { $j++; }
          if ($j < @toks && $toks[$j] !~ /^(?:&&|\|\||[;|&()\n])$/) {
            my $d = expand_v(unq($toks[$j]));
            if ($d eq "-" || is_unresolved_dir_tok($d)) {
              $unresolved = 1;
              $cur_unresolved = 1;
              taint_var("PWD");
            } else {
              my $r = norm_rel($cur, $d);
              my $r0 = norm_rel($cwd, $d);
              push @cands, $r, $r0;
              $cur = $r;
              $git_base = $cur;
              $vars{PWD} = $cur unless $all_vars_tainted || $tainted_vars{PWD};
              $cur_dirty = 1 if $had_planter_cmd;
              $cur_unresolved = 0 if $d =~ m{^(?:/|~(?:/|$))};
            }
          } elsif ($w eq "cd") {
            if ($all_vars_tainted || $tainted_vars{HOME} || !exists($vars{HOME}) || is_unresolved_dir_tok($vars{HOME})) {
              $unresolved = 1;
              $cur_unresolved = 1;
              taint_var("PWD");
            } else {
              $cur = $vars{HOME};
              $git_base = $cur;
              push @cands, $cur;
              $vars{PWD} = $cur unless $all_vars_tainted || $tainted_vars{PWD};
            }
          }
          next;
        }
        # Round-5 P2-1 + Round-6 P1-2: `-C` on git/hub is only a directory flag BEFORE the subcommand
        # (never `git diff -C HEAD` or `git log -C -p -1`). An unresolved directory variable always
        # fails closed (never looked up in `%ENV` and never trusted to a partial walk).
        if ($w eq "-C" && $i + 1 < @toks && !($in_git && $git_sub_seen)) {
          $has_dir_op = 1;
          my $raw_arg = $toks[++$i];
          my $d = expand_v(unq($raw_arg));
          if (is_unresolved_dir_tok($d)) {
            $unresolved = 1;
            $seg_unresolved_dir = 1;
            push @npm_prefixes, ["__UNRESOLVED__", 1] if $in_npm;
          } else {
            my $r = norm_rel($git_base, $d);
            my $r0 = norm_rel($cur, $d);
            push @cands, $r, $r0;
            push @seg_git_dirs, $r;
            push @npm_prefixes, [$r, $had_planter_cmd] if $in_npm;
            $git_base = $r;
          }
          next;
        }
        if ($w =~ /^-C(.+)$/ && !($in_git && $git_sub_seen)) {
          $has_dir_op = 1;
          my $d = expand_v($1);
          if (is_unresolved_dir_tok($d)) {
            $unresolved = 1;
            $seg_unresolved_dir = 1;
            push @npm_prefixes, ["__UNRESOLVED__", 1] if $in_npm;
          } else {
            my $r = norm_rel($git_base, $d);
            my $r0 = norm_rel($cur, $d);
            push @cands, $r, $r0;
            push @seg_git_dirs, $r;
            push @npm_prefixes, [$r, $had_planter_cmd] if $in_npm;
            $git_base = $r;
          }
          next;
        }
        if ($w =~ /^--(?:chdir|git-dir|work-tree|prefix|cwd|directory|dir)=(.+)$/ || $w =~ /^(?:GIT_DIR|GIT_WORK_TREE)=(.+)$/) {
          $has_dir_op = 1;
          my $is_prefix = ($w =~ /^--prefix=/) ? 1 : 0;
          my $d = expand_v($1);
          if (is_unresolved_dir_tok($d)) {
            $unresolved = 1;
            $seg_unresolved_dir = 1;
            push @npm_prefixes, ["__UNRESOLVED__", 1] if $is_prefix && $in_npm;
          } else {
            my $r = norm_rel($cur, $d);
            push @cands, $r, norm_rel($git_base, $d);
            push @seg_git_dirs, $r;
            push @npm_prefixes, [$r, $had_planter_cmd] if $is_prefix && $in_npm;
          }
          next;
        }
        if ($w =~ /^--(?:chdir|git-dir|work-tree|prefix|cwd|directory|dir)$/ && $i + 1 < @toks) {
          $has_dir_op = 1;
          my $is_prefix = ($w eq "--prefix") ? 1 : 0;
          my $d = expand_v(unq($toks[++$i]));
          if (is_unresolved_dir_tok($d)) {
            $unresolved = 1;
            $seg_unresolved_dir = 1;
            push @npm_prefixes, ["__UNRESOLVED__", 1] if $is_prefix && $in_npm;
          } else {
            my $r = norm_rel($cur, $d);
            push @cands, $r, norm_rel($git_base, $d);
            push @seg_git_dirs, $r;
            push @npm_prefixes, [$r, $had_planter_cmd] if $is_prefix && $in_npm;
          }
          next;
        }
        if ($raw =~ /^['\''"]/ && $w =~ /(?:\s|[;&|()])/
            && $seg_head =~ /^(?:sh|bash|zsh|dash|ksh|eval|npx|npm|pnpm|yarn|bun|mise|rtx|nix|nix-shell|find|fd|fdfind|xargs|env|sudo|doas|nohup|nice|time|timeout|gtimeout|setsid|caffeinate|stdbuf|command|exec)$/) {
          scan_cmd($w, $depth + 1);
        }
      }
      $flush_seg->();
    }

    scan_cmd($cmd, 0);

    # Round-4 P1-1 + Round-6 P1-2: fail closed when a git/hub/git-running tool uses an unresolved
    # directory target (glob, $, `, ~+, ~-, ~user, or any variable not resolved to a literal on the line).
    if ($fail_unresolved_dir) {
      print "unresolved directory target for git or git-running tool";
      exit 0;
    }

    unshift @cands, $cwd;

    # P2-2: inspect cwd and any cd/git target regardless of whether the command is git (non-git
    # tools like `go build` run git VCS stamping inside the enclosing repo).
    my %seen;
    for my $c (@cands) {
      next if !defined($c) || $c eq "" || $seen{$c}++;
      my $hit = check_dir($c);
      if (defined $hit) { print $hit; exit 0; }
    }

    # Round-4 P2-2: inspect project and user .npmrc for program-running keys when npm/npx runs.
    if (@npm_cwds) {
      if ($had_subst_write) {
        print "unresolved write destination before npm/npx on same line";
        exit 0;
      }
      my %nseen;
      for my $nc (@npm_cwds) {
        next if !defined($nc) || $nc eq "" || $nseen{$nc}++;
        my $hit = check_npmrc_chain($nc);
        if (defined $hit) { print $hit; exit 0; }
      }
    }

    # Round-4 P1-2 + P2-2: npm/npx --prefix / -C reads <prefix>/etc/npmrc as its global config.
    for my $np (@npm_prefixes) {
      my ($dir, $after_cmd) = @$np;
      next if !defined($dir) || $dir eq "";
      if ($dir eq "__UNRESOLVED__") {
        print "unresolved npm prefix target";
        exit 0;
      }
      if (-e "$dir/etc/npmrc") {
        print "npm prefix contains etc/npmrc: $dir/etc/npmrc";
        exit 0;
      }
      if ($after_cmd) {
        print "npm prefix target after earlier command on same line: $dir";
        exit 0;
      }
    }

    # P1-2: resolve write destinations (redirects, cp/mv/ln/install/rsync/tee/...) through symlinks
    # so `ln -s sub_clean/.git gl && cp stage/config gl/` cards even when `.git` is not named.
    my %wseen;
    for my $wd (@write_dests) {
      next if !defined($wd) || $wd eq "" || $wseen{$wd}++;
      my $rp = resolve_write_path($wd);
      if (defined($rp) && is_resolved_git_control($rp)) {
        print "write destination resolves into .git: $rp";
        exit 0;
      }
    }

    # Round-4 P1-2: after an earlier real command on the same or an earlier line, any git,
    # git-runner, or npm --prefix target other than the worktree root itself cards (any subfolder
    # inside the worktree could have gained a `.git` or `etc/npmrc` during the command). Pure
    # non-git commands (`npm run build && cd dist && ls`, `tar xzf ... && cd release && make`)
    # stay local.
    my %pseen;
    for my $pc (@post_cmd_cands) {
      next if !defined($pc) || $pc eq "" || $pseen{$pc}++;
      if (!-e $pc) {
        print "target dir does not exist at hook time: $pc";
        exit 0;
      }
      my $rp = realpath($pc);
      if (!defined($rp) || !defined($wt_real) || $rp ne $wt_real) {
        print "non-root target after earlier command on same line: $pc";
        exit 0;
      }
    }

    # Round-5 P2-2: verify the worktree own .git pointer before inspecting gitlinks or running
    # git ls-files, whenever any git, hub, or git-running tool appears on the line.
    if ($has_git_or_runner) {
      my $wt_err = check_wt_gitdir();
      if (defined $wt_err) { print $wt_err; exit 0; }
    }

    # Round-5 P1-2: `git add`/`git stage`/`git update-index --add` staging an untracked, unignored
    # nested repo as a gitlink. Uses `git ls-files --others --exclude-standard -z` on the verified
    # worktree (with core.fsmonitor=false) so gitignored directories like node_modules/ and .venv/
    # never cause false cards on `git add -A && git commit`, while unignored nested repos at any
    # depth (or under unignored node_modules / behind 2,000+ padding dirs) are caught immediately.
    if ($has_git_add) {
      my @resolved_targets;
      my %aseen;
      for my $t (@add_targets) {
        next if !defined($t) || $t eq "" || $aseen{$t}++;
        next unless -e $t;
        my $rp = realpath($t);
        next unless defined $rp;
        my $rgd = gitdir_of_root($rp);
        if (defined $rgd && (!defined($wt_real) || $rp ne $wt_real) && (!defined($wt_gd) || $rgd ne $wt_gd)) {
          print "git add stages nested repo as gitlink: $rp";
          exit 0;
        }
        push @resolved_targets, $rp if -d $rp;
      }
      if (defined($wt_real) && defined($wt_gd) && $wt_gd ne "__UNREADABLE__"
          && ($unresolved || @resolved_targets)) {
        my @gcmd = ("git", "-C", $wt_real,
          "-c", "core.fsmonitor=false",
          "-c", "core.hooksPath=/dev/null",
          "-c", "core.pager=cat",
          "ls-files", "--others", "-z");
        push @gcmd, "--exclude-standard" unless $git_add_force;
        $child_pid = open(my $gfh, "-|", @gcmd);
        if (!defined $child_pid) {
          print "git ls-files failed to start";
          exit 0;
        }
        local $/ = "\0";
        my @nested_untracked;
        while (my $entry = <$gfh>) {
          chomp $entry;
          next unless $entry =~ s|/$||;
          my $full = "$wt_real/$entry";
          next unless -d $full && !-l $full;
          my $ngd = gitdir_of_root($full);
          if (defined $ngd && (!defined($wt_gd) || $ngd ne $wt_gd)) {
            my $nrp = realpath($full);
            push @nested_untracked, (defined($nrp) ? $nrp : $full);
          }
        }
        my $ok = close $gfh;
        $child_pid = undef;
        if (!$ok) {
          print "git ls-files failed (exit $?)";
          exit 0;
        }
        for my $nr (@nested_untracked) {
          if ($unresolved) {
            print "git add stages nested repo as gitlink: $nr";
            exit 0;
          }
          for my $rt (@resolved_targets) {
            if ($nr eq $rt || index($nr, "$rt/") == 0) {
              print "git add stages nested repo as gitlink: $nr";
              exit 0;
            }
          }
        }
      }
    }

    # Round-5 P2-1: outcome check — whenever ANY git, hub, or git-running tool appears anywhere on
    # the line, inspect the worktree own gitlinked paths (.git/index mode-160000 entries,
    # .gitmodules, modules/), regardless of what directory base the scanner computed.
    if (defined($wt_real) && defined($wt_gd) && $has_git_or_runner) {
      my $hit = check_repo_gitlinks($wt_gd, $wt_real);
      if (defined $hit) { print $hit; exit 0; }
    }
  '
}

# The policy's input for one hook payload (lib/permit.jq's header says what each field is). It runs
# before every tool call of every worker, so it reads the payload and the task's record once each, and the
# call's signature only when a pre-approval or an "always" record could need it.
permit_query() { # <id> <event> <payload>
  local id="$1" ev="$2" payload="$3" tool cmd pcwd="" has_nl=false cur="" wt branch sig="" pre="" pd nested_git=""
  pd="$(permit_tdir "$id")"
  { IFS= read -r tool; IFS= read -r cmd; IFS= read -r pcwd; IFS= read -r has_nl; } < <(jq -r '(.tool_name // ""), ((.tool_input.command | strings) // "" | gsub("\n"; " ") | .[0:4000]), ((.cwd | strings) // ""), (((.tool_input.command | strings) // "" | contains("\n")) | tostring)' <<<"$payload") || return 1
  [[ -n "$tool" ]] || return 1
  meta_path "$id"; [[ -n "$META_PATH" ]] || return 1
  store_uid_of # STORE_DB: the database the home's records went into (the policy guards it)
  local base="" project="" bprefix="" repo="" prs="" kind="" review_of="" task_project="" is_review=false rr='[]'
  { IFS= read -r wt; IFS= read -r branch; IFS= read -r base; IFS= read -r project; IFS= read -r kind; IFS= read -r review_of; } < <(jq -r '(.worktree // ""), (.branch // ""), (.base // ""), (.project // ""), (.kind // ""), (.review_of // "")' "$META_PATH") || return 1
  task_project="${project%/}"; task_project="${task_project##*/}"
  [[ -n "$review_of" ]] && is_review=true
  rr="$(permit_ruling_rules_json)"
  # A nested (or external) repo's git config (core.fsmonitor, core.hooksPath, core.pager,
  # diff.external, ...) runs a program on `git -C sub status` or `cd sub && git status` with no
  # command-line flag. Always pass the raw command (newlines preserved, P1-1) and project path
  # (worktree .git integrity check, P2-2) to permit_nested_git_config; fail closed on any error.
  if [[ "$tool" == Bash ]]; then
    local full_cmd="$cmd" ng_rc=0
    if [[ "$has_nl" == true ]] || (( ${#cmd} >= 4000 )); then
      full_cmd="$(jq -r '(.tool_input.command | strings) // ""' <<<"$payload" 2>/dev/null || printf '%s' "$cmd")"
    fi
    nested_git="$(permit_nested_git_config "$wt" "${pcwd:-$wt}" "$full_cmd" "$project" 2>/dev/null)" || ng_rc=$?
    if (( ng_rc != 0 )); then
      nested_git="nested git config check failed (exit $ng_rc)"
    fi
  fi
  # The worktree's branch, only when a grant (or a ruling-backed non-null grant) could need it; and what a push's grant measures against.
  if [[ "$tool" == Bash && ( -s "$pd/grants.json" || "$rr" == *'"grant":"'* ) && -n "$wt" && -d "$wt" && "$cmd" =~ (^|[^A-Za-z0-9_-])(git|gh)[[:space:]] ]]; then
    cur="$(git -C "$wt" branch --show-current 2>/dev/null || true)"
    [[ -z "$branch" || "$branch" != *"$id" ]] || bprefix="${branch%"$id"}"
    base="${base#origin/}"; base="${base#refs/heads/}"; [[ "$base" =~ ^[0-9a-f]{40}$ ]] && base=""
  fi
  # The task's repo and the pull requests its record names, only for a GitHub API write a grant could
  # cover, or a gh call that names a repository (-R/--repo): a grant covers only the task's own.
  if [[ "$tool" == Bash && ( -s "$pd/grants.json" || "$rr" == *'"grant":"'* ) && ( "$cmd" =~ (^|[^A-Za-z0-9_-])gh[[:space:]]+api[[:space:]] ||
        ( "$cmd" =~ (^|[^A-Za-z0-9_-])gh[[:space:]] && "$cmd" =~ (^|[[:space:]])(-R|--repo) ) ) ]]; then
    repo="$(node_canon_remote "$(git -C "$project" config --get remote.origin.url 2>/dev/null || true)")"
    if [[ "$repo" == github.com/*/* ]]; then
      repo="${repo#github.com/}"
      events_path "$id"
      prs="$(cat "$EVENTS_PATH" "$(tdir "$id")/report.md" "$(tdir "$id")/links.ndjson" 2>/dev/null | grep -oiE "github\.com/$repo/pull/[0-9]+" | grep -oE '[0-9]+$' | sort -u | paste -sd, - || true)"
    else repo=""; fi
  fi
  if [[ -d "$pd/pre" || -s "$pd/always.ndjson" ]]; then
    sig="$(permit_sig "$tool" "$(jq -c '.tool_input // {}' <<<"$payload")")"
    [[ -f "$pd/pre/$sig" ]] && pre="$(cat "$pd/pre/$sig" 2>/dev/null || true)"
  fi
  jq -c --arg ev "$ev" --arg sig "$sig" \
    --arg wt "$wt" --arg td "$(tdir "$id")" --arg permits "$(permit_root)" --arg uh "$HOME" --arg db "${STORE_DB:-$CR_DB}" \
    --arg branch "$branch" --arg cur "$cur" --argjson grants "$(permit_grants_json "$id")" \
    --arg bprefix "$bprefix" --arg bbase "$base" --arg repo "${repo,,}" --arg prs "$prs" \
    --argjson always "$(permit_always_json "$id")" --arg pre "$pre" \
    --arg tkind "$kind" --argjson is_review "$is_review" --arg tproj "$task_project" --argjson rrules "$rr" \
    --arg nested_git "$nested_git" '
    {event: $ev, tool: .tool_name, input: (.tool_input // {}), sig: $sig, cwd: (.cwd // $wt),
     roots: {agy: (.chartroom_agent == "agy"), worktree: $wt, task_dir: $td, scratch: (.scratchpad_dir // ""), permits: $permits, user_home: $uh, db: $db},
     branch: $branch, current_branch: $cur, grants: $grants, always: $always, pre: (if $pre == "" then null else $pre end),
     branch_prefix: $bprefix, base_branch: $bbase, repo: $repo, prs: ($prs | split(",") | map(select(length > 0))),
     task_kind: $tkind, is_review: $is_review, task_project: $tproj, ruling_rules: $rrules,
     nested_git_config: (if $nested_git == "" then false else $nested_git end)}' <<<"$payload"
}

# The policy's verdict, in at most CHARTROOM_PERMIT_EVAL_SECS seconds (20; whole seconds up to 30,
# so a card's hold still ends inside the hook's own timeout of the wait + 60). Claude lets a call run
# when its hook times out, so a line the policy is slow on must be cut off here. perl's alarm
# survives its exec into jq, so the alarm kills jq itself: 142 is a timeout. A SIGALRM the hook's
# parent ignored or blocked would pass through exec too, and jq would run to its end (CI's GNU
# parallel pool did that), so perl sets it back to default and unblocks it first.
permit_eval_secs() { # <var>
  cfg_set "$1" PERMIT_EVAL_SECS '' 20
  [[ "${!1}" =~ ^[1-9][0-9]?$ ]] && (( ${!1} <= 30 )) || printf -v "$1" '%s' 20
}
permit_decide() { # <query json> -> verdict json
  local s; permit_eval_secs s
  perl -e 'use POSIX (); $SIG{ALRM} = "DEFAULT"; POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), POSIX::SigSet->new(POSIX::SIGALRM()));
    alarm shift; exec @ARGV or exit 127' "$s" jq -c -f "$CR_ROOT/lib/permit.jq" <<<"$1"
}

# What a hook prints for its event: allow, deny <message>, or ask <reason> (PreToolUse only).
permit_reply() { # <event> <allow|deny|ask> [message]
  case "$1" in
    agy-pre-tool) jq -cn --arg d "$2" --arg r "${3:-}" '{decision: $d, reason: $r}' ;;
    pre-tool) jq -cn --arg d "$2" --arg r "${3:-}" '{hookSpecificOutput: ({hookEventName: "PreToolUse", permissionDecision: $d} + (if $r != "" then {permissionDecisionReason: $r} else {} end))}' ;;
    permission)
      if [[ "$2" == allow ]]; then jq -cn '{hookSpecificOutput: {hookEventName: "PermissionRequest", decision: {behavior: "allow"}}}'
      else jq -cn --arg m "${3:-}" '{hookSpecificOutput: {hookEventName: "PermissionRequest", decision: {behavior: "deny", message: $m}}}'; fi ;;
  esac
}

permit_log() { log_event "$1" permit "$2" >/dev/null 2>&1 || true; } # <id> <text>

# The "Always for this task" pattern a card offers: Claude's own suggested rule for Bash, the
# path for a file tool, otherwise the exact call.
permit_pattern() { # <tool> <payload> <sig>
  jq -r --arg t "$1" --arg sig "$3" '
    if $t == "Bash" then
      ([.permission_suggestions[]? | select(.type == "addRules" and (.behavior // "allow") == "allow") | .rules[]? | select(.toolName == "Bash") | .ruleContent | strings | select(. != "")] | first)
      // (.tool_input.command // "")
    elif (.tool_input.file_path // .tool_input.notebook_path // .tool_input.path // "") != "" then (.tool_input.file_path // .tool_input.notebook_path // .tool_input.path)
    else "sig:\($sig)" end' <<<"$2"
}

# Write a card and its `permit: asks` line (the watch wakes on it). Prints the card's id.
permit_card() { # <id> <event> <payload> <verdict json> <blocking 1|0>
  local id="$1" ev="$2" payload="$3" v="$4" blocking="$5" pid tool input sig d now_s desc pattern
  pid="$(permit_new_id)"; d="$(permit_tdir "$id")"; mkdir -p "$d"
  tool="$(jq -r '.tool_name' <<<"$payload")"; input="$(jq -c '.tool_input // {}' <<<"$payload")"
  sig="$(permit_sig "$tool" "$input")"; now_s="$(date +%s)"
  desc="$(permit_desc "$tool" "$input")"
  # A Bash line the policy can read offers its commands by their leading words (lib/permit.jq).
  pattern="$(jq -r '.offer // empty | map((.words | join(" ")) + (if .exact then "" else ":*" end)) | join(" ; ")' <<<"$v")"
  [[ -n "$pattern" ]] || pattern="$(permit_pattern "$tool" "$payload" "$sig")"
  jq -n --arg id "$pid" --arg task "$id" --arg ev "$ev" --arg tool "$tool" --argjson input "$input" --arg sig "$sig" \
    --argjson v "$v" --arg desc "$desc" --arg pattern "$pattern" --argjson now "$now_s" --argjson wait "$CR_PERMIT_WAIT" \
    --argjson blocking "$blocking" --argjson p "$payload" '
    def cap(n): if length > n then .[0:n] + "..." else . end;
    {id: $id, task: $task, created: ($now | todate), created_epoch: $now, expires_epoch: ($now + $wait),
     event: $ev, blocking: ($blocking == 1), tool: $tool, input: $input, sig: $sig, desc: $desc,
     cwd: ($p.cwd // ""), why: (($input.description // "") | cap(300)), rule: $v.rule, reason: $v.why,
     pattern: $pattern, offer: ($v.offer // null), reason_denied: ($p.reason // null), session_id: ($p.session_id // null),
     transcript: ($p.transcript_path // null), transcript_off: ($toff | tonumber)}' --arg toff "$(permit_size "$(jq -r '.transcript_path // ""' <<<"$payload")")" >"$d/$pid.json.tmp" &&
    mv "$d/$pid.json.tmp" "$d/$pid.json" || { rm -f "$d/$pid.json.tmp"; return 1; }
  if [[ "$blocking" == 1 ]]; then
    permit_log "$id" "asks $pid: $desc ($(jq -r '.rule' <<<"$v"), $(jq -r '.why' <<<"$v")); waits $(permit_wait_text), then denies. Answer: chartroom permit answer $pid once|always|deny [--note <text>] (always allows \`${pattern:0:160}\` until the task closes)"
  else
    permit_log "$id" "asks $pid: allow a retry of $desc, which auto mode refused ($(jq -r '.reason // "no reason given"' <<<"$payload" | tr '\n' ' ' | cut -c1-120)). Answer: chartroom permit answer $pid once|always|deny [--note <text>] (always allows \`${pattern:0:160}\` until the task closes)"
  fi
  printf '%s' "$pid"
}

permit_size() { if [[ -n "$1" && -f "$1" ]]; then wc -c <"$1" | tr -d ' '; else echo 0; fi; } # <file>

# The transcript's id for the call a card waits on: the newest tool_use of that tool with that input.
permit_tool_use_id() { # <card file>
  local t; t="$(jq -r '.transcript // ""' "$1")"
  [[ -n "$t" && -f "$t" ]] || return 0
  tail -c 4000000 "$t" 2>/dev/null | jq -r --slurpfile c "$1" '
    select(.type == "assistant") | .message.content[]? | select(type == "object" and .type == "tool_use")
    | select(.name == $c[0].tool and .input == $c[0].input) | .id' 2>/dev/null | tail -n 1
}

# Write an answer once: 0 written, 1 there already.
permit_write_once() { ( set -o noclobber; printf '%s\n' "$2" >"$1" ) 2>/dev/null; } # <file> <json>

# Wait for a card's answer, up to its expiry, into PERMIT_ANSWER (in this shell, not a subshell, so
# a signal is handled within a second). An expired card is answered "expired" by chartroom itself,
# unless an answer won the race. If Claude goes on without it (its terminal's dialog was answered,
# which cancels the hook, or the worker stopped), the card is closed as "lapsed" at once.
permit_wait() { # <id> <p-id>
  local id="$1" pid="$2" d ans exp parent="$PPID" tuid="" tr off n=0
  d="$(permit_tdir "$id")"; ans="$d/$pid.answer.json"
  exp="$(jq -r '.expires_epoch' "$d/$pid.json")"
  tr="$(jq -r '.transcript // ""' "$d/$pid.json")"; off="$(jq -r '.transcript_off // 0' "$d/$pid.json")"
  # shellcheck disable=SC2064 # the ids, now
  trap "permit_lapse $(printf '%q %q' "$id" "$pid"); exit 0" TERM INT HUP
  while [[ ! -f "$ans" ]]; do
    if [[ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" != "$parent" ]]; then permit_lapse "$id" "$pid"; break; fi
    # Claude does not stop this hook when its terminal answers the prompt: its transcript shows the
    # call's result instead (verified on 2.1.330), checked every few seconds.
    if [[ -n "$tr" && $((n++ % 3)) -eq 0 ]]; then
      [[ -n "$tuid" ]] || tuid="$(permit_tool_use_id "$d/$pid.json")"
      if [[ -n "$tuid" ]] && tail -c +"$((off + 1))" "$tr" 2>/dev/null | grep -qF "\"tool_use_id\":\"$tuid\""; then permit_lapse "$id" "$pid" "its terminal answered the prompt"; break; fi
    fi
    if [[ -n "$(meta_file "$id" closed 2>/dev/null)" ]]; then
      permit_write_once "$ans" "$(jq -cn '{answer: "deny", by: "chartroom", note: "the task was closed", at: (now | todate)}')" || true
      break
    fi
    if (( $(date +%s) >= exp )); then
      if permit_write_once "$ans" "$(jq -cn '{answer: "expired", by: "chartroom", at: (now | todate)}')"; then
        permit_log "$id" "denied $pid: no answer within $(permit_wait_text) (expired)"
      fi
      break
    fi
    sleep 1
  done
  trap - TERM INT HUP
  PERMIT_ANSWER="$(cat "$ans" 2>/dev/null || echo '{"answer":"expired"}')"
}
permit_lapse() { # <id> <p-id> [why]
  permit_write_once "$(permit_tdir "$1")/$2.answer.json" "$(jq -cn --arg w "${3:-it stopped, or its terminal answered the prompt}" '{answer: "lapsed", by: "chartroom", why: $w, at: (now | todate)}')" &&
    permit_log "$1" "closed $2: the worker went on without chartroom's answer (${3:-it stopped, or its terminal answered the prompt})"
}

# The message a worker reads with a deny.
permit_deny_message() { # <answer json> <p-id>
  jq -r --arg p "$2" --arg m "$(permit_wait_text)" '
    def who:
      if .by == "second-mate" then "The second mate\(if (.ruling // "") != "" then " (under ruling \(.ruling))" else "" end)"
      elif .by == "xo" then "The XO\(if (.ruling // "") != "" then " (under ruling \(.ruling))" else "" end)"
      else "The commander" end;
    if .answer == "expired" then "No answer from the commander within \($m) (permission card \($p)), so this did not run. Post a `decision` event naming what you need and why, then carry on with other work or stop."
    elif .by == "chartroom" then "chartroom denied this (permission card \($p)): \(.note // "no answer")."
    else "\(who) denied this (permission card \($p))\(if (.note // "") != "" then ": \(.note)" else "" end). Do not retry it; carry on with other work, or post a `decision` event if you are blocked." end' <<<"$1"
}

# A hook's whole job for one payload. Claude runs a call whose hook prints nothing or times out, so
# a call the policy cannot judge fails closed: its input could not be built, the policy failed or ran
# past permit_eval_secs, or it gave anything but one verdict. That is `permit: unjudged` in the task's
# events, then a card held here at PreToolUse (on every runner: an "ask" would reach the policy
# again, in the permission hook), a deny at PermissionRequest, and no retry card after a refusal.
permit_hook() { # <event> <id> <payload>
  local ev="$1" id="$2" payload="$3" q="" v="" rc=0 fail="" failwhy="" s verdict="" rule="" why="" always_by="" tool input desc pid ans a r pre_by=""
  if ! q="$(permit_query "$id" "$ev" "$payload" 2>/dev/null)" || [[ -z "$q" ]]; then fail=error failwhy="its input could not be built"
  else
    v="$(permit_decide "$q" 2>/dev/null)" || rc=$?
    if (( rc == 142 )); then permit_eval_secs s; fail=timeout failwhy="the policy ran past ${s}s"
    elif (( rc != 0 )); then fail=error failwhy="the policy failed (exit $rc)"
    else
      IFS=$'\t' read -r verdict rule why always_by < <(jq -rs 'select(length == 1) | .[0] | select(type == "object" and (.verdict | IN("none", "allow", "deny", "card")))
        | [.verdict, .rule // "", .why // "", .always_by // ""] | @tsv' <<<"$v" 2>/dev/null)
      [[ -n "$verdict" ]] || fail=error failwhy="the policy gave no verdict"
    fi
  fi
  if [[ -n "$fail" ]]; then
    tool="$(jq -r '.tool_name | strings' <<<"$payload" 2>/dev/null)" || tool=""
    input="$(jq -c '.tool_input // {}' <<<"$payload" 2>/dev/null)" || input=""
    desc="a call chartroom could not read"
    [[ -z "$tool" || -z "$input" ]] || desc="$(permit_desc "$tool" "$input")"
    case "$ev" in
      denied) permit_log "$id" "unjudged $desc ($fail: $failwhy); auto mode had refused it, so no retry card"; return 0 ;;
      permission)
        permit_log "$id" "unjudged $desc ($fail: $failwhy); denied"
        permit_reply permission deny "chartroom could not judge this call ($fail), so it did not run. Retry it as a simpler command, or post a \`decision\` event naming what you need and why."
        return 0 ;;
    esac
    if [[ -z "$tool" || -z "$input" ]]; then
      permit_log "$id" "unjudged $desc ($fail: $failwhy); denied"
      permit_reply "$ev" deny "chartroom could not read this call, so it did not run. Report the failure to the XO."
      return 0
    fi
    permit_log "$id" "unjudged $desc ($fail: $failwhy); a card holds it for the commander"
    verdict=card rule=commander:unjudged why="chartroom could not judge this line: $fail"
    v="$(jq -cn --arg r "$rule" --arg w "$why" '{verdict: "card", rule: $r, why: $w}')"
  else
    if [[ "$ev" == agy-pre-tool && "$verdict" == none && "$rule" == question ]]; then permit_reply "$ev" allow; return 0; fi
    [[ "$verdict" == none && "$ev" != denied ]] && return 0 # the common case: nothing to say or log
    tool="$(jq -r '.tool' <<<"$q")"; input="$(jq -c '.input' <<<"$q")"; desc="$(permit_desc "$tool" "$input")"
    if [[ "$ev" == denied ]]; then permit_denied "$id" "$payload" "$q" "$desc"; return 0; fi
  fi
  case "$verdict" in
    deny)
      permit_reply "$ev" deny "chartroom refused this: it $why ($rule). A worker may not answer its own permission cards or change chartroom's records; if you need this, post a \`decision\` event saying why."
      permit_log "$id" "refused $desc ($rule)" ;;
    allow)
      permit_reply "$ev" allow
      case "$rule" in
        preapproved:*)
          rm -f "$(permit_tdir "$id")/pre/$(jq -r '.sig' <<<"$q")"
          pre_by="$(jq -r '.by // "commander"' "$(permit_tdir "$id")/${rule#preapproved:}.late.json" 2>/dev/null || jq -r '.by // "commander"' "$(permit_tdir "$id")/${rule#preapproved:}.answer.json" 2>/dev/null || echo commander)"
          case "$pre_by" in
            xo) a="once, as the XO allowed (${rule#preapproved:})" ;;
            second-mate) a="once, as the second mate allowed (${rule#preapproved:})" ;;
            *) a="once, as the commander allowed (${rule#preapproved:})" ;;
          esac ;;
        always:*)
          case "$always_by" in
            xo) a="by the XO's always rule (${rule#always:})" ;;
            second-mate) a="by the second mate's always rule (${rule#always:})" ;;
            ""|commander|app) a="by the commander's always rule (${rule#always:})" ;;
            *) a="by ${always_by}'s always rule (${rule#always:})" ;;
          esac ;;
        grant:*) a="by the task's grant (${rule#grant:})" ;;
        *) a="by policy ($rule)" ;;
      esac
      permit_log "$id" "allowed $desc $a" ;;
    card)
      if [[ "$ev" == pre-tool && "$rule" != commander:unjudged && "$(backend_runner "$id")" != headless ]]; then
        # An interactive worker shows a prompt for "ask", which reaches the permission hook.
        permit_reply pre-tool ask "chartroom: this needs the commander ($rule: $why). A permission card is waiting for their answer."
        return 0
      fi
      # No card, no hold: a call nobody can answer does not run.
      if ! pid="$(permit_card "$id" "$ev" "$payload" "$v" 1 2>/dev/null)" || [[ -z "$pid" ]]; then
        permit_log "$id" "could not raise a card for $desc ($rule); denied"
        permit_reply "$ev" deny "chartroom could not raise a permission card for this call, so it did not run. Post a \`decision\` event naming what you need and why."
        return 0
      fi
      PERMIT_ANSWER=""; permit_wait "$id" "$pid"; ans="$PERMIT_ANSWER"
      a="$(jq -r '.answer // "expired"' <<<"$ans")"
      case "$a" in
        once|always) permit_reply "$ev" allow ;;
        *) r="$(permit_deny_message "$ans" "$pid")"; permit_reply "$ev" deny "$r" ;;
      esac ;;
  esac
  return 0
}

# agy has no PermissionRequest callback: its catch-all PreToolUse must both classify and
# wait. A separate event selects the policy's local/unlisted rules and agy's reply protocol,
# leaving Claude's and Codex's flows unchanged. Bad payloads/records/policy results deny.
agy_permit_hook() { # <id> <agy payload>
  local payload reply="" tool mode
  if [[ -n "$1" ]] && task_exists "$1" && [[ -z "$(meta "$1" closed 2>/dev/null)" ]]; then
    payload="$(jq -ce -f "$CR_ROOT/lib/agy-permit.jq" <<<"$2" 2>/dev/null)" || payload=""
    if [[ -n "$payload" ]]; then
      tool="$(jq -r .tool_input.agy_tool <<<"$payload")"
      # Match the running process even if the home's or task's setting changes after launch.
      mode="${CHARTROOM_AGY_LAUNCH_PERMISSION:-$(agy_permission "$1")}" || mode=""
      [[ "$mode" =~ ^(bypass|auto|accept-edits|plan)$ ]] || { permit_reply agy-pre-tool deny "invalid agy permission mode"; return 0; }
      if [[ "$mode" == bypass && "$tool" =~ ^(invoke_subagent|define_subagent|schedule)$ ]]; then
        permit_reply agy-pre-tool deny "chartroom refuses $tool in bypass: subagent and scheduled-work hook inheritance is not verified. Report the need to the XO."
        permit_log "$1" "refused $tool in bypass (unverified hook inheritance)"
        return 0
      fi
      reply="$(permit_hook agy-pre-tool "$1" "$payload")" || reply=""
    fi
  fi
  if jq -e 'type == "object" and (.decision == "allow" or .decision == "deny")' >/dev/null 2>&1 <<<"$reply"; then
    # Empty output delegates to agy's own approvals in opt-out modes (older versions'
    # "allow" skipped those approvals). A deny is always explicit, in every mode.
    if [[ "$(jq -r .decision <<<"$reply")" == allow && "$mode" != bypass ]]; then return 0; fi
    printf '%s\n' "$reply"
  else
    permit_reply agy-pre-tool deny "chartroom could not evaluate this call (invalid payload, unavailable task or broker error). It did not run; report the failure to the XO."
  fi
}

# Auto mode refused a call: record it, say so when a chartroom allow should have covered it (then
# the hook's allow did not reach the classifier), and offer the commander a retry card.
permit_denied() { # <id> <payload> <query> <desc>
  local id="$1" payload="$2" q="$3" desc="$4" reason v rc=0
  reason="$(jq -r '.reason // "no reason given"' <<<"$payload" | tr '\n' ' ' | cut -c1-200)"
  v="$(permit_decide "$(jq -c '.event = "pre-tool"' <<<"$q")" 2>/dev/null)" || rc=$?
  # No verdict, no retry card: only a verdict says whether a guard refused the call.
  if (( rc != 0 )) || [[ -z "$(jq -rs 'select(length == 1) | .[0] | select(type == "object") | .verdict | strings' <<<"$v" 2>/dev/null)" ]]; then
    permit_log "$id" "auto mode refused $desc. Reason: $reason"
    permit_log "$id" "unjudged $desc ($(if (( rc == 142 )); then echo timeout; else echo error; fi): the policy gave no verdict for a retry); no retry card"
    return 0
  fi
  if [[ "$(jq -r '.verdict // ""' <<<"$v")" == allow ]]; then
    permit_log "$id" "auto mode refused $desc although chartroom allowed it ($(jq -r '.rule' <<<"$v")): the hook's allow did not pre-empt the classifier. Reason: $reason"
  else
    permit_log "$id" "auto mode refused $desc. Reason: $reason"
  fi
  [[ "$(jq -r '.verdict // ""' <<<"$v")" == deny ]] && return 0 # a guard's call: never a retry card
  permit_card "$id" denied "$payload" "$(jq -c '{rule: (.rule // "classifier"), why: (.why // ""), offer: (.offer // null)}' <<<"$v")" 0 >/dev/null || true
}

# ---------------------------------------------------------------- answers and grants

# 0 when this process runs under a chartroom worker: its environment says so, or an ancestor is a
# claude started with a task's claude-settings.json (every launched Claude worker is), in any home,
# while that file exists. Neither the environment nor the config decides it, since a worker sets
# both. The XO, the app and the commander's terminal have no such ancestor. A process that detaches
# itself from its worker (a double fork) escapes this check: the PreToolUse guard, which refuses
# any tool call that answers a permit or touches the record, is the first line.
permit_from_worker() {
  [[ -n "${CHARTROOM_TASK:-}" ]] && return 0
  local p="$$" args i
  for i in $(seq 1 40); do
    args="$(ps -o args= -p "$p" 2>/dev/null || true)"
    if [[ "$args" =~ ^[^[:space:]]*claude[^[:space:]/]*[[:space:]](.*[[:space:]])?--settings[[:space:]=]([^[:space:]]*/tasks/[^/[:space:]]+)/claude-settings\.json ]]; then
      [[ -f "${BASH_REMATCH[2]}/claude-settings.json" ]] && return 0
    fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)"
    [[ -n "$p" && "$p" -gt 1 ]] || break
  done
  return 1
}
permit_refuse_worker() { # <what> <task id or ""> -> dies
  if [[ -n "$2" ]] && task_exists "$2"; then
    permit_log "$2" "refused: a worker tried to $1 (guard:self-answer)"
    log_event "$2" decision "[breaking] a worker tried to $1; chartroom refused it. Need: the commander's look at what the worker was doing (chartroom peek $2)" >/dev/null 2>&1 || true
  fi
  die "a worker may not $1: only the commander answers permission cards (through the XO or the app)"
}

# 0 when the file has a character that is not whitespace. An empty file and a
# whitespace-only file are no answer, the same rule the desk parse uses.
permit_answer_present() { # <file>
  [[ -f "$1" ]] || return 1
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ [^[:space:]] ]] && return 0
  done <"$1"
  return 1
}

# Names of card files to read, in PERMIT_FILES. An answer with a non-space character is an
# answered, expired or lapsed card: `open` skips it before any parse. An empty or
# whitespace-only answer is no answer, so that card is still read. `all` keeps every card.
# The desk list is permit_desk_json, which keeps the last hour without this walk.
permit_collect() { # <task id or empty> <open|all>
  local only="$1" mode="$2" root f ans ng=0
  PERMIT_FILES=()
  root="$(permit_root)"
  [[ -d "$root" ]] || return 0
  shopt -q nullglob && ng=1
  shopt -s nullglob
  for f in "$root"/${only:-*}/p-*.json; do
    case "$f" in
      *.answer.json|*.late.json|*.escalated.json) continue ;;
    esac
    [[ -f "$f" ]] || continue
    ans="${f%.json}.answer.json"
    if [[ "$mode" != all ]] && permit_answer_present "$ans"; then continue; fi
    PERMIT_FILES+=("$f")
  done
  (( ng )) || shopt -u nullglob
}

# One jq per named card file: the card plus its answer, late and escalated siblings
# (null when absent or empty) and .state. A file that does not parse is skipped.
# `open` drops anything that is not still waiting. An empty or whitespace-only answer is no answer.
permit_rows_read() { # <now> <open|all> <card files...>
  local now="$1" keep="$2" f d
  shift 2
  (( $# )) || return 0
  for f in "$@"; do
    d="${f%.json}"
    jq -c --argjson now "$now" --arg keep "$keep" \
      --slurpfile a <(cat "$d.answer.json" 2>/dev/null || true) \
      --slurpfile l <(cat "$d.late.json" 2>/dev/null || true) \
      --slurpfile x <(cat "$d.escalated.json" 2>/dev/null || true) '
      . + {answer: ($a[0] // null), late: ($l[0] // null), escalated: ($x[0] // null)}
      | .state = (if .answer == null then (if $now < .expires_epoch then "open" else "lapsed" end)
                  elif .answer.answer == "expired" then "expired"
                  elif .answer.answer == "lapsed" then "lapsed" else "answered" end)
      | if $keep == "open" then select(.state == "open") else . end' "$f" 2>/dev/null || true
  done
}

# A card's state: open (waiting), answered, expired, lapsed (its wait ended unanswered: the hook
# was stopped, or the terminal answered), and the answer if any.
permit_rows() { # [<task id>] [--all] -> one JSON object per card
  local only="${1-}" all="${2-}" now mode=open
  [[ "$all" == 1 ]] && mode=all
  permit_collect "$only" "$mode"
  (( ${#PERMIT_FILES[@]} )) || return 0
  now="$(date +%s)"
  if [[ "$mode" == all ]]; then permit_rows_read "$now" all "${PERMIT_FILES[@]}"
  else permit_rows_read "$now" open "${PERMIT_FILES[@]}"; fi
}

# What the desk lists: open cards, plus expired or lapsed ones from the last hour.
# One jq reads the card files. One find selects answers older than an hour that
# contain a non-space character, and those cards are left out before the read.
# An empty or whitespace-only answer is no answer. A file that does not parse,
# or a sibling that is JSON but not an object, skips that card only. A file that
# cannot be read is an empty body, so that file is skipped and the other cards
# stay. A failed jq is a failed read, not an empty desk. An empty desk is the
# one find, and nothing from the read is written down.
permit_desk_add() { # <card json path>
  local base ans
  files+=("$1")
  base="${1%.json}"
  ans="$base.answer.json"
  [[ -e "$ans" ]] && files+=("$ans")
  [[ -e "$base.late.json" ]] && files+=("$base.late.json")
  [[ -e "$base.escalated.json" ]] && files+=("$base.escalated.json")
}

permit_desk_json() {
  local now root cut d f desk ref="" ng=0
  local -a files=()
  printf -v now '%(%s)T' -1
  root="$(permit_root)"
  [[ -d "$root" ]] || { echo '[]'; return 0; }
  cut=$((now - 3600))
  # One find, not a stat per card. The reference is touched at now-3600. The
  # stamp and touch -t both use UTC, so the autumn daylight-saving hour cannot
  # make the cut the later instant. An answer that is not newer, and that has a
  # non-space character, is settled: its card is left out before the read. The
  # find prints those answers and every card, and awk keeps only a card whose
  # answer was not settled. No per-card fork, and no bash loop over the settled ones.
  ref="$(mktemp "${TMPDIR:-/tmp}/cr-permit-cut.XXXXXX" 2>/dev/null || true)"
  if [[ -n "$ref" ]] && TZ=UTC0 touch -t "$(TZ=UTC0 printf '%(%Y%m%d%H%M.%S)T' "$cut")" "$ref"; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      permit_desk_add "$f"
    done < <(find "$root" -mindepth 2 -maxdepth 2 \
      \( -name 'p-*.answer.json' '!' -newer "$ref" -exec grep -l -E '[^[:space:]]' -- {} + \) -o \
      \( -name 'p-*.json' ! -name 'p-*.answer.json' ! -name 'p-*.late.json' ! -name 'p-*.escalated.json' -print \) \
      2>/dev/null | awk '
        /\.answer\.json$/ { old[$0] = 1; next }
        { cards[++n] = $0 }
        END {
          for (i = 1; i <= n; i++) {
            ans = cards[i]
            sub(/\.json$/, ".answer.json", ans)
            if (!(ans in old)) print cards[i]
          }
        }
      ' || true)
  else
    shopt -q nullglob || ng=1
    shopt -s nullglob
    for d in "$root"/*/; do
      [[ -d "$d" ]] || continue
      for f in "$d"p-*.json; do
        case "${f##*/}" in
          *.answer.json|*.late.json|*.escalated.json) continue ;;
        esac
        [[ -f "$f" ]] || continue
        permit_desk_add "$f"
      done
    done
    (( ng )) && shopt -u nullglob
  fi
  rm -f "$ref"
  if (( ${#files[@]} == 0 )); then
    echo '[]'
    return 0
  fi
  local one filter
  # Each file is copied into jq with its NUL bytes removed. A NUL inside one
  # file must not become a separator, or every card read after it shifts and
  # drops. A file that cannot be opened, or that vanishes between the find and
  # the read, is an empty body. One --rawfile of a path jq cannot open would
  # fail the whole program, and that must not hide every card.
  filter="$(cat <<'JQ'
def kind:
  if endswith(".answer.json") then "answer"
  elif endswith(".late.json") then "late"
  elif endswith(".escalated.json") then "escalated"
  else "card" end;
def base:
  if endswith(".answer.json") then .[0:-12]
  elif endswith(".late.json") then .[0:-10]
  elif endswith(".escalated.json") then .[0:-15]
  else .[0:-5] end;
def parse:
  if (. == "" or (test("\\S") | not)) then {v: null, st: "empty"}
  else (try fromjson catch "BAD") as $v
  | if $v == "BAD" then {v: null, st: "bad"}
    elif ($v | type) == "object" then {v: $v, st: "ok"}
    else {v: null, st: "bad"} end
  end;
(split("\u0000") | if length > 0 and .[-1] == "" then .[0:-1] else . end) as $parts
| [range(0; ($parts | length); 2) | {file: $parts[.], body: ($parts[. + 1] // "")}]
| group_by(.file | base)
| map(
    (map({key: (.file | kind), value: (.body | parse)}) | from_entries) as $p
    | ($p.card // {v: null, st: "missing"}) as $c
    | ($p.answer // {v: null, st: "missing"}) as $a
    | ($p.late // {v: null, st: "missing"}) as $l
    | ($p.escalated // {v: null, st: "missing"}) as $e
    | select($c.st == "ok" and $a.st != "bad" and $l.st != "bad" and $e.st != "bad")
    | $c.v + {answer: $a.v, late: $l.v, escalated: $e.v}
    | .state = (if .answer == null then (if $now < .expires_epoch then "open" else "lapsed" end)
                elif .answer.answer == "expired" then "expired"
                elif .answer.answer == "lapsed" then "lapsed" else "answered" end)
    | (.answer.at // null) as $at
    | (if ($at | type) == "string" and ($at | length) >= 19 then
         try ($at[0:19] + "Z" | fromdateiso8601) catch null
       else null end) as $at_epoch
    | (if (.expires_epoch | type) == "number" then .expires_epoch else null end) as $exp
    | (if $at_epoch != null then $at_epoch elif $exp != null then $exp else null end) as $base
    | select(.state == "open"
        or ((.state == "expired" or .state == "lapsed") and .late == null and $base != null and ($now - $base) < 3600))
  )
JQ
)"
  desk="$(
    {
      for one in "${files[@]}"; do
        printf '%s\0' "$one"
        tr -d '\000' < "$one" 2>/dev/null || true
        printf '\0'
      done
    } | jq -Rs --argjson now "$now" "$filter"
  )" || return 1
  printf '%s\n' "$desk"
}
# A card of the task answered in the last <seconds> (by anyone: the commander, the app, chartroom's expiry).
permit_answered_within() { # <task id> <seconds>
  local f now t; [[ "$2" =~ ^[0-9]+$ ]] && (( $2 > 0 )) || return 1
  now="$(date +%s)"; shopt -s nullglob
  for f in "$(permit_tdir "$1")"/p-*.answer.json; do
    permit_answer_present "$f" || continue
    # GNU stat first: on Linux `stat -f` reports the filesystem and succeeds.
    t="$(stat -c %Y "$f" 2>/dev/null)" || t="$(stat -f %m "$f" 2>/dev/null)" || t=0; [[ "$t" =~ ^[0-9]+$ ]] || t=0
    (( now - t <= $2 )) && { shopt -u nullglob; return 0; }
  done
  shopt -u nullglob; return 1
}
# A card the worker's call is waiting on (not a retry card, which holds nothing).
permit_open() { [[ -n "$(permit_rows "$1" 0 | jq -c 'select(.blocking)' | head -n 1)" ]]; } # <task id>

# A one-time pre-approval of the card's exact call, consumed by the next matching hook.
permit_preapprove() { # <task id> <card json>
  local d; d="$(permit_tdir "$1")/pre"; mkdir -p "$d"
  jq -r '.id' <<<"$2" >"$d/$(jq -r '.sig' <<<"$2")"
}
# A card with an offer adds one record per command of its line: its words, and the rule and reason
# the card was asked under, which a later call must share (lib/permit.jq, always_words).
permit_always_add() { # <task id> <card json> <by>
  jq -c --arg by "$3" '(now | todate) as $at
    | if (.offer | type) == "array" and (.offer | length) > 0 then
        . as $c | .offer[] | {tool: $c.tool, pattern: ((.words | join(" ")) + (if .exact then "" else ":*" end)),
          words, exact, rule: $c.rule, why: $c.reason, from: $c.id, by: $by, at: $at}
      else {tool, pattern, from: .id, by: $by, at: $at} end' <<<"$2" >>"$(permit_tdir "$1")/always.ndjson"
}

cmd_permit() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    ls|list) permit_cmd_ls "$@" ;;
    show) permit_cmd_show "$@" ;;
    answer) permit_cmd_answer "$@" ;;
    escalate) permit_cmd_escalate "$@" ;;
    audit) permit_cmd_audit "$@" ;;
    grant|revoke|grants) permit_cmd_grant "$sub" "$@" ;;
    *) die "usage: chartroom permit ls [<task or card>] [--all] [--json] | show <card> | answer <card> once|always|deny [--note <text>] [--by commander|app|xo|second-mate] [--via xo|terminal|app|second-mate] [--ruling <r-id>] | escalate <card> [--note <text>] [--by xo|second-mate] | audit [--since <Nd|Nh|YYYY-MM-DD>] [--by commander|app|xo|second-mate|policy] [--ruling <r-id>] [--json] | grant <task> <name>... | revoke <task> <name>... | grants <task>" ;;
  esac
}

# The XO hands an open card to the commander: the app pushes it at once (not after its hold) and
# the card says the XO left it to them, with its note. The second mate never addresses the
# commander: its escalation hands the card to the XO (an es- record in the XO's stream) and the
# card keeps the app's usual hold, like any other card; only the XO's own escalate skips it.
# Never a worker.
permit_cmd_escalate() {
  local pid="${1:-}" note="" by="xo" id d rec desc
  [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]] && by="second-mate"
  [[ -n "$pid" ]] || die "usage: chartroom permit escalate <p-id or task/p-id> [--note <text>] [--by xo|second-mate]"
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --note) [[ $# -ge 2 ]] || die "permit escalate: --note requires a value"; note="$2"; shift 2 ;;
      --by) [[ $# -ge 2 ]] || die "permit escalate: --by requires a value"; by="$2"; shift 2 ;;
      *) die "permit escalate: unknown arg $1" ;;
    esac
  done
  [[ "$by" =~ ^(xo|second-mate)$ ]] || die "permit escalate: --by is xo or second-mate"
  permit_ref "$pid" || true
  id="$PR_TASK"
  permit_from_worker && permit_refuse_worker "escalate permission card $PR_ID" "$id"
  [[ -n "$id" ]] || die "$PR_ERR"
  pid="$PR_ID"
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]]; then
    [[ "$by" == second-mate ]] || die "second-mate authority fence: 'permit escalate' during a second-mate run may only use --by second-mate (got --by $by)"
    if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" && "$id" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
      die "second-mate authority fence: 'permit escalate $pid' targets task '$id' outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
    fi
  fi
  [[ "$(permit_rows "$id" 1 | jq -r --arg p "$pid" 'select(.id == $p) | .state')" == open ]] \
    || die "permit escalate: $pid is not open (answered, expired or lapsed): nothing to hand over"
  [[ "$note" != *$'\n'* ]] || note="${note//$'\n'/ }"
  d="$(permit_tdir "$id")"
  desc="$(jq -r '.desc // .tool // ""' "$d/$pid.json" 2>/dev/null || true)"
  if [[ "$by" == second-mate ]]; then
    if declare -F second_mate_emit_escalation >/dev/null 2>&1; then
      second_mate_emit_escalation --task "$id" --reason permit --ref "$pid" \
        --summary "Permission card $pid (${desc:-tool call})${note:+ — $note}" >/dev/null ||
        die "permit escalate: failed to deliver escalation for $pid to the XO"
    fi
    permit_log "$id" "handed $pid to the XO (by second-mate)${note:+: \"$note\"}"
  else
    rec="$(jq -cn --arg by "$by" --arg n "$note" '{by: $by, note: $n, at: (now | todate)}')"
    printf '%s\n' "$rec" >"$d/$pid.escalated.json.tmp" && mv "$d/$pid.escalated.json.tmp" "$d/$pid.escalated.json"
    permit_log "$id" "escalated $pid to the commander${note:+: \"$note\"}"
  fi
  if declare -F second_mate_record_action >/dev/null 2>&1; then
    second_mate_record_action permit_escalate "$pid" "" "$note" "$id"
  fi
  stamp_changed
  if [[ "$by" == second-mate ]]; then echo "handed $pid to the XO: the app keeps its usual hold"
  else echo "escalated $pid: the commander's app pushes it now"; fi
}

permit_cmd_ls() {
  local only="" all=0 json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) all=1 ;;
      --json) json=1 ;;
      -*) die "permit ls: unknown flag $1" ;;
      *)
        if [[ "$1" =~ ^p-[0-9a-f]{4,16}$ ]]; then
          permit_ref "$1" || die "$PR_ERR"
          only="$PR_TASK"
        else
          only="$(cmd_resolve "$1")" || exit 1
        fi
        ;;
    esac
    shift
  done
  if [[ $json -eq 1 ]]; then permit_rows "$only" "$all" | jq -s -c '.'; return; fi
  permit_rows "$only" "$all" | jq -r --argjson now "$(date +%s)" '
    "\(.id)  \(.task)  \(.state)\(if .state == "open" then " (\(((.expires_epoch - $now) / 60) | floor)m left)" else "" end)  \(.desc)  [\(.rule)]"
    + (if .why != "" then "\n    why: \(.why)" else "" end)
    + "\n    always would allow: \(.pattern)"
    + (if .answer != null then "\n    answer: \(.answer.answer) by \(.answer.by)\(if (.answer.via // "") != "" then " via \(.answer.via)" else "" end)\(if (.answer.ruling // "") != "" then " (ruling \(.answer.ruling))" else "" end)\(if (.answer.note // "") != "" then ": \(.answer.note)" else "" end)" else "" end)'
}

permit_cmd_show() {
  local pid="${1:-}" id
  [[ -n "$pid" ]] || die "usage: chartroom permit show <p-id or task/p-id>"
  permit_ref "$pid" || die "$PR_ERR"
  id="$PR_TASK"; pid="$PR_ID"
  permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)'
}

# Verify <r-id> exists and is currently live in rulings.log. Dies with a specific message if not.
permit_require_live_ruling() { # <r-id>
  local rid="$1" all
  [[ "$rid" =~ ^r-[0-9a-f]{4,}$ ]] || die "ruling must be an id such as r-1a2b (got '$rid')"
  rules_live_json | jq -e --arg r "$rid" 'any(.[]; .id == $r)' >/dev/null && return 0
  all="$(rules_json)"
  if jq -e --arg r "$rid" 'any(.[]; .id == $r)' <<<"$all" >/dev/null; then
    die "ruling $rid is no longer live (superseded or retired): cannot cite it"
  fi
  die "no such ruling: $rid"
}

# Mechanical fence for --by second-mate: re-evaluates the card's actual call through
# lib/permit.jq (with inspect_classes=true) so EVERY matched class across the entire command line is
# checked, never just the card's headline rule. Allows answering when chartroom's policy positively
# allows the call (local:* or the cited ruling's own structured permit rule) OR when the call falls
# in commander:unlisted or commander:elsewhere (safe outside-worktree reads/writes) with no
# forbidden class anywhere on the line, so a live standing ruling can cover it by judgment
# (ruling r-9f49, 2026-12-03, superseding earlier plan text on prod-read: production — including
# production reads — stays fenced and goes to the XO). Every other class (guard:*, secrets, money,
# controls, outward, non-local HTTP calls, production and flags, sudo/remote hosts, unsafe write
# targets including shell rc/profile files, ~/.gitconfig, outside .git/hooks or .git/config, ~/bin
# and PATH dirs, unreadable lines/scripts, precommand wrappers) is forbidden. Prints the refusal
# reason and returns 0 when forbidden; returns 1 when eligible.
permit_second_mate_forbidden() { # <task id> <card json> <ruling id>
  local id="$1" card="$2" ruling="${3:-}" card_rule wt="" branch="" base="" project="" kind="" review_of="" cur="" bprefix="" repo="" prs="" tool="" cmd=""
  card_rule="$(jq -r '.rule // ""' <<<"$card")"
  if [[ "$card_rule" == guard:* || "$card_rule" =~ ^commander:(secrets|money|controls)$ ]]; then
    echo "$card_rule requires the commander; escalate instead"; return 0
  fi
  meta_path "$id"
  if [[ -n "$META_PATH" && -f "$META_PATH" ]]; then
    { IFS= read -r wt; IFS= read -r branch; IFS= read -r base; IFS= read -r project; IFS= read -r kind; IFS= read -r review_of; } < <(jq -r '(.worktree // ""), (.branch // ""), (.base // ""), (.project // ""), (.kind // ""), (.review_of // "")' "$META_PATH" 2>/dev/null) || true
  fi
  { IFS= read -r tool; IFS= read -r cmd; } < <(jq -r '(.tool // ""), ((.input.command | strings) // "" | gsub("\n"; " ") | .[0:4000])' <<<"$card") || { echo "unreadable card payload"; return 0; }
  if [[ "$tool" == Bash && -n "$wt" && -d "$wt" && "$cmd" =~ (^|[^A-Za-z0-9_-])(git|gh)[[:space:]] ]]; then
    cur="$(git -C "$wt" branch --show-current 2>/dev/null || true)"
    [[ -z "$branch" || "$branch" != *"$id" ]] || bprefix="${branch%"$id"}"
    base="${base#origin/}"; base="${base#refs/heads/}"; [[ "$base" =~ ^[0-9a-f]{40}$ ]] && base=""
  fi
  if [[ "$tool" == Bash && -n "$project" && "$cmd" =~ (^|[^A-Za-z0-9_-])gh[[:space:]]+api[[:space:]] ]]; then
    repo="$(node_canon_remote "$(git -C "$project" config --get remote.origin.url 2>/dev/null || true)")"
    if [[ "$repo" == github.com/*/* ]]; then
      repo="${repo#github.com/}"
      events_path "$id"
      prs="$(cat "$EVENTS_PATH" "$(tdir "$id")/report.md" "$(tdir "$id")/links.ndjson" 2>/dev/null | grep -oiE "github\.com/$repo/pull/[0-9]+" | grep -oE '[0-9]+$' | sort -u | paste -sd, - || true)"
    else repo=""; fi
  fi
  store_uid_of
  local q v bad
  q="$(jq -c --arg wt "$wt" --arg td "$(tdir "$id")" --arg permits "$(permit_root)" --arg uh "$HOME" --arg db "${STORE_DB:-$CR_DB}" \
    --arg branch "$branch" --arg cur "$cur" --arg bprefix "$bprefix" --arg bbase "$base" --arg repo "${repo,,}" --arg prs "$prs" '
    {event: "pre-tool", tool: .tool, input: (.input // {}), sig: (.sig // ""), cwd: (if (.cwd // "") != "" then .cwd else $wt end),
     roots: {agy: ((.event // "") == "agy-pre-tool"), worktree: $wt, task_dir: $td, scratch: "", permits: $permits, user_home: $uh, db: $db},
     branch: $branch, current_branch: $cur, grants: [], always: [], pre: null,
     branch_prefix: $bprefix, base_branch: $bbase, repo: $repo, prs: ($prs | split(",") | map(select(length > 0))),
     ruling_rules: [], inspect_classes: true}' <<<"$card")" || { echo "could not build policy query"; return 0; }
  v="$(permit_decide "$q" 2>/dev/null)" || { echo "policy evaluation failed (fail-closed)"; return 0; }
  [[ -n "$v" ]] && jq -e 'type == "object" and (.verdict | type) == "string"' >/dev/null 2>&1 <<<"$v" || { echo "invalid policy verdict (fail-closed)"; return 0; }
  if [[ "$(jq -r '.verdict' <<<"$v")" == deny ]]; then
    echo "guard rule ($(jq -r '.rule' <<<"$v")) cannot be answered by second-mate"; return 0
  fi
  # Any match of secrets, money, controls, sudo or remote machine anywhere on the line is always forbidden.
  bad="$(jq -r '
    [.classes[]? | select((.class | IN("secrets", "money", "controls"))
      or (.class == "elsewhere" and (.kind | IN("a file outside the worktree", "a write outside the worktree") | not)))]
    | first // empty | "\(.class) (\(.kind))"' <<<"$v")"
  if [[ -n "$bad" ]]; then
    echo "commander:$bad requires the commander; escalate instead"; return 0
  fi
  # Any network client (curl/wget/http/xh/nc/ssh/scp/rsync/tsh/rclone/... or WebFetch) stays
  # forbidden to the second mate and goes to the XO.
  local net_cli
  net_cli="$(jq -r '[.sm_net_clients[]?] | first // empty' <<<"$v")"
  if [[ -n "$net_cli" || "$tool" == WebFetch ]]; then
    echo "commander:outward (network client '${net_cli:-$tool}') requires the commander; escalate instead"; return 0
  fi
  # Fail closed on unresolved paths, any path inside chartroom's home outside this task's work roots
  # (regardless of command), and non-readonly writes into unsafe system/agent-config/Library/secrets,
  # shell rc/profile, global git/tool config, outside .git/hooks or .git/config, ~/bin or PATH dirs.
  # Every protection check compares paths case-insensitively (macOS/APFS disks ignore capitals).
  local bad_write
  bad_write="$(jq -r --arg home "${CR_HOME:-}" --arg wt "$wt" --arg td "$(tdir "$id")" --arg uh "$HOME" --arg path_env "${PATH:-}" '
    def lc: ascii_downcase;
    def under_exact($r): $r != "" and (. == $r or startswith($r + "/"));
    def under_ci($r): $r != "" and ((lc) as $p | ($r | lc) as $rl | $p == $rl or ($p | startswith($rl + "/")));
    def path_dirs: ($path_env | split(":") | map(select(length > 1 and startswith("/")) | sub("/+$"; "")));
    def unsafe_target($uh; $pds):
      . as $p
      | $p == "" or $p == "/" or ($uh != "" and ($p | lc) == ($uh | lc))
      or ($p | test("^/(etc|usr|bin|sbin|opt|System|Library|Applications)(/|$)"; "i"))
      or ($p | test("^/(var|Users|home|private|private/var)$"; "i"))
      or ($p | test("^/private/(?!tmp(/|$)|var/tmp(/|$)|var/folders(/|$))"; "i"))
      or ($p | test("/\\.(ssh|aws|kube|gnupg|claude|codex|agents|gemini|grok|config|local)(/|$)"; "i"))
      or ($p | test("/\\.(zshrc|zshenv|zprofile|zlogin|zlogout|bashrc|bash_profile|bash_login|bash_logout|profile|kshrc|cshrc|tcshrc|inputrc|gitconfig|gitattributes|netrc|npmrc|pypirc|gemrc|curlrc|wgetrc|hgrc)$"; "i"))
      or ($p | test("/\\.git/(hooks|config|info)(/|$)"; "i"))
      or ($uh != "" and (($p | under_ci($uh + "/Library")) or ($p | under_ci($uh + "/bin")) or ($p | under_ci($uh + "/.local/bin"))))
      or ($pds | any(. as $d | $p | under_ci($d)));
    path_dirs as $pds
    | ((.wpaths // []) + (.tool_write_paths // [])) as $wp
    | ((.non_ro_paths // []) + $wp) as $nrp
    | ((.all_paths // []) + (.tool_all_paths // []) + $nrp) as $ap
    | if ($ap | any(startswith("/__unresolved__/"))) then
        "path or write target after an unresolved cd or variable requires the commander; escalate instead"
      elif $home != "" and ($ap | any(under_ci($home) and ((under_exact($wt) or under_exact($td)) | not))) then
        "access inside chartroom home (\($home)) outside the task'\''s work roots requires the commander; escalate instead"
      elif ($nrp | any(((under_exact($wt) or under_exact($td)) | not) and unsafe_target($uh; $pds))) then
        "write target in a protected system, shell/git config, PATH, agent-config, Library or secrets location requires the commander; escalate instead"
      else empty end' <<<"$v")"
  if [[ -n "$bad_write" ]]; then
    echo "$bad_write"; return 0
  fi
  # Refuse any Bash card the policy could not read (inline code, git -c/GIT_*, shells/eval,
  # substitutions/heredocs, or scripts/binaries outside the task's work roots).
  local unreadable
  unreadable="$(jq -r '.unreadable // empty' <<<"$v")"
  if [[ -n "$unreadable" ]]; then
    echo "$unreadable; escalate instead"; return 0
  fi
  # A command behind a precommand wrapper or modifier (sudo, env, exec, command, builtin, nice,
  # nohup, time, timeout, xargs, arch, script, flock, watch, parallel, noglob, stdbuf, ...):
  # what runs is the commander's to judge.
  local wrapped
  wrapped="$(jq -r '[.wrappers[]?] | first // empty' <<<"$v")"
  if [[ -n "$wrapped" ]]; then
    echo "the call runs a command behind the precommand wrapper '$wrapped'; escalate instead"; return 0
  fi
  # Refuse subcommand runners (find -exec, fd -exec, git rebase --exec / submodule foreach),
  # production env vars, remote DB URIs, and unknown commands with outward/deploy/remote/prod args.
  local sm_risky
  sm_risky="$(jq -r '.sm_risky // empty' <<<"$v")"
  if [[ -n "$sm_risky" ]]; then
    echo "$sm_risky; escalate instead"; return 0
  fi
  # Eligibility check: re-evaluate the call as a permission prompt with no implicit grants and
  # only the cited ruling's own structured permit rules. Eligible when:
  #   1. chartroom's policy allows it as local work (local:*) or under the cited ruling's own
  #      structured permit rule; OR
  #   2. the call is commander:unlisted or commander:elsewhere with no forbidden class anywhere on
  #      the line AND every program in the Bash command is on the explicit known-safe allowlist
  #      (read-only tools, plain shell/local file utilities, direct test runners, linters,
  #      formatters, and type checkers — unknown = forbidden), or the tool is a safe file tool
  #      (outside protected targets).
  local tproj="${project%/}" rr qa va vrule vverdict non_eligible dis
  tproj="${tproj##*/}"
  # (With no ruling named, the service's own check before a judgment run: any live ruling's rule.)
  rr="$(permit_ruling_rules_json 2>/dev/null | jq -c --arg r "$ruling" '[.[]? | select($r == "" or .ruling == $r)]' 2>/dev/null)" || rr='[]'
  [[ -n "$rr" ]] || rr='[]'
  qa="$(jq -c --argjson rr "$rr" --arg tkind "$kind" --argjson is_review "$([[ -n "$review_of" ]] && echo true || echo false)" --arg tproj "$tproj" '
    .event = "permission" | .grants = [] | .always = [] | .pre = null | .ruling_rules = $rr
    | .task_kind = $tkind | .is_review = $is_review | .task_project = $tproj | del(.inspect_classes)' <<<"$q")" || { echo "could not build policy query"; return 0; }
  va="$(permit_decide "$qa" 2>/dev/null)" || va='{}'
  vverdict="$(jq -r '.verdict // ""' <<<"$va" 2>/dev/null || true)"
  vrule="$(jq -r '.rule // ""' <<<"$va" 2>/dev/null || true)"
  if [[ "$vverdict" == allow ]] && [[ ( -n "$ruling" && "$vrule" == "ruling:$ruling" ) || ( -z "$ruling" && "$vrule" == ruling:* ) ]]; then
    return 1
  fi
  non_eligible="$(jq -r '[.classes[]? | select(.class != "elsewhere")] | first // empty | "\(.class) (\(.kind))"' <<<"$v")"
  if [[ -n "$non_eligible" ]]; then
    echo "commander:$non_eligible requires the commander; escalate instead"; return 0
  fi
  if [[ ( "$vverdict" == allow && "$vrule" == local:* ) || ( "$vverdict" == card && ( "$vrule" == commander:unlisted || "$vrule" == commander:elsewhere ) ) ]]; then
    if [[ "$tool" == Bash ]]; then
      dis="$(jq -r '[.sm_disallowed[]?] | join(", ")' <<<"$v")"
      if [[ -n "$dis" ]]; then
        echo "program not on second-mate safe allowlist ($dis) requires the commander; escalate instead"; return 0
      fi
      return 1
    fi
    case "$tool" in
      Read|Glob|Grep|LS|NotebookRead|Write|Edit|MultiEdit|NotebookEdit) return 1 ;;
      *) echo "tool '$tool' is not on second-mate safe allowlist and requires the commander; escalate instead"; return 0 ;;
    esac
  fi
  echo "$(jq -r '"\(.rule // "commander:unlisted") (\(.why // "no rule covers it"))"' <<<"$va" 2>/dev/null || echo "commander:unlisted") requires the commander; escalate instead"
  return 0
}

permit_cmd_answer() {
  local pid="${1:-}" ans="${2:-}" note="" by=commander via="" ruling="" id d card rec cur desc msg why
  [[ -n "$pid" && -n "$ans" ]] || die "usage: chartroom permit answer <p-id or task/p-id> once|always|deny [--note <text>] [--by commander|app|xo|second-mate] [--via xo|terminal|app|second-mate] [--ruling <r-id>]"
  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --note) [[ $# -ge 2 ]] || die "permit answer: --note requires a value"; note="$2"; shift 2 ;;
      --by) [[ $# -ge 2 ]] || die "permit answer: --by requires a value"; by="$2"; shift 2 ;;
      --via) [[ $# -ge 2 ]] || die "permit answer: --via requires a value"; via="$2"; shift 2 ;;
      --ruling) [[ $# -ge 2 ]] || die "permit answer: --ruling requires a value"; ruling="$2"; shift 2 ;;
      *) die "permit answer: unknown arg $1" ;;
    esac
  done
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 && "$by" != second-mate ]]; then
    die "second-mate authority fence: 'permit answer' during a second-mate run may only use --by second-mate (got --by $by)"
  fi
  permit_ref "$pid" || true
  id="$PR_TASK"
  permit_from_worker && permit_refuse_worker "answer permission card $PR_ID" "$id"
  [[ -n "$id" ]] || die "$PR_ERR"
  pid="$PR_ID"
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 && -n "${CHARTROOM_SECOND_MATE_TASK:-}" && "$id" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
    die "second-mate authority fence: 'permit answer $pid' targets task '$id' outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
  fi
  [[ "$ans" =~ ^($PERMIT_ANSWERS)$ ]] || die "an answer is one of: ${PERMIT_ANSWERS//|/, }"
  [[ "$by" =~ ^(commander|app|xo|second-mate)$ ]] || die "--by is commander, app, xo or second-mate"
  if [[ -z "$via" ]]; then
    case "$by" in
      app) via=app ;;
      second-mate) via=second-mate ;;
      xo) via=xo ;;
      *) if [[ -n "${CLAUDECODE:-}${CODEX_SANDBOX:-}${CHARTROOM_HARNESS:-}" ]]; then via=xo; else via=terminal; fi ;;
    esac
  fi
  [[ "$via" =~ ^(xo|terminal|app|second-mate)$ ]] || die "--via is xo, terminal, app or second-mate"
  if [[ "$by" == second-mate && "$via" != second-mate ]]; then
    die "permit answer refused (--by second-mate): --via must be second-mate (got --via $via)"
  fi
  if [[ "$by" == second-mate && "$ans" == always ]]; then
    die "permit answer refused (--by second-mate): second-mate may only answer once or deny (use 'once', or attach a standing policy rule with 'chartroom rule permit' for recurring calls)"
  fi
  if [[ "$by" == second-mate && -z "$ruling" ]]; then
    die "permit answer: --by second-mate requires --ruling <r-id> naming a live standing ruling"
  fi
  if [[ -n "$ruling" ]]; then permit_require_live_ruling "$ruling"; fi
  [[ "$note" != *$'\n'* ]] || note="${note//$'\n'/ }"
  d="$(permit_tdir "$id")"; card="$(cat "$d/$pid.json")"; desc="$(jq -r '.desc' <<<"$card")"
  if [[ "$by" == second-mate ]] && why="$(permit_second_mate_forbidden "$id" "$card" "$ruling")"; then
    die "permit answer refused (--by second-mate): $why"
  fi
  rec="$(jq -cn --arg a "$ans" --arg by "$by" --arg via "$via" --arg n "$note" --arg r "$ruling" \
    '{answer: $a, by: $by, via: $via, note: $n, at: (now | todate)} + (if $r != "" then {ruling: $r} else {} end)')"
  local word; case "$ans" in once) word="allowed $pid once" ;; always) word="allowed $pid always for this task" ;; deny) word="denied $pid" ;; esac
  local who="by $by (via $via${ruling:+, ruling $ruling})${note:+, note: \"$note\"}"
  if permit_write_once "$d/$pid.answer.json" "$rec"; then
    [[ "$ans" == always ]] && permit_always_add "$id" "$card" "$by"
    permit_log "$id" "$word $who: $desc"
    if declare -F second_mate_auto_ack_ref >/dev/null 2>&1; then second_mate_auto_ack_ref "$pid" || true; fi
    if declare -F second_mate_record_action >/dev/null 2>&1; then second_mate_record_action "permit_${ans}" "$pid" "$ruling" "$note" "$id"; fi
    if [[ "$(jq -r '.blocking' <<<"$card")" != true ]]; then
      # A retry card: the worker moved on, so the answer is a pre-approval and a word to it.
      [[ "$ans" == once ]] && permit_preapprove "$id" "$card"
      permit_tell_worker "$id" "$ans" "$card" "$note" "$by" "$ruling"
    fi
    # a worker on a device waits there: the answer goes to it (lib/backends/node.sh)
    if [[ "$(backend_runner "$id")" == node ]]; then node_permit_sync "$id"; fi
    echo "$word: $desc"
    return 0
  fi
  cur="$(cat "$d/$pid.answer.json")"
  if [[ "$(jq -r '.answer' <<<"$cur")" =~ ^(expired|lapsed)$ && "$ans" != deny ]]; then
    # Answered after the wait ran out: the worker was denied, so this becomes a pre-approval and a
    # word to it (the commander's ruling: a late allow is not lost).
    permit_write_once "$d/$pid.late.json" "$rec" || die "$pid was already answered late: $(jq -r '"\(.answer) by \(.by) at \(.at)"' "$d/$pid.late.json")"
    if [[ "$ans" == always ]]; then permit_always_add "$id" "$card" "$by"; else permit_preapprove "$id" "$card"; fi
    permit_log "$id" "$word (late, after it $(jq -r '.answer' <<<"$cur")) $who: $desc"
    if declare -F second_mate_auto_ack_ref >/dev/null 2>&1; then second_mate_auto_ack_ref "$pid" || true; fi
    if declare -F second_mate_record_action >/dev/null 2>&1; then second_mate_record_action "permit_${ans}" "$pid" "$ruling" "$note" "$id"; fi
    permit_tell_worker "$id" "$ans" "$card" "$note" "$by" "$ruling"
    if [[ "$(backend_runner "$id")" == node ]]; then node_permit_sync "$id"; fi
    echo "$word (late): $desc; the worker is told to run it again"
    return 0
  fi
  msg="$(jq -r '"\(.answer) by \(.by)\(if (.via // "") != "" then " via \(.via)" else "" end)\(if (.ruling // "") != "" then " (ruling \(.ruling))" else "" end) at \(.at)"' <<<"$cur")"
  die "$pid was already answered: $msg (the first answer wins)"
}

# A task's answers, "always" patterns and pre-approvals as {relative path: content}: what a
# worker on a device needs of them (lib/backends/node.sh node_permit_sync).
permit_sync_files_json() { # <id>
  local d; d="$(permit_tdir "$1")"
  (cd "$d" 2>/dev/null && find . -maxdepth 2 -type f \( -name 'p-*.answer.json' -o -name 'p-*.late.json' -o -name always.ndjson -o -path './pre/*' \) | sed 's|^\./||') |
    while IFS= read -r f; do jq -cn --arg f "$f" --rawfile c "$d/$f" '{($f): $c}'; done | jq -s -c 'add // {}'
}

# Tell the worker the outcome of a card it is no longer waiting on.
permit_tell_worker() { # <task id> <answer> <card json> <note> [by] [ruling]
  local id="$1" ans="$2" card="$3" note="$4" by="${5:-commander}" ruling="${6:-}" desc pattern actor msg
  desc="$(jq -r '.desc' <<<"$card")"; pattern="$(jq -r '.pattern' <<<"$card")"
  case "$by" in
    second-mate) actor="The second mate${ruling:+ (under ruling $ruling)}" ;;
    xo) actor="The XO${ruling:+ (under ruling $ruling)}" ;;
    *) actor="The commander" ;;
  esac
  case "$ans" in
    once) msg="$actor allowed $desc (permission card $(jq -r '.id' <<<"$card")). Run it again now; chartroom lets exactly that call through once." ;;
    always) msg="$actor allowed $desc for the rest of this task (permission card $(jq -r '.id' <<<"$card")): chartroom now allows calls matching \`$pattern\`. Run it again now." ;;
    deny) msg="$actor said no to $desc (permission card $(jq -r '.id' <<<"$card")). Do not retry it." ;;
  esac
  [[ -n "$note" ]] && msg+=" Their note: $note"
  [[ -n "$(meta "$id" dispatched)" && -z "$(meta "$id" closed)" ]] || return 0
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 && "${CHARTROOM_SECOND_MATE_SNAP_OFF:-}" =~ ^[0-9]+$ ]]; then
    ( cmd_steer "$id" --by second-mate --if-unchanged "$CHARTROOM_SECOND_MATE_SNAP_OFF" "$msg" >/dev/null 2>&1 ) || log_event "$id" note "could not tell the worker about $(jq -r '.id' <<<"$card"); steer it: $msg"
  else
    ( cmd_steer "$id" "$msg" >/dev/null 2>&1 ) || log_event "$id" note "could not tell the worker about $(jq -r '.id' <<<"$card"); steer it: $msg"
  fi
}

# ---------------------------------------------------------------- audit

# Parse --since (<Nd>, <Nh>, YYYY-MM-DD, or ISO-8601 UTC) into an ISO-8601 UTC string.
permit_since_iso() { # <spec>
  local s="$1"
  if [[ "$s" =~ ^([0-9]+)([dh])$ && "${BASH_REMATCH[1]}" -gt 0 ]]; then
    local mult=3600; [[ "${BASH_REMATCH[2]}" == d ]] && mult=86400
    jq -rn --argjson off "$((BASH_REMATCH[1] * mult))" 'now - $off | floor | todate'
  elif [[ "$s" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    printf '%sT00:00:00Z' "$s"
  elif [[ "$s" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z$ ]]; then
    jq -rn --arg s "$s" '$s | sub("T(?<hm>[0-9]{2}:[0-9]{2})Z$"; "T\(.hm):00Z")'
  else
    die "permit audit: --since takes <N>d, <N>h, YYYY-MM-DD or an ISO UTC timestamp (got '$s')"
  fi
}

# Audit every answered permission card (open + archived tasks) and policy ruling:<r-id> allow.
permit_cmd_audit() {
  local since="" since_iso="" by_filter="" ruling_filter="" json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --since) [[ $# -ge 2 ]] || die "permit audit: --since needs a value"; since="$2"; shift 2 ;;
      --by) [[ $# -ge 2 ]] || die "permit audit: --by needs a value"; by_filter="$2"; shift 2 ;;
      --ruling) [[ $# -ge 2 ]] || die "permit audit: --ruling needs a ruling id"; ruling_filter="$2"; shift 2 ;;
      --json) json=1; shift ;;
      *) die "permit audit: unknown arg $1 (usage: chartroom permit audit [--since 7d|24h|YYYY-MM-DD] [--by commander|app|xo|second-mate|policy] [--ruling r-xxxx] [--json])" ;;
    esac
  done
  [[ -z "$since" ]] || since_iso="$(permit_since_iso "$since")"
  [[ -z "$by_filter" || "$by_filter" =~ ^(commander|app|xo|second-mate|policy)$ ]] || die "permit audit: --by is commander, app, xo, second-mate or policy"
  [[ -z "$ruling_filter" || "$ruling_filter" =~ ^r-[0-9a-f]{4,}$ ]] || die "permit audit: --ruling takes a ruling id (r-xxxx)"

  local entries
  entries="$({
    shopt -s nullglob
    local f d
    # 1. Answered cards (open tasks under permits/<id>/ and closed tasks under tasks/<id>/permits/).
    for f in "$(permit_root)"/*/p-*.json "$CR_HOME"/tasks/*/permits/p-*.json; do
      [[ -f "$f" ]] || continue
      [[ "$f" == *.answer.json || "$f" == *.late.json || "$f" == *.escalated.json ]] && continue
      d="${f%.json}"
      [[ -f "$d.answer.json" || -f "$d.late.json" ]] || continue
      jq -c --slurpfile a <(cat "$d.answer.json" 2>/dev/null || true) --slurpfile l <(cat "$d.late.json" 2>/dev/null || true) '
        ($a[0] // null) as $ans | ($l[0] // null) as $late
        | (if $ans != null and ($ans.answer | IN("once", "always", "deny")) then $ans
           elif $late != null and ($late.answer | IN("once", "always", "deny")) then $late
           else null end) as $use
        | select($use != null)
        | {at: ($use.at // .created), task: .task, card: .id, answer: $use.answer,
           by: ($use.by // "commander"), via: ($use.via // null), ruling: ($use.ruling // null),
           desc: (.desc // .tool), rule: (.rule // null), note: (if ($use.note // "") == "" then null else $use.note end)}' "$f" 2>/dev/null || true
    done
    # 2. Policy ruling:<r-id> allows from task events (both file tasks and SQLite store tasks).
    task_meta_files
    store_render_events all
    local m tid ef
    for m in "${TASK_METAS[@]+"${TASK_METAS[@]}"}"; do
      tid="${m%/meta.json}"; tid="${tid##*/}"
      events_path "$tid"; ef="$EVENTS_PATH"
      [[ -f "$ef" ]] || continue
      grep -F ' permit: allowed ' "$ef" 2>/dev/null | grep -F ' by policy (ruling:' 2>/dev/null |
        jq -R -c --arg t "$tid" '
          capture("^(?<at>[^ ]+) permit: allowed (?<desc>.+) by policy \\(ruling:(?<r>r-[0-9a-f]{4,})\\)$")?
          | select(. != null)
          | {at, task: $t, card: null, answer: "policy", by: "policy", via: "policy", ruling: .r,
             desc, rule: ("ruling:" + .r), note: null}' || true
    done
  } | jq -s -c --arg since "$since_iso" --arg by "$by_filter" --arg r "$ruling_filter" '
    [.[]
     | select(($since == "" or (.at // "") >= $since)
              and ($by == "" or .by == $by)
              and ($r == "" or .ruling == $r))]
    | sort_by(.at) | reverse
    | {since: (if $since == "" then null else $since end),
       total: length,
       by_actor: (reduce .[] as $e ({commander: 0, app: 0, xo: 0, "second-mate": 0, policy: 0}; .[$e.by] = ((.[$e.by] // 0) + 1))),
       by_ruling: ([.[] | select(.ruling != null)] | group_by(.ruling)
         | map({ruling: .[0].ruling, total: length,
                policy: ([.[] | select(.by == "policy")] | length),
                "second-mate": ([.[] | select(.by == "second-mate")] | length),
                xo: ([.[] | select(.by == "xo")] | length),
                commander: ([.[] | select(.by == "commander" or .by == "app")] | length)})
         | sort_by(-.total)),
       entries: .}')"

  if [[ $json -eq 1 ]]; then jq . <<<"$entries"; return 0; fi
  jq -r '
    if .total == 0 then "permit audit: no matching entries"
    else
      "permit audit: \(.total) total" + (if .since then " (since \(.since))" else "" end),
      "  by actor: commander=\(.by_actor.commander) app=\(.by_actor.app) xo=\(.by_actor.xo) second-mate=\(.by_actor["second-mate"]) policy=\(.by_actor.policy)",
      (if (.by_ruling | length) > 0 then
        "  by ruling:",
        (.by_ruling[] | "    \(.ruling): \(.total) (policy=\(.policy) second-mate=\(.["second-mate"]) xo=\(.xo) commander=\(.commander))")
       else empty end),
      "  entries:",
      (.entries[] | "    \(.at)  \(.by)\(if .ruling then " [\(.ruling)]" else "" end)  \(.answer)  \(.task)\(if .card then "/\(.card)" else "" end)  \(.desc)\(if .note then " — \(.note)" else "" end)")
    end' <<<"$entries"
}

# ---------------------------------------------------------------- ruling-backed permit rules CLI

permit_ruling_usage() {
  echo "usage: chartroom rule permit <r-id> [--tool <T>] [--cmd \"<words>\"]... [--root <dir>]... [--class commander:elsewhere|commander:unlisted] [--kind ship|scout|review]... [--project <name>]... [--grant prod-read|comment-pr]"
  echo "       chartroom rule permit rm <r-id>  |  ls [--json]  |  test <r-id> <tool> <cmd-or-path> [--event pre-tool|permission] [--task <id>] [--kind ship|scout|review] [--project <name>]"
}

# Check one normalized path against the root safety fence (shared for raw and resolved paths).
permit_ruling_check_root_path() { # <raw label> <normalized path>
  local p="$1" norm="$2" proot
  proot="$(permit_root)"
  if [[ "$norm" == "/" || "$norm" == "$HOME" || "$norm" =~ ^/(etc|usr|bin|sbin|opt|System|Library|Applications)(/|$) || "$norm" =~ ^/(var|Users|home|private|private/var)$ ]]; then
    die "rule permit: --root '$p' is too broad or a system directory"
  fi
  if [[ "$norm" == /private/* && ! "$norm" =~ ^/private/(tmp|var/tmp|var/folders)(/|$) ]]; then
    die "rule permit: --root '$p' cannot target a protected /private system directory"
  fi
  if [[ "$norm" == "$proot" || "$norm" == "$proot"/* || "$proot" == "$norm"/* ]]; then
    die "rule permit: --root '$p' cannot overlap chartroom's permit store ($proot)"
  fi
  if [[ -n "${CR_HOME:-}" && ( "$norm" == "$CR_HOME" || "$norm" == "$CR_HOME"/* || "$CR_HOME" == "$norm"/* ) ]]; then
    die "rule permit: --root '$p' cannot overlap chartroom's home directory ($CR_HOME)"
  fi
  if [[ "$norm" =~ /\.(ssh|aws|kube|gnupg|claude|codex|agents|gemini|grok|config|local)(/|$) || "$norm" == "$HOME/Library" || "$norm" == "$HOME/Library/"* ]]; then
    die "rule permit: --root '$p' cannot target a secrets, agent-config or Library directory"
  fi
}

# Validate one --root path for a ruling permit rule (rejects /, ~, system dirs, permits/, secret/config dirs).
permit_ruling_validate_root() { # <raw path>
  local p="$1" norm real=""
  [[ -n "$p" ]] || die "rule permit: --root cannot be empty"
  [[ "$p" != *".."* && "$p" != *"*"* && "$p" != *"?"* && "$p" != *"["* ]] || die "rule permit: --root '$p' must be a plain directory path (no .. or globs)"
  if [[ "$p" =~ ^\$HOME/(.+)$ ]]; then
    [[ "${BASH_REMATCH[1]}" != *'$'* ]] || die "rule permit: --root '$p' may not contain variables after \$HOME/"
    norm="$HOME/${BASH_REMATCH[1]}"
  elif [[ "$p" =~ ^~/(.+)$ ]]; then
    [[ "$p" != *'$'* ]] || die "rule permit: --root '$p' may not contain variables"
    norm="$HOME/${BASH_REMATCH[1]}"
  elif [[ "$p" == /* ]]; then
    [[ "$p" != *'$'* ]] || die "rule permit: --root '$p' may not contain variables"
    norm="$p"
  else
    die "rule permit: --root '$p' must start with /, ~/ or \$HOME/"
  fi
  norm="$(jq -rn --arg p "$norm" '$p | split("/") | reduce .[] as $s ([]; if $s == "" or $s == "." then . else . + [$s] end) | "/" + join("/")')"
  permit_ruling_check_root_path "$p" "$norm"
  if [[ -d "$norm" ]]; then
    real="$(cd -P -- "$norm" 2>/dev/null && pwd)" || real=""
    [[ -z "$real" || "$real" == "$norm" ]] || permit_ruling_check_root_path "$p" "$real"
  fi
}

# Validate one --cmd prefix and print it as a JSON array of words.
permit_ruling_validate_cmd() { # <cmd string>
  local raw="$1" w
  [[ -n "${raw//[[:space:]]/}" ]] || die "rule permit: --cmd cannot be empty"
  if [[ "$raw" =~ [\;\&\|\(\)\{\}\`\$\<\>] || "$raw" == *$'\n'* ]]; then
    die "rule permit: --cmd '$raw' must be plain command words (no shell operators, variables or redirects)"
  fi
  local -a words=()
  read -ra words <<<"$raw"
  [[ ${#words[@]} -ge 1 ]] || die "rule permit: --cmd cannot be empty"
  local head="${words[0]##*/}"
  if [[ "$head" =~ ^(bash|sh|zsh|dash|ksh|eval|source|\.|sudo|doas|ssh|scp|sftp|mosh|xargs|env|op|vault|bw|lpass|pass|security|printenv|stripe|ldcli)$ ]]; then
    die "rule permit: --cmd cannot start with '$head' (shells, wrappers, remote hosts and secret/money/flag CLIs are forbidden)"
  fi
  if [[ "$head" =~ ^(vercel|netlify|fly|flyctl|heroku|firebase|wrangler|railway|render|serverless|sls|eb|cdk|sam|amplify)$ ]]; then
    die "rule permit: --cmd cannot allow deploy CLI '$head'"
  fi
  # Publishing and forge CLIs: what they upload, release or merge leaves the machine like a push.
  if [[ "$head" =~ ^(twine|glab|nuget|goreleaser|semantic-release|release-it)$ ]]; then
    die "rule permit: --cmd cannot allow publish, release or forge CLI '$head'"
  fi
  if [[ "$head" =~ ^(curl|wget|http|https|xh|httpie|docker|kubectl|helm|terraform|tofu|pulumi|argocd|ansible|ansible-playbook|gcloud|az|aws|gsutil|doctl|bq|psql|mysql|sqlcmd|pg_dump|pg_restore|redis-cli|mongosh|mongo|slack|gog|mail|mailx|mutt|sendmail|msmtp|twilio|jira|acli|linear|osascript|terminal-notifier)$ ]]; then
    die "rule permit: --cmd cannot allow outward/infra/network CLI '$head' (use --grant prod-read for read-only production access)"
  fi
  if [[ "$head" == gh ]] && [[ -z "${words[1]:-}" || "${words[1]:-}" =~ ^(api|workflow|run|repo|release|pr|issue|secret|variable|auth|gist|label|ssh-key|gpg-key|codespace|project|ruleset|cache)$ ]]; then
    die "rule permit: --cmd cannot allow 'gh ${words[1]:-<bare>}' (use --grant comment-pr for PR comments)"
  fi
  if [[ "$head" == git ]]; then
    if [[ -z "${words[1]:-}" || "${words[1]:-}" =~ ^(push|remote|config|send-email|request-pull|credential|filter-branch|filter-repo|lfs|daemon|svn|p4)$ ]]; then
      die "rule permit: --cmd cannot allow 'git ${words[1]:-<bare>}'"
    fi
    for w in "${words[@]:1}"; do
      if [[ "$w" =~ ^(-c|--config-env|--exec-path|--git-dir|--work-tree|-C)(=|$) ]]; then
        die "rule permit: --cmd cannot allow git option '$w'"
      fi
    done
  fi
  for w in "${words[@]}"; do
    [[ "$w" =~ ^[A-Za-z0-9._/@:+-]+$ ]] || die "rule permit: --cmd word '$w' contains unsupported characters"
    if [[ "$w" =~ ^(push|api|delete|destroy|drop|rm|remove|merge|publish|unpublish|deploy|apply|release|secret|auth|reset|purge|terminate|revoke|rotate|force|upload|register|yank|owner|login|signin|ship)$ ]]; then
      die "rule permit: --cmd cannot include forbidden verb '$w'"
    fi
    if [[ "${w##*/}" =~ ^(twine|glab|nuget|goreleaser|semantic-release|release-it|np|vercel|netlify|wrangler|firebase|firebase-tools)$ ]]; then
      die "rule permit: --cmd cannot reach publish, release, deploy or forge CLI '$w'"
    fi
    # (a task or script named for one: deploy:prod, release-patch, :lib:publish, publishToX)
    if [[ "$w" =~ ^(deploy|publish|release|upload|ship)[:_.-] || "$w" =~ (^|:)(deploy|publish|upload) ]]; then
      die "rule permit: --cmd cannot include '$w', a task that deploys, publishes or uploads"
    fi
  done
  if [[ "$head" =~ ^(python[0-9.]*|node|nodejs|deno|bun|tsx|ts-node|ruby|perl|php|lua|osascript|Rscript|npx|bunx|pnpx)$ ]]; then
    (( ${#words[@]} >= 2 )) || die "rule permit: --cmd '$head' needs a fixed subcommand/module (e.g. 'python3 -m pytest'), not the bare interpreter"
    for w in "${words[@]:1}"; do
      if [[ "$w" =~ ^(-c|-e|-E|-p|--eval|--print|-r|--require|-|eval|-pe|-ne|-lne|-le)$ ]]; then
        die "rule permit: --cmd cannot allow inline code execution ('$w')"
      fi
    done
  fi
  printf '%s\n' "${words[@]}" | jq -R . | jq -s -c .
}

permit_ruling_cmd() { # called from cmd_rule permit ...
  local sub="${1:-}"
  case "$sub" in
    ""|-h|--help) permit_ruling_usage; [[ -n "$sub" ]]; return ;;
    ls|list)
      shift
      local json=0 a
      for a in "$@"; do case "$a" in --json) json=1 ;; *) die "rule permit ls: unknown arg $a" ;; esac; done
      local rules live
      rules="$(permit_ruling_rules_json)"; live="$(rules_live_json)"
      if [[ $json -eq 1 ]]; then
        jq -n --argjson rules "$rules" --argjson live "$live" '
          ($live | map({key: .id, value: .}) | from_entries) as $m
          | [$rules[] | . + {topic: $m[.ruling].topic, text: $m[.ruling].text}]'
        return 0
      fi
      jq -rn --argjson rules "$rules" --argjson live "$live" '
        ($live | map({key: .id, value: .}) | from_entries) as $m
        | if ($rules | length) == 0 then "no ruling permit rules"
          else $rules[] | "\(.ruling)  \($m[.ruling].topic // "-")  match=\(.match | tojson)  :: \($m[.ruling].text // "")" end'
      return 0 ;;
    rm|remove)
      shift
      local rid="${1:-}"
      [[ -n "$rid" && $# -eq 1 ]] || die "usage: chartroom rule permit rm <r-id>"
      permit_from_worker && permit_refuse_worker "remove a ruling permit rule" "${CHARTROOM_TASK:-}"
      [[ "$rid" =~ ^r-[0-9a-f]{4,}$ ]] || die "rule permit rm: '$rid' is not a ruling id (r-xxxx)"
      mkdir -p "$(permit_root)"
      jq -cn --arg r "$rid" '{schema: 1, ruling: $r, removed: true, at: (now | todate)}' >>"$(permit_rulings_file)"
      permit_rulings_invalidate
      rules_render
      echo "removed permit rule from $rid"
      return 0 ;;
    test)
      shift
      local rid="${1:-}" tool="${2:-}" arg="${3:-}" ev=permission task="" tkind="" tproj="" is_review=false
      [[ -n "$rid" && -n "$tool" && -n "$arg" ]] || die "usage: chartroom rule permit test <r-id> <tool> <cmd-or-path> [--event pre-tool|permission] [--task <id>] [--kind ship|scout|review] [--project <name>]"
      shift 3
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --event) ev="${2:-}"; shift 2 ;;
          --task) task="${2:-}"; shift 2 ;;
          --kind) tkind="${2:-}"; shift 2 ;;
          --project) tproj="${2:-}"; shift 2 ;;
          *) die "rule permit test: unknown arg $1" ;;
        esac
      done
      [[ "$ev" =~ ^(pre-tool|permission|agy-pre-tool)$ ]] || die "rule permit test: --event is pre-tool, permission or agy-pre-tool"
      local rule_arr wt="/tmp/chartroom-test-wt" td="/tmp/chartroom-test-task"
      rule_arr="$(permit_ruling_rules_json | jq -c --arg r "$rid" '[.[] | select(.ruling == $r)]')"
      [[ "$(jq length <<<"$rule_arr")" -gt 0 ]] || die "rule permit test: no live permit rule attached to $rid"
      if [[ -n "$task" ]]; then
        task="$(cmd_resolve "$task")" || exit 1; need_task "$task"
        meta_path "$task"
        wt="$(jq -r '.worktree // ""' "$META_PATH")"; td="$(tdir "$task")"
        [[ -n "$tkind" ]] || tkind="$(jq -r '.kind // ""' "$META_PATH")"
        [[ -n "$(jq -r '.review_of // ""' "$META_PATH")" ]] && is_review=true
        if [[ -z "$tproj" ]]; then tproj="$(jq -r '.project // ""' "$META_PATH")"; tproj="${tproj%/}"; tproj="${tproj##*/}"; fi
      elif [[ "$tkind" == review ]]; then
        tkind="scout"; is_review=true
      fi
      local input q v
      if [[ "$tool" == Bash ]]; then input="$(jq -cn --arg c "$arg" '{command: $c}')"
      elif [[ "$tool" =~ ^(Read|Write|Edit|MultiEdit|NotebookEdit|Glob|Grep|LS)$ ]]; then input="$(jq -cn --arg p "$arg" '{file_path: $p}')"
      else input="$(jq -cn --arg a "$arg" 'try ($a | fromjson) catch {arg: $a}')"; fi
      q="$(jq -cn --arg ev "$ev" --arg t "$tool" --argjson in "$input" --arg wt "$wt" --arg td "$td" \
        --arg permits "$(permit_root)" --arg uh "$HOME" --arg db "${STORE_DB:-$CR_DB}" \
        --arg tkind "$tkind" --argjson is_review "$is_review" --arg tproj "$tproj" --argjson rrules "$rule_arr" '
        {event: $ev, tool: $t, input: $in, sig: "test", cwd: $wt,
         roots: {agy: ($ev == "agy-pre-tool"), worktree: $wt, task_dir: $td, scratch: "", permits: $permits, user_home: $uh, db: $db},
         branch: "", current_branch: "", grants: [], always: [], pre: null,
         branch_prefix: "", base_branch: "", repo: "", prs: [],
         task_kind: $tkind, is_review: $is_review, task_project: $tproj, ruling_rules: $rrules}')"
      v="$(permit_decide "$q")"
      jq -r '"\(.verdict) \(.rule)\(if (.why // "") != "" then " — \(.why)" else "" end)"' <<<"$v"
      return 0 ;;
  esac

  local rid="$1"; shift
  permit_from_worker && permit_refuse_worker "attach a permit rule to ruling $rid" "${CHARTROOM_TASK:-}"
  permit_require_live_ruling "$rid"
  local tool="" rclass="" grant="" k p _cw
  local -a cmds=() roots=() kinds=() projects=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tool) [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"; tool="$2"; shift 2 ;;
      --cmd) [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"; _cw="$(permit_ruling_validate_cmd "$2")" || exit 1; cmds+=("$_cw"); shift 2 ;;
      --root) [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"; permit_ruling_validate_root "$2"; roots+=("$2"); shift 2 ;;
      --class) [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"; rclass="$2"; shift 2 ;;
      --kind)
        [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"
        for k in ${2//,/ }; do
          [[ "$k" =~ ^(ship|scout|review)$ ]] || die "rule permit: --kind must be ship, scout or review (got '$k')"
          kinds+=("$k")
        done; shift 2 ;;
      --project)
        [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"
        for p in ${2//,/ }; do
          [[ "$p" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "rule permit: --project '$p' is not a valid project name"
          projects+=("$p")
        done; shift 2 ;;
      --grant) [[ $# -ge 2 ]] || die "$(permit_ruling_usage)"; grant="$2"; shift 2 ;;
      *) die "rule permit: unknown flag $1"$'\n'"$(permit_ruling_usage)" ;;
    esac
  done
  if [[ -n "$rclass" ]]; then
    if [[ "$rclass" == commander:outward && "$grant" != comment-pr ]]; then
      die "rule permit: --class commander:outward is only allowed with --grant comment-pr"
    elif [[ ! "$rclass" =~ ^commander:(elsewhere|unlisted|outward)$ ]]; then
      die "rule permit: --class may only be commander:elsewhere or commander:unlisted (got '$rclass')"
    fi
  fi
  if [[ -n "$grant" && ! "$grant" =~ ^(prod-read|comment-pr)$ ]]; then
    die "rule permit: --grant may only be prod-read or comment-pr (push-branch, open-pr and merge-auto cannot be set via a standing ruling)"
  fi
  if [[ -n "$tool" ]]; then
    if [[ "$tool" =~ ^(Bash|Read|Write|Edit|MultiEdit|NotebookEdit|Glob|Grep|LS|WebFetch|WebSearch)$ ]]; then :
    elif [[ "$tool" =~ ^mcp__[A-Za-z0-9_.-]+$ ]]; then
      if [[ "${tool,,}" =~ (launch[-_]?darkly|stripe|billing|payment|invoice|charge|refund|secret|token|password|deploy|publish|delete|merge|destroy|drop|revoke|rotate) ]]; then
        die "rule permit: MCP tool '$tool' falls under a forbidden category (secrets, money, flags, deploy, publish, delete or merge)"
      fi
    else
      die "rule permit: unsupported --tool '$tool'"
    fi
  fi
  if [[ "$tool" =~ ^(Write|Edit|MultiEdit|NotebookEdit)$ ]] && (( ${#roots[@]} == 0 )); then
    die "rule permit: --tool $tool requires at least one --root directory (unbounded writes are forbidden)"
  fi
  if (( ${#cmds[@]} > 0 )); then
    [[ -z "$tool" ]] && tool="Bash"
    [[ "$tool" == Bash ]] || die "rule permit: --cmd only applies to --tool Bash"
  fi
  if (( ${#cmds[@]} == 0 && ${#roots[@]} == 0 )) && [[ -z "$grant" ]]; then
    if [[ -z "$tool" || "$tool" == Bash ]]; then
      die "rule permit: specify at least one of --cmd, --root, --grant, or a non-Bash read-only --tool"
    fi
  fi

  local had_rule=0
  if permit_ruling_rules_json | jq -e --arg r "$rid" 'any(.[]; .ruling == $r)' >/dev/null 2>&1; then had_rule=1; fi
  local cmds_json='[]' roots_json='[]' kinds_json='[]' projects_json='[]' rec
  (( ${#cmds[@]} == 0 )) || cmds_json="$(printf '%s\n' "${cmds[@]}" | jq -s -c .)"
  (( ${#roots[@]} == 0 )) || roots_json="$(printf '%s\n' "${roots[@]}" | jq -R . | jq -s -c 'unique')"
  (( ${#kinds[@]} == 0 )) || kinds_json="$(printf '%s\n' "${kinds[@]}" | jq -R . | jq -s -c 'unique')"
  (( ${#projects[@]} == 0 )) || projects_json="$(printf '%s\n' "${projects[@]}" | jq -R . | jq -s -c 'unique')"

  rec="$(jq -cn --arg r "$rid" --arg tool "$tool" --arg rclass "$rclass" --arg grant "$grant" \
    --argjson cmds "$cmds_json" --argjson roots "$roots_json" --argjson kinds "$kinds_json" --argjson projs "$projects_json" '
    {schema: 1, ruling: $r, at: (now | todate),
     match: {
       tool: (if $tool == "" then null else $tool end),
       task_kind: $kinds,
       project: $projs,
       rule_class: (if $rclass == "" then null else $rclass end),
       allow_roots: $roots,
       cmd_words: $cmds,
       grant: (if $grant == "" then null else $grant end)
     }}')"
  mkdir -p "$(permit_root)"
  printf '%s\n' "$rec" >>"$(permit_rulings_file)"
  permit_rulings_invalidate
  rules_render
  if [[ $had_rule -eq 1 ]]; then echo "replaced permit rule on $rid: $(jq -c '.match' <<<"$rec")"
  else echo "attached permit rule to $rid: $(jq -c '.match' <<<"$rec")"; fi
}

permit_cmd_grant() { # grant|revoke|grants <task> [<name>...]
  local sub="$1" id d cur n names=()
  shift
  [[ -n "${1:-}" ]] || die "usage: chartroom permit $sub <task>${sub/grants/} [<name>...] (names: ${PERMIT_GRANTS//|/, })"
  id="$(cmd_resolve "$1")" || exit 1; shift; need_task "$id"
  cur="$(permit_grants_json "$id")"
  if [[ "$sub" == grants ]]; then jq -r 'if length == 0 then "(none)" else join(", ") end' <<<"$cur"; return 0; fi
  permit_from_worker && permit_refuse_worker "$sub a permission grant" "$id"
  [[ $# -gt 0 ]] || die "usage: chartroom permit $sub <task> <name>... (names: ${PERMIT_GRANTS//|/, })"
  for n in "$@"; do [[ "$n" =~ ^($PERMIT_GRANTS)$ ]] || die "unknown grant '$n' (names: ${PERMIT_GRANTS//|/, })"; names+=("$n"); done
  d="$(permit_tdir "$id")"; mkdir -p "$d"
  if [[ "$sub" == grant ]]; then cur="$(jq -c --args '. + $ARGS.positional | unique' "${names[@]}" <<<"$cur")"
  else cur="$(jq -c --args '. - $ARGS.positional' "${names[@]}" <<<"$cur")"; fi
  printf '%s\n' "$cur" >"$d/grants.json.tmp" && mv "$d/grants.json.tmp" "$d/grants.json"
  log_event "$id" note "grants: $(jq -r 'if length == 0 then "none" else join(", ") end' <<<"$cur") (${sub}ed ${names[*]})"
  echo "grants for $id: $(jq -r 'if length == 0 then "none" else join(", ") end' <<<"$cur")"
}

# The grants as the brief's Authority line says them.
permit_grants_text() { # <json array>
  jq -r '
    def say: {"push-branch": "push the task branch to its remote (never --force, never another branch)",
              "open-pr": "open or edit the pull request for the task branch",
              "merge-auto": "turn on squash auto-merge for the task branch'"'"'s pull request (gh pr merge --squash --auto)",
              "comment-pr": "comment on the task branch'"'"'s pull request",
              "prod-read": "read production and the feature-flag service (curl GETs, kubectl get/describe/logs, gcloud describe/list/get-credentials; never a write, a secret'"'"'s value or a shell on a production machine; wget, aws, az, helm and MCP tools still ask)"}[.] // .;
    map(say) | join("; ")' <<<"$1"
}

# close: the record moves into the task's own directory, where the policy no longer reads it.
permit_archive() { # <task id>
  local d; d="$(permit_tdir "$1")"
  [[ -d "$d" ]] || return 0
  rm -rf "$(tdir "$1")/permits"
  mv "$d" "$(tdir "$1")/permits" 2>/dev/null || rm -rf "$d"
}
