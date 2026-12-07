# permit.jq - the permission policy for chartroom's Claude and agy workers: the one place its rules live.
#
# lib/permit.sh feeds it one request and acts on the verdict. Input:
#   {event: "pre-tool"|"permission"|"denied"|"agy-pre-tool", tool, input (the tool's input object), sig, cwd,
#    roots: {worktree, task_dir, scratch, permits, user_home, db},
#    branch (the task's branch), current_branch (the worktree's; "" when not looked up),
#    grants: [name], always: [{tool, pattern, from}], pre: <p-id of a one-time pre-approval> | null}
# Output: {verdict: "allow"|"deny"|"card"|"none", rule, why}
#
# The rules, first match wins:
#   1. guard:*      deny   touching the permit store, answering or granting a permit, rewriting
#                          the task's own control files (meta.json, claude-settings.json, launch.sh,
#                          and the machine's task store)
#   -  question     none   AskUserQuestion and ExitPlanMode are questions, not permissions
#   2. preapproved  allow  a one-time pre-approval for exactly this call (a late or retry answer)
#   3. always:*     allow  an "Always for this task" pattern the commander chose
#   4. commander:*  card   production, secrets, flags (the feature-flag service), money, outward-facing,
#                          elsewhere (other places and machines, sudo), controls (the worker's own
#                          settings, hooks, git config); except that when every match is
#                          `outward` and a task grant covers each one: grant:<name> allow
#   5. local:*      allow  only for "permission" (a prompt Claude would show): reads anywhere, a
#                          web search, and writes, tests, installs, local git, a dev server,
#                          scratch files inside the worktree, the task dir, the scratchpad and /tmp
#   6. otherwise    card for "permission" and "agy-pre-tool"; none for "pre-tool"
#                   (Claude's own flow decides). agy uses the same local rules as permission.
#
# Bash is read as bash and zsh read it (the reader under "reading Bash": quotes, escapes, comments,
# heredocs, $(...), `...`, <(...), ${...}, $((...))), split into commands at ; & | ( ) { } and
# newlines, with the commands nested in it, `sh -c '...'`, `eval` and a heredoc fed to a shell read
# too, each command named by its first word past VAR=value and wrappers (env, timeout, xargs, ...).
# A line it cannot be sure of (an unclosed quote, a heredoc with no end) is the commander's to
# look at (elsewhere). It is a classifier for routine work, not a sandbox: a script a shell gets
# from a file, a pipe or a variable is not read, and what it cannot read never becomes an allow.

def lc: ascii_downcase;
def esc: gsub("(?<c>[.+?^$()\\[\\]{}|\\\\*])"; "\\\(.c)");

# ---------------------------------------------------------------- paths

def expand($home): if . == "~" then $home elif startswith("~/") then $home + .[1:] else . end;
def normpath:
  (startswith("/")) as $abs
  | reduce (split("/")[]) as $s ([]; if $s == "" or $s == "." then . elif $s == ".." then (if length > 0 then .[:-1] else . end) else . + [$s] end)
  | (if $abs then "/" else "" end) + join("/");
# A path's leading ~ as the shell reads it: ~ and ~/x are the home, ~+ the directory the command
# runs in, and ~<name> the home when <name> is the home's own last part (.../<name>). Any other
# ~name, ~- (the last directory) and ~N are unknown: a place under no root.
def tilde($cwd; $home):
  if startswith("~") | not then .
  elif . == "~" or startswith("~/") then $home + .[1:]
  elif test("^~\\+(/|$)") then $cwd + .[2:]
  elif ($home // "") != "" and (($home | split("/") | last) as $u | $u != "" and test("^~" + ($u | esc) + "(/|$)")) then $home + .[(($home | split("/") | last | length) + 1):]
  else "/__unresolved__/" + . end;
# A word that starts with = is, to zsh, the full path of the program it names (=gh is the gh on PATH,
# EQUALS being on by default): a place under no root, its rest kept from normpath.
def resolve($cwd; $home):
  if startswith("=") and length > 1 then "/__unresolved__/(equals)/" + (.[1:] | gsub("/"; "%"))
  else tilde($cwd; $home) | (if startswith("/") then . else $cwd + "/" + . end) | normpath end;
def under($r): $r != "" and (. == $r or startswith($r + "/"));
def under_any($rs): . as $p | any($rs[]; . as $r | $p | under($r));
# Case-insensitive path predicates for guards, secrets and protected targets (APFS/macOS disks
# ignore case, so ~/.SSH and .../CHARTROOM/permits are the real directories).
def under_ci($r): $r != "" and ((lc) as $p | ($r | lc) as $rl | $p == $rl or ($p | startswith($rl + "/")));
def under_any_ci($rs): . as $p | any($rs[]; . as $r | $p | under_ci($r));
def in_ci($xs): lc as $p | any($xs[]; lc == $p);

def tmp_roots: ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"];
def work_roots($R): [$R.worktree, $R.task_dir, $R.scratch] + tmp_roots | map(select(. != null and . != ""));
def dev_roots: ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty", "/dev/fd"];

def control_files($R): [$R.task_dir + "/meta.json", $R.task_dir + "/claude-settings.json", $R.task_dir + "/launch.sh",
    $R.task_dir + "/second-mate-state.json", $R.task_dir + "/second-mate.md", $R.task_dir + "/.sm-lock"]
  + (if $R.agy then [$R.task_dir + "/.agents/hooks.json"] else [] end)
  + (if ($R.db // "") != "" then [$R.db, $R.db + "-wal", $R.db + "-journal"] else [] end);
def control_tree($R): (if $R.agy then [$R.worktree + "/.agents", $R.worktree + "/.gemini"] else [] end) + [$R.worktree + "/.claude", $R.worktree + "/.mcp.json", $R.worktree + "/.git/config", $R.worktree + "/.git/hooks"];

# ---------------------------------------------------------------- reading Bash

# The reader. A line is read as bash and zsh read it, so that no text the shell runs is taken
# for data: quotes, $'...', a backslash outside quotes, comments, line continuations, $(...),
# `...`, <(...), ${...}, $((...)) and heredocs (test/permit.bats checks it against both
# shells). It gives the line's tokens: words, and runs of the separators ; & | ( ) { } and
# newline. Each word comes with the commands nested in it ($(...), `...`, <(...), an unquoted
# heredoc's $(...), a heredoc fed to a shell), and the line says when it held something the
# reader could not be sure of (an unclosed quote or $(...), a heredoc with no end).
#
# The pieces it reads by: a backslash and the next character, the openers of quotes and
# expansions, heredoc and process-substitution operators, runs of blanks, runs of plain text,
# and any other single character.
def sh_atoms_of: [scan("\\\\[\\s\\S]|\\$'|\\$\"|\\$\\(\\(|\\$\\(|\\$\\{|\\$\\[|\\(\\(|<<<|<<-?|[<>=]\\(|[ \\t]+|[^\\\\$'\"`#<>=;&|(){}\\[\\]\\n \\t]+|[\\s\\S]")];
# (jq's scan slows with the square of its text, so the text is scanned a line at a time, and a
# long line in pieces cut before a blank that follows neither a blank nor a backslash: no piece
# the shell reads by spans such a point, nor a newline but a backslash's.)
def sh_chunks:
  if length <= 256 then .
  else reduce (split(" ")[]) as $p ({out: [], cur: null};
      if .cur == null then .cur = $p
      elif (.cur | length) >= 256 and (.cur | test("[^ \\t\\\\]$")) then .out += [.cur] | .cur = " " + $p
      else .cur += " " + $p end)
    | (.out + [.cur])[]
  end;
def sh_atoms:
  split("\n") as $ls | ($ls | length) as $n
  | [ range(0; $n) as $i
      | [$ls[$i] | sh_chunks | sh_atoms_of[]] as $a
      | if $i == $n - 1 then $a[]
        elif ($a | length) > 0 and $a[-1] == "\\" then $a[:-1][], "\\\n"
        else $a[], "\n" end ];
# $'...' as the shell reads it, with its escapes decoded.
def ansi_val:
  def num($b): explode | map(if . >= 97 then . - 87 elif . >= 65 then . - 55 else . - 48 end) | reduce .[] as $d (0; . * $b + $d);
  def ch: if (. >= 0 and . < 55296) or (. >= 57344 and . <= 1114111) then [.] | implode else "?" end;
  {"a": "\u0007", "b": "\b", "e": "\u001b", "E": "\u001b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\u000b"} as $m
  | [scan("\\\\(?:x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|c[\\s\\S]|[\\s\\S])|\\\\$|[^\\\\]+")
     | if (startswith("\\") | not) or . == "\\" then .
       elif test("^\\\\[xuU]") then .[2:] | num(16) | ch
       elif test("^\\\\[0-7]") then .[1:] | num(8) | ch
       elif . == "\\c" then .
       elif test("^\\\\c[\\s\\S]") then (.[2:] | explode[0]) % 32 | ch
       else $m[.[1:]] // .[1:] end]
  | join("");
def sh_quote: "'" + (split("'") | join("'\"'\"'")) + "'";
def bq_text: gsub("\\\\(?<c>[\\\\`$])"; .c);

# The reader's state: o (tokens) and n (each token's nested commands); w and nw (the word being
# read); s (the separator run being read); st (the open quotes and expansions, innermost last:
# {k, op, raw (the source inside), o (what it reads as), d (paren or brace depth), cs (open
# case statements), q (inside double quotes)}); ws (at the start of a word); hd (heredocs waiting
# for their bodies); dl (a heredoc's delimiter being read); hb (a heredoc body being read); cm (in
# a comment); ln (the line so far, at the top level); un (something it could not be sure of).
def lx_top: (.st | length) == 0;
def lx_inraw: any(.st[]; .k == "cmd" or .k == "bq");
# Brace expansion, as bash does it, of a word read at the top level, where \u0001 \u0002 \u0003
# mark its unquoted { } and , (lx_code): {a,b} and {1..3} / {a..e} (with a step), left to right,
# nested. Null when the word would make more than 64 (a range of more than 64 numbers is left as
# written).
def sh_braces:
  def lit: gsub("\u0001"; "{") | gsub("\u0002"; "}") | gsub("\u0003"; ",");
  def seq:
    if test("^-?[0-9]+\\.\\.-?[0-9]+(\\.\\.-?[0-9]+)?$") then
      split("..") as $p | ($p[0] | tonumber) as $a | ($p[1] | tonumber) as $b
      | (if ($p | length) > 2 then ($p[2] | tonumber | fabs) else 1 end | if . == 0 then 1 else . end) as $s
      | (if ([$p[0], $p[1]] | any(test("^-?0[0-9]"))) then ([$p[0], $p[1]] | map(length) | max) else 0 end) as $w
      # (a long run of numbers stays as written: digits spell no command or ref name)
      | if (($b - $a) | fabs) / $s > 64 then empty
        else [range($a; (if $b >= $a then $b + 1 else $b - 1 end); (if $b >= $a then $s else -$s end))
              | tostring | if $w > 0 and length < $w then ("0" * ($w - length)) + . else . end] end
    elif test("^[A-Za-z]\\.\\.[A-Za-z](\\.\\.-?[0-9]+)?$") then
      split("..") as $p | ($p[0] | explode[0]) as $a | ($p[1] | explode[0]) as $b
      | (if ($p | length) > 2 then ($p[2] | tonumber | fabs) else 1 end | if . == 0 then 1 else . end) as $s
      | if (($b - $a) | fabs) / $s > 64 then ["\u0004"]
        else [range($a; (if $b >= $a then $b + 1 else $b - 1 end); (if $b >= $a then $s else -$s end)) | [.] | implode] end
    else empty end;
  # The first pair of braces that expands: {at, to, alts}, or null.
  def pair:
    explode as $c
    | first(range(0; $c | length) as $i | select($c[$i] == 1)
        | (reduce range($i + 1; $c | length) as $k ({d: 1, j: null, cs: []};
             if .j != null then .
             elif $c[$k] == 1 then .d += 1
             elif $c[$k] == 2 then .d -= 1 | (if .d == 0 then .j = $k else . end)
             elif $c[$k] == 3 and .d == 1 then .cs += [$k]
             else . end)) as $m
        | select($m.j != null)
        | if ($m.cs | length) > 0 then
            {at: $i, to: $m.j, alts: [([$i] + $m.cs) as $s | ($m.cs + [$m.j]) as $e | range(0; $s | length) | $c[$s[.] + 1:$e[.]] | implode]}
          else ($c[$i + 1:$m.j] | implode | lit | seq) as $q | {at: $i, to: $m.j, alts: $q} end)
    // null;
  def go($n):
    if $n > 64 then "\u0004"
    else pair as $p
      | if $p == null then .
        else .[:$p.at] as $pre | .[$p.to + 1:] as $post | $p.alts[] | ($pre + . + $post) | go($n * ($p.alts | length)) end
    end;
  if contains("\u0001") | not then [lit]
  else [limit(65; go(1))] | if length > 64 or any(.[]; contains("\u0004")) then null else map(lit) end end;
# A word read at the top level ends: its brace expansion's words, the first with its nested
# commands, each with its value (wv: what the shell passes, quotes removed). One that would make
# too many is the commander's to look at.
def lx_flushw0:
  if .w == null then .
  elif .w + .wv | test("[\u0001\u0002\u0003]") | not then .o[.o | length] = .w | .v[.v | length] = .wv | .n[.n | length] = .nw | .w = null | .wv = null | .nw = []
  else
    def lit: gsub("\u0001"; "{") | gsub("\u0002"; "}") | gsub("\u0003"; ",");
    (.w | sh_braces) as $ws | (.wv | sh_braces) as $vs
    | (if $ws == null or $vs == null or ($ws | length) != ($vs | length) then .un = true else . end)
    # An expansion to an empty word (git -C {,.} push): bash drops it and zsh keeps it, so the two
    # shells see different words in each place (bash: git -C . push). Not read.
    | (if ($ws // []) | any(. == "") then .un = true else . end)
    | (if $ws == null or $vs == null or ($ws | length) != ($vs | length) then {w: [.w | lit], v: [.wv | lit]} else {w: $ws, v: $vs} end) as $x
    # A redirection's target that expands to several words (`> d/{a,b}`): zsh writes each one
    # (MULTIOS), so each is a target of the same operator.
    | ((.o[-1] // null) | if type == "string" and test("^[0-9]*[<>]+$") then . else null end) as $rd
    | reduce range(0; $x.w | length) as $i (.;
        (if $rd != null and $i > 0 then .o[.o | length] = $rd | .v[.v | length] = $rd | .n[.n | length] = [] else . end)
        | .o[.o | length] = $x.w[$i] | .v[.v | length] = $x.v[$i] | .n[.n | length] = (if $i == 0 then .nw else [] end))
    | .w = null | .wv = null | .nw = []
  end;
# A target after zsh's >! or >>! (<bang>: the operator): bash writes the !-named file, zsh the
# rest, so the word goes out twice, bash's spelling first (with no nested commands, read once).
# A blank after the ! (`>! f`) leaves the shells apart on what follows (bash: the file `!`, and f
# an argument; zsh: f the target), and one reading cannot hold both: the line is not read.
def lx_flushw:
  if (.bang // null) == null then lx_flushw0
  else .bang as $op | .w as $w | .wv as $wv | .nw as $nw | .bang = null
    | (if $w == $op then .un = true else . end)
    | if $w != null and ($w | startswith($op)) and (($wv // "") | startswith($op)) then
        .w = $op + "!" + $w[($op | length):] | .wv = $op + "!" + $wv[($op | length):] | .nw = []
        | lx_flushw0 | .w = $w | .wv = $wv | .nw = $nw | lx_flushw0
      else lx_flushw0 end
  end;
def lx_flushs: if .s != null then .o[.o | length] = .s | .v[.v | length] = .s | .n[.n | length] = [] | .s = null else . end;
# Text of a word: <raw> as written, <out> as it reads, <val> as the shell passes it.
def lx_word($raw; $out; $val):
  (if lx_top then lx_flushs | .w = ((.w // "") + $out) | .wv = ((.wv // "") + $val) | .ln[.ln | length] = $raw
   else .st[-1].raw += $raw | .st[-1].o += $out end) | .ws = false;
def lx_word($raw; $out): lx_word($raw; $out; $out);
def lx_text($x): lx_word($x; $x);
def lx_sep($c):
  (if lx_top then lx_flushw | .s = ((.s // "") + $c) | .ln[.ln | length] = $c else .st[-1].raw += $c | .st[-1].o += $c end) | .ws = true;
def lx_blank($t):
  (if lx_top then lx_flushw | lx_flushs | .ln[.ln | length] = $t else .st[-1].raw += $t | .st[-1].o += $t end) | .ws = true;
def lx_push($k; $op):
  (([.st[] | select(.k | IN("dq", "hd", "cmd", "bq"))] | last | .k // "") | IN("dq", "hd")) as $q
  | .st += [{k: $k, op: $op, raw: "", o: "", d: 0, cs: 0, q: $q}] | .ws = true;
# The value of "...": a backslash before " $ ` or \\ is dropped, one before a newline goes with it,
# and any other stays. (Split at backslashes: jq's gsub slows with the square of its matches.)
def dq_val:
  if contains("\\") | not then .
  else split("\\") as $p | ($p | length) as $n
    | reduce range(1; $n) as $i ({out: [$p[0]], skip: false};
        $p[$i] as $s
        | if .skip then .out[.out | length] = $s | .skip = false
          elif $s == "" then .out[.out | length] = "\\" | .skip = ($i < $n - 1)
          elif $s[0:1] == "\n" then .out[.out | length] = $s[1:]
          elif $s[0:1] | IN("\"", "$", "`") then .out[.out | length] = $s
          else .out[.out | length] = "\\" + $s end)
    | .out | join("") end;
# Whether a text's ( ) or [ ] do not pair up.
def sh_unpaired:
  explode | reduce .[] as $ch ({p: 0, b: 0, bad: false};
    if .bad then .
    elif $ch == 40 then .p += 1 elif $ch == 91 then .b += 1
    elif $ch == 41 then (if .p == 0 then .bad = true else .p -= 1 end)
    elif $ch == 93 then (if .b == 0 then .bad = true else .b -= 1 end)
    else . end)
  | .bad or .p != 0 or .b != 0;
def lx_close($cl):
  .st[-1] as $c | .st |= .[:-1]
  # Inside arithmetic zsh pairs ( ) and [ ] whatever quotes or expansions hold them: text in one
  # whose brackets do not pair could end the arithmetic elsewhere than bash would.
  | (if (.st[-1].k // "") == "arith" and ($c.raw | sh_unpaired) then .un = true else . end)
  | (if $c.k == "sq" then "'" + $c.raw + "'"
     elif $c.k == "dq" then "\"" + $c.o + "\""
     elif $c.k == "ansi" then $c.raw | ansi_val | sh_quote
     elif $c.k == "cmd" or $c.k == "bq" then "$(" + $c.raw + ")"
     else $c.op + $c.o + $cl end) as $out
  # (what a $(...) or ${...} makes is not known: its value keeps the text)
  | (if $c.k == "sq" then $c.raw
     elif $c.k == "dq" then $c.o | dq_val
     elif $c.k == "ansi" then $c.raw | ansi_val
     else $out end) as $val
  | (if ($c.k == "cmd" or $c.k == "bq") and (lx_inraw | not) then .nw += [if $c.k == "bq" then $c.raw | bq_text else $c.raw end] else . end)
  | lx_word($c.op + $c.raw + $cl; $out; $val);
# A redirection's operator, at the top level: the word so far is one (2>, >>, <>).
def lx_redirop: lx_top and ((.w // "") | test("^[0-9]*[<>]+$"));
def lx_open: if lx_top then lx_sep("(") else .st[-1].d += 1 | .st[-1].raw += "(" | .st[-1].o += "(" | .ws = true end;
def lx_newline:
  (if lx_top then lx_sep("\n") else .st[-1].raw += "\n" | .st[-1].o += "\n" | .ws = true end)
  | (if (.hd | length) > 0 then
       (.st | length) as $l
       | (if any(.hd[]; .lvl != $l) then .un = true else . end)
       | .hb = {line: "", text: "", maybe: (lx_top and (.ln | join("") | test("(^|[[:space:];|&(])(bash|sh|zsh|dash|ksh|ssh|eval|source|xargs)([[:space:]]|$)")))}
     else . end)
  | if lx_top then .ln = [] else . end;
# Code: the top level, or inside $(...).
def lx_code($x; $n):
  if $x == "\\\n" then (if lx_top then .ln[.ln | length] = $x else .st[-1].raw += $x end)
  elif $x | startswith("\\") then lx_word($x; if $x == "\\'" then "\"'\"" else "'" + $x[1:] + "'" end; $x[1:])
  elif $x == "'" then lx_push("sq"; $x)
  elif $x == "\"" or $x == "$\"" then lx_push("dq"; $x)
  elif $x == "$'" then lx_push("ansi"; $x)
  elif $x == "$(" or $x == "<(" or $x == ">(" then lx_push("cmd"; $x)
  elif $x == "=(" then (if .ws then lx_push("cmd"; $x) else lx_text("=") | lx_open end)
  elif $x == "$((" or $x == "$[" then lx_push("arith"; $x)
  # (A ( glued to a word is zsh's glob qualifier, which can run code: `*(e:'cmd':)`; not a
  # function's `f()` or an array's `a=(`. One past a blank after a command's word is zsh's
  # alternation glob, `git (push|zz)`: a file in the worktree picks the word. Not after a
  # separator or a word a subshell may follow: `ls && (cd x)`, `if (...)`, `f ()`.)
  elif $x == "((" then (if .ws then lx_push("arith"; $x) else (if lx_top then .un = true else . end) | lx_open | lx_open end)
  elif $x == "${" then lx_push("param"; $x)
  elif $x == "`" then lx_push("bq"; $x)
  elif $x == "(" then
    (if lx_top and $n != ")"
        and (((.ws | not) and ((.w // "") | test("=$") | not))
             or (.ws and .s == null
                 and ((.w // .o[-1] // null) | type == "string" and (test("^[;&|(){}\n]+$") | not) and (test("^[0-9]*[<>]") | not)
                      and (IN("if", "then", "else", "elif", "do", "while", "until", "!", "time", "in", "coproc", "{", "[[") | not))))
     then .un = true else . end) | lx_open
  elif $x == ")" then
    if lx_top then lx_sep(")")
    elif .st[-1].d > 0 then .st[-1].d -= 1 | .st[-1].raw += ")" | .st[-1].o += ")" | .ws = true
    # (the ) of a case pattern: `$(case $x in a) ...;; esac)`)
    elif .st[-1].cs > 0 then .st[-1].raw += ")" | .st[-1].o += ")" | .ws = true
    else lx_close(")") end
  elif $x == "#" and .ws then .cm = true | (if lx_top then . else .st[-1].raw += $x end)
  elif $x == "<<" or $x == "<<-" then
    (if lx_top then lx_flushw | lx_flushs | .ln[.ln | length] = $x else .st[-1].raw += $x end)
    | .dl = {op: $x, raw: "", val: "", q: false, m: null, on: false} | .ws = false
  elif $x == "<<<" or $x == "<" or $x == ">" then
    if lx_top then
      (if lx_redirop or ((.w // "") | test("^[0-9]+$")) then lx_flushs | .w += $x | .wv = ((.wv // "") + $x) else lx_flushw | lx_flushs | .w = $x | .wv = $x end)
      | .w |= sub("<>$"; ">") | .wv |= sub("<>$"; ">") | .ln[.ln | length] = $x | .ws = false
    else .st[-1].raw += $x | .st[-1].o += $x | .ws = false end
  # (>| and >&file write a file like >; <&3 reads like <)
  elif ($x == "|" or $x == "&") and lx_redirop then .ln[.ln | length] = $x
  # zsh's >! and >>! write like >| (past noclobber); bash reads the ! as the start of the target's
  # name. Both: lx_flushw writes the !-named file (bash) and the rest of the word (zsh).
  elif ($x | startswith("!")) and lx_redirop and (.w | test(">$")) then
    .bang = .w | lx_word($x; $x[1:])
  elif $x == "\n" then lx_newline
  # { opens a group only as a word of its own; } closes one at a word's start. Elsewhere they,
  # and a comma, are a word's text, marked for brace expansion (lx_flushw).
  elif $x == "{" then (if .ws and ($n == null or ($n | test("^[ \t\n]"))) then lx_sep($x) | .ws = false else lx_word($x; if lx_top then "\u0001" else $x end) end)
  elif $x == "}" then (if .ws then lx_sep($x) | .ws = false else lx_word($x; if lx_top then "\u0002" else $x end) end)
  elif $x == ";" or $x == "&" or $x == "|" then lx_sep($x)
  elif $x | test("^[ \t]") then lx_blank($x)
  else
    .ws as $w0 | lx_word($x; if lx_top and ($x | contains(",")) then $x | gsub(","; "\u0003") else $x end)
    | if (lx_top | not) and $w0 and ($n == null or ($n | test("^[ \t\n;&|()]"))) then
        (if $x == "case" then .st[-1].cs += 1 elif $x == "esac" and .st[-1].cs > 0 then .st[-1].cs -= 1 else . end)
      else . end
  end;
# A heredoc's delimiter word, as the shell reads it: quotes removed (any quote or backslash
# makes the body plain text), ended by a blank, a newline or ; & | ( ) < >.
def lx_dl_end:
  .dl as $d
  | (if $d.on then .hd += [{d: $d.val, tabs: ($d.op == "<<-"), q: $d.q, lvl: (.st | length), at: (.o | length)}] else . end)
  | (if lx_top then .w = $d.op + $d.raw | .wv = .w else . end)
  | .dl = null;
def lx_dl($x; $n):
  .dl as $d
  | def take($v; $q; $m):
      .dl.raw += $x | .dl.val += $v | .dl.q = ($d.q or $q) | .dl.m = $m | .dl.on = true
      | (if lx_top then .ln[.ln | length] = $x else .st[-1].raw += $x end);
    if $d.m == "sq" then
      (if $x == "'" then take(""; true; null) elif $x == "$'" then take("$"; true; null) elif $x == "\\'" then take("\\"; true; null) else take($x; true; "sq") end)
    elif $d.m == "dq" then
      (if $x == "\"" then take(""; true; null) elif $x == "$\"" then take("$"; true; null)
       elif $x == "\\\n" then take(""; true; "dq")
       elif $x | test("^\\\\[\"$`\\\\]$") then take($x[1:]; true; "dq") else take($x; true; "dq") end)
    elif $d.m == "ansi" then
      (if $x == "'" then take(""; true; null) elif $x == "$'" then take("$"; true; null)
       elif $x | startswith("\\") then take($x | ansi_val; true; "ansi") else take($x; true; "ansi") end)
    elif ($x | test("^[ \t]")) and ($d.on | not) then (if lx_top then .ln[.ln | length] = $x else .st[-1].raw += $x end)
    elif $x | test("^[ \t\n;&|()<>]") then lx_dl_end | lx_code($x; $n)
    elif $x == "=(" then take("="; false; null) | lx_dl_end | lx_code("("; $n)
    elif $x == "\\\n" then (if lx_top then .ln[.ln | length] = $x else .st[-1].raw += $x end)
    elif $x | startswith("\\") then take($x[1:]; true; null)
    elif $x == "'" then take(""; true; "sq")
    elif $x == "\"" or $x == "$\"" then take(""; true; "dq")
    elif $x == "$'" then take(""; true; "ansi")
    # (no shell expands a delimiter; this reader does not try to say what one made of $(...) is)
    elif $x | IN("$(", "$((", "${", "$[", "`") then take($x; false; null) | .un = true
    else take($x; false; null) end;
def lx_cm($x; $n):
  if $x == "\n" then .cm = false | lx_code($x; $n)
  elif $x == "\\\n" then (if lx_top then . else .st[-1].raw += "\\" end) | .cm = false | lx_code("\n"; $n)
  else (if lx_top then . else .st[-1].raw += $x end) end;
# A heredoc's body: whole lines up to the one that is its delimiter (tabs stripped first for
# <<-). An unquoted body's line continuation joins two lines into one.
def lx_hb($x):
  .hd[0] as $h
  | (if lx_top then . else .st[-1].raw += $x end)
  | if $x == "\n" or ($x == "\\\n" and $h.q) then
      (if $x == "\\\n" then .hb.line += "\\" else . end)
      | if (if $h.tabs then .hb.line | sub("^\t+"; "") else .hb.line end) == $h.d then
          (if lx_top then lx_flushw | lx_flushs | .o += [{hd: .hb.text, maybe: .hb.maybe, at: $h.at, q: $h.q}] | .v += [null] | .n += [[]] else . end)
          | .hd |= .[1:]
          | .hb = (if (.hd | length) > 0 then {line: "", text: "", maybe: .hb.maybe} else null end)
        else .hb.text += .hb.line + "\n" | .hb.line = "" end
    elif $x == "\\\n" then .
    else .hb.line += $x end;
def lx_sq($x):
  if $x == "'" then lx_close("'")
  elif $x == "$'" then .st[-1].raw += "$" | lx_close("'")
  elif $x == "\\'" then .st[-1].raw += "\\" | lx_close("'")
  else .st[-1].raw += $x end;
# Inside "...", and in an unquoted heredoc's body (where a " is plain text).
# (A '...' inside arithmetic reads as "..." does, and ends at its own quote.)
def lx_dq($x):
  (.st[-1].k == "dq") as $dq | (.st[-1].sq == true) as $sq
  | if $sq and ($x == "'" or $x == "$'" or $x == "\\'") then (if $x == "'" then . else .st[-1].raw += $x[0:1] | .st[-1].o += $x[0:1] end) | lx_close("'")
    elif $sq and ($x == "\"" or $x == "$\"") then .st[-1].raw += $x | .st[-1].o += $x
    elif $dq and $x == "\"" then lx_close("\"")
    elif $dq and $x == "$\"" then .st[-1].raw += "$" | .st[-1].o += "$" | lx_close("\"")
    elif $x == "\\\n" then .st[-1].raw += $x
    elif $x == "$(" then lx_push("cmd"; $x)
    elif $x == "$((" or $x == "$[" then lx_push("arith"; $x)
    elif $x == "${" then lx_push("param"; $x)
    elif $x == "`" then lx_push("bq"; $x)
    else .st[-1].raw += $x | .st[-1].o += $x end;
def lx_ansi($x):
  if $x == "'" then lx_close("'")
  elif $x == "$'" then .st[-1].raw += "$" | lx_close("'")
  else .st[-1].raw += $x end;
# `...` ends at the first backtick not escaped, whatever quotes are inside.
def lx_bq($x): if $x == "`" then lx_close("`") else .st[-1].raw += $x end;
# ${...}: nested braces, quotes (a ' is plain text inside "...") and expansions.
def lx_param($x):
  if $x == "}" then (if .st[-1].d > 0 then .st[-1].d -= 1 | .st[-1].raw += $x | .st[-1].o += $x else lx_close("}") end)
  elif $x == "{" then .st[-1].d += 1 | .st[-1].raw += $x | .st[-1].o += $x
  elif ($x == "'" or $x == "$'") and (.st[-1].q | not) then lx_push(if $x == "'" then "sq" else "ansi" end; $x)
  elif $x == "\"" or $x == "$\"" then lx_push("dq"; $x)
  elif $x == "$(" then lx_push("cmd"; $x)
  elif $x == "$((" or $x == "$[" then lx_push("arith"; $x)
  elif $x == "${" then lx_push("param"; $x)
  elif $x == "`" then lx_push("bq"; $x)
  else .st[-1].raw += $x | .st[-1].o += $x end;
# $((...)), ((...)) and $[...]. One that does not end in )) is a $(...) or a subshell that
# begins with one: `$((cmd) )`.
def lx_arith($x; $n):
  .st[-1] as $c
  | if $c.op == "$[" and ($x == "[" or $x == "]") then
      (if $x == "[" then .st[-1].d += 1 | .st[-1].raw += $x | .st[-1].o += $x
       elif $c.d > 0 then .st[-1].d -= 1 | .st[-1].raw += $x | .st[-1].o += $x
       else lx_close("]") end)
    elif $c.op != "$[" and ($x == "(" or $x == "((") then .st[-1].d += ($x | length) | .st[-1].raw += $x | .st[-1].o += $x
    elif $c.op != "$[" and $x == ")" then
      (if $c.d > 0 then .st[-1].d -= 1 | .st[-1].raw += $x | .st[-1].o += $x
       elif $n == ")" then lx_close("))") | .skip = true
       else .st[-1] |= (.k = "cmd" | .op = (if .op == "$((" then "$(" else "(" end) | .raw = "(" + .raw + ")" | .d = 0 | .cs = 0) | .ws = true end)
    # A quote hides nothing here: bash and zsh expand $(...), `...` and ${...} inside '...' and
    # $'...' as inside "...". No arithmetic holds a single quote (both shells refuse one), and
    # zsh matches the parentheses without regard to quotes, so a quoted ( or ) can turn the rest
    # into commands (`$(( ')' ; cmd ; ')' ))`): the commander's look, with what it holds read.
    elif $x == "'" or $x == "$'" then .un = true | lx_push("dq"; $x) | .st[-1].sq = true
    elif $x == "\"" or $x == "$\"" then lx_push("dq"; $x)
    elif $x == "$(" then lx_push("cmd"; $x)
    elif $x == "$((" or $x == "$[" then lx_push("arith"; $x)
    elif $x == "${" then lx_push("param"; $x)
    elif $x == "`" then lx_push("bq"; $x)
    else .st[-1].raw += $x | .st[-1].o += $x end;
# The words that may take a heredoc's body as a script, or run a script given as output.
def sh_feed_word: gsub("[\"']"; "") | split("/") | last | IN("bash", "sh", "zsh", "dash", "ksh", "ssh", "eval", "source", ".", "xargs");
# Whether the heredoc whose operator is token <at> of <o> feeds a shell: a word of its pipeline
# names one, or, when the heredoc is inside ( ) or { }, a word of the pipeline the group is part
# of. Pipelines end at ; & && || and newline outside every group (a newline after | && || does
# not end one: `cat <<EOF |` then the body, then `bash`).
def sh_feeds($o; $at):
  (reduce range(0; $o | length) as $i ({d: 0, c: false, b: []};
     $o[$i] as $t
     | if ($t | type) != "string" then .
       elif ($t | test("^[;&|(){}\n]+$") | not) then .c = false
       else reduce ($t | [scan("\\|\\||&&|\\|&|[\\s\\S]")][]) as $p (.;
         if $p == "(" or $p == "{" then .d += 1 | .c = true
         elif $p == ")" or $p == "}" then .d = ([.d - 1, 0] | max) | .c = false
         elif $p == "|" or $p == "|&" then .c = true
         elif $p == "||" or $p == "&&" then (if .d == 0 then .b += [$i] else . end) | .c = true
         elif $p == "\n" and .c then .
         else (if .d == 0 then .b += [$i] else . end) | .c = false end)
       end)).b as $b
  | ([$b[] | select(. < $at)] | max // -1) as $l
  | ([$b[] | select(. > $at)] | min // ($o | length)) as $r
  | any($o[($l + 1):$r][]; type == "string" and (test("^[;&|(){}\n]+$") | not) and sh_feed_word);
# Read a line: {toks, vals, nest, un} (vals: each token's value as the shell passes it, quotes
# removed and escapes undone, for the scripts it hands a shell). With <base> [the heredoc-body context], read an unquoted
# heredoc's body for the commands nested in it instead: {nw, un}. With <all>, the line's output
# may be a shell's script (it is nested in a command that names a shell): every heredoc feeds one.
#
# A heredoc's body that feeds a shell is read as a script. One that does not is read only for
# what an unquoted body expands ($(...), `...`), as the shell reads it; and, when a shell is
# named elsewhere on its line (it may be saved and run), as a script that adds no unread mark:
# that text runs nowhere on this line, so what the reader cannot be sure of in it hides nothing.
def sh_lex($base; $all):
  sh_atoms as $a
  | reduce range(0; $a | length) as $i (
      {o: [], v: [], n: [], w: null, wv: null, nw: [], s: null, st: $base, ws: true, hd: [], dl: null, hb: null, cm: false, ln: [], skip: false, un: false};
      $a[$i] as $x | $a[$i + 1] as $n
      | if .skip then .skip = false
        elif .hb != null then lx_hb($x)
        elif .cm then lx_cm($x; $n)
        elif .dl != null then lx_dl($x; $n)
        else (.st[-1].k // "top") as $k
          | if $k == "top" or $k == "cmd" then lx_code($x; $n)
            elif $k == "sq" then lx_sq($x)
            elif $k == "dq" or $k == "hd" then lx_dq($x)
            elif $k == "ansi" then lx_ansi($x)
            elif $k == "bq" then lx_bq($x)
            elif $k == "param" then lx_param($x)
            else lx_arith($x; $n) end
        end)
  # The end of the text: a delimiter or a last line without its newline, then whatever is still
  # open (the shell would refuse the line, or read to its end).
  | (if .dl != null then lx_dl_end else . end)
  | (if .hb != null and .hb.line != "" then lx_hb("\n") else . end)
  | (if .hb != null then .un = true | (if lx_top then lx_flushw | lx_flushs | .o += [{hd: .hb.text, maybe: .hb.maybe, at: .hd[0].at, q: .hd[0].q}] | .v += [null] | .n += [[]] else . end) | .hb = null else . end)
  | until((.st | length) <= ($base | length); .un = true | lx_close(""))
  | lx_flushw | lx_flushs
  | if ($base | length) > 0 then {nw, un}
    else
      reduce range(0; .o | length) as $i ({toks: [], vals: [], nest: [], un: .un} + {o: .o, v: .v, n: .n};
        .o[$i] as $t
        | if ($t | type) == "string" then .toks[.toks | length] = $t | .vals[.vals | length] = .v[$i] | .nest[.nest | length] = .n[$i]
          else
            ($all or sh_feeds(.o; $t.at)) as $f
            | (if $t.q then {nw: [], un: false} else $t.hd | sh_lex([{k: "hd", op: "", raw: "", o: "", d: 0, cs: 0, q: true}]; false) end) as $b
            | .un = (.un or $b.un)
            | ($b.nw + (if $f then [$t.hd] elif $t.maybe then [{lax: $t.hd}] else [] end)) as $nn
            | if ($nn | length) > 0 then .toks += [":", "\n"] | .vals += [":", "\n"] | .nest += [$nn, []] else . end
          end)
      | {toks, vals, nest, un}
    end;
def sh_lex($base): sh_lex($base; false);

def is_sep: test("^[;&|(){}\n]+$");
def unq: gsub("[\"']"; "");
def shells: ["bash", "sh", "zsh", "dash", "ksh"];
def is_redirect: test("^[0-9]*[<>]");

# Precommand wrappers and modifiers (zsh's noglob and nocorrect among them), and the shell's
# words that a command follows; the command is the first word past them and their flags.
def keyword_heads: ["do","then","else","elif","if","while","until","!"];
def wrappers: ["sudo","doas","exec","command","builtin","env","nohup","nice","time","timeout","setsid","xargs","caffeinate","gtimeout","noglob","nocorrect","stdbuf"] + keyword_heads;
# A wrapper's options that take a value: v, its short ones (the rest of the word, or else the next
# word: nice -n 5, nice -n5, timeout -sKILL 5); ov, short ones whose value is only ever glued
# (xargs -i{}); lv, its long ones (--signal KILL, --signal=KILL), or a prefix of one, which getopt
# takes for it (--sig KILL).
def wrap_opts($h):
  if $h == "nice" then {v: ["n"], lv: ["--adjustment"]}
  elif ($h | IN("timeout", "gtimeout")) then {v: ["s", "k"], lv: ["--signal", "--kill-after"]}
  elif $h == "env" then {v: ["u", "C", "P", "L", "U", "S"], lv: ["--unset", "--chdir", "--split-string"]}
  elif $h == "sudo" then {v: ["u", "g", "h", "p", "C", "D", "R", "r", "t", "T", "U"],
    lv: ["--user", "--group", "--host", "--prompt", "--close-from", "--chdir", "--chroot", "--role", "--type", "--command-timeout", "--other-user"]}
  elif $h == "doas" then {v: ["u", "C"]}
  elif $h == "stdbuf" then {v: ["i", "o", "e"], lv: ["--input", "--output", "--error"]}
  elif $h == "caffeinate" then {v: ["t", "w"]}
  elif $h == "time" then {v: ["f", "o"], lv: ["--format", "--output"]}
  elif $h == "exec" then {v: ["a"]}
  elif $h == "xargs" then {v: ["a", "E", "I", "L", "n", "P", "d", "s", "J", "R", "S"], ov: ["e", "i", "l"],
    lv: ["--arg-file", "--delimiter", "--max-args", "--max-chars", "--max-procs", "--process-slot-var"]}
  else {} end;
# The words past VAR=value and wrappers, with what they hold: n, how many words went; ow, the
# indexes of the wrappers' option words and vw, of their values (seg_cmd reads them, wrap_read);
# un, a word that is a command line of its own (env -S '...'); xs and xr, an xargs among them and
# its replace string (-I R, -iR, -i or --replace: {}), when it has one; cd, a directory option of
# env or sudo in any spelling (env -C dir, -Cdir, -iCdir, --chdir[=]dir or a prefix of it, --c=dir;
# sudo -D, -R, --chdir, --chroot): what runs past it runs in another directory, which may be another
# repository, so no grant covers it (grant_for).
def wrap_dirs($h): if $h == "env" then {s: ["C"], l: ["--chdir"]} elif $h == "sudo" then {s: ["D", "R"], l: ["--chdir", "--chroot"]} else {s: [], l: []} end;
def strip_wrappers:
  if (.w | length) == 0 then .
  # (past env or sudo, NAME=value is an argument, not the shell's assignment: an unquoted
  # expansion in it splits, and the words past the first are the command, env X=$(echo 1 git
  # push). Its word goes with the option words, so wrap_read checks it as one.)
  # (NAME+=value appends, and is the shell's assignment as NAME=value is: A+=1 git push runs git.
  # Past env, any word with an = in it is one, as env takes it: env 'x y=1' git push runs git.)
  elif (.w[0] | test("^[A-Za-z_][A-Za-z0-9_]*\\+?=")) or ((.pe // false) and (.w[0] | test("^[^-=][^=]*="))) then
    (if .pe // false then .ow += [(.n // 0)] else . end)
    | .env += [.w[0]] | .w |= .[1:] | .n = ((.n // 0) + 1) | strip_wrappers
  elif (.w[0] | split("/") | last) as $h0 | wrappers | index($h0) then
    (.w[0] | split("/") | last) as $h | wrap_opts($h) as $o
    | .pe = ((.pe // false) or ($h | IN("env", "sudo")))
    | .sudo = (.sudo or ($h | IN("sudo", "doas"))) | .xargs = (.xargs or $h == "xargs") | .xs = ((.xs // false) or $h == "xargs")
    | (if ($h | IN(keyword_heads[])) then . else .wrapped += [$h] end)
    | .w |= .[1:] | .n = ((.n // 0) + 1) | .ol = true
    | until((.w | length) == 0 or (.ol | not);
        .w[0] as $x
        | if $x == "--" then .ow += [.n] | .w |= .[1:] | .n += 1 | .ol = false
          elif ($x | test("^--.")) then
            ($x | sub("=[\\s\\S]*$"; "")) as $nm | ($x | contains("=")) as $eq | (($nm | length) >= 4) as $pre
            | (if ($nm | length) >= 3 and any(wrap_dirs($h).l[]; startswith($nm)) then .cd = true else . end)
            | (if $h == "env" and $pre and ("--split-string" | startswith($nm)) then .un = true else . end)
            | (if $h == "xargs" and $pre and ("--replace" | startswith($nm)) then .xr = (if $eq then ($x | sub("^[^=]*="; "")) else "%braces%" end) else . end)
            | .ow += [.n] | .w |= .[1:] | .n += 1
            | if $pre and ($eq | not) and any(($o.lv // [])[]; startswith($nm)) and (.w | length) > 0 then .vw += [.n] | .alt = (.alt // [.w]) | .w |= .[1:] | .n += 1 else . end
          elif ($x | startswith("-")) then
            ($x[1:] | split("")) as $cs
            | (first(range(0; $cs | length) as $k | select($cs[$k] | IN(($o.v // [])[], ($o.ov // [])[])) | $k) // null) as $k
            | (if $k == null then "" else $cs[($k + 1):] | join("") end) as $rest
            | (if $k != null and $h == "env" and $cs[$k] == "S" then .un = true else . end)
            # (macOS's env -P dir looks the command up in dir, not PATH: exec_env_names reads it as PATH=dir)
            | (if $k != null and $h == "env" and $cs[$k] == "P" then .altpath = ((.altpath // []) + [if $rest != "" then $rest else (.w[1] // "") end]) else . end)
            | (if $k != null and ($cs[$k] | IN(wrap_dirs($h).s[])) then .cd = true else . end)
            | (if $k != null and $h == "xargs" and ($cs[$k] | IN("I", "J")) then .xr = (if $rest != "" then $rest else (.w[1] // "") end)
               elif $k != null and $h == "xargs" and $cs[$k] == "i" then .xr = (if $rest != "" then $rest else "%braces%" end)
               else . end)
            | .ow += [.n] | .w |= .[1:] | .n += 1
            | if $k != null and ($cs[$k] | IN(($o.v // [])[])) and $rest == "" and (.w | length) > 0 then .vw += [.n] | .alt = (.alt // [.w]) | .w |= .[1:] | .n += 1 else . end
          else .ol = false end)
    # (timeout's duration, when the next word is one)
    | (if ($h | IN("timeout", "gtimeout")) and (.w | length) > 0 and (.w[0] | test("^[0-9.]+[smhd]?$")) then .w |= .[1:] | .n += 1 else . end)
    | del(.ol)
    | strip_wrappers
  else . end;

# The commands of a command line: [{env, sudo, xargs, wrappers, path, head, args, redirs}], each
# followed by the commands nested in it.
def fdredirs: gsub("[0-9]*>&[0-9-]+"; " ") | gsub("&>>?"; ">");
# (An empty {} is a word, as in `xargs -I{} cmd {}` or `find -exec cmd {} \;`, not a group.)
def sh_read($all): fdredirs | gsub("\\{\\}"; "%braces%") | sh_lex([]; $all);
def sh_read: sh_read(false);
# The tokens between separators: [{t: [token], n: [nested command], sep: the separators before}].
def sh_groups:
  . as $l
  | reduce (range(0; $l.toks | length), null) as $i ({g: [], cur: [], cv: [], nn: [], sep: ""};
      (if $i == null then ";" else $l.toks[$i] end) as $t
      | if $i == null or ($t | is_sep) then
          (if (.cur | length) > 0 then .g[.g | length] = {t: .cur, v: .cv, n: [.nn[][]], sep: .sep} | .cur = [] | .cv = [] | .nn = [] | .sep = $t else .sep += $t end)
        else .cur[.cur | length] = $t | .cv[.cv | length] = ($l.vals[$i] // $t) | .nn[.nn | length] = $l.nest[$i] end)
  | .g;
# Words that name what runs: the command, and the verb a tool is told (git push, npm publish,
# cargo publish), which the classes below compare as written. One the line cannot resolve there
# makes its command unread (the commander's look), whether or not it holds a blank: a $ or `
# (an expansion), an unquoted glob (* ? [...]: a file in the worktree can make it any verb) or
# zsh's leading = (=npm is npm's path), or an empty word (bash drops the empty alternative of
# `git {,push}`, zsh keeps it). The word is read with its quotes, as the reader gives it;
# without <glob> a glob stays as written: node's script (node --test test/*.js), and a verb word
# with a / in it (pnpm --filter ./packages/* test), since no verb has one.
# (a word longer than word_cap is not resolved: it cards, and its scan costs nothing; no command,
# verb, option or value it names is that long, and a long argument, a message or a heredoc, is
# never such a word)
def word_cap: 4096;
def unres_word($glob):
  if length > word_cap then true else
  [scan("'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|[\\s\\S]")] as $p
  | ($p | map(if test("^['\"]") then .[1:-1] else . end) | join("") == "")
    or ($p | map(select(startswith("'") | not)) | join("") | test("[$`]"))
    or ($p[0] == "=")
    or ($glob and ($p | map(select(test("^['\"]") | not)) | join("") | test("[*?]|\\[.*\\]"))) end;
# A head's options before the word it runs or is told: b, ones known to take no value (and any
# --no-...); v, ones known to take one, whose value is never that word (npm -w pkg publish, make -C
# "$(dir)" test). Any other option may take one, so both the word after it and the next are read
# as that word (npm --foo pkg publish).
def verb_opts($h):
  if ($h | IN("npm", "npx", "pnpx")) then
    {b: ["-y","--yes","-s","--silent","-q","--quiet","-d","--verbose","-g","--global","-f","--force","-l","--long","--json","--offline","--prefer-offline","--prefer-online","--ignore-scripts","--dry-run","--ws","--workspaces","--include-workspace-root","--if-present","--no","--legacy-peer-deps"],
     v: (["-w","--workspace","--prefix","-C","--registry","--userconfig","--cache","--loglevel","--tag","--otp","--access","--package","-c","--call","--node-options"] + (if $h == "npm" then [] else ["-p"] end)),
     tf: ($h == "npm")}
  elif $h == "pnpm" then
    {b: ["-r","--recursive","-s","--silent","-w","--workspace-root","-D","--dev","-P","--prod","-g","--global","-c","--shell-mode","--parallel","--stream","--aggregate-output","--frozen-lockfile","--offline","--prefer-offline","--if-present","--ignore-scripts","--no-bail","--fail-if-no-match"],
     v: ["-C","--dir","-F","--filter","--filter-prod","--reporter","--loglevel","--registry","--workspace-concurrency","--test-pattern","--changed-files-ignore-pattern","--store-dir","--package"],
     w: ["recursive","multi","m"]}
  elif $h == "yarn" then
    {b: ["-s","--silent","-v","--verbose","-A","--all","--parallel","-t","--topological","--topological-dev","-i","--interlaced","-R","--recursive","-W","--worktree","--frozen-lockfile","--immutable","--offline","--prefer-offline","--ignore-scripts","--json"],
     v: ["--cwd","--cache-folder","--modules-folder","--registry","--network-timeout","--mutex","--include","--exclude","--from","-j","--jobs"]}
  elif ($h | IN("bun", "bunx")) then
    {b: ["-b","--bun","--silent","--watch","--hot","--smol","-y","--yes","-g","--global","--frozen-lockfile","--production","--if-present","--no-install","--verbose"],
     v: ["--cwd","-c","--config","-r","--preload","--require","--import","-F","--filter","--env-file","--tsconfig-override","--port","-p","--package","-e","--eval","--print"]}
  elif ($h | IN("make", "gmake")) then
    {b: ["-s","--silent","--quiet","-k","--keep-going","-n","--dry-run","--just-print","-B","--always-make","-e","--environment-overrides","-i","--ignore-errors","-q","--question","-r","--no-builtin-rules","-R","--no-builtin-variables","-w","--print-directory","--no-print-directory","-p","--print-data-base","-S","--trace"],
     v: ["-f","--file","--makefile","-C","--directory","-I","--include-dir","-o","--old-file","--assume-old","-W","--what-if","--new-file","--assume-new"],
     dv: ["-j","--jobs","-l","--load-average"]}
  elif $h == "cargo" then
    {b: ["-q","--quiet","-v","-vv","--verbose","--locked","--frozen","--offline","--release","-r","--all-features","--no-default-features","--workspace","--all","--all-targets","--lib","--bins","--tests","--examples","--benches","--no-run","--no-fail-fast","--doc","--keep-going"],
     v: ["-C","--manifest-path","--color","-Z","--config","--target-dir","-p","--package","-F","--features","--target","-j","--jobs","--profile","--bin","--example","--test","--bench","--exclude","--message-format"],
     plus: true}
  elif ($h | IN("uv", "uvx")) then
    {b: ["-q","--quiet","-v","--verbose","-n","--no-cache","--system-certs","--managed-python","--no-managed-python","--no-python-downloads","--frozen","--locked","--offline","--no-sync","--isolated","--no-project","--all-packages","--no-dev","--dev","--all-extras","--all-groups","--no-default-groups","--exact","--active","--native-tls","--no-config","--no-progress","--preview","-m","--module","-s","--script","-U","--upgrade","--refresh","--reinstall","--no-editable"],
     v: ["--directory","--project","-p","--python","--with","--with-editable","--with-requirements","--index","--index-url","--extra-index-url","--cache-dir","--config-file","--color","--allow-insecure-host","--trusted-host","--package","--extra","--group","--env-file","--from"]}
  elif $h == "poetry" then {b: ["-q","--quiet","-v","-vv","--verbose","-n","--no-interaction","--ansi","--no-ansi"], v: ["-C","--directory","-P","--project"]}
  elif ($h | IN("bundle", "bundler")) then {b: ["-V","--verbose","--no-color"], v: ["-r","--retry"]}
  elif ($h | IN("node", "nodejs")) then
    {b: ["--inspect","--inspect-brk","--inspect-wait","--test","--watch","--watch-preserve-output","--no-warnings","--enable-source-maps","--experimental-vm-modules","--experimental-strip-types","--experimental-transform-types","--no-experimental-strip-types","--experimental-detect-module","--experimental-require-module","--experimental-test-coverage","--test-only","--expose-gc","--trace-warnings","--trace-deprecation","--trace-uncaught","--trace-exit","--abort-on-uncaught-exception","--preserve-symlinks","--preserve-symlinks-main","--pending-deprecation","--throw-deprecation","--no-deprecation","--frozen-intrinsics","--no-addons","--prof","--cpu-prof","--heap-prof","-i","--interactive","-c","--check"],
     v: ["-e","-p","--eval","--print","-r","--require","--import","--loader","--experimental-loader","-C","--conditions","--title","--input-type","--env-file","--env-file-if-exists","--inspect-port","--test-reporter","--test-reporter-destination","--test-name-pattern","--test-skip-pattern","--test-concurrency","--test-timeout","--test-shard","--watch-path","--run","--disable-warning","--redirect-warnings"]}
  elif ($h | IN("gh", "glab")) then {b: [], v: ["-R","--repo","--hostname"]}
  elif ($h | IN("kubectl", "helm")) then
    {b: [], v: ["-n","--namespace","--context","--kube-context","--kubeconfig","--cluster","--user","-s","--server","--as","--as-group","--token","--request-timeout","--registry-config","--repository-config","--repository-cache"]}
  elif $h == "docker" then {b: ["-D","--debug","--tls","--tlsverify"], v: ["-H","--host","-c","--context","--config","-l","--log-level","--tlscacert","--tlscert","--tlskey"]}
  elif $h == "aws" then {b: ["--debug"], v: ["--profile","--region","--output","--endpoint-url","--query","--color","--ca-bundle","--cli-read-timeout","--cli-connect-timeout","--cli-binary-format"]}
  elif ($h | IN("gcloud", "gsutil", "bq")) then
    {b: ["-q","--quiet","-m","-D","-d"], v: ["--project","--account","--configuration","--format","--verbosity","--impersonate-service-account","--billing-project","--flags-file","-o","-h","-u","--project_id","--location"]}
  elif $h == "az" then {b: ["--debug","--verbose","--only-show-errors"], v: ["--subscription","-o","--output","--query"]}
  elif $h == "doctl" then {b: [], v: ["--context","-t","--access-token","-o","--output","-c","--config","-u","--api-url"]}
  elif ($h | IN("mvn", "mvnw")) then
    {b: ["-B","--batch-mode","-q","--quiet","-X","--debug","-e","--errors","-o","--offline","-U","--update-snapshots","-am","--also-make","-amd","--also-make-dependents","-N","--non-recursive","-ntp","--no-transfer-progress","-fae","-ff","-fn","-C","-c"],
     v: ["-pl","--projects","-f","--file","-s","--settings","-gs","--global-settings","-t","--toolchains","-P","--activate-profiles","-T","--threads","-rf","--resume-from","-l","--log-file"]}
  elif ($h | IN("gradle", "gradlew")) then
    {b: ["-q","--quiet","-i","--info","-d","--debug","-s","--stacktrace","-S","--full-stacktrace","-w","--warn","--scan","--offline","--parallel","--continue","--build-cache","--configuration-cache","--daemon","--refresh-dependencies","--rerun-tasks","--dry-run","-m"],
     v: ["-p","--project-dir","-b","--build-file","-c","--settings-file","-g","--gradle-user-home","-I","--init-script","-x","--exclude-task","--console","--warning-mode","--max-workers","--include-build"]}
  elif $h == "ansible" then {b: ["-b","--become","-C","--check","-D","--diff","-v","-vv","-vvv"], v: ["-i","--inventory","-u","--user","-e","--extra-vars","-m","--module-name","-a","--args","-f","--forks","-l","--limit","--private-key","--vault-password-file","-c","--connection"]}
  elif $h == "pulumi" then {b: ["--non-interactive","--debug"], v: ["-C","--cwd","-s","--stack","--color"]}
  elif $h == "lerna" then {b: ["--stream","--parallel","--no-bail"], v: ["--scope","--ignore","--concurrency","--since","--loglevel"]}
  else {b: [], v: []} end;
# The words of <args> from <from> that may be the one a command runs or is told, past its options
# (<o>, verb_opts): each up to the first that is neither an option nor right after one of unknown
# arity, or the word after --. As [{i (its index), m (right after such an option: maybe a value)}].
# Also from <o>: w, words that act as options there (pnpm recursive); plus, a leading +word is one
# (cargo +nightly); tf, a true or false after a no-value option is its value (npm --json false);
# dv, options whose value is the next word only when it is a literal number (make -j 4 test, make
# -j test): make takes any other word there for a goal, so make -j "$(echo deploy)" runs a deploy.
def lead_cap: 64;
# How deep the reader follows nested commands or launchers. Past it, and wherever the reader
# could not be sure of the line, it adds an unread mark: the commander's look (seg_classes).
def sh_cap: 8;
def opt_walk_st($o; $from):
  . as $a | ($a | length) as $n
  | {i: $from, at: [], vals: [], stop: false, pf: false, sk: false, dd: false, bt: false, cap: false}
  | until(.i >= $n or .stop or .cap;
      if (.i - $from) >= lead_cap then .cap = true
      else $a[.i] as $x
        | .i += 1
        | if .sk then .sk = false | .vals += [.i - 1]
          elif .dd then .at += [{i: (.i - 1), m: false}] | .stop = true
          elif $x == "--" then .dd = true | .pf = false
          elif ($x | startswith("-")) then
            (if ($x | test("=")) then .pf = false | .bt = false
             elif ($x | startswith("--no-")) or ($x | IN($o.b[])) then .pf = false | .bt = ($o.tf // false)
             elif ($x | IN($o.v[])) then .sk = true | .pf = false | .bt = false
             elif ($x | IN(($o.dv // [])[])) then .sk = (($a[.i] // "") | test("^[0-9][0-9.]*$")) | .pf = false | .bt = false
             else .pf = true | .bt = false end)
          elif .bt and ($x | IN("true", "false")) then .bt = false
          elif ($x | test("^[A-Za-z_][A-Za-z0-9_]*=")) or ($x | IN(($o.w // [])[]))
               or (($o.plus // false) and ($x | startswith("+")) and (.at | length) == 0) then .pf = false | .bt = false
          else .at += [{i: (.i - 1), m: .pf}] | .bt = false | (if .pf then .pf = false else .stop = true end) end
      end);
def opt_walk($o; $from): opt_walk_st($o; $from) | .at;
# git's global options that take the next word as their value (git --attr-source HEAD push).
def git_vopts: ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--attr-source", "--config-env"];
# The heads whose verb the policy reads, and the indexes in a command's args of the words its verb
# may be: git's subcommand, past its global flags as git_sub reads them; for the others, opt_walk's.
def verb_heads: ["git","gh","glab","npm","pnpm","yarn","bun","npx","bunx","pnpx","cargo","poetry","uv","deno","hatch","pdm","flit","jsr","vsce","ovsx","twine","lerna","changeset","gem","nuget","dotnet","pod","dart","flutter","swift","mix","sbt","lein","rake","bundle","goreleaser","make","gmake","mvn","mvnw","gradle","gradlew","docker","kubectl","helm","terraform","tofu","pulumi","argocd","ansible","gcloud","az","aws","gsutil","doctl","bq","security","chartroom"];
def verb_at:
  .args as $a | .head as $h
  | if $h == "git" then
      [{i: 0} | until(.i >= ($a | length) or ($a[.i] | startswith("-") | not);
          if ($a[.i] | IN(git_vopts[])) then .i += 2 else .i += 1 end) | .i]
    elif ($h | IN(verb_heads[])) then [$a | opt_walk(verb_opts($h); 0)[] | .i]
    else [] end;
# The read-only forms where a value slot may hold an inherited variable read as one word
# (inh_ok, line_inh): its value is the environment's, which the hook cannot see, so only a command
# that reads, wherever the value points, may take it as one word (git -C $DIR status, gh -R $REPO
# pr view 1, kubectl -n $NS get pods). Anywhere else it is a value the policy cannot read, as
# before: git -C $DIR reset --hard, make -C $DIR clean, npm --prefix $DIR install.
def git_ro_verbs: ["status","log","diff","show","ls-files","ls-tree","rev-parse","rev-list","describe","shortlog","blame","cat-file","show-ref","for-each-ref","merge-base","name-rev","whatchanged","diff-tree","diff-files","diff-index","count-objects","check-ignore","check-attr"];
def ro_seg:
  .head as $h | .args as $a | verb_at as $va | ($va[0] // null) as $vi
  | ($a[$vi // ($a | length)] // "") as $v
  | if $vi == null then false
    elif $h == "git" then ($v | IN(git_ro_verbs[]))
      # (no config a program comes from, -c core.pager=..., and no file written, --output=)
      and all($a[:$vi][]; IN("-c", "--config-env") | not)
      and all($a[]; test("^(--output|--ext-diff|--textconv|-O)") | not)
    elif $h == "gh" then ($v | IN("pr", "issue", "run", "release", "repo", "workflow", "label", "gist", "cache"))
      and (([$a[($vi + 1):][] | select(startswith("-") | not)] | first // "") | IN("view", "list", "diff", "checks", "status"))
    elif $h == "kubectl" then ($v | IN("get", "describe", "logs", "top", "explain", "version", "api-resources", "api-versions", "cluster-info"))
    else false end;
# The git subcommand past -C <path>, -c <k=v> and other global flags, and its args.
def git_sub:
  .args as $a
  | {i: 0} | until(.i >= ($a | length) or ($a[.i] | startswith("-") | not);
      if ($a[.i] | IN(git_vopts[])) then .i += 2 else .i += 1 end)
  | {sub: ($a[.i] // ""), sargs: $a[(.i + 1):]};
# The config keys git is told before its subcommand: -c <key>[=<value>], --config-env
# <key>=<var> and --config-env=<key>=<var> (git takes no glued -c<key>, and no other spelling).
def git_cfg_keys:
  .args as $a
  | [{i: 0} | recurse(if .i >= ($a | length) or ($a[.i] | startswith("-") | not) then empty
                      elif ($a[.i] | IN("-c", "--config-env")) then {i: (.i + 2), k: ($a[.i + 1] // "")}
                      elif ($a[.i] | IN(git_vopts[])) then {i: (.i + 2)}
                      elif ($a[.i] | startswith("--config-env=")) then {i: (.i + 1), k: ($a[.i] | ltrimstr("--config-env="))}
                      else {i: (.i + 1)} end)
     | .k // empty | sub("=[\\s\\S]*$"; "")];
# A config key that runs nothing and points git nowhere: who commits (user.*), colours (color.*),
# advice (advice.*), how paths print (core.quotePath) and the first branch's name
# (init.defaultBranch). git reads section and name in any case. Any other key may name a program
# git runs as it reads: core.fsmonitor, core.pager, diff.external, a diff or filter driver's
# command, an alias, core.sshCommand, credential.helper, gpg.program, include.path, ...
def git_cfg_inert: ascii_downcase | test("^(user|color|advice)\\.|^core\\.quotepath$|^init\\.defaultbranch$");
# The builtins that set a variable they are given the name of, in bash or zsh: export and its kin,
# read, printf -v, getopts, wait -p, let, mapfile, zsh's print -v, vared, zparseopts and sysread,
# and a for or select loop. (Under set -a, or for a name already exported, the value reaches
# what runs after: set -a; for GIT_DIR in ...; do git push ...)
def assign_heads: ["export", "declare", "typeset", "local", "readonly", "integer", "float", "read", "printf", "print", "mapfile", "readarray", "getopts", "wait", "let", "vared", "zparseopts", "sysread", "for", "select"];
# The words of a command that may name a variable it sets: its NAME=value prefixes and
# assignments, an assignment builtin's words (a nameref's target among them, declare -n r=NAME),
# and a for or select loop's variables (the words before in, or before zsh's (list)).
def set_words:
  (.env // [])[],
  (if (.head | IN("for", "select")) then (.args // []) | (first(range(0; length) as $k | select(.[$k] == "in" or (.[$k] | startswith("("))) | $k) // length) as $e | .[:$e][]
   elif (.head | IN(assign_heads[])) then (.args // [])[] else empty end);
# A word set_words gives that names a variable matching <re>: NAME=..., NAME+=..., NAME, or =NAME
def names_var($re): test("(^|=)" + $re + "([+]?=|$)");
def ident: test("^[A-Za-z_][A-Za-z0-9_]*$");
# A command that sets a variable whose name is an expansion the policy does not read: export $V
# or "$V" (with V=NAME=value), declare "${P}X=1", read "$N", printf -v "$N", getopts o "$N",
# wait -p "$N", bash's indirect ${!N:=value} or zsh's ${(P)N::=value}. It may set any variable:
# git's config (GIT_CONFIG_PARAMETERS), the repository a push goes to (GIT_DIR), npm's package.
# (Gated on the head, and on a word holding ${, before any pattern is built.)
# What zsh lets stand between ${ and a name it assigns: flags, (L), (U), (P), and the =, ^ and ~
# modifiers. ${(L)NAME::=v}, ${=NAME::=v} and ${~NAME::=v} assign v as ${NAME::=v} does, and under
# set -a export it.
def zsh_sub_pfx: "(?:\\([^)]*\\)|[=^~])*";
def name_unread:
  .head as $h | (.args // []) as $a
  | (if ($h | IN("export", "declare", "typeset", "local", "readonly", "integer", "float")) then
       # (each word past the options is NAME or NAME=value; -f, -F and -p name functions or print)
       (any($a[]; test("^-[A-Za-z]*[fFp]")) | not)
       and any($a[] | select(test("^[-+]") | not); sub("[+]?=[\\s\\S]*$"; "") | sub("\\[[^\\]]*\\]$"; "") | ident | not)
     elif $h == "read" then
       # (its names, past the values of -a, -d, -i, -n, -N, -p, -t and -u; zsh's name?prompt)
       any(foreach $a[] as $x ({skip: false, w: null};
             if .skip then {skip: false, w: null}
             elif ($x | startswith("-")) then {skip: ($x | test("^-[A-Za-z]*[adinNptu]$")), w: null}
             else {skip: false, w: $x} end;
             .w // empty);
           sub("\\?[\\s\\S]*$"; "") | ident | not)
     elif ($h | IN("printf", "print", "wait")) then
       # (the value of -v, or wait's -p, among the options before the first other word or a --:
       # printf -- '-v\n' prints -v)
       (if $h == "wait" then "p" else "v" end) as $o
       | ($a | first(range(0; length) as $k | select((.[$k] | startswith("-") | not) or .[$k] == "--") | $k) // length) as $e
       | any(range(0; $e) as $k | $a[$k]
             | if test("^-[A-Za-z]*" + $o + "$") then ($a[$k + 1] // "") elif test("^-[A-Za-z]*" + $o + ".") then sub("^-[A-Za-z]*?" + $o; "") else empty end;
             ident | not)
     elif $h == "getopts" then ($a[1] // "x") | ident | not
     elif $h == "set" then any($a[]; test("^-[^-]*k") or . == "keyword")
     else false end)
  or any((.env // [])[], $a[]; contains("${") and test("\\$\\{(?:!|" + zsh_sub_pfx + "\\([^)]*P[^)]*\\)" + zsh_sub_pfx + ")[A-Za-z_][A-Za-z0-9_]*:{0,2}="));
# A command that sets git's config by the environment for what runs after it: GIT_CONFIG_PARAMETERS,
# the GIT_CONFIG_COUNT, GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n> list, GIT_CONFIG_GLOBAL,
# GIT_CONFIG_SYSTEM or GIT_CONFIG (a config file to read, one the worker may have written), or
# GIT_EXTERNAL_DIFF (the program git diff runs, as diff.external): as a prefix or an assignment, by
# env, by any builtin that sets a name it is given (set_words: export, declare, read, printf -v, a
# for loop's variable, a nameref, ...), or by ${NAME:=...}. (One named by an expansion, export $V,
# is name_unread.)
def git_env_names: "(GIT_CONFIG(_(PARAMETERS|COUNT|GLOBAL|SYSTEM|KEY_[0-9]+|VALUE_[0-9]+))?|GIT_EXTERNAL_DIFF)";
# (every name holds GIT_: a word without it is passed over before any pattern is built)
def git_env_cfg:
  ((.env // []) + (.args // [])) as $all
  | ($all | any(.[]; contains("GIT_")))
    and (any(set_words; names_var(git_env_names))
         or ($all | any(test("\\$\\{" + zsh_sub_pfx + git_env_names + ":{0,2}="))));
# npm's package config set by the environment (npm reads its env config names in any case):
# npm_config_package=<pkg>, which npx and npm exec install and run as they do -p <pkg>. A prefix,
# an assignment and export npm_config_package=<pkg> (or declare, typeset, local, readonly) are
# read as -p <pkg> (seg_launch); export npm_config_package alone sets nothing new.
def npm_pkg_word: ascii_downcase | startswith("npm_config_package") and test("^npm_config_package[+]?=");
# ... and one set where the policy cannot read the value: read npm_config_package, a for loop over
# it, printf -v, a nameref to it, ${npm_config_package:=...}. (Only a command with an assignment,
# an assignment builtin's head or a ${ looks at its words' text at all.)
def npm_pkg_unread:
  ((((.env // []) | length) > 0) or (.head | IN(assign_heads[])) or any((.args // [])[]; contains("${")))
  and (((.env // []) + (.args // [])) as $all
  | ($all | any(.[]; ascii_downcase | contains("npm_config_package")))
    and (([(.env // [])[], (if (.head | IN("export", "declare", "typeset", "local", "readonly")) then (.args // [])[] else empty end)] | map(ascii_downcase)) as $rd
         | any(set_words | ascii_downcase; names_var("npm_config_package") and ((IN($rd[]) and test("^npm_config_package([+]?=|$)")) | not))
           or ($all | any(ascii_downcase | test("\\$\\{" + zsh_sub_pfx + "npm_config_package:{0,2}=")))));
# npm's staged and trusted publishing (npm 11): stage publish uploads a version, stage approve
# publishes it and stage reject removes it; trust github|gitlab|circleci lets a CI workflow
# publish with no token, and trust revoke removes that. Only stage list, view and download, and
# trust list, read. npm takes the subcommand exactly as written (no prefix) past its options:
# npm -w pkg stage publish, npm stag publish (npm_canon), npm stage --otp 1 approve x. As
# "npm <command> <subcommand>", or null (npm stage alone runs nothing).
def npm_stage_kind:
  . as $s
  # (verb_at only when a word is stage or trust as written: npm_canon has already resolved npm's
  # prefixes and aliases)
  | if .head != "npm" or (any((.args // [])[]; . == "stage" or . == "trust") | not) then null
    else first(verb_at[] as $i | ($s.args[$i] // "") as $v | select($v | IN("stage", "trust"))
           | ($s.args | opt_walk_st(verb_opts("npm"); $i + 1)) as $st
           | [$st.at[] | $s.args[.i]] as $sub
           | select($st.cap or ($sub | any(. as $x | if $v == "stage" then ($x | IN("list", "view", "download") | not) else $x != "list" end)))
           | "npm \($v) \($sub[0] // "")") // null end;
# The index in args of git's subcommand, past -C <path>, -c <k=v> and other global flags (as git_sub).
def git_sub_at:
  .args as $a
  | {i: 0} | until(.i >= ($a | length) or ($a[.i] | startswith("-") | not);
      if ($a[.i] | IN(git_vopts[])) then .i += 2 else .i += 1 end)
  | .i;
# The indexes in args of the values verb_at skips before the verb (npm -w <pkg>, git -C <dir>).
def val_at:
  .args as $a | .head as $h
  | if $h == "git" then
      ({i: 0, out: []} | until(.i >= ($a | length) or ($a[.i] | startswith("-") | not);
          if ($a[.i] | IN(git_vopts[])) then .out += [.i + 1] | .i += 2 else .i += 1 end) | .out)
    elif ($h | IN(verb_heads[])) then ($a | opt_walk_st(verb_opts($h); 0) | .vals)
    else [] end;
# A build tool's options whose value is the next word (make -f release.mk, mvn -pl deploy-tools,
# gradle -x publish), and make's, whose value is the next word only when it is a number (make -j 4).
def goal_vopts($h):
  if ($h | IN("make", "gmake")) then ["-f", "--file", "--makefile", "-C", "--directory", "-I", "--include-dir", "-o", "--old-file", "--assume-old", "-W", "--what-if", "--new-file", "--assume-new"]
  elif ($h | IN("mvn", "mvnw")) then ["-pl", "--projects", "-P", "--activate-profiles", "-f", "--file", "-s", "--settings", "-gs", "--global-settings", "-rf", "--resume-from", "-T", "--threads", "-l", "--log-file", "-t", "--toolchains", "-b", "--builder", "-D", "--define"]
  elif ($h | IN("gradle", "gradlew")) then ["-x", "--exclude-task", "-p", "--project-dir", "-b", "--build-file", "-c", "--settings-file", "-I", "--init-script", "-g", "--gradle-user-home", "-D", "-P", "--console"]
  else [] end;
def goal_dv($h): if ($h | IN("make", "gmake")) then ["-j", "--jobs", "-l", "--load-average"] else [] end;
# A build tool's args: {goals (its goals or tasks), vals (its options' values), opts (its options
# and NAME=value words)}, as indexes.
def goal_walk($vo; $dv):
  . as $a
  | reduce range(0; $a | length) as $i ({goals: [], vals: [], opts: [], sk: false};
      $a[$i] as $x
      | if .sk then .sk = false | .vals += [$i]
        elif ($x | startswith("-")) then .opts += [$i] | .sk = (($x | IN($vo[])) or (($x | IN($dv[])) and (($a[$i + 1] // "") | test("^[0-9][0-9.]*$"))))
        elif ($x | test("^[A-Za-z_][A-Za-z0-9_]*=")) then .opts += [$i]
        else .goals += [$i] end);
# The words past the verb that the classes also compare as written, so that one the line cannot
# resolve there makes its command unread (seg_launch) as it does in the verb: a build tool's goals
# or tasks (make build $(echo deploy), make build deplo?, mvn clean $(echo deploy)), the script a
# package manager's run is told (npm run $(echo deploy)), the second word of dotnet nuget, pod
# trunk, dart or flutter pub and swift package-registry, gh's command (gh pr $(echo merge)), and
# git's where its subcommand takes one (git stash $(echo drop), git branch $(echo -D) main, git
# config). {at: their indexes in args; vals: a build tool's option values; open: every word may be
# one (a build tool's goals), so every option word counts too (seg_launch); split: any word that
# can split counts (gh api, whose method and fields any word can add)}.
# find's primaries that take the next word as their value, whatever it is (find . -name "$PAT"):
# that word is never a primary, so a quoted expansion there is one value (later_at's vals). find
# reads the words in order, so a value is only where a primary before it took it: find . -name
# -name "$X" ... has "$X" where a primary goes, and so has the command an -exec runs up to its ;.
def find_vopts: ["-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex", "-lname", "-ilname",
  "-type", "-xtype", "-user", "-group", "-uid", "-gid", "-perm", "-size", "-newer", "-anewer", "-cnewer",
  "-atime", "-ctime", "-mtime", "-Btime", "-amin", "-cmin", "-mmin", "-Bmin", "-used", "-links", "-inum", "-samefile",
  "-maxdepth", "-mindepth", "-fstype", "-regextype", "-printf", "-fprint", "-fprint0", "-fls", "-flags", "-context"];
def find_vals:
  . as $a
  | reduce range(0; $a | length) as $i ({out: [], sk: false, ex: false};
      if .sk then .sk = false | .out += [$i]
      elif .ex then .ex = ($a[$i] | IN(";", "+") | not)
      elif ($a[$i] | IN("-exec", "-execdir", "-ok", "-okdir")) then .ex = true
      elif ($a[$i] | IN(find_vopts[]) or test("^-newer[aBcmt][aBcmt]$")) then .sk = true
      else . end) | .out;
def later_at:
  .args as $a | .head as $h
  | if ($h | IN("make", "gmake", "mvn", "mvnw", "gradle", "gradlew", "sbt", "lein", "rake", "mix")) then
      ($a | goal_walk(goal_vopts($h) + (if ($h | IN("gradle", "gradlew")) then ["--tests"] else [] end); goal_dv($h))) as $g
      | {at: $g.goals, vals: $g.vals, open: true, split: false}
    elif ($h | IN("npm", "pnpm", "yarn", "bun", "dotnet", "pod", "dart", "flutter", "swift")) then
      [verb_at[] | select(($a[.] // "") as $x
         | (($h | IN("npm", "pnpm", "yarn", "bun")) and ($x | IN("run", "run-script")))
           or ($h == "dotnet" and $x == "nuget") or ($h == "pod" and $x == "trunk")
           or (($h | IN("dart", "flutter")) and $x == "pub") or ($h == "swift" and $x == "package-registry"))] as $vs
      | {at: [$vs[] as $i | $a | opt_walk(verb_opts($h); $i + 1)[] | .i], vals: [], open: false, split: false}
    elif $h == "git" then
      (verb_at[0] // null) as $si
      | (if $si == null then [] else $a[$si] as $sub
         | if ($sub | IN("stash", "worktree", "submodule", "bisect", "remote")) then [range($si + 1; [$si + 2, ($a | length)] | min)]
           # (and the subcommands that carry a command, git_carriers: an option there that comes from
           # a substitution, a variable or a glob may be the carrier, git rebase $(echo -x) '...')
           elif ($sub | IN("branch", "tag", "config", "rebase", "difftool", "fetch", "pull", "clone", "ls-remote", "archive", "grep")) then [range($si + 1; $a | length)]
           else [] end end) as $at
      | {at: $at, vals: [], open: false, split: false}
    # (find's -exec and fd's -x, likewise: find . $(echo -exec) git push \;)
    elif ($h | IN("find", "fd", "fdfind")) then
      (if $h == "find" then $a | find_vals else [] end) as $fv
      | {at: [range(0; $a | length) | select(IN($fv[]) | not)], vals: $fv, open: false, split: false}
    elif $h == "gh" then
      (reduce range(0; $a | length) as $i ({p: [], sk: false};
         if .sk then .sk = false
         elif ($a[$i] | IN("-R", "--repo", "--hostname")) then .sk = true
         elif ($a[$i] | startswith("-")) then .
         else .p += [$i] end)).p as $p
      | (($p[0] // null) as $i0 | $i0 != null and $a[$i0] == "api") as $api
      | {at: ($p[1:2] + (if $api then [range(0; $a | length) | select($a[.] | IN("-X", "--method")) | . + 1] else [] end)),
         vals: [], open: false, split: $api}
    else {at: [], vals: [], open: false, split: false} end;
# A raw word in an option's value slot (val_at) that the policy can read as one word. Unquoted,
# an expansion there can split into the verb or vanish so the next word takes the slot
# (npm -w $(echo pkg publish), npm --prefix $E . publish), and so can a glob with no / in it.
# Read as one word: what is quoted ("$DIR", "$(...)"), and a variable named exactly ($NAME, not
# followed by a name's character, : or [; or ${NAME}) that the line set to a one-word literal
# before (<lv>, line_vars: W=/w/wt; git -C $W status) or that it reads from its environment
# (<inh>, line_inh: git -C $PWD log). No command's output is read as one word: even git rev-parse
# prints nothing outside a repository, and two words for some arguments. (PR 54 has a copy.)
def var_refs: "\\$\\{(?<k1>[A-Za-z_][A-Za-z0-9_]*)\\}|\\$(?<k2>[A-Za-z_][A-Za-z0-9_]*)(?![A-Za-z0-9_:\\[])";
# The variables a line reads from its environment that a value slot may hold: uppercase names (a
# zsh array such as $path is lowercase) the line never names bare (W=, read W, unset W, for W,
# ${W:=x}), on a line that sets none some other way (vars_unsure), and none the shell sets itself
# as it runs ($_, $REPLY, $OPTARG, $BASH_REMATCH, ...; $PWD only on a line with no cd, pushd or
# popd). Its value is the environment's, a value the worker's own lines do not set.
def shell_set_vars: ["PWD","OLDPWD","REPLY","OPTARG","OPTIND","MAPFILE","COPROC","DIRSTACK","PIPESTATUS","FUNCNAME","GROUPS","HISTCMD","LINENO","RANDOM","SRANDOM","SECONDS","EPOCHREALTIME","EPOCHSECONDS","PPID","SHLVL","UID","EUID","HOSTNAME","IFS","MATCH","MBEGIN","MEND","ERRNO","TRY_BLOCK_ERROR","CDPATH"];
def inh_ok($k):
  . != null and ($k | test("^[A-Z][A-Z0-9_]*$")) and (.bare[$k] // false | not)
  and (($k | IN(shell_set_vars[]) | not) or ($k == "PWD" and (.cd | not)))
  and ($k | test("^(BASH|ZSH|COMP_|READLINE)") | not);
# Also pwd's output, $(pwd), $(pwd -P), `pwd`, on a line whose $PWD reads as one word (segments
# marks it in <lv> as "(pwd)"): the working directory's path, which the policy cards when it holds
# a blank or glob character, as for $PWD (env FOO=$(pwd) npm test).
def value_reads($lv; $inh):
  if length > word_cap then false else
  (if ($lv["(pwd)"] // false) then gsub("\\$\\(pwd( +-[LP])?\\)|`pwd( +-[LP])?`"; "_") else . end)
  | [scan("'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|[\\s\\S]")]
  | map(select(test("^['\"]") | not)) | join("")
  | gsub(var_refs; (.k1 // .k2) as $k | if ($lv[$k] // null) != null or ($inh | inh_ok($k)) then "_" else "$" end)
  | (test("[$`]") or (test("[*?]|\\[.*\\]") and (test("/") | not))) | not end;
def value_reads($lv): value_reads($lv; null);
# A value word that is only variables, unquoted, none of them a line's literal: each may be empty,
# and then the word is gone (git -C $DIR . push: git -C . push).
def vanishes($lv):
  test("^(\\$\\{[A-Za-z_][A-Za-z0-9_]*\\}|\\$[A-Za-z_][A-Za-z0-9_]*)+$")
  and ([scan("[A-Za-z_][A-Za-z0-9_]*")] | all(($lv[.] // null) == null));
# A read-only form with one place for its verb, that stays read-only, or has no verb at all,
# when an inherited variable in a value slot is empty (<raw>: [command] + args as written; <lv>:
# the line's literals). The worker can name a variable that is unset, and then the option takes
# the read verb for its value: git -C $U status -C /other reset --hard runs git -C status -C
# /other reset --hard, and kubectl -n $U get delete ns prod deletes. So git -C $DIR status (git
# -C status runs nothing) and git -C $DIR log --oneline may take $DIR as one word; gh -R $REPO pr
# view 1 (gh -R pr view 1) and kubectl -n $NS get pods (kubectl -n get pods) may not.
def ro_one: ro_seg and (verb_at | length) == 1;
def ro_none: verb_at as $va | ($va | length) == 0 or (.args[$va[0]] // null) == null;
def ro_trust($raw; $lv):
  . as $s | ([.path] + .args) as $w
  | ($s | ro_one)
  and ([$s | val_at[] | select(($raw[. + 1] // null) as $x | $x != null and ($x | vanishes($lv)))] as $vz
       | ($vz | length) == 0
         or (($vz | if length == 1 then [.] else [[.[0]], [.[1]], .[:2]] end)
             | all(. as $drop
                   | [range(0; $w | length) | select(. as $k | all($drop[]; . + 1 != $k))] as $keep
                   | $s | .args = [$keep[1:][] | $w[.]] | ro_one or ro_none)));
# A raw word's unquoted text: its quoted parts dropped.
def unq_text: [scan("'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|[\\s\\S]")] | map(select(test("^['\"]") | not)) | join("");
# An option word (or NAME=value) that an unquoted expansion glued to it can split into more words
# (--opt=$(...), -x$(...)): "valx" when the expansion is in its value after a literal name (--name=,
# -x, NAME=) and is not one value_reads reads as one word; "unread" for any other (-$(...),
# --no-pager$(...), --$(...)) and a glob in its name (-?, --x*: a file can name the option); else
# "ok".
def opt_check($cx):
  if length > word_cap then "unread" else
  . as $raw | unq_text as $u
  | if ($u | sub("=[\\s\\S]*$"; "") | test("[*?]|\\[")) then "unread"
    elif ($u | test("[$`]") | not) then "ok"
    elif ($raw | test("^(--?[A-Za-z0-9][A-Za-z0-9_-]*=|-[A-Za-z0-9]|[A-Za-z_][A-Za-z0-9_]*=)")) then
      (if $raw | value_reads($cx.lv // {}; $cx.inh) then "ok" else "valx" end)
    else "unread" end end;
# What a package runner launches, from [command] + args: {at, soft: the indexes of the words that
# may name a program it runs, each read as if typed directly; chk: those of the words that may name
# one, which must resolve; cap: a walk that stopped at its cap (lead_cap), which is unread}.
# - A JavaScript launcher runs any program: npx, bunx, pnpx; npm, pnpm, yarn or bun's exec, x or
#   dlx (past pnpm -r|recursive and --filter, yarn workspace <name>, yarn workspaces foreach);
#   corepack's package manager. So npx git push is read as git push, npx jest as jest. So does a
#   Python or Ruby runner's run or exec (uv run, poetry run, pipenv run, pdm run, hatch run, rye
#   run, bundle exec; uvx and pipx run's package).
# - Any runner runs an interpreter, a shell, another runner or a precommand wrapper it is given
#   (yarn node -e, uv run python -c, bundle exec ruby -e, npx npx node -e, npx env node -e).
# - A JS package manager's run names a package script: only an interpreter past it is read.
# Such a program (launch_word) is at: its own verdict counts in full, so npx node -e cards as
# node -e does. Any other is soft: it is read as if typed directly, but only a verdict stricter
# than unlisted counts (seg_launch marks it soft, which the local rule skips), so npx git push and
# uv run twine upload card and npx vite build, uv run ruff check stay local. So are the words that
# name a package script or, failing one, a program: what bare pnpm, yarn or bun is told when it is
# not one of their own commands (pnpm ran pnpm echo as echo), and the word past yarn's or bun's
# run (bun run echo ran echo; pnpm's and npm's run refuse a program). A script named like a
# program the policy cards (a script called git) cards too; one the policy does not list is not
# looked at.
def pm_builtins($h):
  if $h == "pnpm" then ["add","i","install","up","update","upgrade","remove","rm","uninstall","un","link","ln","unlink","import","rebuild","rb","prune","fetch","install-test","it","dedupe","patch","patch-commit","patch-remove","audit","list","ls","ll","la","outdated","why","licenses","run","run-script","test","t","tst","exec","dlx","create","start","stop","restart","publish","pack","recursive","multi","m","server","store","root","bin","setup","init","deploy","doctor","config","c","get","set","env","self-update","cat-file","cat-index","find-hash","approve-builds","ignored-builds","help","version","access","adduser","bugs","deprecate","dist-tag","docs","edit","info","login","logout","owner","ping","prefix","profile","pkg","repo","s","search","set-script","show","star","stars","team","token","unpublish","unstar","v","view","whoami","xmas","sbom"]
  elif $h == "yarn" then ["add","install","remove","upgrade","up","upgrade-interactive","run","exec","dlx","workspace","workspaces","init","info","config","cache","why","link","unlink","pack","publish","npm","plugin","set","version","constraints","dedupe","explain","rebuild","stage","unplug","search","bin","node","patch","patch-commit","outdated","audit","autoclean","check","create","generate-lock-entry","global","help","import","licenses","list","login","logout","owner","policies","tag","team","test","versions","start"]
  elif $h == "bun" then ["run","test","x","exec","repl","install","i","add","a","remove","rm","update","outdated","link","unlink","pm","publish","patch","patch-commit","why","audit","info","build","init","create","c","upgrade","completions","discord","help","feedback"]
  else [] end;
# The programs the policy has rules for (the local rule and the classes); listed_head and
# prog_word below.
def infra_heads: ["kubectl","helm","terraform","tofu","pulumi","gcloud","gsutil","bq","az","aws","doctl","flyctl","fly","heroku","vercel","netlify","psql","mysql","sqlcmd","pg_dump","pg_restore","redis-cli","mongosh","mongo","pgcli","mycli","usql","litecli","ssh","scp","rsync","sftp","tsh","curl","wget","http","https","xh","httpie","docker","podman","nerdctl","skopeo","crane","buildah","argocd","kustomize","ansible","ansible-playbook","firebase","wrangler","railway","render","supabase","fastlane","sentry-cli","eas","expo","prisma","alembic","flyway","liquibase","atlas","goose","dbmate","sqlx","knex","kamal","cap","caprover","modal","sst","rclone","s3cmd","azcopy","jj","gt","just"];
# Commands that only read: their paths may be anywhere (a secret's path was carded before this).
# Those that can also write a file their words name (sort -o, uniq's second file) have that file
# checked as a redirect's target is (ro_writes). Not less or more: `-o file`, or the same in $LESS,
# copies their input to a file.
def ro_heads: ["ls","cat","head","tail","wc","grep","egrep","fgrep","rg","ag","diff","cmp","comm","stat","file","du","df","tree","od","hexdump","xxd","strings","md5","md5sum","shasum","sha1sum","sha256sum","find","fd","which","type","basename","dirname","realpath","readlink","echo","printf","test","[","[[","]]","jq","yq","sort","uniq","cut","tr","awk","gawk","sed","paste","join","column","fold","nl","rev","tac","lsof","ps","pgrep","whoami","id","hostname","uname","sw_vers","nproc","date","sleep","pwd","true","false",":","export","unset","set","local","read","wait","exit","return","break","continue","shift","for","case","esac","in","done","fi","then","do","seq","bc","expr","uptime","git","gh","chartroom"];
# Programs the policy knows beyond the read-only and local lists: the shell's own words.
def known_heads: ["cd","pushd","popd","declare","typeset","readonly","source",".","eval","bash","sh","zsh","dash","ksh"];
# Commands that change only their own paths, which must be inside the work roots.
def rw_heads: ["mkdir","touch","cp","mv","rm","rmdir","ln","chmod","tee","tar","zip","unzip","gzip","gunzip","bzip2","xz","zcat","patch","mktemp","sed","awk","gawk","base64","sqlite3","kill","git","node","npx","bunx","bun","npm","pnpm","yarn","deno","tsx","ts-node","tsc","python","python3","pip","pip3","uv","uvx","poetry","pytest","ruby","bundle","rake","go","cargo","rustc","make","cmake","ninja","bats","shellcheck","shfmt","eslint","prettier","vitest","jest","playwright","dotnet","java","javac","mvn","gradle","swift","perl","curl","wget","open","pbcopy","pbpaste","yes","envsubst"];
def runner_heads: ["npx","bunx","pnpx","npm","pnpm","yarn","bun","uv","uvx","poetry","pdm","pipenv","hatch","rye","pipx","bundle","bundler","corepack"];
# A runner's own commands, as its first word names them; any other word there is one the reader
# cannot follow, which makes the command unread (launched's uk). Some run a program the reader
# does not see: bundler runs bundler-<word> for a word it does not know (bundle zz exec ...),
# and poetry (cleo) and bundler (Thor) take a prefix of a command, poetry ru as poetry run. Only
# the exact names are listed, so a prefix cards. bundler's e, ex and exe are its exec (launched).
# true for a runner whose first word is its program or a package script (npx, pnpm, yarn, bun),
# and for npm, whose words the reader takes from npm's own table (npm_canon: a prefix is the
# command it names) and which runs nothing for any other word.
def runner_known($h):
  if $h == "uv" then IN("auth","run","init","add","remove","version","sync","lock","export","tree","format","check","audit","tool","python","pip","venv","build","publish","workspace","cache","self","generate-shell-completion","help")
  elif $h == "poetry" then IN("about","add","build","cache","check","config","debug","env","export","help","init","install","list","lock","new","publish","python","remove","run","search","self","shell","show","source","sync","update","version")
  elif $h == "pdm" then IN("add","build","cache","completion","config","export","fix","import","info","init","install","list","lock","outdated","plugin","publish","py","python","remove","run","search","self","show","sync","update","use","venv")
  elif $h == "pipenv" then IN("check","clean","graph","install","lock","open","requirements","run","scripts","shell","sync","uninstall","update","upgrade","verify")
  elif $h == "hatch" then IN("build","clean","config","dep","env","fmt","new","project","publish","python","run","self","shell","status","test","version")
  elif $h == "rye" then IN("add","build","config","fetch","fmt","init","install","lint","list","lock","make-req","pin","publish","remove","run","self","show","sync","test","toolchain","tools","uninstall","version")
  elif $h == "pipx" then IN("completions","ensurepath","environment","inject","install","install-all","interpreter","list","pin","reinstall","reinstall-all","run","runpip","uninject","uninstall","uninstall-all","unpin","upgrade","upgrade-all","upgrade-shared")
  elif ($h | IN("bundle", "bundler")) then IN("add","binstubs","cache","check","clean","config","console","doctor","env","exec","fund","gem","help","info","init","inject","install","issue","licenses","list","lock","open","outdated","package","pack","platform","plugin","pristine","remove","show","update","version","viz","i","c","ls","e","ex","exe")
  elif $h == "corepack" then IN("enable","disable","install","pack","prepare","use","up","cache","hydrate","help")
  else true end;
# RubyGems' version selector, which a gem's executable takes as its first word and drops (bundle
# _1.17.2_ exec ...): Gem::Version's form between underscores.
def gem_version_word: test("^_[0-9]+(\\.[0-9A-Za-z]+)*(-[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?_$");
# A runner's or mise's option that runs its command in another directory (pnpm -C dir, uv
# --directory dir, npm --prefix dir, yarn --cwd dir): what it runs gets no grant (grant_for). A
# long one by any prefix of three or more characters, a short one glued or in a bundle.
def runner_dirs($h):
  if ($h | IN("uv", "uvx")) then {s: [], l: ["--directory"]}
  elif $h == "pnpm" then {s: ["C"], l: ["--dir"]}
  elif $h == "npm" then {s: ["C"], l: ["--prefix"]}
  elif ($h | IN("yarn", "bun")) then {s: [], l: ["--cwd"]}
  elif $h == "poetry" then {s: ["C"], l: ["--directory"]}
  elif $h == "pdm" then {s: ["p"], l: ["--project"]}
  elif ($h | IN("mise", "rtx")) then {s: ["C"], l: ["--cd"]}
  else {s: [], l: []} end;
def dir_opt($o):
  sub("=[\\s\\S]*$"; "") as $nm
  | if startswith("--") then ($nm | length) >= 3 and any($o.l[]; startswith($nm))
    elif test("^-[A-Za-z]") then (.[1:] | capture("^(?<l>[A-Za-z]*)").l) as $ls | any($o.s[]; . as $c | $ls | contains($c))
    else false end;
def js_launchers: ["npx","bunx","pnpx","npm","pnpm","yarn","bun","corepack"];
def launched_word: sub("@[^@/]*$"; "") | split("/") | (last // "") | test("^(python[0-9.]*|node|nodejs|deno|bun|tsx|ts-node|ruby|perl|php|lua|osascript|Rscript|bash|sh|zsh|dash|ksh)$");
# The other launchers (launch_extra) and the precommand wrappers.
def other_launchers: ["mise", "rtx", "asdf", "nix", "nix-shell", "direnv", "dotenv", "dotenvx", "rbenv", "pyenv", "nodenv", "goenv", "jenv", "plenv", "rustup",
  "env", "nohup", "nice", "time", "timeout", "gtimeout", "setsid", "xargs", "caffeinate", "stdbuf", "sudo", "doas", "noglob", "nocorrect", "exec", "command", "builtin"];
def launch_word:
  launched_word
  or (sub("@[^@/]*$"; "") | split("/") | (last // "") | IN(runner_heads[], other_launchers[]));
# A command head the policy lists (hub is git, seg_launch); and a word that names such a program
# or one launched reads (its last path part), from which a soft program the policy does not list
# may run the rest of its words: uv run xcrun git push runs git push, bundle exec arch -arm64 git
# push and uv run script -q out git push too (seg_launch reads the rest from each such word).
# Not . or cd: a soft program's . is a path (uv run ruff check .).
def listed_head: IN((ro_heads + rw_heads + infra_heads + known_heads + verb_heads)[], "hub");
def prog_word:
  (sub("@[^@/]*$"; "") | split("/") | (last // "")) as $p
  | ($p | IN((verb_heads + infra_heads + rw_heads + known_heads)[], "hub", "find", "fd") and ($p | IN(".", "cd", "pushd", "popd") | not))
    or launch_word;
# hub's own GitHub commands (hub pull-request, hub release, hub delete): its other words are git's.
def hub_own: ["api", "browse", "ci-status", "compare", "create", "delete", "fork", "gist", "issue", "pr", "pull-request", "release", "sync"];
# A package spec that is no registry name and no path in the worktree: one with a : before its
# first / (github:o/r, https://h/x.tgz, git+https://h/r.git, git+ssh://h/r, file:../x), or an
# owner/repo word with one /, which npm reads as a GitHub repository (npx o/r fetches
# github.com/o/r; hosted-git-info's shortcut). npm reads a word with more than one / as a path.
# The spec after a name's @ is read the same way: npx eslint@o/r fetches github.com/o/r as eslint.
def pkg_spec:
  def gh_short: test("^[^:@%/\\s.~-][^:@%/\\s]*/[^:@\\s/%]+(#[\\s\\S]*)?$");
  test("^[^/]*:") or gh_short
  or ((capture("^(@[^/@]+/)?[^@/]+@(?<s>[\\s\\S]+)$") // null) as $m | $m != null and ($m.s | gh_short));
# Also pk: where a launcher that fetches a package (npx, bunx, pnpx, uvx, npm exec|x, bun x, pnpm
# or yarn dlx) finds a wrapper's name (time, env, nohup, nice, command, ...), a scoped package
# (@scope/pkg) or a URL or git spec (pkg_spec). It fetches and runs that package: npx time npm
# test runs the package time, npx @evil/tsc is not tsc, and npx github:o/r is no worktree path.
# And pv: the packages a JavaScript launcher that fetches is told to install by -p or --package
# (npx -p <pkg> <bin>, npm exec --package=<pkg> -- <bin>, pnpm --package=<pkg> dlx <bin>), or uvx
# or uv tool run by --from, which it runs, not only the bin named: [{i (the word's index), p (a
# prefix the word holds before the package, --package=, -p or --from=; "" when the word is the
# package)}]. npm's own -p is --parseable.
def launched:
  . as $w
  | (($w[0] // "") | split("/") | (last // "")) as $h
  | if ($h | IN(runner_heads[]) | not) then {at: [], chk: [], soft: [], cap: false, open: false, pk: [], pv: [], fx: false, uk: false}
    else verb_opts($h) as $o | ($h | IN(js_launchers[])) as $all
      | ($h | IN("npx", "pnpx", "bunx", "bun", "yarn", "pnpm", "npm")) as $pj
      | {i: 1, chk: [], at: [], soft: [], done: false, sr: false, on: ($h | IN("npx", "bunx", "pnpx", "uvx")), fx: ($h | IN("npx", "bunx", "pnpx", "uvx")), pk: [], pv: [], ck: ($h == "corepack"), k: 0, cap: false, open: false}
      | until(.done;
          (if .on then $o | del(.w) else $o end) as $oo
          | .i as $from | ($w | opt_walk_st($oo; $from)) as $st | [$st.at[] | .i] as $ws
          # (-p and --package among the options this walk read, before the launcher's command or
          # past its exec or dlx; kept only when it turns out to fetch. npm reads its options
          # anywhere before a --, so npm exec|x's are also the words after its command, up to the
          # first --: npm exec tsc --package=<pkg> installs <pkg>. npx puts a -- before the
          # command, so npx tsc --package=x is tsc's. npm and npx strip every leading dash before
          # they match an option: ---package=<pkg> and -package=<pkg> are --package, and to npx,
          # --p=<pkg> is -p; npm's own -p, in any spelling, is --parseable)
          | (if .on and $h == "npm" then
               (first(range($from; $w | length) as $k | select($w[$k] == "--") | $k) // ($w | length)) as $dd
               | if $dd < $st.i then $st.i else $dd end
             else $st.i end) as $pe
          | .pv += (if $pj then [range($from; $pe) as $k | $w[$k] as $x
                     | if ($x | test("^-+package$")) or ($x == "-p" and $h != "npm") or ($h == "npx" and ($x | test("^-+p$"))) then (select($k + 1 < ($w | length)) | {i: ($k + 1), p: ""})
                       elif ($x | test("^-+package=")) or ($h == "npx" and ($x | test("^-+p="))) then {i: $k, p: ($x | sub("=[\\s\\S]*$"; ""))}
                       elif $h != "npm" and ($x | test("^-p.")) then {i: $k, p: "-p"}
                       else empty end]
                   # (uvx's, and uv tool run's, is --from: uvx --from <pkg> <bin>)
                   elif ($h | IN("uv", "uvx")) then [range($from; $st.i) as $k | $w[$k] as $x
                     | if $x == "--from" then (select($k + 1 < ($w | length)) | {i: ($k + 1), p: ""})
                       elif ($x | startswith("--from=")) then {i: $k, p: "--from"}
                       else empty end] else [] end)
          # (a runner's own verb, bundle exec or uv run, is no launched exec)
          # (and hatch's env is its command group, hatch env run, not the env wrapper)
          | ([$ws[] | select($w[.] | launch_word and (IN("exec", "x", "dlx", "run") | not) and (($h == "hatch" and . == "env") | not))] | first) as $li
          | .k += 1
          | if $st.cap or .k > sh_cap then .cap = true | .done = true
            elif ($ws | length) == 0 then .open = .on | .done = true
            # (a JavaScript launcher's program gets its direct verdict, as on main: one the policy does
            # not list cards, npx vite build; so does a package a Python launcher fetches and runs,
            # uvx, uv tool run, pipx run; a Python or Ruby runner's is soft, as bare pnpm's is)
            elif .on then ($all or .fx) as $dv
              | .at += [$ws[] | select(($w[.] | launch_word) or $dv)] | .soft += [$ws[] | select((($w[.] | launch_word) or $dv) | not)] | .chk += $ws
              | .pk += (if .fx then [$ws[] | select($w[.] | IN(wrappers[]) or startswith("@") or pkg_spec)] else [] end) | .done = true
            elif $li != null then .at += [$li] | .chk += (if .ck then [$ws[] | select(. < $li)] else [] end) | .done = true
            elif .sr then .soft += $ws | .done = true
            else (first($ws[] | select($w[.] | IN("exec", "x", "dlx", "run", "workspace", "workspaces"))) // ($ws | last)) as $d
              | $w[$d] as $x
              | .chk += (if .ck then [$ws[] | select(. <= $d)] else [] end)
              # (uv tool run is uvx's long form, and uv tool uvx its hidden alias: they fetch the
              # package and run it, as uvx does; hatch env run runs a command, as hatch run does)
              | ($h == "uv" and ((.tl // false) or any($ws[] | select(. < $d); $w[.] == "tool"))) as $tl
              | ($h | IN("bundle", "bundler")) as $bd
              # (RubyGems drops a leading _<version>_ before bundler reads its words)
              | if $bd and $d == 1 and ($x | gem_version_word) and ((.gv // false) | not) then .i = $d + 1 | .gv = true
              # (the runner's first word, past its options: one it does not know is unread)
              elif ((.fc // false) | not) and any($ws[]; $w[.] | runner_known($h) | not) then .uk = true | .done = true
              else .fc = true
              | if $h == "uv" and $x == "tool" and ((.tl // false) | not) then .i = $d + 1 | .tl = true
                elif $h == "hatch" and $x == "env" and ((.he // false) | not) then .i = $d + 1 | .he = true
                elif ($x | IN("exec", "x", "dlx")) or ($bd and ($x | IN("e", "ex", "exe"))) or ($x == "run" and ($h | IN("npm", "pnpm", "yarn", "bun") | not)) or ($tl and $x == "uvx") then .i = $d + 1 | .on = true
                  | .fx = ($x == "dlx" or ($h == "npm" and ($x | IN("exec", "x"))) or ($h == "bun" and $x == "x") or $tl or ($h == "pipx" and $x == "run"))
                elif $x == "run" then .i = $d + 1 | .ck = false | .sr = ($h | IN("yarn", "bun"))
                elif $h == "yarn" and $x == "workspace" then .i = $d + 2 | .ck = true
                elif $h == "yarn" and $x == "workspaces" and ($w[$d + 1] // "") == "foreach" then .i = $d + 2 | .ck = true
                elif ($h | IN("pnpm", "yarn", "bun")) then .soft += [$ws[] | select($w[.] | IN(pm_builtins($h)[]) | not)] | .done = true
                else .done = true end end end)
      | {at, chk, soft, cap, open, pk, pv: (if .fx then .pv else [] end), fx, uk: (.uk // false)} end;
# A runner's own shell script, which it hands a shell (npx -c '...', npm exec -c|--call '...', pnpm
# exec|dlx -c ..., pnpx -c ...), from [command] + args: {at: its index, eq: it is the value of
# --call=, rest: the words after it join it (pnpm's shell mode)}; or none. npm reads its options
# anywhere before --, npx and pnpm only before what they run.
def runner_sh:
  . as $w
  | (($w[0] // "") | split("/") | last) as $h
  | verb_opts($h) as $o
  | if ($h | IN("npx", "npm")) then
      reduce range(1; $w | length) as $j ({r: null, stop: false, sk: false, ex: ($h == "npx")};
        $w[$j] as $x
        | if .stop then .
          elif .sk then .sk = false
          elif $x == "--" then .stop = true
          # (npm takes a long option by a prefix that names only it: --cal is --call)
          elif $x == "-c" or ($x | test("^--cal(l)?$")) then .r //= {at: ($j + 1), eq: false, rest: false} | .sk = true
          elif ($x | test("^--cal(l)?=")) then .r //= {at: $j, eq: true, rest: false}
          elif ($x | startswith("-")) then .sk = ($x | IN($o.v[]))
          elif $h == "npm" and ($x | IN("exec", "x")) and (.ex | not) then .ex = true
          elif $h == "npm" and .ex then .
          else .stop = true end)
      | select(.ex) | .r
    elif ($h | IN("pnpm", "pnpx")) then
      reduce range(1; $w | length) as $j ({sh: false, at: null, stop: false, sk: false, ex: ($h == "pnpx")};
        $w[$j] as $x
        | if .stop then .
          elif .sk then .sk = false
          elif $x == "-c" or ($x | test("^--shell-m(o(d(e)?)?)?$")) then .sh = true
          elif $x == "--" then .at = (if .ex then $j + 1 else null end) | .stop = true
          elif ($x | startswith("-")) then .sk = ($x | IN($o.v[]))
          elif .ex then .at = $j | .stop = true
          elif ($x | IN("exec", "dlx")) then .ex = true
          else .stop = true end)
      | select(.sh and .at != null) | {at, eq: false, rest: true}
    else null end
  | select(. != null and .at < ($w | length));
# That script from [command] + args, given their values <v>.
def runner_script($v):
  runner_sh as $r
  | if $r.rest then $v[$r.at:] | join(" ") elif $r.eq then $v[$r.at] | sub("^--cal(l)?="; "") else $v[$r.at] end;
# The package manager a script names when node runs it (node node_modules/npm/bin/npm-cli.js,
# node .yarn/releases/yarn-4.1.0.cjs): npm, npx, pnpm, pnpx or yarn; or null. The file's own
# name comes first: npm's package holds npx too (node_modules/npm/bin/npx-cli.js is npx).
def pm_script:
  ([split("/") | map(select(. != "" and . != ".")) | (last // "")
    | capture("^(?<m>npm|npx|pnpm|pnpx|yarn)(-cli)?(\\.[cm]?js)?$|^(?<y>yarn)-[0-9][^/]*\\.[cm]?js$") | .m // .y]
   + [capture("(^|/)node_modules/(?<m>npm|pnpm|yarn)(/|$)") | .m])
  | first // null;
# The words that may be the script node (or bun) runs, past its options as opt_walk reads them
# (the code or module of -e, -p, -r, --import is never one); their indexes in args.
def script_at: .head as $h | [.args | opt_walk(verb_opts($h); 0)[] | .i];
# The most commands one command is read as (seg_cmd).
def seg_max: 12;
# npm's own commands and aliases (npm 11, lib/utils/cmd-list.js), and the command npm reads a word
# as: camelCase as kebab-case, a command or alias as itself, else a prefix of exactly one of them
# (npm publ is publish, npm exe is exec, npm run-s is run), its alias followed; null for none.
def npm_cmds: ["access","adduser","approve-scripts","audit","bugs","cache","ci","completion","config","dedupe","deny-scripts","deprecate","diff","dist-tag","docs","doctor","edit","exec","explain","explore","find-dupes","fund","get","help","help-search","init","install","install-ci-test","install-scripts","install-test","link","ll","login","logout","ls","org","outdated","owner","pack","ping","pkg","prefix","profile","prune","publish","query","rebuild","repo","restart","root","run","sbom","search","set","shrinkwrap","stage","star","stars","start","stop","team","test","token","trust","undeprecate","uninstall","unpublish","unstar","update","version","view","whoami"];
def npm_aliases: {"author":"owner","home":"docs","issues":"bugs","info":"view","show":"view","find":"search","add":"install","unlink":"uninstall","remove":"uninstall","rm":"uninstall","r":"uninstall","un":"uninstall","rb":"rebuild","list":"ls","ln":"link","create":"init","i":"install","it":"install-test","cit":"install-ci-test","u":"update","up":"update","c":"config","s":"search","se":"search","tst":"test","t":"test","ddp":"dedupe","v":"view","run-script":"run","clean-install":"ci","clean-install-test":"install-ci-test","x":"exec","why":"explain","la":"ll","verison":"version","ic":"ci","innit":"init","in":"install","ins":"install","inst":"install","insta":"install","instal":"install","isnt":"install","isnta":"install","isntal":"install","isntall":"install","install-clean":"ci","isntall-clean":"ci","hlep":"help","dist-tags":"dist-tag","upgrade":"update","udpate":"update","rum":"run","sit":"install-ci-test","urn":"run","ogr":"org","add-user":"adduser"};
def npm_deref:
  (if test("[A-Z]") then gsub("(?<u>[A-Z])"; "-" + (.u | ascii_downcase)) else . end) as $c
  | npm_aliases as $al
  | if $c == "" then null
    elif ($c | IN(npm_cmds[])) then $c
    elif $al[$c] != null then $al[$c]
    else [npm_cmds[], ($al | keys[]) | select(startswith($c))] as $m
      | if ($m | length) == 1 then $m[0] | until($al[.] == null; $al[.]) else null end end;
# npm's verb words (verb_at's) as npm reads them: npm publ, npm -w pkg publis, npm exe.
def npm_canon: reduce verb_at[] as $i (.; .args[$i] = ((.args[$i] | npm_deref) // .args[$i]));
# A word that is plain text to a shell: a command given as such words runs as those words.
def plain_word: test("^[A-Za-z0-9_./@%+=:,~^-]+$");
def pick($a; $ks): [$ks[] | $a[.]];
# The command at indexes <ks> of [command] + args, as unquoted words (<w>), as written (<r>) and
# as values (<v>), by how its launcher runs it (<mode>): words, a program and its words; join,
# words it joins into shell code (npm explore, git bisect run); argv0, shell code in its first
# word, the rest its arguments (git submodule foreach, yarn exec); code, one word of shell code.
# Code that is plain words is read as that program ({w, r, v, soft}: soft unless it is an
# interpreter, shell, runner or wrapper, as launched reads them); any other as a script ({script}).
def cmd_words($w; $r; $v; $ks; $mode):
  select(($ks | length) > 0)
  | pick($w; $ks) as $cw | pick($r; $ks) as $cr | pick($v; $ks) as $cv
  | if $mode == "code" then {script: $cv[0]}
    elif $mode == "words" or ($mode == "join" and ($cv | all(plain_word))) or ($mode == "argv0" and ($cv[0] | plain_word))
      then {w: $cw, r: $cr, v: $cv, soft: ($cw[0] | launch_word | not)}
    elif $mode == "join" then {script: ($cv | join(" "))}
    else {script: ([$cv[0]] + ($cv[1:] | map(sh_quote)) | join(" "))} end;
# The positional words of [command] + args from <from>: past options, the values of those in <v1>
# (one word) and <v2> (two), and a --.
def pos_from($w; $from; $v1; $v2):
  reduce range($from; $w | length) as $i ({p: [], sk: 0, dd: false};
    if .sk > 0 then .sk -= 1
    elif .dd then .p += [$i]
    elif $w[$i] == "--" then .dd = true
    elif ($w[$i] | startswith("-")) then .sk = (if ($w[$i] | IN($v2[])) then 2 elif ($w[$i] | IN($v1[])) then 1 else 0 end)
    else .p += [$i] end) | .p;
# The program a nix installable runs, named by its attribute's last part (nixpkgs#git,
# nixpkgs#python3Packages.twine) less a variant's suffix (gitMinimal, nodejs_22, python311); null
# for a flake's default (nix run .).
def nix_prog:
  if contains("#") | not then null
  else sub("^[^#]*#"; "") | sub("\\^[\\s\\S]*$"; "") | split(".") | (last // "") | gsub("\""; "")
    | sub("(Full|Minimal|Small|_?[0-9][0-9_]*)$"; "") | if . == "" then null else . end end;
# The shell code git runs for a subcommand: git submodule foreach's command, git rebase -x|--exec,
# git bisect run's words (joined), git grep -O<pager>, git difftool -x|--extcmd, --upload-pack of
# fetch, pull, clone (-u) and ls-remote, and archive's --exec. git takes a long option by any
# prefix that names only it (--exe), which is read as the option, and a short one in a bundle.
def git_carriers($w; $r; $v):
  git_sub as $g | ($w | length) as $n
  | (verb_at[0] // null) as $si | select($si != null)
  | ($si + 2) as $s0
  | if $g.sub == "submodule" then
      (first(range($s0; $n) | select($w[.] | startswith("-") | not)) // null) as $f
      | select($f != null and $w[$f] == "foreach")
      | (first(range($f + 1; $n) | select($w[.] | IN("--recursive", "-q", "--quiet") | not)) // null) as $c
      | select($c != null) | cmd_words($w; $r; $v; [range($c; $n)]; "argv0") | . + {nd: true}
    elif $g.sub == "bisect" then
      (first(range($s0; $n) | select($w[.] | startswith("-") | not)) // null) as $f
      | select($f != null and $w[$f] == "run") | cmd_words($w; $r; $v; [range($f + 1; $n)]; "join")
    else
      range($s0; $n) as $k | $w[$k] as $x | ($x | sub("=[\\s\\S]*$"; "")) as $nm | ($x | contains("=")) as $eq
      | (if $g.sub == "rebase" then {s: ["-x"], l: ["--exec"]}
         elif $g.sub == "grep" then {g: ["-O"], l: ["--open-files-in-pager"], eqo: true}
         elif $g.sub == "difftool" then {s: ["-x"], l: ["--extcmd"]}
         elif $g.sub == "clone" then {s: ["-u"], l: ["--upload-pack"]}
         elif ($g.sub | IN("fetch", "pull", "ls-remote")) then {l: ["--upload-pack", "--exec"]}
         elif $g.sub == "archive" then {l: ["--exec"]}
         else {} end) as $o
      | (($nm | length) >= 4 and ($nm | startswith("--")) and any(($o.l // [])[]; startswith($nm))) as $long
      | if $long and $eq then {script: ($v[$k] | sub("^[^=]*="; ""))}
        elif $long and ($o.eqo | not) and $k + 1 < $n then {script: $v[$k + 1]}
        # (a short one also in a bundle, as git reads -ix <cmd> or -ixcmd: its value is the rest of
        # the word, else the next word; a -O pager only ever the rest)
        else (first(($o.s // [])[], ($o.g // [])[] | ltrimstr("-") as $c | select($x | test("^-[A-Za-z]*" + $c)) | $c) // null) as $c
          | select($c != null)
          | ($v[$k] | sub("^-[A-Za-z]*?" + $c; "")) as $rest
          | if $rest != "" then {script: $rest}
            elif any(($o.s // [])[]; . == "-" + $c) and $k + 1 < $n then {script: $v[$k + 1]}
            else empty end
        end
    end;
# The commands find's -exec and fd's -x give: the indexes of each one's words, from the word past
# an option in <opts> to the first in <ends> (or the line's end), the next option sought past it.
# (A command's own -exec, find . -exec find . -exec ..., is read when that command is.)
def exec_spans($w; $opts; $ends):
  ($w | length) as $n
  | [{k: 1} | recurse(if .k >= $n then empty
                      elif ($w[.k] | IN($opts[])) then (first(range(.k + 1; $n) | select($w[.] | IN($ends[]))) // $n) as $e | {k: ($e + 1), s: [range(.k + 1; $e)]}
                      else {k: (.k + 1)} end) | .s // empty | select(length > 0)];
# What npm init|create <spec>, and pnpm, yarn or bun create <spec>, fetches and runs, as npx
# create-<name> does: <name> is create-<name>, @scope is @scope/create and @scope/<name> is
# @scope/create-<name> (its version dropped). A URL, a git spec or owner/repo (bun create
# o/r) is a package the policy does not list; a local template (./t, /t) and a bare npm init or
# npm init -y run nothing fetched. <vi>: the verb's index in .args.
def create_runs($w; $r; $v; $vi):
  .head as $h | .args as $a
  | (first($a | opt_walk(verb_opts($h); $vi + 1)[] | .i) // null) as $pi | select($pi != null)
  | $a[$pi] as $spec | select($spec | test("^[./~]") | not)
  | if ($spec | test("^[A-Za-z][A-Za-z0-9+.-]*:") or test("^[^@][^/]*/")) then
      {w: ([$spec] + $w[($pi + 2):]), r: ([$r[$pi + 1]] + $r[($pi + 2):]), v: ([$v[$pi + 1]] + $v[($pi + 2):]), soft: false, fx: true, pkg: true}
    else
      ($spec | sub("(?<=.)@[^/@]*$"; "")
       | if test("^@[^/]+$") then . + "/create"
         elif test("^@[^/]+/") then capture("^(?<s>@[^/]+)/(?<n>.+)$") | "\(.s)/create-\(.n)"
         else "create-" + . end) as $pkg
      | ($pkg | split("/") | last) as $nm
      | {w: ([$nm] + $w[($pi + 2):]), r: ([$nm] + $r[($pi + 2):]), v: ([$nm] + $v[($pi + 2):]), soft: false, fx: true},
        {w: ([$pkg] + $w[($pi + 2):]), r: ([$pkg] + $r[($pi + 2):]), v: ([$pkg] + $v[($pi + 2):]), soft: false, fx: true, pkg: ($pkg | startswith("@"))}
    end;
# What other launchers run, from [command] + args as unquoted words (<w>), as written (<r>) and as
# values (<v>): {w, r, v, soft} a program (cmd_words; fed: found paths fill its {}, as xargs does),
# {script} shell code, {chk: i} a word that must resolve, {pre: [i]} the words before the command,
# none of which may split or vanish (direnv exec $(echo . git) push).
# - git's own (git_carriers); npm explore <pkg> [--] <command> (joined); yarn exec's command
#   (shell code, its other words appended) and bun exec's (joined); deno run npm:<package> as
#   that package's program and as the package, deno run <url> as a package, deno run of a
#   package manager's script (pm_script), and go run <module>@<version> as a package.
# - mise|rtx exec|x -- <command> and -c|--command <code>; asdf, rbenv, pyenv, nodenv, goenv, jenv
#   and plenv exec <command>; nix run <installable> [--] <args> (nix_prog); nix shell|develop ...
#   -c|--command <command>; nix-shell --run|--command <code>; direnv exec <dir> <command>; dotenv
#   and dotenvx [run] [--] <command>; rustup run <toolchain> <command>.
# - find's -exec, -execdir, -ok and -okdir <command> {} ; or +, and fd's -x|--exec|-X|--exec-batch
#   <command> (the path appended when no {} placeholder is given).
def launch_extra($w; $r; $v):
  .head as $h | .args as $a | ($w | length) as $n
  | if $h == "git" then git_carriers($w; $r; $v)
    elif $h == "npm" then
      ((verb_at[] | select($a[.] == "explore")) as $vi
       | (first($a | opt_walk(verb_opts("npm"); $vi + 1)[] | .i) // null) as $pk | select($pk != null)
       | {pre: [range(1; $pk + 2)]}, cmd_words($w; $r; $v; [range($pk + 2; $n) | select($w[.] != "--")]; "join") | . + {nd: true}),
      ((verb_at[] | select($a[.] | IN("init", "create", "innit"))) as $vi | create_runs($w; $r; $v; $vi))
    elif ($h | IN("yarn", "bun")) then
      ((verb_at[] | select($a[.] == "exec")) as $vi
       | (first($a | opt_walk(verb_opts($h); $vi + 1)[] | .i) // null) as $ci | select($ci != null)
       | cmd_words($w; $r; $v; [range($ci + 1; $n)]; if $h == "yarn" then "argv0" else "join" end)),
      ((verb_at[] | select($a[.] == "create")) as $vi | create_runs($w; $r; $v; $vi))
    elif $h == "pnpm" then
      (verb_at[] | select($a[.] == "create")) as $vi | create_runs($w; $r; $v; $vi)
    elif $h == "deno" then
      # (deno 2 runs a script given with no command, deno -A https://host/x.ts, as deno run does)
      # (deno's permission flags take a value only after an =, --allow-net=host: -A, --allow-all,
      # --allow-<x> or --deny-<x> alone takes none, so the word after it is the script, and deno
      # run -A main.ts https://host/x runs main.ts; any other flag may take the next word)
      # (deno serve, test and bench take a module as run does, deno serve -A https://host/x.ts; deno x
      # is deno's npx, deno x npm:<pkg>, jsr:<pkg>, or a bare name read as npm:<name>)
      {b: [$a[] | select(test("^(-A|--(allow|deny)-[a-z][a-z0-9-]*)$"))], v: []} as $do
      | ((verb_at[] | select($a[.] | IN("run", "serve", "test", "bench", "x")) | . as $vi | $a | opt_walk($do; $vi + 1)[] | {i: .i, x: ($a[$vi] == "x")}),
         ($a | opt_walk($do; 0)[] | .i | select($a[.] | test("^[A-Za-z][A-Za-z0-9+.-]*:") and (test("^file:"; "i") | not)) | {i: ., x: false})) as $sv
      | $sv.i as $si
      | ($a[$si] | if $sv.x and (test("^[A-Za-z][A-Za-z0-9+.-]*:") | not) then "npm:" + . else . end) as $s
      | {chk: ($si + 1)},
        # (npm:<package>[/<bin>] is fetched, as npx -p <package> <bin> is: its bin gets its direct
        # verdict, and so does the package, by its whole name, a scoped one as a package)
        (if ($s | startswith("npm:")) then
           ($s | sub("^npm:"; "") | capture("^(?<p>(@[^/@]+/)?[^/@]+)(@[^/]*)?(/(?<b>.+))?$")) as $m
           | ($m.b // ($m.p | split("/") | last)) as $nm
           | {w: ([$nm] + $w[($si + 2):]), r: ([$nm] + $r[($si + 2):]), v: ([$nm] + $v[($si + 2):]), soft: false, fx: true},
             {w: ([$m.p] + $w[($si + 2):]), r: ([$m.p] + $r[($si + 2):]), v: ([$m.p] + $v[($si + 2):]), soft: false, fx: true, pkg: (($m.p | startswith("@")) or ($m.p | IN(wrappers[])))}
         # (a script from a URL, jsr: or data: is code from elsewhere, a package the policy does not
         # list: deno run -A https://host/x.ts)
         elif ($s | test("^[A-Za-z][A-Za-z0-9+.-]*:")) and ($s | test("^file:"; "i") | not) then
           {w: ([$s] + $w[($si + 2):]), r: ([$r[$si + 1]] + $r[($si + 2):]), v: ([$v[$si + 1]] + $v[($si + 2):]), soft: false, fx: true, pkg: true}
         elif ($s | pm_script) != null then
           ($s | pm_script) as $pm | {w: ([$pm] + $w[($si + 2):]), r: ([$pm] + $r[($si + 2):]), v: ([$pm] + $v[($si + 2):]), soft: false}
         else empty end)
    # (go run <module>@<version> fetches that module and runs it, as npx <pkg> does: a package,
    # by its path's last element; go run . and go run ./cmd/x run the worktree's own code)
    elif $h == "go" then
      (["-C", "-p", "-asmflags", "-buildmode", "-compiler", "-gccgoflags", "-gcflags", "-installsuffix", "-ldflags", "-mod", "-modfile",
        "-overlay", "-pgo", "-pkgdir", "-tags", "-toolexec", "-exec", "-coverpkg", "-covermode"] | . + map("-" + .)) as $gv
      # (go build's flags that take no value, from go help build; a flag in neither list, such as
      # the hidden -debug-trace <file>, may take the next word, so both words after it may be the
      # package: go run -debug-trace t example.com/x@latest)
      | (["-a", "-n", "-x", "-v", "-race", "-msan", "-asan", "-cover", "-work", "-trimpath", "-linkshared", "-modcacherw", "-buildvcs", "-json"] | . + map("-" + .)) as $gb
      | (if ($w[1] // "") | IN("-C", "--C") then 3 elif ($w[1] // "") | test("^--?C=") then 2 else 1 end) as $vi
      | select(($w[$vi] // "") == "run")
      # (one pass, keeping the positions a reading may stand at: at most two ahead)
      | (reduce range($vi + 1; $n) as $k ({at: [$vi + 1], pos: []};
           if any(.at[]; . == $k) | not then .
           elif ($w[$k] | startswith("-") | not) then .pos += [$k]
           elif ($w[$k] | IN($gv[])) then .at += [$k + 2]
           elif ($w[$k] | contains("=")) or ($w[$k] | IN($gb[])) then .at += [$k + 1]
           else .at += [$k + 1, $k + 2] end
           | .at |= map(select(. > $k))) | .pos) as $pis
      | $pis[] as $pi | select($w[$pi] | test("@"))
      | {w: $w[$pi:], r: $r[$pi:], v: $v[$pi:], soft: false, fx: true, pkg: true}
    elif ($h | IN("mise", "rtx")) then
      (first(range(1; $n) | select($w[.] | IN("exec", "x"))) // null) as $e | select($e != null)
      | (first(range($e + 1; $n) | select($w[.] == "--")) // null) as $dd
      | (range($e + 1; ($dd // $n)) as $k
         | if ($w[$k] | IN("-c", "--command")) and $k + 1 < $n then {script: $v[$k + 1]}
           elif ($w[$k] | test("^--command=")) then {script: ($v[$k] | sub("^--command="; ""))}
           elif ($w[$k] | test("^-c.")) then {script: ($v[$k] | .[2:])}
           else empty end),
        (select($dd != null) | {pre: [range(1; $dd)]}, cmd_words($w; $r; $v; [range($dd + 1; $n)]; "words"))
    elif ($h | IN("asdf", "rbenv", "pyenv", "nodenv", "goenv", "jenv", "plenv")) then
      (first(range(1; $n) | select($w[.] == "exec")) // null) as $e | select($e != null)
      | {pre: [range(1; $e + 1)]}, cmd_words($w; $r; $v; [range($e + 1; $n)]; "words")
    elif $h == "direnv" then
      (first(range(1; $n) | select($w[.] == "exec")) // null) as $e | select($e != null)
      | {pre: [range(1; $e + 2)]}, cmd_words($w; $r; $v; [range($e + 2; $n)]; "words")
    elif $h == "rustup" then
      (first(range(1; $n) | select($w[.] == "run")) // null) as $e | select($e != null)
      | (pos_from($w; $e + 1; []; [])[1] // null) as $c | select($c != null)
      | {pre: [range(1; $c)]}, cmd_words($w; $r; $v; [range($c; $n)]; "words")
    elif $h == "nix" then
      (first(range(1; $n) | select($w[.] | IN("run", "shell", "develop"))) // null) as $s | select($s != null)
      | if $w[$s] == "run" then
          pos_from($w; $s + 1; ["-I", "--include", "--expr", "-f", "--file", "--profile", "--priority", "--store", "--eval-store", "--inputs-from", "--system", "--log-format", "-k", "--keep", "-u", "--unset", "--chdir", "--reference-lock-file", "--output-lock-file", "--update-input"];
                   ["--arg", "--argstr", "--option", "--override-input", "--override-flake"])[:2] as $ps
          | {pre: [range(1; (($ps | last) // $s) + 1)]},
            ($ps[] as $ik | ($w[$ik] | nix_prog) as $nm | select($nm != null)
             | [range($ik + 1; $n)] as $ks | (first($ks[] | select($w[.] == "--")) // null) as $d1
             | [$ks[] | select(. != $d1)] as $ks
             | {w: ([$nm] + pick($w; $ks)), r: ([$nm] + pick($r; $ks)), v: ([$nm] + pick($v; $ks)), soft: ($nm | launch_word | not)})
        else
          (first(range($s + 1; $n) | select($w[.] | IN("-c", "--command"))) // null) as $c | select($c != null)
          | {pre: [range(1; $c)]}, cmd_words($w; $r; $v; [range($c + 1; $n)]; "words")
        end
    elif $h == "nix-shell" then
      range(1; $n) as $k | select(($w[$k] | IN("--run", "--command")) and $k + 1 < $n) | {script: $v[$k + 1]}
    elif ($h | IN("dotenv", "dotenvx")) then
      (first(range(1; $n) | select($w[.] == "--")) // null) as $dd
      | if $dd != null then {pre: [range(1; $dd)]}, cmd_words($w; $r; $v; [range($dd + 1; $n)]; "words")
        else pos_from($w; 1; ["-e", "-f", "--file", "-v", "-p", "--env-file"]; []) as $p
          | (if ($p[0] // null) != null and $w[$p[0]] == "run" then $p[1:] else $p end)[:2][] as $c
          | {pre: [range(1; $c)]}, cmd_words($w; $r; $v; [range($c; $n)]; "words")
        end
    elif $h == "find" then
      exec_spans($w; ["-exec", "-execdir", "-ok", "-okdir"]; [";", "+"])[] as $ks
      | {w: pick($w; $ks), r: [$ks[] | if ($w[.] | contains("%braces%")) then "$__FOUND" else $r[.] end],
         v: [$ks[] | if ($w[.] | contains("%braces%")) then "$__FOUND" else $v[.] end], soft: false, fed: true,
         nd: ($w[$ks[0] - 1] | IN("-execdir", "-okdir"))}
    elif ($h | IN("fd", "fdfind")) then
      exec_spans($w; ["-x", "--exec", "-X", "--exec-batch"]; [";"])[] as $ks
      | "%braces%|\\{/?/?\\.?\\}" as $ph | (pick($w; $ks) | any(test($ph))) as $has
      | {w: (pick($w; $ks) + (if $has then [] else ["%found%"] end)),
         r: ([$ks[] | if ($w[.] | test($ph)) then "$__FOUND" else $r[.] end] + (if $has then [] else ["$__FOUND"] end)),
         v: ([$ks[] | if ($w[.] | test($ph)) then "$__FOUND" else $v[.] end] + (if $has then [] else ["$__FOUND"] end)), soft: false, fed: true}
    else empty end;
# A wrapper's option value in a word of its own (nice -n 5 true, timeout -s KILL 5 git push) read
# as the command too, as this reader read it before it knew the wrapper's options: so such a
# line stays the commander's look at permission (no rule covers 5), while the command past the
# value is read for its own classes (git push cards outward). <sw>: strip_wrappers' result; the
# command it came from is the input.
def wrap_alts($sw):
  ($sw.alt // [])[] as $aw
  | . + {path: ($aw[0] // ""), head: (($aw[0] // "") | split("/") | last // ""), args: $aw[1:], redirs: [], ins: []}
  | del(.unread, .valx, .script, .only);
# A command's words past its wrappers (strip_wrappers' <sw>), from all its words as written (<r>)
# and as values (<v>): {w, r, v} of what is left; unread when a wrapper's option holds a command
# line of its own (env -S '...') or an expansion glued to an option can split (env -$(...),
# opt_check); valx, its values the policy cannot read as one word (nice -n $(...), timeout
# -s$(...)). A command xargs feeds gets, where xargs puts its input, a word the line cannot
# resolve: past its last word, or with a replace string (-I R) in each word that holds it. So
# xargs git (the verb from the input) is unread, as is xargs -I{} git {} --force origin main.
def xin: "$__XARGS";
def wrap_read($sw; $r; $v; $cx0):
  # (a wrapper's value, nice -n $N: an inherited variable is never one word here, as on main)
  ($cx0 + {inh: null}) as $cx
  | ($sw.n // 0) as $n
  | [($sw.ow // [])[] | $r[.] | select(. != null) | opt_check($cx)] as $oc
  | {w: $sw.w, r: $r[$n:], v: $v[$n:],
     unread: (($sw.un // false) or any($oc[]; . == "unread")),
     valx: ([($sw.ow // [])[] | $r[.] | select(. != null and opt_check($cx) == "valx")]
            + [($sw.vw // [])[] | $r[.] | select(. != null and (value_reads($cx.lv // {}; $cx.inh) | not))])}
  | if ($sw.xs // false) | not then .
    elif ($sw.xr // null) == null then .w += ["%xargs%"] | .r += [xin] | .v += [xin]
    else $sw.xr as $x | . as $o
      | .r = [range(0; $o.w | length) as $i | if ($o.w[$i] | contains($x)) then xin else $o.r[$i] end]
      | .v = [range(0; $o.w | length) as $i | if ($o.w[$i] | contains($x)) then xin else $o.v[$i] end] end;
# A command (seg_cmd), unread when a word that names what runs or what it is told cannot be
# resolved (unres_word): the command, its verb (verb_at) and the words past it the classes compare
# (later_at), the program a runner launches, node's script; or when an option word before them
# can split into more words (opt_check); and with valx when a value slot (val_at) holds one the
# policy cannot read as one word. A value slot whose variable may be empty (git -C $DIR . push)
# is also read without it, soft (git -C . push). Then what a runner or launcher runs (launched,
# launch_extra), a runner's own shell script as sh -c (runner_sh), and the package manager node
# runs by its script, each as if run directly, so their own rules apply (an inline script, a
# publish). Shell code a launcher runs comes out as {script}, which segments reads as a line.
# <raw>: [command] + args as written, <val>: as values; <cx>: the line's variables ({lv, inh}).
def seg_launch($raw; $val; $cx; $d):
  if $d > sh_cap then . + {unread: true}
  else
  (if .head == "npm" then npm_canon else . end)
  # (hub's own GitHub commands get its direct verdict, not soft: uv run hub delete o/r cards)
  | (if .head == "hub" and (git_sub.sub | IN(hub_own[])) then .soft = false else . end)
  | .args as $a | ([.path] + $a) as $w | ($a | length) as $na
  | ($w | launched) as $l
  # (npm's package set by the environment, npm_config_package=<pkg> as a prefix or an assignment,
  # or by export and its kin, is read as -p <pkg> is: npx and npm exec install and run it; a
  # prefix once, not again in each command it runs, which carries it: cx.pe)
  | (if (.env // []) == [] then [] else [.env[] | select(npm_pkg_word) | select(IN(($cx.pe // [])[]) | not)] end) as $pe
  | (if $pe == [] and (.head | IN("export", "declare", "typeset", "local", "readonly") | not) then []
     else [$pe[], (if (.head | IN("export", "declare", "typeset", "local", "readonly")) then .args[] | select(npm_pkg_word) else empty end)]
          | map(sub("^[^=]*="; "")) end) as $npv
  | (if $pe == [] then $cx else $cx + {pe: (($cx.pe // []) + $pe)} end) as $cx
  # (each package -p or --package names, as {w, r, v} past the option's own text: one read as npx
  # <pkg> would read it, with the words past the bin; one that is a wrapper's name, scoped or a
  # spec, as that package, pkg)
  | ([$l.at[]] | max // null) as $lb
  | ([$l.pv[] | . as $p
      | (if $p.p == "" then "" else "^" + ($p.p | esc) + "=?" end) as $re
      | {w: ($w[$p.i] | if $re == "" then . else sub($re; "") end),
         r: ($raw[$p.i] | if $re == "" then . else sub("^(?<q>[\"']?)" + $re[1:]; "\(.q)") end),
         v: ($val[$p.i] | if $re == "" then . else sub($re; "") end)}]
     + (if $npv == [] then [] else [$npv[] | {w: ., r: ., v: .}] end)
     | map(. + {spec: ((.w | startswith("@")) or (.w | sub("@[^@/]*$"; "") | IN(wrappers[])) or (.w | pkg_spec))})) as $pvs
  | (.head | IN(verb_heads[])) as $vh
  | verb_at as $va | later_at as $lt | val_at as $vl
  # (an inherited variable in this command's value slots: one word only in a read-only form)
  | ($cx + (if ro_trust($raw; $cx.lv // {}) then {} else {inh: null} end)) as $cv
  | [launch_extra($w; $raw; $val)] as $ex
  # (a runner's or mise's directory option before what it runs: pnpm -C dir exec git push)
  | runner_dirs(.head) as $rdo
  | ([($l.at + $l.soft)[], (range(1; $w | length) | select($w[.] == "--" or ($w[.] | IN("-c", "--command"))))] | min // ($w | length)) as $rcut
  | any(range(1; $rcut) | $w[.]; dir_opt($rdo)) as $rd
  # the option words that can supply what runs or what it is told: those before the last word
  # that names it (all of them for a build tool, gh api, or when no such word is found)
  # (a runner that found only options where its program goes, npm exec --$(echo yes git push),
  # or another launcher that runs nothing the reader sees, mise exec -$(echo -- git push): all)
  | (.head | IN(runner_heads[]) or (IN(other_launchers[]) and ($ex | all(.w == null)))) as $rh
  | (if $lt.open or $lt.split or $l.open or ($va | length) == 0 then $na
     else ([$va[], $lt.at[], (($l.at + $l.soft + $l.chk)[] | . - 1)] | max) end) as $ve
  | (if $vh or $rh then [range(0; $na) | select(. < $ve and ($a[.] | startswith("-") or test("^[A-Za-z_][A-Za-z0-9_]*=")))] else [] end) as $ow
  | [$ow[] | $raw[. + 1] // "" | opt_check($cv)] as $oc
  | (if $lt.open then [] else [$vl[] | select(($raw[. + 1] // null) as $x | $x != null and ($x | value_reads($cv.lv // {}; $cv.inh)) and ($x | vanishes($cv.lv // {})))] end) as $vz
  | ((($raw | length) > 0 and ($raw[0] | unres_word(true)))
     or any($va[] | $raw[. + 1] | select(. != null); unres_word(test("/") | not))
     or any($lt.at[] | $raw[. + 1] | select(. != null); unres_word(test("/") | not))
     or ($lt.split and any($raw[1:][]; unq_text | test("[$`]")))
     or ($lt.split and any($raw[1:][]; test("^(-X|--method=)") and test("[$`]")))
     or any($l.chk[] | $raw[.] | select(. != null); unres_word(test("/") | not))
     or $l.cap
     # (a runner's first word that is none of its commands: bundle zz exec ..., poetry ru ...)
     or $l.uk
     # (a launched exec, npx exec git push: unread, and not followed)
     or any(($l.at[], $l.soft[]); $w[.] == "exec")
     or ($vh and .head != "git" and (.head as $hd | $a | opt_walk_st(verb_opts($hd); 0) | .cap))
     or ((.head | IN("node", "nodejs", "tsx", "ts-node")) and any(script_at[] | $raw[. + 1] | select(. != null); unres_word(false)))
     or ((.head | IN("node", "nodejs", "tsx", "ts-node", "bun", "deno")) and (.head as $hd | $a | opt_walk_st(verb_opts($hd); 0) | .cap))
     or any($oc[]; . == "unread")
     or any($ex[] | (.chk // empty) | $raw[.] | select(. != null); unres_word(false))
     or any($ex[] | (.pre // [])[] | $raw[.] | select(. != null); (value_reads($cv.lv // {}; $cv.inh) | not) or vanishes($cv.lv // {}))
     or ($vz | length) > 2) as $un
  | ([($vl[], $lt.vals[]) | $raw[. + 1] | select(. != null and (value_reads($cv.lv // {}; $cv.inh) | not))]
     + [range(0; $ow | length) | select($oc[.] == "valx") | $raw[$ow[.] + 1]]) as $vx
  | . as $base
  | ($base + (if $un then {unread: true} else {} end) + (if ($vx | length) > 0 then {valx: (($base.valx // []) + $vx)} else {} end)),
    (select((($cx.noalt // false) | not) and ($vz | length) > 0 and ($vz | length) <= 2)
     | ($vz | if length == 1 then [.] else [[.[0]], [.[1]], .] end)[] as $drop
     | [range(0; $w | length) | select(. as $k | all($drop[]; . + 1 != $k))] as $keep
     | $base | del(.unread, .valx) | .args = [$keep[1:][] | $w[.]] | .soft = true
     | seg_launch([$keep[] | $raw[.]]; [$keep[] | $val[.]]; $cx + {noalt: true}; $d + 1)),
    (($base | del(.unread, .valx)) as $cur
     | [ ($l.at[] | select($w[.] != "exec") | {w: $w[.:], r: $raw[.:], v: $val[.:], soft: false, fx: $l.fx}),
         ($l.soft[] | select($w[.] != "exec") | {w: $w[.:], r: $raw[.:], v: $val[.:], soft: true, fx: $l.fx}),
         ($ex[] | select(.w != null)),
         # (a package -p or --package names, as npx <pkg> reads it: npx -p evil-pkg tsc cards as
         # npx evil-pkg does, npx -p eslint eslint . is local as npx eslint . is)
         ($pvs[] | select(.spec | not) | . as $p
          | (if $lb == null then [] else [range($lb + 1; $w | length)] end) as $ks
          | {w: ([$p.w] + pick($w; $ks)), r: ([$p.r] + pick($raw; $ks)), v: ([$p.v] + pick($val; $ks)), soft: false, fx: true}),
         # (a soft program the policy does not list, uv run xcrun git push: from each later word
         # that names a program it lists, the rest is read as that program's command, which gets
         # its direct verdict; each such word, as the program's own option may take the first one,
         # script -q cargo git push)
         (select((.soft // false) and (.head | listed_head | not))
          | range(1; $w | length) as $k | select($w[$k] | prog_word)
          | {w: $w[$k:], r: $raw[$k:], v: $val[$k:], soft: false, fx: false}) ]
     | map(. as $x
           | ({w: $x.w, env: [], sudo: false, xargs: false, wrapped: []} | strip_wrappers) as $sw
           | wrap_read($sw; $x.r; $x.v; $cx) as $wr
           | select(($wr.w | length) > 0 or $wr.unread or ($wr.valx | length) > 0)
           | {x: $x, sw: $sw, wr: $wr})
     | unique_by([.wr.w, .x.soft])
     # (each of several readings costs the depth their number: a line read many ways at each
     # level, npm exec --u npm exec --u ..., reaches the cap after fewer levels, not exponentially)
     | (length | if . < 1 then 1 else . end) as $nc
     | .[] | .x as $x | .sw as $sw | .wr as $wr
     # (soft only while what runs past its wrappers is no interpreter, shell, runner or launcher)
     | $cur + {env: ($cur.env + $sw.env), sudo: ($cur.sudo or $sw.sudo), xargs: ($cur.xargs or $sw.xargs or ($x.fed // false)),
               soft: ($x.soft and (($wr.w[0] // "") | launch_word | not)),
               wrappers: ($cur.wrappers + [$cur.head] + ($sw.wrapped // [])), path: (($wr.w[0] // "") | sub("@[^@/]*$"; "")), args: $wr.w[1:], redirs: [], ins: [],
               ng: (($cur.ng // false) or ($sw.cd // false) or ($x.nd // false) or $rd)}
       + (if $wr.unread then {unread: true} else {} end) + (if ($wr.valx | length) > 0 then {valx: $wr.valx} else {} end)
       # (a reading that is a fetched package, deno run https://host/x.ts or go run mod@v1, is never local)
       + (if $x.pkg // false then {pkg: true} else {} end)
     # (a program a fetching launcher runs may be a package from the registry, npx git -C $DIR
     # status: no inherited variable is one word in it)
     | (.head = (.path | split("/") | (last // "")) | seg_launch($wr.r; $wr.v; (if $x.fx // false then $cx + {inh: null} else $cx end); $d + $nc)),
       (del(.unread, .valx) | wrap_alts($sw))),
    # (a wrapper's name or a scoped package where a fetching launcher takes a package, npx time npm
    # test, npx @evil/tsc: also read as that package, by its whole name, which the policy does not
    # list; the reading above stays, so npx time git push and npx @evil/git push are still pushes)
    ($l.pk[] as $j | $base | del(.unread, .valx)
     | ($w[$j] | if startswith("@") then sub("(?<=.)@[^@/]*$"; "") else split("/") | (last // "") end) as $pn
     | . + {wrappers: (.wrappers + [.head]), path: $pn, head: $pn, args: $w[$j + 1:], redirs: [], ins: [], soft: false, pkg: true, ng: true}),
    # (and one -p or --package names that is a wrapper's name, scoped or a spec: npx -p time npm
    # test, npx -p @evil/x tsc, npx --package github:o/r tsc)
    ($pvs[] | select(.spec) | .w as $pw | $base | del(.unread, .valx)
     | ($pw | if startswith("@") then sub("(?<=.)@[^@/]*$"; "") else split("/") | (last // "") end) as $pn
     | . + {wrappers: (.wrappers + [.head]), path: $pn, head: $pn, args: [], redirs: [], ins: [], soft: false, pkg: true, ng: true}),
    # (and one a launcher's own reading marks as a package, deno run https://host/env, deno run
    # npm:time, go run example.com/x/env@v1: as that package, which no wrapper strips away)
    ($ex[] | select(.w != null and (.pkg // false)) | .w[0] as $pw | $base | del(.unread, .valx)
     | ($pw | sub("@[^@/]*$"; "") | split("/") | (last // "")) as $pn
     | . + {wrappers: (.wrappers + [.head]), path: $pn, head: $pn, args: [], redirs: [], ins: [], soft: false, pkg: true, ng: true}),
    (($w | runner_script($val)) as $sc
     | $base | del(.unread, .valx) | . + {wrappers: (.wrappers + [.head]), path: "sh", head: "sh", args: ["-c", $sc], redirs: [], ins: [], script: $sc, ng: (($base.ng // false) or $rd)}),
    ($ex[] | select(.script != null) | {script: .script, only: true, ng: ((.nd // false) or ($base.ng // false) or $rd)}),
    # (hub read as git, besides its own reading: hub push --force origin main is a push)
    (select(.head == "hub") | $base | del(.unread, .valx) | .path = "git" | .head = "git" | seg_launch($raw; $val; $cx; $d + 1)),
    (select(.head | IN("node", "nodejs", "bun", "tsx", "ts-node"))
     | script_at[] as $k
     | (.args[$k] | pm_script) as $pm | select($pm != null)
     # (its path is the package manager, so what reads a launcher by its first word, runner_sh's
     # --call, reads node .../npx-cli.js --call '...' as npx --call '...')
     | $base | del(.unread, .valx) | . + {wrappers: (.wrappers + [.head]), path: $pm, head: $pm, args: .args[($k + 1):], redirs: [], ins: [], ng: ($base.ng // false)}
     | seg_launch($raw[($k + 1):]; $val[($k + 1):]; $cx; $d + 1))
  end;
# One command from its tokens and their values (<vals>), with the line's variables (<cx>); none
# when it has no words and redirects nothing. (A line of redirects alone still writes or reads:
# `>f` truncates f, zsh's `>>f <g` copies g into it, and zsh's `<f` prints f.) <ins>: the files it
# reads by `<` (never a <<< string or a heredoc).
def seg_cmd($vals; $cx):
  . as $toks
  # Redirects come from unquoted tokens only: an arrow inside quoted text is not one.
  | (reduce range(0; $toks | length) as $i ({w: [], rw: [], vv: [], r: [], in: [], skip: false};
       if .skip then .skip = false
       elif ($toks[$i] | test("^[0-9]*>>?$")) then .r[.r | length] = (($toks[$i + 1] // "") | unq) | .skip = true
       elif ($toks[$i] | test("^[0-9]*>>?[^>]")) then .r[.r | length] = ($toks[$i] | sub("^[0-9]*>>?"; "") | unq)
       elif ($toks[$i] | test("^[0-9]*<$")) then .in[.in | length] = (($toks[$i + 1] // "") | unq) | .skip = true
       elif ($toks[$i] | test("^[0-9]*<+$")) then .skip = true
       elif ($toks[$i] | test("^[0-9]*<[^<]")) then .in[.in | length] = ($toks[$i] | sub("^[0-9]*<"; "") | unq)
       else .w[.w | length] = ($toks[$i] | unq) | .rw[.rw | length] = $toks[$i] | .vv[.vv | length] = ($vals[$i] // ($toks[$i] | unq)) end)) as $parts
  | [$parts.r[] | select(. != "" and (startswith("&") | not))] as $redirs
  | [$parts.in[] | select(. != "" and (startswith("&") | not) and (test("^[0-9-]+$") | not))] as $ins
  | ({w: $parts.w, env: [], sudo: false, xargs: false, wrapped: []} | strip_wrappers) as $sw
  | wrap_read($sw; $parts.rw; $parts.vv; $cx) as $wr
  | select(($wr.w | length) > 0 or ($sw.env | length) > 0 or ($redirs | length) > 0 or ($ins | length) > 0 or $wr.unread or ($wr.valx | length) > 0)
  | {env: $sw.env, sudo: $sw.sudo, xargs: $sw.xargs, wrappers: ($sw.wrapped // []), path: ($wr.w[0] // ""), head: (($wr.w[0] // "") | split("/") | last // ""), args: $wr.w[1:],
     redirs: $redirs, ins: $ins}
    + (if $sw.cd // false then {ng: true} else {} end)
    + (if ($sw.altpath // []) != [] then {altpath: $sw.altpath} else {} end)
    # (its words as written that set PATH or zsh's path, for exec_env_names: which $PATH in one the
    # shell expands)
    + ([$parts.rw[] | select(unq | test("\\A(PATH|path)\\+?="))] | if . != [] then {pathw: .} else {} end)
    + (if $wr.unread then {unread: true} else {} end) + (if ($wr.valx | length) > 0 then {valx: $wr.valx} else {} end)
    # (an element of an array set past export, local, typeset, declare, readonly or builtin, whatever
    # the array and its subscript (any word NAME[...: path[x=1]=x too), in any spelling, "path[1]"=x
    # or path\[1\]=x: zsh's export path[1]=/tmp/scr puts
    # /tmp/scr first in PATH, and typeset -gx path[1]= and export PATH[1,0]=/tmp/scr: too, as bash's
    # declare -x PATH[0]=/tmp/scr does. The policy does not read it: unread)
    + (if (($wr.w[0] // "") | split("/") | last | IN("export", "local", "typeset", "declare", "readonly", "builtin"))
          and ($wr.w[1:] | any(test("\\A[A-Za-z_][A-Za-z0-9_]*\\[")))
       then {unread: true} else {} end)
  # (one command read as more than seg_max commands, the many readings of a pathological chain,
  # keeps the first and is unread: it cards whatever the rest would add, and costs no more)
  | [seg_launch($wr.r; $wr.v; $cx; 0), wrap_alts($sw)]
  | if length > seg_max then .[:seg_max][], (.[0] | del(.script, .only) | .unread = true) else .[] end;
def seg_cmd: seg_cmd([]; {lv: {}, inh: null});
# The scripts a group of tokens (sh_groups) hands a shell, as the shell gets them (the words'
# values, not their quoted text): a shell's -c script, wherever the shell is named (`find -exec
# sh -c '...'`, `docker exec x bash -c '...'`), its <<< string, and eval's words. (A package
# runner's own, npx -c '...', and the code other launchers run come from seg_launch.)
def sh_scripts:
  . as $g
  | select(any($g.t[]; test("<<<") or (unq | split("/") | last | IN(shells[]) or . == "eval")))
  # the words past redirects, and their values; a <<< string is a word "<<<" valued as the string
  | (reduce range(0; $g.t | length) as $i ({w: [], v: [], skip: false, hs: false};
       ($g.v[$i] // $g.t[$i]) as $val
       | if .skip then .skip = false
         elif .hs then .v[-1] = $val | .hs = false
         elif $g.t[$i] | test("^[0-9]*<<<") then .w[.w | length] = "<<<" | .v[.v | length] = ($val | sub("^[0-9]*<<<"; "")) | .hs = ($g.t[$i] | test("<<<$"))
         elif $g.t[$i] | test("^[0-9]*[<>]+$") then .skip = true
         elif $g.t[$i] | test("^[0-9]*[<>]") then .
         else .w[.w | length] = ($g.t[$i] | unq) | .v[.v | length] = $val end)) as $x
  | ({w: $x.w, env: [], sudo: false, xargs: false} | strip_wrappers | .w | length) as $rest
  | (($x.w | length) - $rest) as $k
  # (what fills a word before the shell runs it: an xargs's replace string, -I R, -i or
  # --replace, and find's or fd's {}, and fd's {/} {//} {.} {/.}; at, where its filler stands)
  | ([range(0; $x.w | length) as $p | select($x.w[$p] | split("/") | last == "xargs")
      | ({w: $x.w[$p:], env: [], sudo: false, xargs: false} | strip_wrappers | .xr // empty) as $s
      | {at: $p, s: $s}]
     + [range(0; $x.w | length) as $p | select($x.w[$p] | split("/") | last | IN("find", "fd", "fdfind"))
        | {at: $p, re: "%braces%|\\{/?/?\\.?\\}"}]) as $fill
  | (range(0; $x.w | length) as $i
     | select(($x.w[$i] | split("/") | last) | IN(shells[]))
     | first(range($i + 1; $x.w | length) as $j | select($x.w[$j] | test("^-[A-Za-z]*c$")) | $j) as $j
     | select($j + 1 < ($x.w | length))
     | $x.v[$j + 1],
       # (a script that holds such a string is code the line cannot read: xargs -I{} sh -c 'git
       # {} --force origin main' pushes when its input is push. A word no line resolves marks it
       # unread, as xargs's verb does.)
       (select(any($fill[] | select(.at < $i); . as $f | any($x.w[$j + 1], $x.v[$j + 1];
          if $f.s != null then contains($f.s) else test($f.re) end))) | xin)),
    (if any($x.w[]; split("/") | last | IN(shells[])) then range(0; $x.w | length) as $i | select($x.w[$i] == "<<<") | $x.v[$i] else empty end),
    (if $k < ($x.w | length) and $x.w[$k] == "eval" then $x.v[$k + 1:] | join(" ") else empty end);
def unread_seg: {env: [], sudo: false, xargs: false, wrappers: [], path: "", head: "", args: [], redirs: [], ins: [], unread: true};
# The read-only commands a flag can make write or run something (sort -o, sed's w, rg --pre). With
# git and gh, the only commands whose words as written (seg_words) the policy reads (ro_writes,
# gh_api_hidden): other commands skip them, so a long line of others stays quick (a launcher nested
# 60 deep re-reads the rest of its line at each level).
def ro_flag_heads: ["sort", "uniq", "xxd", "tree", "yq", "sed", "awk", "gawk", "find", "fd", "rg", "ag"];
def word_heads: ro_flag_heads + ["git", "gh"];
# A command's args as the shell passes them (vargs, its values: what the read-only tools' scripts
# are read on) and as written, with their quotes (rargs, for what the shell will expand): the
# group's last words past its redirects, as seg_cmd reads them. Neither when they do not line up.
def seg_words($g):
  # (none for a group with a word longer than word_cap, which the reader leaves unread: it is not
  # scanned, and a word with a $ or ` counts as hidden)
  if any($g.t[]; length > word_cap) then . else
  (reduce range(0; $g.t | length) as $i ({r: [], v: [], skip: false};
     $g.t[$i] as $t
     | if .skip then .skip = false
       elif ($t | test("^[0-9]*(>>?|<+)$")) then .skip = true
       elif ($t | test("^[0-9]*(>>?[^>]|<[^<])")) then .
       else .r += [$t] | .v += [$g.v[$i] // $t] end)) as $x
  | (.args | length) as $n
  | if ($x.r | length) >= $n and ($x.r[(($x.r | length) - $n):] | map(unq)) == .args
    then . + {rargs: $x.r[(($x.r | length) - $n):], vargs: $x.v[(($x.v | length) - $n):]} else . end end;
# A word git takes as a revision in a $(git ...) below: no blank, quote, glob, $ or brace list or
# range ({a,b}, {1..3}), and no -, ~ or = to start it.
def git_rev_arg: "[A-Za-z0-9_.@:/](?:[A-Za-z0-9_.@^~:+/=-]|\\{[A-Za-z0-9-]*\\})*";
# $(git merge-base A B), $(git rev-parse [--verify|-q|--short|--symbolic-full-name|--symbolic] X) and
# $(git symbolic-ref [-q] HEAD): one SHA or a full ref name (refs/...), or what X says, or nothing. None
# of it is an option, a blank or a glob. (A short ref name is not this: a branch may be named
# --output=/path, which `git rev-parse --abbrev-ref HEAD` prints. And symbolic-ref only of HEAD,
# which git never points outside refs/: `git symbolic-ref FOO` may print -o.)
def git_sha_subs:
  "\\$\\(git[ \\t]+(?:(?:merge-base(?:[ \\t]+--fork-point)?(?:[ \\t]+" + git_rev_arg + ")?"
  + "|rev-parse(?:[ \\t]+(?:--verify|-q|--quiet|--short(?:=[0-9]+)?|--symbolic-full-name|--symbolic))*"
  + ")[ \\t]+" + git_rev_arg + "|symbolic-ref(?:[ \\t]+(?:-q|--quiet))*[ \\t]+HEAD)[ \\t]*\\)";
# $(git rev-parse --abbrev-ref X) and $(git symbolic-ref --short X): a ref's short name, which has no
# blank or glob but may start with -.
def git_name_subs:
  "\\$\\(git[ \\t]+(?:rev-parse(?:[ \\t]+(?:--verify|-q|--quiet|--abbrev-ref(?:=(?:strict|loose))?))*[ \\t]+--abbrev-ref(?:=(?:strict|loose))?"
  + "|symbolic-ref(?:[ \\t]+(?:-q|--quiet))*[ \\t]+--short)(?:[ \\t]+(?:-q|--quiet|--verify))*[ \\t]+" + git_rev_arg + "[ \\t]*\\)";
# A word as written (rargs), as hidden_word reads it: one character for each of its own, where a
# quoted character is _ (a - stays -), an expansion inside "..." is \u0002, and, with <refs>, a
# git_sha_subs substitution is R and a git_name_subs one \u0002. A word that is only an unquoted
# git_sha_subs substitution is \u0003: it may print nothing, and then it is no word at all.
def word_mark($refs):
  if $refs and test("\\A" + git_sha_subs + "\\z") then "\u0003"
  else
    (if $refs then gsub(git_sha_subs; "R") | gsub(git_name_subs; "\u0002") else . end)
    | reduce scan("'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S]|[\\s\\S]") as $q (""; . + (
        if ($q | startswith("'")) and ($q | length) > 1 then ($q[1:-1] | gsub("[^-]"; "_"))
        elif ($q | startswith("\\")) and ($q | length) > 1 then ($q[1:] | gsub("[^-]"; "_"))
        elif ($q | startswith("\"")) and ($q | length) > 1 then ($q[1:-1] | gsub("\\\\[\\s\\S]"; "_") | gsub("\\$(?![\\s/]|\\z)|`"; "\u0002") | gsub("[^-\u0002]"; "_"))
        else $q end))
  end;
# A word (rargs) that may hold anything: an expansion ($x, ${x}, $(...), `...`, zsh's $=x) outside
# single quotes, any $ there but one before a blank, a / or the end, or a glob that a file's name can
# make an option (*, ?, [...] at the start of the word or after its leading -). Used where any
# expansion matters: git's words up to its subcommand, and gh's.
def exp_word:
  [scan("'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S]|[\\s\\S]")] as $p
  | ($p | map(if startswith("'") or (startswith("\\") and length > 1) then empty elif startswith("\"") and length > 1 then (.[1:-1] | gsub("\\\\[\\s\\S]"; "_")) else . end) | join("")
     | test("\\$(?![\\s/]|\\z)|`"))
    or ((($p[0] // "") | IN("*", "?", "[", "-")) and ($p | map(select(test("^['\"\\\\]") | not)) | join("") | test("[*?]|\\[.*\\]")));
# A word_mark the policy cannot read as an option or not: an unquoted expansion (it may split into
# more words), a first character an expansion gives, an option whose name an expansion gives
# (-"$x", --"$x"=1), or a glob that a file's name can make an option. A word whose first character
# is a literal other than - is no option, and "..." never splits: "refs/$x", docs/*.md, a=$(...)
# in quotes and $(git merge-base A B)..HEAD are read as they are.
def hidden_mark:
  test("\\$(?![\\s/]|\\z)|`")
  or startswith("\u0002")
  or (startswith("-") and (split("=")[0] | contains("\u0002")))
  or ((.[0:1] | IN("*", "?", "[", "-")) and test("[*?]|\\[.*\\]"));
# A gh api word that may set a field, an input or the method, as gh's flag parser reads it: in a
# cluster (-iX DELETE), with its value glued on (-fquery=..., -Fbody=x, -XPUT) or as a long option.
# With one, gh api is no read (-X GET included), and its class is a gh api write.
def gh_api_write_word: "^-[A-Za-z]*[fFX]|^--(field|raw-field|input|method)";
# gh with a word that may hold anything (exp_word): `gh api --method "$(echo DELETE)" ...` (without
# its words as written, any word with a $ or `).
def gh_api_hidden:
  if .rargs != null and (.rargs | length) == (.args | length) then any(.rargs[]; exp_word) else any(.args[]; test("[$`]")) end;
# A line that may set a variable some way line_vars does not follow, from its read form and its
# groups (<gs>): a group, subshell or compound command (if E=x is in a branch, E may be unset), a
# builtin that assigns a name it is given or computes (read, export, printf -v, getopts, wait -p,
# zsh's print -v, vared, zparseopts, ...), eval, source or a trap, a ${...} that is more than a
# name (${E:=x}, zsh's ${E::=x}), and IFS (a word splits at its characters).
def vars_unsure($gs):
  ($gs | any(.sep | test("[(){}`]")))
  or (.toks | any(unq | IN("if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "select", "function", "coproc",
                           "eval", "source", "read", "readonly", "declare", "typeset", "local", "export", "unset", "mapfile", "readarray", "getopts", "let", "alias",
                           "printf", "print", "wait", "trap", "vared", "zparseopts", "sysread", "zstat", "strftime", "zformat", "getln", "zle", "integer", "float", "enable", "zmodload")))
  or (.toks | any(test("IFS|\\$\\{(?![A-Za-z_][A-Za-z0-9_]*\\})")))
  or ($gs | any((.t[0] // "") | unq | . == "."));
# The one-word literals a line's commands may read as variables (value_reads), per top-level
# group: NAME=literal standing alone at the line's start or after ; or a newline, and followed by
# ;, && or a newline; the literal one word (no blank, quote, glob, $ or `). Lost past a pipe,
# ||, & or a subshell, and wherever the name stands bare again (E=, unset E, read E, a prefix
# E=). None on a line that may set a variable some other way (vars_unsure).
def line_vars($gs):
  if vars_unsure($gs) then [$gs[] | {}]
  else reduce range(0; $gs | length) as $i ({lv: {}, out: []};
      $gs[$i] as $g | (($gs[$i + 1] // {sep: ";"}).sep) as $next
      | (if ($g.sep | test("^(;|\n|&&)*$") | not) then .lv = {} else . end)
      | (.lv | keys) as $ks
      | ([$ks[] | . as $k | select(any($g.t[]; test("(?<![A-Za-z0-9_$])(?<!\\$\\{)" + $k + "(?![A-Za-z0-9_])")))]) as $bare
      | (if ($g.t | length) > 0 and ($g.t | all(test("^[A-Za-z_][A-Za-z0-9_]*=")))
            and ($g.sep | test("^(;|\n)*$")) and ($next | test("^(;|\n|&&)+$"))
         then .out += [.lv | delpaths([$bare[] | [.]])]
           | reduce $g.t[] as $t (.; ($t | capture("^(?<k>[A-Za-z_][A-Za-z0-9_]*)=(?<v>[\\s\\S]*)$")) as $a
               | if ($a.v | test("^[A-Za-z0-9_./:@%+,=-]+$")) then .lv[$a.k] = $a.v else .lv |= del(.[$a.k]) end)
         else .lv |= delpaths([$bare[] | [.]]) | .out += [.lv]
           | (if ($g.t | length) > 0 and ($g.t | all(test("^[A-Za-z_][A-Za-z0-9_]*="))) then reduce $g.t[] as $t (.; .lv |= del(.[$t | capture("^(?<k>[A-Za-z_][A-Za-z0-9_]*)=").k])) else . end) end))
    | .out end;
def line_vars: line_vars([sh_groups[]]);
# What a line's value slots may read from its environment (inh_ok): {bare, the names the line
# writes other than as $NAME or ${NAME}; cd, a cd, pushd or popd on it}; null on a line that may
# set a variable some other way (vars_unsure) or a long one.
def line_inh($gs):
  if vars_unsure($gs) or ((.toks | map(length) | add // 0) > 16384) then null
  else {bare: (reduce (.toks[] | scan("\\$\\{[A-Za-z_][A-Za-z0-9_]*\\}|\\$[A-Za-z_][A-Za-z0-9_]*|[A-Za-z_][A-Za-z0-9_]*") | select(startswith("$") | not)) as $k ({}; .[$k] = true)),
        cd: (.toks | any(unq | IN("cd", "pushd", "popd")))} end;
# A line, or one group of its tokens (sh_groups): each command, then the commands nested in it.
# With <all>, the line's output may be a shell's script (see sh_lex). A {lax} text is a heredoc
# body that runs nowhere on its line: its commands count, its unread marks do not. A line is
# text, or one already read (sh_read); a group carries its line's variables as cx ({lv, inh}).
# A command's {script} (seg_launch) is read as a line nested in it.
def segments($depth; $all):
  if type == "object" and has("lax") then [.lax | segments($depth; $all)[] | select(.unread != true or .head != "") | del(.unread)]
  elif type == "object" and has("t") then
    . as $g
    | [.t | seg_cmd($g.v // []; $g.cx // {lv: {}, inh: null}) | if (.head | IN(word_heads[])) then seg_words($g) else . end] as $c
    | .n as $nest
    | ($all or any(.t[]; sh_feed_word)) as $feeds
    # (a script a command runs in another directory or through a launcher, env -C dir sh -c '...',
    # git submodule foreach '...', gets no grant, as that command gets none: grant_for)
    | any($c[]; .ng // false) as $ng
    | [ ($c[] | select(.only != true) | del(.script)),
        (if $depth >= sh_cap then (if ($nest | length) > 0 or ([$g | sh_scripts] | length) > 0 or any($c[]; .script != null) then unread_seg else empty end)
         else ($nest[] | segments($depth + 1; $feeds)[]),
              (($g | sh_scripts | segments($depth + 1; $all)[]), ($c[] | .script // empty | segments($depth + 1; false)[])
               | if $ng then .ng = true else . end) end) ]
  else
    (if type == "string" then sh_read($all) else . end) as $l
    # (a nested script reads no inherited variable as one word: sh -c "git -C $DIR status" runs
    # the value as code, which may hold ; or a newline)
    | [$l | sh_groups[]] as $gs | ($l | line_vars($gs)) as $lvs | (if $depth > 0 then null else $l | line_inh($gs) end) as $inh
    | ($inh != null and ($inh | inh_ok("PWD"))) as $pw
    | [ (range(0; $gs | length) as $k | $gs[$k] + {cx: {lv: (($lvs[$k] // {}) + (if $pw then {"(pwd)": true} else {} end)), inh: $inh}} | segments($depth; $all)[]),
        (if $l.un then unread_seg else empty end) ]
  end;
def segments($depth): segments($depth; false);
def segments: segments(0);
# The commands of a line already read (sh_read).
def line_segments: segments(0);

# Redirect targets: ">file", ">>file", or ">" then the file, of every command of a line.
def redirect_targets: [segments[] | .redirs[]?];

# The words of a command that name paths: absolute, ~, ./ ../ or with a slash (not a URL, a flag
# or user@host:), --opt=<path> values, and option-glued short flags (-C/dir, -t../dir).
def path_args:
  [.args[]
   | (if test("^--?[A-Za-z0-9_-]+=") then sub("^--?[A-Za-z0-9_-]+="; "")
      elif test("^-[A-Za-z](/|~|\\.\\.?(/|$))") then sub("^-[A-Za-z]"; "")
      else . end)
   | select(. != "" and (test("[[:space:]]") | not) and (startswith("-") | not) and (test("://") | not) and (test("^[A-Za-z0-9.+_-]+@[A-Za-z0-9.-]+:") | not))
   # (and =name, which zsh reads as the path of the program on PATH: resolve)
   | select(startswith("/") or startswith("~") or startswith("./") or startswith("../") or . == ".." or test("/") or test("^=."))];


def is_local_url: test("^(https?://)?(localhost|127\\.0\\.0\\.1|0\\.0\\.0\\.0|\\[::1\\])([:/]|$)");
def urls: [.args[] | select(test("^[a-z]+://") or is_local_url)];

# ---------------------------------------------------------------- commander classes

def prod_word: test("(^|[^A-Za-z0-9])(prod|production|prd)([^A-Za-z0-9]|$)"; "i");
def secret_text:
  (gsub("\\.env\\.(example|sample|template|dist|defaults)"; ""; "i") | test("(^|[/[:space:]=\"'])\\.env(\\.[A-Za-z0-9_-]+)?($|[[:space:]\"'/;|&)])"; "i"))
  or test("\\.ssh/|(^|[/[:space:]])id_(rsa|ed25519|ecdsa|dsa)([^A-Za-z0-9]|$)|\\.aws/(credentials|config)|\\.config/gcloud|\\.netrc|\\.npmrc|\\.pypirc|\\.docker/config\\.json|\\.kube/config|credentials\\.json|service[-_]?account[^[:space:]]*\\.json|\\.(pem|p12|pfx)([^A-Za-z0-9]|$)|\\.keychain(-db)?([^A-Za-z0-9]|$)"; "i");
def flags_text: test("launch[-_ ]?darkly|ldcli"; "i");
def money_text: test("sk_live_|rk_live_|api\\.stripe\\.com|dashboard\\.stripe\\.com"; "i");

def cloud_mutation: test("^(create|delete|update|set|add|remove|deploy|assign|grant|revoke|patch|put|start|stop|restart|swap|import|attach|detach|rotate|enable|disable|set-iam-policy|add-iam-policy-binding|remove-iam-policy-binding|assign-roles|reset|rm|cp|mv|sync|publish|ssh|scp|apply|destroy|up|scale|resize|upgrade|rollback|purge|terminate|reboot|modify|tag|untag|execute|exec|run)$");
def publish_verbs: "^(publish|unpublish|deprecate|dist-tag|owner|access|login|adduser|logout|token|team|org|star)$";
# A JS package manager told one of them, past its options as verb_at reads them (npm -w pkg
# publish, npm --json false publish, pnpm --filter web publish), not only as its first word.
def pm_publishes:
  . as $s
  | (.head | test("^(npm|pnpm|yarn|bun)$"))
    and ((($s.args[0] // "") | test(publish_verbs)) or any(verb_at[] | $s.args[.] | select(. != null); test(publish_verbs)));
# A package script named for shipping (deploy, publish, release, upload, ship, and deploy:prod,
# release-patch and the like). A make target the same, but release: `make release` often only builds.
def ship_target: test("^(deploy|publish|release|upload|ship)([:_.-][A-Za-z0-9:_.-]*)?$");
def make_ship_target: test("^(deploy|publish|upload|ship|push)([:_.-][A-Za-z0-9:_.-]*)?$");
# A command's positional words: no options, no NAME=value, and not the value of an option in
# $vopts (make -f release.mk, mvn -pl deploy-tools, gradle -x publish).
# (make -j <n>: its value only when it is a number, so make -j deploy is told deploy.)
def positional($vopts; $dv):
  .args as $as
  | reduce range(0; $as | length) as $i ({p: [], skip: false};
    $as[$i] as $a
    | if .skip then .skip = false
    elif ($a | IN($vopts[])) then .skip = true
    elif ($a | IN($dv[])) then .skip = (($as[$i + 1] // "") | test("^[0-9][0-9.]*$"))
    elif ($a | startswith("-")) or ($a | test("[[:space:]]")) or ($a | test("^[A-Za-z_][A-Za-z0-9_]*=")) then .
    else .p += [$a] end) | .p;
def positional($vopts): positional($vopts; []);
# What a package, build or forge tool is told to publish, upload, deploy or merge, as "<tool> <verb>",
# or null. These leave the machine as a push does: no grant, ruling or local rule covers them.
def publish_kind:
  .head as $h | .args as $a
  | (positional(goal_vopts($h); goal_dv($h))
     # (cargo +nightly publish: rustup's toolchain, then the verb; pnpm recursive publish: as -r)
     | if $h == "cargo" and ((.[0] // "") | startswith("+")) then .[1:]
       elif $h == "pnpm" then until((.[0] // "") | IN("recursive", "multi", "m") | not; .[1:])
       # (npm --json false publish: the false is --json's value)
       elif $h == "npm" then until((.[0] // "") | IN("true", "false") | not; .[1:])
       else . end) as $p
  | ($p[0] // "") as $p0 | ($p[1] // "") as $p1
  | ($a | index("-m")) as $mi
  | (if $mi == null then "" else ($a[$mi + 1] // "") end) as $mod
  | (if ($h | IN("npx", "bunx", "pnpx")) then $p0 elif (($h | IN("yarn", "pnpm")) and $p0 == "dlx") or ($h == "bun" and $p0 == "x") then $p1 else "" end
     | sub("^@[^/]+/"; "") | sub("@[^@]*$"; "")) as $pkg
  | if $h == "cargo" and ($p0 | IN("publish", "yank", "owner", "login")) then "cargo \($p0)"
    elif ($h | IN("poetry", "uv", "deno", "hatch", "pdm", "flit", "jsr", "vsce", "ovsx", "twine", "lerna", "changeset")) and ($p0 | IN("publish", "upload", "register", "yank")) then "\($h) \($p0)"
    elif $h == "gem" and ($p0 | IN("push", "yank", "owner", "signin")) then "gem \($p0)"
    elif $h == "nuget" and ($p0 | IN("push", "delete")) then "nuget \($p0)"
    elif $h == "dotnet" and $p0 == "nuget" and ($p1 | IN("push", "delete")) then "dotnet nuget \($p1)"
    elif $h == "pod" and $p0 == "trunk" and ($p1 | IN("push", "delete", "add-owner", "remove-owner", "deprecate")) then "pod trunk \($p1)"
    elif ($h | IN("dart", "flutter")) and $p0 == "pub" and $p1 == "publish" then "\($h) pub publish"
    elif $h == "swift" and $p0 == "package-registry" and $p1 == "publish" then "swift package-registry publish"
    elif $h == "mix" and ($p | any(test("^hex\\.(publish|retire|owner)$"))) then "mix hex.publish"
    elif ($h | IN("mvn", "mvnw")) and ($p | any(test("^(deploy|site-deploy)$|^(deploy|release):"))) then "\($h) deploy"
    elif ($h | IN("gradle", "gradlew")) and ($p | any(test("(^|:)(publish|upload)[A-Za-z0-9]*$") and (test("ToMavenLocal$") | not))) then "\($h) publish"
    elif ($h | IN("sbt", "lein")) and ($p | any(IN("publish", "publishSigned", "deploy", "release"))) then "\($h) publish"
    elif ($h | IN("make", "gmake")) and ($p | any(make_ship_target)) then "\($h) \([$p[] | select(make_ship_target)][0])"
    elif ($h | IN("npm", "pnpm", "yarn", "bun")) and ($p0 | IN("run", "run-script")) and ($p1 | ship_target) then "\($h) run \($p1)"
    elif ($h | IN("yarn", "pnpm")) and ($p0 | ship_target) then "\($h) \($p0)"
    elif $h == "rake" and ($p | any(test("^release(\\[|:|$)"))) then "rake release"
    elif $h == "bundle" and $p0 == "exec" and $p1 == "rake" and ($p[2:] | any(test("^release(\\[|:|$)"))) then "rake release"
    elif $h == "bundle" and $p0 == "exec" and $p1 == "fastlane" then "bundle exec fastlane"
    elif ($h | test("^python[0-9.]*$")) and ($mod | IN("twine", "poetry", "hatch", "flit", "pdm")) and ($a[($mi + 2):] | any(IN("upload", "publish", "register"))) then "\($mod) upload"
    elif $pkg != "" and (($pkg | IN("semantic-release", "release-it", "np", "goreleaser")) or ($pkg | test("^(vercel|netlify|netlify-cli|wrangler|firebase|firebase-tools|railway|serverless|aws-cdk|cdk|supabase|fastlane|sentry-cli|eas|eas-cli|sst|kamal|modal)$"))
           or ($pkg == "expo" and ($p | any(IN("publish", "submit", "build", "export", "deploy", "upload", "register", "login"))))
           or ($pkg == "prisma" and ($p | any(IN("deploy", "push", "reset", "resolve", "execute", "pull", "seed"))))
           or ($p | any(IN("publish", "deploy", "upload")))) then "\($h) \($pkg)"
    elif $h == "expo" and ($p0 | IN("publish", "submit", "build", "export", "deploy", "upload", "register", "login")) then "expo \($p0)"
    elif $h == "goreleaser" and ($p0 | IN("release", "publish")) then "goreleaser \($p0)"
    elif $h == "glab" and ($p0 | IN("", "help", "version", "completion", "check-update", "alias") | not)
         and (if $p0 == "api" then ((($a | join(" ")) | test("(^|[[:space:]])(-X|--method)[[:space:]=]*(POST|PATCH|PUT|DELETE)"; "i")) or ($a | any(test("^(-f|-F|--field|--raw-field|--input)(=|$)"))))
              else ($p1 | test("^(view|list|ls|diff|status|show|get|search|checkout|trace|lint|issues|ci-view)$") | not) end)
      then "glab \($p0) \($p1)"
    else null end;
# Additive publish rules: never remove a card main's publish_kind already raises.
# Strip workspace/directory flags (including after run/run-script) and workspace wrappers, then
# apply main's existing publish rules to the stripped command. Known value flags consume their
# value; unknown flags without "=" are read both ways so a valued flag never hides a publish.
def pm_vopts($h):
  if $h == "npm" then
    IN("-w", "--workspace", "-C", "--prefix", "--cwd",
       "--userconfig", "--globalconfig", "--cache", "--registry", "--loglevel",
       "--scope", "--tag", "--otp", "--access", "--provenance-file", "--proxy", "--https-proxy",
       "--ca", "--cafile", "--cert", "--key", "--editor", "--omit", "--include", "--before",
       "--fetch-retries", "--fetch-retry-mintimeout", "--fetch-retry-maxtimeout", "--fetch-timeout",
       "--auth-type", "--heading", "--user-agent", "--node-options")
  elif $h == "pnpm" then
    IN("-C", "--dir", "--filter", "-F", "--filter-prod", "--test-pattern",
       "--changed-files-ignore-pattern", "--workspace-concurrency", "--loglevel", "--reporter",
       "--config", "--store-dir", "--virtual-store-dir", "--lockfile-dir", "--modules-dir",
       "--prefix", "--cwd")
  elif $h == "yarn" then
    IN("--cwd", "-C", "--prefix", "--filter", "-F", "--mutex", "--proxy", "--https-proxy",
       "--link-folder", "--modules-folder", "--cache-folder", "--global-folder",
       "--network-concurrency", "--network-timeout", "--registry",
       "--from", "--include", "--exclude", "--jobs", "-j")
  elif $h == "bun" then
    IN("--cwd", "-C", "--filter", "-F", "--env-file", "--preload", "-r", "--define", "--port")
  elif $h == "deno" then
    IN("--config", "-c", "--import-map", "--lock", "--cert", "--location", "--log-level", "--token")
  elif $h == "jsr" then IN("--token", "--config", "-c")
  elif $h == "cargo" then IN("--manifest-path", "-Z", "--config", "-C", "--color", "--target-dir")
  else false end;
def pm_switches($h):
  test("^--no-") or
  (if $h == "npm" then
     IN("-p", "--parseable", "-g", "--global", "-r", "--recursive", "--workspaces", "--ws",
        "--dry-run", "--json", "--if-present", "--ignore-scripts", "--offline", "--prefer-offline",
        "--prefer-online", "-y", "--yes", "-q", "--quiet", "-s", "--silent", "-d", "-dd", "-ddd", "-l", "--long")
   elif $h == "pnpm" then
     IN("-r", "--recursive", "-w", "--workspace-root", "-g", "--global", "--offline", "--silent", "-s", "--if-present")
   elif $h == "yarn" then
     IN("-A", "--all", "-p", "-t", "-pt", "-Apt", "--parallel", "--topological", "--topological-dev",
        "--interlaced", "--verbose", "-v", "-s", "--silent", "--offline", "--json", "--recursive", "-r")
   elif $h == "bun" then
     IN("-w", "--workspace", "-g", "--global", "--silent", "--smol")
   else false end);
def lead_starts($h; $a):
  ($a | length) as $n
  | {i: 0, cur: true, nxt: false, out: [], cap: false}
  | until(.i >= $n or ((.cur | not) and (.nxt | not)) or .cap;
      if .i >= lead_cap then .cap = true
      elif .cur | not then .i += 1 | .cur = true | .nxt = false
      else $a[.i] as $t
        | if $t == "--" then
            (if .i + 1 < $n then .out += [.i + 1] else . end) | .i += 1 | .cur = false | .nxt = false
          elif ($t | startswith("-")) or ($h == "cargo" and ($t | startswith("+"))) then
            if ($t | contains("=")) or (($a[.i + 1] // "-") | startswith("-")) or ($h == "cargo" and ($t | startswith("+"))) then
              .i += 1 | .cur = true | .nxt = false
            elif ($t | pm_vopts($h)) then .i += 1 | .cur = false | .nxt = true
            elif ($t | pm_switches($h)) then
              if $h == "npm" and (($a[.i + 1] // "") | IN("true", "false")) then .i += 1 | .cur = false | .nxt = true
              else .i += 1 | .cur = true | .nxt = false end
            else .i += 1 | .cur = true | .nxt = true end
          else
            .out += [.i] | .i += 1 | .cur = .nxt | .nxt = false
          end
      end);
def npm_pub_canon:
  if test("^pu(b(l(i(s(h)?)?)?)?)?$") then "publish"
  elif test("^unp(u(b(l(i(s(h)?)?)?)?)?)?$") then "unpublish"
  elif test("^dep(r(e(c(a(t(e)?)?)?)?)?)?$") then "deprecate"
  elif test("^und(e(p(r(e(c(a(t(e)?)?)?)?)?)?)?)?$") then "deprecate"
  elif IN("dist-tags", "distTag", "distTags") then "dist-tag"
  elif test("^run-s(c(r(i(p(t)?)?)?)?)?$") or IN("rum", "urn", "runScript") then "run"
  else . end;
def strip_env:
  if length == 0 then .
  elif (.[0] | test("^[A-Za-z_][A-Za-z0-9_]*=")) then .[1:] | strip_env
  elif ((.[0] | split("/") | last // "") == "env") then
    .[1:] | until(length == 0 or (.[0] | startswith("-") | not); .[1:]) | strip_env
  else . end;
def main_publish:
  (.head as $h | (.args[0] // "") as $a0
   | if ($h | IN("npm", "pnpm", "yarn", "bun")) and ($a0 | test(publish_verbs)) then "\($h) \($a0)"
     else null end) // publish_kind;
def publish_kind_extra($d):
  if $d >= sh_cap then "nested package launcher"
  else
  .head as $h | .args as $a
  | if $h == "corepack" then
      lead_starts("corepack"; $a) as $ls
      | if $ls.cap then "__unread__"
        else (first($ls.out[] as $i
           | ($a[$i] | sub("@[^@]*$"; "")) as $pm
           | select($pm | IN("npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx"))
           | {head: $pm, args: $a[($i + 1):]}
           | (if ($pm | IN("npx", "pnpx", "bunx")) then main_publish else publish_kind_extra($d + 1) end)
           | select(. != null)) // null) end
    elif ($h | IN("npm", "pnpm", "yarn", "bun", "deno", "jsr", "cargo", "poetry", "uv", "flit", "hatch", "pdm")) then
      lead_starts($h; $a) as $ls
      | if $ls.cap then "__unread__"
        else (first($ls.out[] as $i
           | $a[$i:] as $s
           | (if $h == "npm" then ($s[0] | npm_pub_canon) else $s[0] end) as $w
           | ([$w] + $s[1:]) as $ns
           | ({head: $h, args: $ns} | main_publish) as $mp
           | if $mp != null then $mp
             elif ($h | IN("npm", "pnpm", "yarn", "bun")) and ($w | IN("run", "run-script")) then
               lead_starts($h; $s[1:]) as $rls
               | if $rls.cap then "__unread__"
                 else first($rls.out[] as $j
                   | $s[(1 + $j):] as $rs
                   | ({head: $h, args: ([$w] + $rs)} | main_publish)
                     // (if $h == "yarn" and (($rs[0] // "") | IN("changeset", "lerna", "jsr")) then ({head: $rs[0], args: $rs[1:]} | main_publish) else null end)
                   | select(. != null)) end
             elif $h == "npm" and ($w | IN("exec", "exe", "x")) then
               lead_starts("npm"; $s[1:]) as $els
               | if $els.cap then "__unread__"
                 else
                   ([$els.out[] | $s[(1 + .):]] | unique) as $ess
                   | (first($ess[] as $es | ({head: "npx", args: $es} | main_publish) | select(. != null) | "npm exec")
                      // first([$ess[] | strip_env | select(length > 0)
                                | (.[0] | split("/") | last // "") as $eh
                                | select($eh | IN("npm", "pnpm", "yarn", "bun", "npx", "pnpx", "bunx"))
                                | {head: $eh, args: .[1:]}] | unique[]
                               | (if (.head | IN("npx", "pnpx", "bunx")) then main_publish else publish_kind_extra($d + 1) end)
                               | select(. != null))) end
             elif $h == "yarn" and $w == "npm" then
               ({head: "yarn", args: $s[1:]} | publish_kind_extra($d + 1) | select(. != null))
             elif $h == "yarn" and $w == "tag" and ((first($s[1:][] | select(startswith("-") | not)) // "") | IN("add", "remove", "rm")) then "yarn tag"
             elif $h == "yarn" and $w == "workspace" and ($s | length) >= 3 then
               ({head: "yarn", args: $s[2:]} | publish_kind_extra($d + 1) | select(. != null))
             elif $h == "yarn" and $w == "workspaces" and (($s[1] // "") | IN("foreach", "run")) then
               ({head: "yarn", args: $s[2:]} | publish_kind_extra($d + 1) | select(. != null))
             elif $h == "pnpm" and ($w | IN("recursive", "m", "multi")) then
               ({head: "pnpm", args: $s[1:]} | publish_kind_extra($d + 1) | select(. != null))
             elif ($h | IN("pnpm", "yarn")) and ($w | IN("changeset", "lerna", "jsr")) then
               ({head: $w, args: $s[1:]} | main_publish | select(. != null))
             else empty end) // null) end
    else null end
  end;
def publish_kind_extra: publish_kind_extra(0);

# Each commander match of one command, as {class, kind, seg}.
# gh's words past its repository flag (-R/--repo <[HOST/]OWNER/REPO>, anywhere on the line: gh
# reads it before or after the subcommand), and the repositories that flag names.
def gh_words: reduce .args[] as $w ({out: [], skip: false};
  if .skip then .skip = false
  elif ($w | IN("-R", "--repo")) then .skip = true
  elif ($w | test("^(--repo=|-R.)")) then .
  else .out += [$w] end) | .out;
def gh_repos: [range(0; .args | length) as $i | .args[$i] as $w
  | if ($w | IN("-R", "--repo")) then (.args[$i + 1] // "") elif ($w | startswith("--repo=")) then ($w | ltrimstr("--repo="))
    elif ($w | test("^-R.")) then ($w | ltrimstr("-R")) else empty end];
def repo_norm: ascii_downcase | sub("^https?://"; "") | sub("^(www\\.)?github\\.com/"; "") | sub("\\.git$"; "") | sub("/+$"; "");
# The directories no worker writes, which a PATH may put first (PATH=/usr/bin:/bin, env -i
# PATH=/usr/bin npm test).
def sys_bin_dirs: ["/usr/bin", "/bin", "/usr/sbin", "/sbin"];
# The variables a command sets that change which program or library runs: the loaders' LD_* and
# DYLD_* (a library loaded into whatever runs: LD_PRELOAD, DYLD_INSERT_LIBRARIES), BASH_ENV (a
# file every bash script sources first), the program git runs to reach a remote (GIT_SSH_COMMAND,
# GIT_SSH: one the line wrote runs on a granted push), the code node and python load before a
# script (NODE_OPTIONS, PYTHONPATH, PYTHONSTARTUP), and PATH, or zsh's path, unless its new value
# is plain and keeps the directories it had first (path_bad): PATH=$PATH:/opt/x, "${PATH}:/opt/x",
# PATH+=:/opt/x, or a system directory before them (PATH=/usr/bin:$PATH). Any other PATH cards: one
# that puts a directory a worker writes first (PATH=dir:$PATH, PATH=dir: a git in dir runs for
# git), and one not plain, whatever it does (a relative or ~ directory, zsh's path=(...) or
# $PATH:gs#/#x#). Set as the command's prefix (past env too), on their own, by export, declare,
# typeset, local, readonly, integer or float, or by a builtin that gives a name any value (read,
# for, printf -v, zsh's set -A ...). A name an expansion gives (export $(cat f), printf -v "$N",
# read $N) may be any of them. The $PATH kept must be one the shell expands, read from the word as
# written (path_shadow): not '$PATH', \$PATH, "$"PATH, $\PATH or $'\x24PATH', a directory's name.
# A word as written (seg_cmd's pathw) that sets PATH, with each $PATH or ${PATH} the shell expands
# to the PATH it had as \u0003: unquoted or in double quotes, and naming PATH alone, not $PATH[1]
# (zsh's $PATH:t and the like leave a part past the : that path_bad does not take). Every other
# character is itself, a quoted or escaped $ too, and a $'...' or $"..." string, whose text the
# shell rewrites, is \u0004 and its text.
def path_shadow:
  def pexp: "\\$\\{PATH\\}|\\$PATH(?![A-Za-z0-9_\\[])";
  [scan(pexp + "|\\$'(?:[^'\\\\]|\\\\[\\s\\S])*'|\\$\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|'[^']*'|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S]|[^\\\\'\"$]+|[\\s\\S]")
   | if test("\\A(?:" + pexp + ")\\z") then "\u0003"
     elif startswith("$'") or startswith("$\"") then "\u0004" + .
     elif startswith("'") then .[1:-1]
     elif startswith("\"") then
       [.[1:-1] | scan(pexp + "|\\\\[$`\"\\\\\n]|[^\\\\$]+|[\\s\\S]")
        | if test("\\A(?:" + pexp + ")\\z") then "\u0003" elif . == "\\\n" then "" elif startswith("\\") then .[1:] else . end] | add // ""
     elif . == "\\\n" then ""
     elif startswith("\\") then .[1:]
     else . end]
  | add // "";
# A PATH value as written (path_shadow: \u0003 for the PATH it had) that the policy does not take:
# one that is not :-joined absolute directories of plain characters and the PATH it had (a relative
# directory, ~, an empty entry, which is the directory the command runs in, or anything else: zsh's
# $PATH:t, $PATH:gs#/#x#, $PATH[1], a #, a ( or an expansion), or one that puts a directory before
# the PATH it had that is not a system one (sys_bin_dirs). <a>: "+" for PATH+=value, which appends.
def path_bad($a):
  (if $a == "+" then "\u0003" + . else . end) | (if . == "" then [""] else split(":") end) as $e
  | any($e[]; . != "\u0003" and (test("\\A/[A-Za-z0-9._/+@,-]*\\z") | not))
    or ((first(range(0; $e | length) as $j | select($e[$j] == "\u0003") | $j) // ($e | length)) as $i
        | any($e[0:$i][]; IN(sys_bin_dirs[]) | not));
def exec_env_names($cmd):
  .head as $h | .args as $a | (.pathw // []) as $pw
  | [ ((.env // [])[], (if ($h | IN("export", "declare", "typeset", "local", "readonly", "integer", "float")) then $a[] else empty end)
       | . as $w | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)(?<a>\\+?)=(?<v>[\\s\\S]*)\\z") | .w = $w),
      # (env -P dir, the directory macOS's env looks the command up in: as PATH=dir)
      ((.altpath // [])[] | {k: "PATH", a: "", v: .}),
      ((if ($h | IN("for", "select")) then ($a[0] // empty)
        # (unset PATH: a later PATH=$PATH:dir is :dir, the directory the command runs in first)
        elif $h == "unset" then ($a[] | select(IN("PATH", "path")))
        elif ($h | IN("read", "mapfile", "readarray", "getopts", "vared", "zparseopts")) then ($a[] | select(test("\\A[A-Za-z_][A-Za-z0-9_]*\\z") or (test("[$`]") and (startswith("-") | not))))
        elif ($h | IN("printf", "print")) then (range(0; $a | length) as $i | $a[$i] | if . == "-v" then ($a[$i + 1] // empty) elif test("^-v.") then .[2:] else empty end)
        elif $h == "set" then (range(0; $a | length) as $i | select($a[$i] | test("^[-+][A-Za-z]*A")) | ($a[$i + 1] // empty))
        elif ($h | IN("export", "declare", "typeset", "local", "readonly", "integer", "float")) then ($a[] | select(test("[$`]") and (test("\\A[A-Za-z_][A-Za-z0-9_]*\\+?=") | not)))
        else empty end) | {k: ., a: "", v: null}),
      # (${NAME:=v}, and zsh's ${NAME::=v} and flagged ${(L)NAME::=v}, in any word: any value;
      # bash's ${!N:=v} and zsh's ${(P)N::=v} a name the line computes)
      (((.env // [])[], $a[]) | select(contains("${")) | scan("\\$\\{" + zsh_sub_pfx + "([A-Za-z_][A-Za-z0-9_]*)(?:\\[[^\\]]*\\])?:{0,2}=") | {k: .[0], a: "", v: null}),
      (if name_unread then {k: "$", a: "", v: null} else empty end) ]
  # (BASH_ENV and zsh's ZDOTDIR name the files a shell sources first; PS4, which bash expands, $(...)
  # included, for each line it traces, with SHELLOPTS or BASHOPTS turning tracing on in a script it
  # runs; EDITOR and VISUAL, the program git commit and the like run on a message)
  | map(select(
      (.k | test("[$`]") or test("\\A(LD_|DYLD_)") or IN("BASH_ENV", "ZDOTDIR", "PS4", "SHELLOPTS", "BASHOPTS", "EDITOR", "VISUAL", "GIT_SSH_COMMAND", "GIT_SSH", "NODE_OPTIONS", "PYTHONPATH", "PYTHONSTARTUP"))
      # (the value from each word as written that gives it, path_shadow, or with none, as read, any
      # $PATH in it a name; zsh's path array in any form, path=(...) or path+=(...), is not plain)
      or ((.k | IN("PATH", "path"))
          and (.v == null or .k == "path"
               or (.a as $p | ((.w // null) as $w | [$pw[] | select(unq == $w) | path_shadow | capture("\\A[^=]*=(?<v>[\\s\\S]*)\\z").v]) as $vs
                   | any((if $vs != [] then $vs[] else .v end); path_bad($p)))))))
  | map(if (.k | test("[$`]")) then "a name the line computes" else .k end) | unique;
def seg_classes($cmd):
  . as $s | (.args | join(" ")) as $line | .head as $h | (.args[0] // "") as $a0 | (.args[1] // "") as $a1
  # the words that name things (a quoted phrase with spaces is text, not a target)
  | ([.args[] | select(test("[[:space:]]") | not)] | join(" ")) as $names
  # the subcommand words, up to the first flag
  | ([.args[] | select(test("[[:space:]]") | not)]
     | reduce .[] as $w ({v: [], stop: false}; if .stop or ($w | startswith("-")) then .stop = true else .v += [$w] end) | .v) as $verbs
  | [
      (if .sudo then {class: "elsewhere", kind: "sudo"} else empty end),
      (if .unread then {class: "elsewhere", kind: "a command line the policy cannot read"} else empty end),
      (if (.valx // []) != [] then {class: "elsewhere", kind: "a value the policy cannot read"} else empty end),
      (exec_env_names($cmd) | if length > 0 then {class: "elsewhere", kind: "a variable that changes what runs (\(join(", ")))"} else empty end),
      (if $h == "git" then (git_sub as $g
        | if $g.sub == "push" then {class: "outward", kind: "git-push", g: $g}
          elif $g.sub == "lfs" and (($g.sargs[0] // "") | IN("push", "lock", "unlock")) then {class: "outward", kind: "git-lfs-\($g.sargs[0])"}
          elif $g.sub == "remote" and (([$g.sargs[] | select(startswith("-") | not)][0] // "") | test("^(add|set-url|remove|rm|rename)$")) then {class: "outward", kind: "git-remote"}
          elif ($g.sub | IN("send-email", "request-pull")) then {class: "outward", kind: "git-mail"}
          elif $g.sub == "config" and ($g.sargs | any(test("^--?(get|get-all|get-regexp|list|l|show-origin|show-scope|name-only)$")) | not) and (($g.sargs | map(select(startswith("-") | not)) | length) > 1 or ($g.sargs | any(test("^--(unset|unset-all|add|replace-all|edit|e|remove-section|rename-section)$"))))
            then {class: "controls", kind: "git config"}
          else empty end) else empty end),
      # (git told a config key before its subcommand that may run a program, for a read as for any
      # other subcommand: git -c diff.external=<cmd> diff, git -c core.fsmonitor=<cmd> status; and
      # git config set by the environment, GIT_CONFIG_PARAMETERS=... git log: unread)
      (if $h == "git" and ($s | git_cfg_keys | any(git_cfg_inert | not)) then {class: "elsewhere", kind: "git told a config that may run a program"} else empty end),
      (if $s | git_env_cfg then {class: "elsewhere", kind: "git config set by the environment"} else empty end),
      (if $s | name_unread then {class: "elsewhere", kind: "a variable named by an expansion"} else empty end),
      (if $s | npm_pkg_unread then {class: "elsewhere", kind: "npm's package set where the policy cannot read it"} else empty end),
      ($s | npm_stage_kind | if . != null then {class: "outward", kind: .} else empty end),
      (if $h == "jj" and $a0 == "git" and $a1 == "push" then {class: "outward", kind: "jj git push"}
       elif $h == "gt" and ($a0 | test("^(submit|ss|merge|push|publish)$")) then {class: "outward", kind: "gt \($a0)"}
       elif ($h | test("^(just|task)$")) and ($a0 | ship_target) then {class: "outward", kind: "\($h) \($a0)"}
       else empty end),
      (if $h == "gh" then ($s | gh_words) as $gw | ($gw[0] // "") as $a0 | ($gw[1] // "") as $a1
        # A flag before the command's words (`gh --squash --auto pr merge`, `gh pr --x y merge`):
        # gh still finds the command past it, but which words are its values cannot be told here.
        | if (($a0 | startswith("-")) and ($gw[1:] | any(startswith("-") | not)))
             or (($a0 | test("^(pr|issue|release|repo|workflow|run|secret|variable|gist|label|ssh-key|gpg-key|codespace|project|ruleset|cache|auth|extension|alias|config)$"))
                 and ($a1 | startswith("-")) and ($gw[2:] | any(startswith("-") | not)))
          then {class: "outward", kind: "gh with a flag before its command"}
        elif $a0 == "pr" and ($a1 | test("^(create|merge|comment|review|close|edit|ready|reopen|lock|unlock)$")) then {class: "outward", kind: "gh-pr-\($a1)"}
        elif $a0 == "issue" and ($a1 | test("^(create|comment|close|edit|reopen|delete|transfer|lock|unlock|pin|unpin|develop)$")) then {class: "outward", kind: "gh issue \($a1)"}
        elif $a0 == "release" and ($a1 | test("^(create|delete|edit|upload|delete-asset)$")) then {class: "outward", kind: "gh release \($a1)"}
        elif $a0 == "repo" and ($a1 | test("^(create|delete|fork|edit|rename|archive|unarchive|sync|set-default|deploy-key)$")) then {class: "outward", kind: "gh repo \($a1)"}
        elif ($a0 | test("^(workflow|run)$")) and ($a1 | test("^(run|enable|disable|rerun|cancel|delete)$")) then {class: "outward", kind: "gh \($a0) \($a1)"}
        elif ($a0 | test("^(secret|variable)$")) then {class: "secrets", kind: "gh \($a0)"}
        elif ($a0 | test("^(gist|label|ssh-key|gpg-key|codespace|project|ruleset|cache)$")) and ($a1 | test("^(create|edit|delete|add|remove|upload|close|item-add|item-edit|item-delete|link|unlink)$")) then {class: "outward", kind: "gh \($a0) \($a1)"}
        elif $a0 == "auth" and (($a1 | test("^(token|login|refresh|setup-git|switch)$")) or ($line | test("--show-token"))) then {class: "secrets", kind: "gh auth"}
        # (a word the policy cannot read may be the method: --method "$(echo DELETE)")
        elif $a0 == "api" and ($s | gh_api_hidden) then {class: "outward", kind: "gh api with a word the policy cannot read"}
        elif $a0 == "api" and (($line | test("(^|[[:space:]])(-X|--method)[[:space:]=]*(POST|PATCH|PUT|DELETE)"; "i")) or ($s.args | any(test(gh_api_write_word)))) then {class: "outward", kind: "gh api write"}
        else empty end else empty end),
      (if $s | pm_publishes then {class: "outward", kind: "\($h) \([$s | verb_at[] | $s.args[.] | select(. != null and test(publish_verbs))] + [$a0] | first)"} else empty end),
      ($s | (publish_kind // publish_kind_extra) | if . == "__unread__" then {class: "elsewhere", kind: "a command line the policy cannot read"} elif . != null then {class: "outward", kind: .} else empty end),
      (if ($h | test("^(docker|podman|nerdctl|skopeo|crane|buildah)$")) and (($a0 | test("^(push|login|logout|copy)$")) or ($line | test("(^|[[:space:]])--push([[:space:]=]|$)"))) then {class: "outward", kind: "\($h) \($a0)"} else empty end),
      (if ($h | test("^(vercel|netlify|fly|flyctl|heroku|firebase|wrangler|railway|render|serverless|sls|eb|cdk|sam|amplify|supabase|fastlane|sentry-cli|eas|kamal|modal|sst|cap|caprover)$")) then {class: "outward", kind: "deploy (\($h))"} else empty end),
      (if ($h == "rclone" and ($a0 | test("^(copy|copyto|sync|move|moveto|delete|deletefile|purge|mkdir|rmdir|rmdirs|bisync)$")))
          or ($h == "s3cmd" and ($a0 | test("^(put|del|rm|sync|mb|rb|setacl|setpolicy|delpolicy|setcors|delcors|modify|cp|mv)$")))
          or ($h == "azcopy" and ($a0 | test("^(copy|sync|remove|rm)$")))
       then {class: "outward", kind: "\($h) \($a0)"} else empty end),
      (if ($h == "prisma" and (($a0 == "migrate" and ($a1 | test("^(deploy|reset|resolve)$"))) or ($a0 == "db" and ($a1 | test("^(push|pull|execute|seed)$")))))
          or ($h == "alembic" and ($a0 | test("^(upgrade|downgrade|stamp)$")))
          or ($h == "flyway" and ($a0 | test("^(migrate|clean|repair|undo)$")))
          or ($h == "liquibase" and ($a0 | test("^(update|rollback|drop-all|dropAll)$")))
          or ($h == "goose" and ($a0 | test("^(up|down|redo|reset)$")))
          or ($h == "dbmate" and ($a0 | test("^(up|down|migrate|rollback|drop)$")))
          or ($h == "atlas" and ($a0 | test("^(migrate|schema)$")) and ($a1 | test("^(apply|push)$")))
          or ($h == "sqlx" and (($a0 == "migrate" and ($a1 | test("^(run|revert)$"))) or ($a0 == "database" and ($a1 | test("^(reset|drop|create)$")))))
          or ($h == "knex" and ($a0 | test("^(migrate:|seed:)")))
       then {class: "production", kind: "\($h) \($a0)\(if $a1 != "" then " " + $a1 else "" end)"} else empty end),
      (if ($h | test("^(crontab|launchctl|at|atrm|chsh|systemctl)$"))
          or ($h == "defaults" and ($a0 | test("^(write|delete|import)$")))
       then {class: "controls", kind: $h} else empty end),
      (if ($h | test("^(slack|gog|mail|mailx|mutt|sendmail|msmtp|twilio|jira|acli|linear|osascript|terminal-notifier)$")) then {class: "outward", kind: "message (\($h))"} else empty end),
      (if ($h | test("^(curl|wget|http|https|xh|httpie)$")) then
        ($s | urls) as $u
        | if ($u | length) > 0 and ($u | all(is_local_url)) then empty
          elif ($line | test("(^|[[:space:]])(-X|--request|--method)[[:space:]=]*(POST|PUT|PATCH|DELETE)"; "i"))
            or ($s.args | any(test("^(-d|--data|--data-[a-z]+|-F|--form|--form-string|-T|--upload-file|--post-data|--post-file|--body-data|--body-file)(=|$)")))
            or (($h | test("^(http|https|xh|httpie)$")) and ($s.args | any(test("^(POST|PUT|PATCH|DELETE)$"; "i") or test("^[A-Za-z0-9_-]+(=|:=)"))))
          then {class: "outward", kind: "http write (\($h))"}
          else empty end
       else empty end),
      (if ($h | test("^(ssh|scp|sftp|mosh|telnet|nc|ncat|socat|tsh)$")) then {class: "elsewhere", kind: "another machine (\($h))"}
       elif $h == "rsync" and ($s.args | any(test("^[^/[:space:]]+:") and (test("://") | not))) then {class: "elsewhere", kind: "another machine (rsync)"}
       else empty end),
      (if (infra_heads | index($h)) and (($names | prod_word) or ($s.env | any(prod_word))) then {class: "production", kind: "\($h) against production"} else empty end),
      (if ($h | test("^(kubectl|helm|terraform|tofu|pulumi|argocd|ansible)$")) and ($a0 | test("^(apply|create|delete|edit|patch|replace|scale|rollout|set|label|annotate|drain|cordon|uncordon|taint|untaint|exec|cp|install|upgrade|uninstall|rollback|destroy|import|state|force-unlock|up|refresh|stack|config|sync|run|app)$")) or $h == "ansible-playbook"
       then {class: "production", kind: "\($h) \($a0)"} else empty end),
      (if $h == "az" and (($verbs[0] // "") | test("^(repos|boards|pipelines|devops|artifacts)$")) and (($verbs | any(cloud_mutation)) or (($verbs | index("invoke")) and ($line | test("--http-method[[:space:]=]*(POST|PUT|PATCH|DELETE)"; "i"))))
       then {class: "outward", kind: "az \($verbs[0:3] | join(" "))"}
       elif ($h | test("^(gcloud|az|aws|gsutil|doctl)$")) and (($verbs | any(cloud_mutation)) or (($verbs | index("invoke")) and ($line | test("--http-method[[:space:]=]*(POST|PUT|PATCH|DELETE)"; "i"))))
          or ($h == "bq" and ($a0 | test("^(query|load|rm|mk|update|insert|cp)$")))
       then {class: "production", kind: "\($h) change"} else empty end),
      (if ($h | test("^(psql|mysql|sqlcmd|pg_dump|pg_restore|redis-cli|mongosh|mongo|pgcli|mycli|usql|litecli)$")) and ($line | test("(^|[[:space:]])(-h|-H|-S|--host|--uri)([[:space:]=]|$)|://|@")) and ($line | test("localhost|127\\.0\\.0\\.1|::1|0\\.0\\.0\\.0|/tmp/|\\.s\\.PGSQL") | not)
       then {class: "production", kind: "\($h) on a remote host"} else empty end),
      (if ($h | test("^(op|vault|bw|lpass|pass|gopass|aws-vault|doppler|sops|gpg|keybase|printenv)$")) or ($h == "security" and ($a0 | test("^(find-|dump-|export|unlock|show-keychain|add-generic|add-internet|delete-)"))) or ($h == "env" and (.args | length) == 0)
       then {class: "secrets", kind: $h} else empty end),
      (if ($h == "gcloud" and ($line | test("auth (print-access-token|print-identity-token|application-default print)"))) or ($h == "az" and ($line | test("get-access-token"))) or ($h == "aws" and ($line | test("^(sts|configure get|secretsmanager|ssm get)")))
       then {class: "secrets", kind: "\($h) token"} else empty end),
      (if $h == "ldcli" then {class: "flags", kind: "ldcli"} else empty end),
      (if $h == "stripe" or (($h | test("^(gcloud|az|aws)$")) and ($line | test("(^|[[:space:]])(billing|budgets|ce|consumption)([[:space:]]|$)"))) then {class: "money", kind: $h} else empty end)
    ]
  | map(. + {seg: $s});

def text_classes($t; $u): # <names and paths> <URLs and command names>
  [ (if $t | secret_text then {class: "secrets", kind: "a secret's path"} else empty end),
    (if $u | flags_text then {class: "flags", kind: "the feature-flag service"} else empty end),
    (if $t | money_text then {class: "money", kind: "Stripe"} else empty end) ];

def file_tools: ["Write","Edit","MultiEdit","NotebookEdit","Read","Glob","Grep","LS"];
def write_tools: ["Write","Edit","MultiEdit","NotebookEdit"];
def tool_paths($R):
  [(.input.file_path // .input.notebook_path // .input.path // empty) | strings | select(. != "") | resolve($R.cwd; $R.user_home)];

# An MCP tool whose name says it reads, and does not say it writes.
def mcp_read_only: lc | test("(^|_)(get|list|search|read|query|view|fetch|show|describe|status|logs|health|snapshot|traffic)(_|$)")
  and (test("(^|_)(send|post|create|update|delete|remove|comment|publish|deploy|merge|upload|write|set|add|schedule|invite|share|transfer|pay|charge|refund|edit|draft|reply|forward|trash|archive|label|move|rename|revoke|rollback|promote|unset|apply|self|request|call|run|exec|execute)(_|$)") | not);
def mcp_classes:
  (.tool | lc) as $n
  | [ (if ($n | test("launch[-_ ]?darkly")) then {class: "flags", kind: .tool} else empty end),
      (if ($n | test("stripe|billing|payment|invoice|charge|refund")) then {class: "money", kind: .tool} else empty end),
      (if ($n | test("(^|_)(send|post|create|update|delete|remove|comment|publish|deploy|merge|upload|write|set|add|schedule|invite|share|transfer|pay|charge|refund|edit|draft|reply|forward|trash|archive|label|move|rename|revoke|rollback|promote|unset|apply|self)(_|$)")) then {class: "outward", kind: .tool} else empty end),
      (if ((.input | tostring) | prod_word) and ($n | test("(^|_)(get|list|search|read|query|view|fetch|show|describe|status|logs|health|snapshot|traffic)(_|$)") | not) then {class: "production", kind: .tool} else empty end) ];

# ---------------------------------------------------------------- grants

def value_flags: ["-b","--body","-F","--body-file","-t","--title","-R","--repo","-H","--head","-B","--base","-a","--assignee","-l","--label","-r","--reviewer","-m","--milestone","-p","--project","--subject","--match-head-commit","--author-email","-T","--template","-e","--editor"];
def positionals: reduce .[] as $w ({out: [], skip: false};
  if .skip then .skip = false
  elif ($w | startswith("-")) then (if (value_flags | index($w)) then .skip = true else . end)
  else .out += [$w] end) | .out;
# A repository flag, if any, names only the task's own repo: a grant never reaches another one.
def own_repo_only($repo): gh_repos | all(repo_norm as $r | $r != "" and $r == ($repo // "" | repo_norm));
# gh pr <verb> [<the task's branch>] on the task's own repo: no target means the current branch's PR.
def gh_target_ok($b; $cur; $repo): (gh_words[2:] | positionals | first // "") as $t | own_repo_only($repo) and $b != "" and (($t == "" and $cur == $b) or $t == $b);

# A branch the task may push with push-branch: its own, one stacked on it (<branch>-2, <branch>/part), or
# any other it made, but never a shared one (main, master, develop, staging, production, trunk, release*,
# gh-pages), the task's base, or one named for another task (chartroom's prefix, not this task's own).
def branch_ok($R):
  ($R.branch // "") as $b | ($R.branch_prefix // "") as $p
  | ltrimstr("refs/heads/") as $d
  | $b != "" and ($d | test("^[A-Za-z0-9._/-]+$")) and ($d | contains("..") | not) and ($d | startswith("/") | not) and ($d | endswith(".lock") | not)
    and ($d == $b or ($d | startswith($b + "-")) or ($d | startswith($b + "/"))
         or (($d | test("^(main|master|develop|development|dev|staging|stage|production|prod|trunk|gh-pages|release)$|^(release|hotfix)[/-]") | not)
             and ($d != ($R.base_branch // "")) and ($p == "" or ($d | startswith($p) | not))));
def push_ok($R):
  .g.sargs as $a | ($R.current_branch // "") as $cur
  | [$a[] | select(startswith("-"))] as $flags | [$a[] | select(startswith("-") | not)] as $pos
  | ((.seg.args[0] // "") == "push") # nothing before the subcommand: no -C, -c, --git-dir
    and ($flags | all(test("^(-u|--set-upstream|-q|--quiet|-v|--verbose|--porcelain|-n|--dry-run|--no-verify|--progress)$")))
    and (($pos[0] // "origin") | test("^[A-Za-z0-9._-]+$"))
    and (if ($pos | length) < 2 then ($cur != "" and ($cur | branch_ok($R)))
         # each refspec: [<src>:]<dst>, never a force (+), a delete (:dst) or a pattern
         else ($pos[1:] | all(. as $r | ($r | test("^[+:]|\\*") | not)
                 and ((if ($r | contains(":")) then ($r | split(":") | .[1]) elif $r == "HEAD" then $cur else $r end) | . != "" and branch_ok($R)))) end);

def positionals_api: reduce .[] as $w ({out: [], skip: false};
  if .skip then .skip = false
  elif ($w | test("^(-X|--method|-f|-F|--field|--raw-field|--jq|-q|-H|--header|--input|-t|--template|--cache|-p|--preview|--hostname)$")) then .skip = true
  elif ($w | startswith("-")) then .
  else .out += [$w] end) | .out;
# A reply on a review thread of one of the task's own pull requests, or a comment on its conversation: the
# GitHub API, the task's repo, a PR its record names (events, report, links), POST, a body and nothing else.
def api_reply_ok($R):
  (.args[1:]) as $a
  | ($a | [range(0; length) as $i | select($a[$i] | test("^(-X|--method)$")) | $a[$i + 1] // ""] + [$a[] | select(startswith("--method=") or test("^-X.")) | sub("^(--method=|-X)"; "")]) as $methods
  | ($a | positionals_api) as $pos
  | ($R.repo // "") as $repo | ($R.prs // []) as $prs
  | (($pos[0] // "") | ltrimstr("/") | ascii_downcase) as $p
  # every binding above, none inside the `and` chain: jq versions differ on how far `X and Y as $v | Z` reaches
  | ($methods | all(ascii_upcase == "POST")) and ($pos | length) == 1
    and ($a | all(. == $pos[0] or test("^(-X|--method|POST|-f|-F|--field|--raw-field|--jq|-q|--silent)$") or test("^(--method=POST|-XPOST|--field=|--raw-field=|--jq=)") or test("^(body|in_reply_to)=") or test("^[.\\[]")))
    and ($repo != "")
    and (((($p | capture("^repos/(?<r>[^/]+/[^/]+)/pulls/(?<n>[0-9]+)/comments/[0-9]+/replies$")) // ($p | capture("^repos/(?<r>[^/]+/[^/]+)/issues/(?<n>[0-9]+)/comments$")) // null) as $m
       | $m != null and $m.r == $repo and ($prs | index($m.n)) != null));
# resolveReviewThread, on its own: a thread's id cannot be told from here, and resolving says nothing outward.
def api_resolve_ok:
  (.args[1:]) as $a
  | ($a | positionals_api) == ["graphql"]
    and ($a | all(. == "graphql" or test("^(-f|-F|--field|--raw-field|--jq|-q|--silent)$") or test("^[.\\[]") or test("^query=")))
    and ([$a[] | select(startswith("query="))] | length == 1 and (.[0] | sub("^query="; "") | test("^\\s*mutation\\s*[A-Za-z_]*\\s*\\{\\s*resolveReviewThread\\s*\\(\\s*input\\s*:\\s*\\{\\s*threadId\\s*:\\s*\"?[A-Za-z0-9_=+/-]+\"?\\s*\\}\\s*\\)\\s*\\{[^{}]*(\\{[^{}]*\\}[^{}]*)*\\}\\s*\\}\\s*$")));
# A granted command has no environment prefix: not even the ssh command git uses, GIT_SSH_COMMAND,
# which runs any program on a push (one the line wrote: exec_env_names cards it).
def env_ok: (.env // []) == [];
# A command that sets a variable that can point gh or git at another repository, host, account or
# config (GH_REPO, GH_HOST, GH_TOKEN, GIT_DIR, GIT_WORK_TREE, GIT_CONFIG_*, HOME...) for what runs
# after it: `export GH_REPO=o/r &&`, `GIT_DIR=/o/.git; export GIT_DIR;`, `read GH_REPO`,
# `printf -v GH_REPO`, a for loop's variable (`for GIT_DIR in ...`), a nameref to one,
# `${GIT_DIR:=...}` or zsh's `${(L)GIT_DIR::=...}` (which set -a exports), or under `set -a`; or a
# variable named by an expansion (`export $V`: name_unread). Pagers, editors, tracing and the
# author's name are not; git's ssh program is (GIT_SSH_COMMAND: exec_env_names cards it as well).
def repo_env_name:
  test("^(GH_[A-Za-z0-9_]*|GITHUB_[A-Za-z0-9_]*|GIT_[A-Za-z0-9_]*|HOME|XDG_CONFIG_HOME)$")
  and (test("^(GIT_PAGER|GH_PAGER|GIT_EDITOR|GH_EDITOR|GIT_SEQUENCE_EDITOR|GIT_TERMINAL_PROMPT|GH_PROMPT_DISABLED|GIT_TRACE[A-Z0-9_]*|GH_DEBUG|GH_NO_UPDATE_NOTIFIER|GH_SPINNER_DISABLED|GH_FORCE_TTY|GIT_AUTHOR_[A-Z]+|GIT_COMMITTER_[A-Z]+|GIT_OPTIONAL_LOCKS|GIT_MERGE_AUTOEDIT)$") | not);
def sets_repo_env:
  any(set_words, (if .head == "unset" then (.args // [])[] else empty end);
      (sub("[+]?=[\\s\\S]*$"; "") | repo_env_name)
      or (test("^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z_][A-Za-z0-9_]*$") and (sub("^[^=]*="; "") | repo_env_name)))
  or any((.env // [])[], (.args // [])[]; contains("${")
         and any(scan("\\$\\{" + zsh_sub_pfx + "([A-Za-z_][A-Za-z0-9_]*)(?:\\[[^\\]]*\\])?:{0,2}="); .[0] | repo_env_name))
  or name_unread;

def grant_for($R; $grants; $segs): # one outward match -> the grant that covers it, or null
  . as $m | $R.branch as $b | $R.current_branch as $cur | .seg as $s
  # (a line that sets such a variable anywhere gets no grant: it may aim the call elsewhere; nor a gh
  # PR call with bundled short flags, where -dR <repo> or -dH <branch> would pass unseen; nor a
  # command xargs or find feeds words to: echo main | xargs git push origin)
  # (nor one run in another directory: by git submodule foreach, npm explore or find -execdir, past
  # a runner's directory option, pnpm -C dir or uv run --directory dir, or past a wrapper's, env -C
  # dir: it may run in another repository, as git -C dir may; seg_launch's and seg_cmd's ng)
  # (nor git or gh named by a path other than a system one, sys_bin_dirs, the same the PATH rule
  # takes first: ./git, /tmp/x/git, or Homebrew's /opt/homebrew/bin/git, a directory the worker's
  # user may write, so a program the worker wrote may be called git; nor one env -P looks up elsewhere)
  | if ($s | env_ok | not) or ($segs | any(sets_repo_env)) or ($s.xargs // false) or ($s.ng // false) then null
    elif (($s.path // "") | contains("/")) and ((($s.path | sub("/[^/]*$"; "")) | IN(sys_bin_dirs[])) | not) then null
    elif ($s.altpath // []) != [] then null
    elif ($m.kind | startswith("gh-pr-")) and ($s.args | any(test("^-[A-Za-z][A-Za-z]"))) then null
    elif $m.kind == "git-push" and ($grants | index("push-branch")) and ($m | push_ok($R)) then "push-branch"
    elif ($m.kind | IN("gh-pr-edit", "gh-pr-ready")) and ($grants | index("open-pr")) and ($s | gh_target_ok($b; $cur; $R.repo)) then "open-pr"
    elif $m.kind == "gh-pr-create" and ($grants | index("open-pr")) and ($s | own_repo_only($R.repo)) and $b != ""
         and (($s.args | join(" ")) as $l | if ($l | test("(^|[[:space:]])(-H|--head)([[:space:]=]|$)")) then ($l | test("(^|[[:space:]])(-H|--head)[[:space:]=]+" + ($b | esc) + "([[:space:]]|$)")) else $cur == $b end)
      then "open-pr"
    elif $m.kind == "gh-pr-merge" and ($grants | index("merge-auto")) and ($s.args | index("--auto")) and ($s.args | any(IN("--squash", "-s")))
         and ($s.args | any(test("^(--admin|--merge|-m|--rebase|-r|--delete-branch|-d|--body|-b|--body-file|-F|--subject|-t)(=|$)")) | not) and ($s | gh_target_ok($b; $cur; $R.repo))
      then "merge-auto"
    elif $m.kind == "gh-pr-comment" and ($grants | index("comment-pr")) and ($s | gh_target_ok($b; $cur; $R.repo)) then "comment-pr"
    elif $m.kind == "gh api write" and ($grants | index("comment-pr")) and (($s | api_reply_ok($R)) or ($s | api_resolve_ok)) then "comment-pr"
    else null end;

# ---------------------------------------------------------------- prod-read: calls that only read

# The positional words of a command's args, past its flags and the values of <valued> flags.
def pos_words($valued): reduce .[] as $w ({out: [], skip: false};
  if .skip then .skip = false
  elif ($w | startswith("-")) then (if ($w | contains("=") | not) and ($valued | index($w)) then .skip = true else . end)
  else .out += [$w] end) | .out;
# A word that is only a variable ($OPTS, ${M}): it could expand to anything, a method or a body.
def bare_var: test("^\\$(\\{[^}]*\\}|[A-Za-z_][A-Za-z0-9_]*)$");

# curl: no method but GET or HEAD, no body, no upload, no config file. Fails closed: a method or
# word it cannot read is not a read.
def curl_reads: .args as $a
  | ([range(0; $a | length) as $i | select($a[$i] | test("^(-[A-Za-z]*X|--request)$")) | $a[$i + 1] // ""]
     + [$a[] | select(test("^-[A-Za-z]*X.") or startswith("--request=")) | sub("^(-[A-Za-z]*X|--request=)"; "")]) as $methods
  | ($methods | all(test("^(GET|HEAD)$"; "i")))
    and ($a | any(test("^(--data|--data-[a-z]+|--form|--form-string|--upload-file|--json|--config|--post[0-9]*)(=|$)")
                  or test("^-[A-Za-z]*[dFTK]") or bare_var) | not);
# The files curl writes: -o/-D/-c and their long forms, --output-dir, and the like. (-O and -J
# write into the current directory, which the local rule keeps inside the work roots.)
def curl_out_files: .args as $a
  | [range(0; $a | length) as $i | $a[$i] as $w
     | if ($w | test("^-[A-Za-z]*[oDc]$")) then $a[$i + 1] // ""
       elif ($w | test("^-[A-Za-z]*[oDc].")) and ($w | startswith("--") | not) then $w | sub("^-[A-Za-z]*?[oDc]"; "")
       elif ($w | test("^--(output|dump-header|cookie-jar|output-dir|trace|trace-ascii|stderr|libcurl|etag-save|hsts|alt-svc)$")) then $a[$i + 1] // ""
       elif ($w | test("^--(output|dump-header|cookie-jar|output-dir|trace|trace-ascii|stderr|libcurl|etag-save|hsts|alt-svc)=")) then $w | sub("^--[a-z-]+="; "")
       else empty end];
def kubectl_valued: ["-n","--namespace","--context","--cluster","--user","-s","--server","--kubeconfig","--token","--as","--as-group","-l","--selector","-o","--output","-c","--container","--field-selector","--since","--since-time","--tail","--sort-by","--request-timeout","--template","--chunk-size"];
# kubectl: a verb that reads, past -n/--context and the like; never a secret's value or the raw
# kubeconfig.
def kubectl_reads: (.args | pos_words(kubectl_valued)) as $p | ($p[0] // "") as $v | ($p[1] // "") as $v1
  | (($v | IN("get", "describe", "logs", "top", "explain", "version", "api-resources", "api-versions", "cluster-info", "events"))
     or ($v == "config" and ($v1 | IN("view", "get-contexts", "current-context", "get-clusters", "get-users")))
     or ($v == "auth" and $v1 == "can-i")
     or ($v == "rollout" and ($v1 | IN("status", "history"))))
    # never a secret, by name or by path (get --raw /api/v1/.../secrets/x), nor the raw kubeconfig
    and (.args | any(test("secret"; "i") or startswith("--raw")) | not)
    # a bare $X could name a secret or add --raw; after logs, top, events or rollout it cannot
    and (($v | IN("logs", "top", "events", "rollout")) or (.args | any(bare_var) | not));
# gcloud: groups, then a verb that reads (describe, list, get-credentials, logging read, ...), and
# no word that changes anywhere on the line (run and deploy are also group names before the verb:
# gcloud run services describe), nor a word before the verb the line cannot read (`gcloud $G list`
# could be any command).
def gcloud_reads: [.args[] | select((startswith("-") or test("[[:space:]]")) | not)] as $w
  | ([range(0; $w | length) | select($w[.] | test("^(describe|list|list-[a-z-]+|get-credentials|get-iam-policy|get-value|read|tail)$"))] | first) as $i
  | $i != null
    and ([range(0; $w | length) as $k | $w[$k] | select(cloud_mutation and (($k < $i and IN("run", "deploy")) | not))] | length) == 0
    and ($w[0:$i] | any(test("[$`]")) | not)
    and (.args[0:(.args | index($w[$i]))] | any(bare_var) | not);
# (Never a command fed its words by xargs, which could be anything. wget and httpie are not
# covered: they save files by default.)
def seg_reads:
  if .sudo or .xargs then false
  elif .head == "curl" then curl_reads
  elif .head == "kubectl" then kubectl_reads
  elif .head == "gcloud" then gcloud_reads
  else false end;

# The commands a production or flags match stands for: its own, or for a flag-service URL (a text
# match, with no command of its own) every command whose URL names the service.
def match_segs($segs): if .seg != null then [.seg] else [$segs[] | select(([.head] + urls) | join(" ") | flags_text)] end;
# Under prod-read a kubectl or gcloud read is covered wherever it points (which cluster or project
# is production is not on the line). A curl read is covered only as a production or flags match's
# command: a GET to any host could carry data out in its URL.
def cloud_reads($segs): [$segs[] | select(.head | IN("kubectl", "gcloud")) | select(seg_reads)];

# ---------------------------------------------------------------- local

def git_readonly:
  git_sub as $g
  | ([$g.sargs[] | select(startswith("-") | not)][0] // null) as $w1
  # (git told by --config-env to read its config from the environment, a pager or a hook among
  # it, is not only reading: git --config-env core.pager=X log.)
  | (.args | any(test("^--config-env(=|$)")) | not)
  # (nor git told a config key that may run a program, or config by the environment: git -c
  # diff.external=<cmd> diff; git -c color.ui=always log still only reads)
  and (git_cfg_keys | all(git_cfg_inert)) and (git_env_cfg | not)
  and (($g.sub | test("^(status|log|diff|show|blame|grep|ls-files|ls-tree|rev-parse|rev-list|describe|cat-file|shortlog|merge-base|for-each-ref|show-ref|name-rev|count-objects|version|help)$"))
    # (reflog's show, list or exists, or no subcommand: a flag or a ref first, which is show, as git
    # reads a subcommand only there; never expire, delete, drop or a word that may be another)
    or ($g.sub == "reflog" and (($g.sargs[0] // "-") as $r0 | ($r0 | startswith("-")) or ($r0 | IN("show", "exists", "list")) or ($r0 | test("^[a-z-]+$") | not)))
    or (($g.sub | IN("branch", "tag")) and ($g.sargs | map(select(startswith("-") | not)) | length) == 0
        and ($g.sargs | any(test("^-(d|D|m|M|c|C|f)$|^--(delete|move|copy|force|set-upstream-to|unset-upstream|edit-description)")) | not))
    or ($g.sub == "stash" and (($g.sargs[0] // "") | IN("list", "show")))
    or ($g.sub == "worktree" and (($g.sargs[0] // "") == "list"))
    # (remote's -v alone, show or get-url: `git remote -v set-url ...` sets the URL; and, as on main,
    # only from a first word -v, show or get-url: `git remote --verbose` stays a card)
    or ($g.sub == "remote" and (($g.sargs[0] // "-v") | IN("-v", "show", "get-url"))
        and (($g.sargs | all(IN("-v", "--verbose"))) or (($w1 // "") | IN("show", "get-url")))));

# find's actions that change files or run commands (GNU's -fprint0 among them).
def find_writes: "^-(delete|exec|execdir|ok|okdir|fprint|fprint0|fprintf|fls)$";
# sed editing in place: -i (in a cluster too), macOS's -I, and --in-place or any prefix getopt
# takes for it (--in, --i).
def sed_in_place: "^-[a-zA-Z0-9]*[iI]|^--i(n(-(p(l(a(c(e)?)?)?)?)?)?)?(=|$)";
def seg_readonly:
  .head as $h | (ro_heads | index($h)) != null
  and (.head != "find" or (.args | any(test(find_writes)) | not))
  and (.head != "fd" or (.args | any(test("^-[A-Za-z0-9]*[xX]|^--exec")) | not))
  and (.head != "sed" or (.args | any(test(sed_in_place)) | not))
  and (((.head | IN("awk", "gawk")) | not) or (.args | any(test("inplace|system")) | not))
  and (.head != "git" or git_readonly)
  and (.head != "gh" or (gh_words as $gw | ($gw[0] // "") as $a0 | ($gw[1] // "") as $a1
       | (($a0 | test("^(pr|issue|run|release|repo|workflow|search|status|label|cache|ruleset|project|gist)$")) and ($a1 | test("^(view|list|checks|diff|status|watch|download|ls)$")))
         # (api: no word that may set a field, an input or the method, which pflag reads in a
         # cluster or with its value glued on, -iX DELETE, -fquery=..., -XPUT: gh_api_write_word)
         or ($a0 == "api" and (.args | any(test(gh_api_write_word)) | not) and (gh_api_hidden | not))
         or ($a0 == "auth" and $a1 == "status" and ((.args | join(" ")) | test("--show-token") | not))))
  and (.head != "chartroom" or ((.args[0] // "") | test("^(event|status|ls|show|peek|board|todo|version|help|resolve|doctor)$")))
  # (todo only lists: done, drop, keep and add tick, drop, keep or add the commander's asks)
  and (.head != "chartroom" or (.args[0] // "") != "todo" or (.args[1:] | all(IN("--json", "--all", "--color", "--no-color"))));

# A command's words as GNU's getopt reads them, up to `--`: <short> the option letters that take a
# value (glued, -ofile, or the next word: -o file, last in a cluster: -uo file), <long> the long
# options that do (--output=file, --output file, or any prefix of the name: --out file).
# {vals: [[option, value]], ops: [the index of each operand]}.
def getopt($short; $long):
  .args as $a
  | reduce range(0; $a | length) as $i ({skip: false, end: false, vals: [], ops: []};
      $a[$i] as $w
      | if .skip then .skip = false
        elif .end or $w == "-" or ($w | startswith("-") | not) then .ops += [$i]
        elif $w == "--" then .end = true
        elif ($w | startswith("--")) then
          ($w[2:] | split("=")[0]) as $k | ($w | contains("=")) as $eq
          | (if $eq then ($w | sub("^[^=]*="; "")) else ($a[$i + 1] // "") end) as $v
          | [$long[] | select(startswith($k))] as $m
          | if ($m | length) == 0 then . else .vals += [$m[] | ["--" + ., $v]] | .skip = ($eq | not) end
        else
          ($w[1:] | split("")) as $cs
          | (first(range(0; $cs | length) as $j | select(any($short[]; . == $cs[$j])) | $j) // null) as $j
          | if $j == null then .
            else ($w[($j + 2):]) as $g
              | .vals += [["-" + $cs[$j], (if $g != "" then $g else ($a[$i + 1] // "") end)]] | .skip = ($g == "") end
        end)
  | {vals, ops};

# sed's scripts: -e's, or else the first word that is no option, as GNU reads the words and as
# macOS does (no option past the first file; -i and -I take the next word: -i '' 's/a/b/' x; a
# long option is an error there). null for -f's file, a script the words do not show.
def sed_scripts:
  .args as $a
  | getopt(["e", "f", "l"]; ["expression", "file", "line-length"]) as $g
  | (reduce range(0; $a | length) as $i ({skip: false, end: false, e: [], op: null};
       $a[$i] as $w
       | if .end or .skip then .skip = false
         elif $w == "--" then .end = true | .op = ($a[$i + 1] // null)
         elif $w == "-" or ($w | startswith("-") | not) then .end = true | .op = $w
         elif ($w | startswith("--")) then .end = true | .dead = true
         else ($w[1:] | split("")) as $cs
           | (first(range(0; $cs | length) as $j | select($cs[$j] | IN("e", "f", "i", "I")) | $j) // null) as $j
           | if $j == null then .
             else ($w[($j + 2):]) as $v
               | .skip = ($v == "")
               | if $cs[$j] == "e" then .e += [if $v == "" then ($a[$i + 1] // "") else $v end]
                 elif $cs[$j] == "f" then .e += [null] else . end end
         end)) as $b
  | ($g.vals | map(select(.[0] | IN("-e", "--expression", "-f", "--file")))) as $ge
  | [($ge[] | if .[0] | IN("-f", "--file") then null else .[1] end),
     (if ($ge | length) == 0 and ($g.ops | length) > 0 then $a[$g.ops[0]] else empty end),
     (if $b.dead then empty else $b.e[], (if ($b.e | length) == 0 and $b.op != null then $b.op else empty end) end)];
# A sed script that only reads: commands from p, d, q, =, n, N, g, G, h, H, x, l, z, F, {}, labels
# and branches, and s/re/new/ with flags g, p, i, I, m, M or a number, each after an address (a line,
# $, /re/, first~step, a range, !). Never w, W, e, r, R, a, i, c, y or an s flag w or e, which write,
# run or read a file. A bracket in a regex holds no delimiter, backslash or nested bracket but
# [:class:], so GNU's sed and macOS's (which reads [/] as one) end the regex at the same place.
# A label (after :, b, t or T, past blanks) is read as GNU's read_label reads it: $, /, = and the
# like stay in it, so GNU runs the w in ta$a w FILE. GNU 4.10 ends it at a blank, ;, newline, } or
# #; another sed may keep } or # in it, and macOS's reads to the end of the line. So the label
# stops at any of them, and only }s and then a blank, ; or the end may come right after it: every
# reading then sees the same next command (ta}$a w FILE, ba}w /x/p and ta#x w FILE are cards).
def sed_reads:
  ("(?:\\\\[^\\n]|\\[\\^?\\]?(?:\\[:[a-z]+:\\]|[^\\]\\[\\\\\\n/])*\\]|[^\\\\\\[\\n/])*") as $re
  | ("(?:[0-9]+(?:~[0-9]+)?|\\$|/" + $re + "/[IM]*)") as $a1
  | ("(?:[0-9]+|\\$|/" + $re + "/[IM]*|[+~][0-9]+)") as $a2
  | ("s(?<d>[^\\\\\\n\\[\\]A-Za-z0-9 \\t])"
     + "(?:\\\\[^\\n]|\\[\\^?\\]?(?:\\[:[a-z]+:\\]|(?!\\k<d>)[^\\]\\[\\\\\\n])*\\]|(?!\\k<d>)[^\\\\\\[\\n])*\\k<d>"
     + "(?:\\\\[\\s\\S]|(?!\\k<d>)[^\\\\\\n])*\\k<d>[gpiImM0-9]*") as $s
  # y/abc/xyz/, and a, i or c's text, which runs to a newline without a \ before it
  | ("y(?<e>[^\\\\\\n])(?:\\\\[^\\n]|(?!\\k<e>)[^\\\\\\n])*\\k<e>(?:\\\\[^\\n]|(?!\\k<e>)[^\\\\\\n])*\\k<e>") as $y
  | ("[aic](?:[^\\\\\\n]|\\\\[\\s\\S])*") as $text
  | ("(?:#[^\\n]*|\\}|:[ \\t]*+[^\\s;}#]++(?=\\}*+(?:[\\s;]|\\z))|(?:" + $a1 + "(?:[ \\t]*,[ \\t]*" + $a2 + ")?)?(?:[ \\t]*!)?[ \\t]*"
     + "(?:" + $s + "|" + $y + "|" + $text + "|[pPdDnNgGhHxzF=]|[qQl](?:[ \\t]*[0-9]+)?|[btT][ \\t]*+[^\\s;}#]*+(?=\\}*+(?:[\\s;]|\\z))|\\{))") as $cmd
  # (each command atomic and each separator possessive: no backtracking to try on a long script)
  | test("\\A[ \\t\\n;]*+(?:(?>" + $cmd + ")[ \\t\\n;]*+)*\\z");
# An awk program that may write or run something: print or printf to a file (>) or a command (|),
# a command's output into getline, system(), gawk's coprocess (|&) and indirect calls (@f, which
# can name system), or a flag whose program, library or output file the words do not show (-f,
# -E, -i other than inplace, -l, -o, -p, -d, -D and their long names). Read on the text with the
# shell's quotes gone, so a literal | or > printed after print counts too.
def awk_writes:
  .args as $a
  | any(range(0; $a | length) as $i | $a[$i] as $w
      | if ($w | test("\\A--.")) then
          ($w[2:] | split("=")[0]) as $k
          | $k != "" and any(("file", "exec", "include", "load", "pretty-print", "profile", "dump-variables", "debug"); startswith($k))
            and ((($k | test("\\Ainc")) and (($w | sub("\\A[^=]*=?"; "") | if . == "" then ($a[$i + 1] // "") else . end) | test("\\Ainplace(\\.awk)?\\z"))) | not)
        elif ($w | test("\\A-[^-]")) then
          ($w[1:] | split("")) as $cs
          | (first(range(0; $cs | length) as $j | select($cs[$j] | IN("b", "c", "C", "g", "h", "I", "k", "M", "n", "N", "O", "P", "r", "s", "S", "t", "V") | not) | $j) // null) as $j
          | $j != null and ($cs[$j] | IN("F", "v", "e", "L") | not)
            and ($cs[$j] != "i" or ((($w[($j + 2):]) | if . == "" then ($a[$i + 1] // "") else . end) | test("\\Ainplace(\\.awk)?\\z") | not))
        else false end)
  or ($a | join("\n") | test("system|@|\\|&|print[\\s\\S]*?(>|(?<!\\|)\\|(?!\\|))") or (test("getline") and test("(?<!\\|)\\|(?!\\|)")));

# The files a command on the read-only list writes through its own words, each checked as a
# redirect's target is (in the work roots, never a control file): sort's -o and -T; uniq's or
# xxd's second file, and every word past their first (macOS reads `uniq in -c` as two files);
# tree's -o; yq's files when it edits in place; git's --output; gh's download -D and -O.
# /__unresolved__/(<what>)/<head>, under no root, is a write the words do not show (unres_kind): the file xargs adds to
# uniq, xxd or yq -i, yq --split-exp's files (named by an expression), tree -R's page in each
# directory, a sed script or awk program that may write or run something (sed_reads, awk_writes,
# read on the words' values: `sed "s'a'b'w f"` is an s with ' for its delimiter), and a flag that
# runs a program: rg --pre, --pre-glob or --hostname-bin, sort --compress-program, git grep -O
# with no command, git -c, --config-env or --exec-path or a GIT_ variable set on it, fd's -x or -X
# in a form the carrier reading does not take, ag --pager.
# Read on the words with the line's variables in place (`F=-o; sort $F ...`).
def ro_writes_named:
  .head as $h | .args as $a | ("/__unresolved__/(write)/" + $h) as $unk
  | ("/__unresolved__/(flag)/" + $h) as $flag | ("/__unresolved__/(script)/" + $h) as $script | ("/__unresolved__/(run)/" + $h) as $run
  | if $h == "sort" then
      getopt(["k", "o", "S", "t", "T"]; ["key", "output", "buffer-size", "field-separator", "temporary-directory", "files0-from", "random-source", "compress-program", "batch-size", "parallel"]).vals as $v
      | [$v[] | select(.[0] | IN("-o", "--output", "-T", "--temporary-directory")) | .[1]]
        + (if any($v[]; .[0] == "--compress-program") then [$run] else [] end)
    elif $h == "uniq" then
      (getopt(["f", "s", "w"]; ["skip-fields", "skip-chars", "check-chars"]).ops[0]) as $f
      | (if $f == null then [] else $a[($f + 1):] end) + (if .xargs then [$flag] else [] end)
    elif $h == "xxd" then
      # xxd reads one option a word, its value the next word (-c 8, -cols 8, --cols 8) or glued (-c8).
      (first(foreach range(0; $a | length) as $i ({skip: false, end: false, hit: null};
          if .skip then .skip = false
          elif .end or $a[$i] == "-" or ($a[$i] | startswith("-") | not) then .hit = $i
          elif $a[$i] == "--" then .end = true
          else .skip = ($a[$i] | sub("^--"; "-") | IN("-c", "-cols", "-g", "-groupsize", "-l", "-len", "-n", "-name", "-o", "-s", "-seek", "-R")) end;
          .hit | select(. != null))) // null) as $f
      | (if $f == null then [] else $a[($f + 1):] end) + (if .xargs then [$flag] else [] end)
    elif $h == "tree" then
      # Each letter of a cluster that takes a value takes the next word not yet taken (-oL f 2), and
      # a long option that takes one, without its =, the next word (--charset -L: -L is the charset;
      # tree reads the name from the start of the word, so --charsetX is --charset too). -L takes
      # digits glued to it and then no word, and the cluster goes on after them (-L1o f: f is -o's).
      reduce range(0; $a | length) as $i ({skip: 0, end: false, out: []};
        $a[$i] as $w
        | if .skip > 0 then .skip -= 1
          elif .end or $w == "-" or ($w | startswith("-") | not) then .
          elif ($w | startswith("--") and $w != "--") then
            .skip = (first(("charset", "filelimit", "timefmt", "sort", "compress", "gitfile", "infofile", "hintro", "houtro", "scheme", "authority") as $n
                       | select($w[2:] | startswith($n)) | if $w[(2 + ($n | length)):(3 + ($n | length))] == "=" then 0 else 1 end) // 0)
          elif $w == "--" then .end = true
          else [$w[1:] | scan("L[0-9]+|.")] as $cs | [$cs[] | select(IN("P", "I", "L", "o", "H", "T"))] as $vl
            | .out += [range(0; $vl | length) as $k | select($vl[$k] == "o") | ($a[$i + 1 + $k] // "")]
              + (if ($cs | index("R")) != null then [$unk] else [] end)
            | .skip = ($vl | length) end)
      | .out
    elif $h == "yq" then
      (($a | index("--")) // ($a | length)) as $dd
      | if ($a[:$dd] | any(test("^-[A-Za-z0-9]*s|^--split-exp"))) then [$unk]
        elif ($a[:$dd] | any(test("^-[A-Za-z0-9]*i|^--(inplace|in-)"))) then
          [$a[:$dd][] | select(startswith("-") | not)] + $a[($dd + 1):] + (if .xargs then [$flag] else [] end)
        else [] end
    elif $h == "sed" or $h == "awk" or $h == "gawk" then
      (if .vargs != null and (.vargs | length) == ($a | length) then .args = .vargs else . end)
      | if (if $h == "sed" then (sed_scripts | any(. == null or (sed_reads | not))) else awk_writes end) then [$script] else [] end
    elif $h == "rg" then
      if any($a[]; test("^--(pre|pre-glob|hostname-bin)(=|$)")) then [$run] else [] end
    elif $h == "fd" then
      # (the command after an exact -x, -X, --exec or --exec-batch, up to a ;, main's carrier
      # reading takes as typed (exec_spans), so its card names it: fd -x git push is outward. The
      # mark is for an exec flag it does not read: a bundle, -Hx, or --exec=...)
      (reduce range(0; $a | length) as $i ({in: false, hit: false};
         if .in then (if $a[$i] == ";" then .in = false else . end)
         elif ($a[$i] | IN("-x", "-X", "--exec", "--exec-batch")) then .in = true
         elif ($a[$i] | test("^-[A-Za-z0-9]*[xX]|^--exec")) then .hit = true
         else . end)).hit as $hit
      | if $hit then [$run] else [] end
    elif $h == "ag" then
      if any($a[]; test("^--pag(e(r)?)?(=|$)")) then [$run] else [] end
    elif $h == "git" then
      # (after git's own -C <dir>, which it runs in, a relative --output is in <dir>. The options
      # before the subcommand are walked as git_sub_at walks them, with git_vopts, so a value such
      # as --attr-source's never ends the walk before a later -C)
      ({i: 0, d: null} | until(.i >= ($a | length) or ($a[.i] | startswith("-") | not);
          if $a[.i] == "-C" then (($a[.i + 1] // "") as $c | .d = (if $c == "" then .d elif .d == null or ($c | test("\\A[/~]")) then $c else .d + "/" + $c end)) | .i += 2
          elif ($a[.i] | IN(git_vopts[])) then .i += 2 else .i += 1 end) | .d) as $cd
      | [range(0; $a | length) as $i | $a[$i]
         | if . == "--output" then ($a[$i + 1] // "") elif startswith("--output=") then ltrimstr("--output=") else empty end
         | if $cd == null or test("\\A[/~]") then . else $cd + "/" + . end]
        # (git that does more than read has its own checks for these, and its grants)
        + (if git_readonly
              and ((.env | any(startswith("GIT_") and (test("^GIT_PAGER=(cat)?$") | not)))
                   or ($a[:git_sub_at] | any(test("^(-c|--config-env|--exec-path)")))
                   # (a command given in the word, -O<cmd>, -iO<cmd> or --open-files-in-pager=<cmd>,
                   # main's carrier reading takes as typed (git_carriers), so its card names it; the
                   # mark is for a pager it does not read: -O alone, a bundle such as -3O..., or the
                   # long option with no command)
                   or (git_sub as $g | $g.sub == "grep"
                       and ($g.sargs | any(
                             (test("^-[A-Za-z0-9]*O") and ((test("^-[A-Za-z]*O") and (sub("^-[A-Za-z]*?O"; "") != "")) | not))
                             or (sub("=.*$"; "") as $k | ($k | length) >= 4 and ("--open-files-in-pager" | startswith($k))
                                 and ((contains("=") and (sub("^[^=]*="; "") != "")) | not))))))
           then [$run] else [] end)
    elif $h == "gh" and ((gh_words[1] // "") == "download") then
      [range(0; $a | length) as $i | $a[$i]
       | if test("^--(dir|output)$") then ($a[$i + 1] // "")
         elif test("^--(dir|output)=") then sub("^--[a-z]+="; "")
         elif test("^-[A-Za-z0-9]*[DO]") then (sub("^-[A-Za-z0-9]*?[DO]=?"; "") as $g | if $g == "" then ($a[$i + 1] // "") else $g end)
         else empty end]
    else [] end;
# git's subcommands that take --output, and grep's -O (with ro_flag_heads, above, and gh only to
# download: the read-only commands a flag can make write or run something).
def git_flag_subs: ["diff", "diff-tree", "diff-index", "diff-files", "log", "show", "whatchanged", "blame", "annotate", "grep", "rev-list", "shortlog", "reflog", "stash", "format-patch", "range-diff"];
# ... and, for one of those, a write the words do not show: xargs may add the flag from its input
# (`echo -o ~/.zshrc | xargs sort`, `xargs -I{} sort -o {}`), as may a word the policy cannot read
# (`sort $(echo -o) ~/.zshrc`; for git, one naming its subcommand, or for git that only reads one
# before it: git that does more already cards a word it cannot read). Without its
# quoted text (a command the reader built itself), any word with a $ or ` counts.
def ro_writes:
  ro_writes_named as $w | .head as $h | .args as $a
  | ("/__unresolved__/(flag)/" + $h) as $flag
  # (only word_heads may hide one: for others the words are not read)
  | ((if ($h | IN(word_heads[]) | not) then []
     elif .rargs != null and (.rargs | length) == ($a | length) then
       (.refs == true) as $refs | .rargs as $r | (if $h == "git" then git_sub_at else -1 end) as $gk
       | (if $h == "git" then val_at else [] end) as $va
       | ($r | map(word_mark($refs))) as $m
       | [range(0; $r | length) as $i
          # (gh's words, and sed's or awk's, whose script is read as text: any expansion)
          | if ($h | IN("gh", "sed", "awk", "gawk")) then ($r[$i] | exp_word)
            else ($m[$i] | hidden_mark)
              # (a word of nothing moves the next into the value of the option before it)
              or ($h != "git" and $m[$i] == "\u0003" and $i > 0 and ($m[$i - 1] | startswith("-")))
              # (uniq and xxd write their second file: a glob may name more than one)
              or (($h | IN("uniq", "xxd")) and ($m[$i] | test("[*?]|\\[.*\\]")))
            end]
       # git's words up to its subcommand: any expansion (git $(echo -c) ..., git pu"$x"), but for
       # an option's value (val_at: git -C "$DIR" status), which a value the policy cannot read
       # as one word already cards (valx)
       | if $h == "git" then [range(0; $r | length) as $i | if ($i | IN($va[])) then false elif $i <= $gk then ($r[$i] | exp_word) else .[$i] end] else . end
     # (without them: any word with a $ or `, and one over word_cap, which seg_words leaves unread,
     # so a long operand never turns the check off: sort -[o] ~/.zshrc x <5000 characters>)
     else [$a[] | test("[$`]") or length > word_cap] end)
     # (find's primaries that take the next word as their value, whatever it is (find_vals): a
     # pattern in find . -name "$PAT" is never a primary; but for -fprint, -fprint0 and -fls, whose
     # value is the file they write)
     | if $h == "find" then
         ($a | find_vals | map(select(. > 0 and ($a[. - 1] | IN("-fprint", "-fprint0", "-fls") | not)))) as $fv
         | [range(0; length) as $i | if ($i | IN($fv[])) then false else .[$i] end]
       else . end) as $hw
  | (if $h == "git" then
       git_sub_at as $k
       | (.xargs or any($hw[]; .))
         and (($hw[$k] // false) or (git_readonly and (any($hw[:$k][]; .) or (git_sub.sub | IN(git_flag_subs[])))))
     elif $h == "gh" then (.xargs or any($hw[]; .)) and ((gh_words[1] // "") == "download")
     else (.xargs or any($hw[]; .)) and ($h | IN(ro_flag_heads[])) end) as $hide
  | $w + (if ($hide or (.xargs and ($w | length) > 0)) and ($w | any(. == $flag) | not) then [$flag] else [] end);
# What a marker of ro_writes says the policy could not read, as a card says it; null for any other path.
def unres_kind:
  (capture("^/__unresolved__/\\((?<t>[a-z]+)\\)/") | {flag: "a flag the policy cannot read", script: "a script the policy cannot read",
     run: "a flag that runs a program", write: "a write the policy cannot read",
     equals: "a word zsh reads as a program's path (=cmd)"}[.t]) // null;
# A command whose words write only where a redirect may on a line an "always" covers: nowhere, or a
# device (/dev/null).
def ro_writes_plain: ro_writes | all(IN(dev_roots[]) or startswith("/dev/fd/"));

def mutating: ["rm","mv","cp","ln","chmod","tee","touch","mkdir","rmdir","patch","sed","perl"];

# $VAR and ${VAR} replaced by the values a line assigned before (S=/tmp/x; cat $S/a), $HOME and
# $PWD; what is left with a $ in it is not trusted.
# (${N}p is 5p: a brace ends the name, so the next character may be one a name holds. An unbraced
# name followed by : or [ is left as written: zsh reads $F:t, $F:s#a#b# or $F[2,3] as a modifier or
# a subscript of F's value, which may be -o or another path.)
def expand_vars($v): reduce ($v | keys[]) as $k (.; if $v[$k] == null then . else gsub("\\$(?:\\{" + $k + "\\}|" + $k + "(?![A-Za-z0-9_:\\[]))"; $v[$k]) end);
# (A value may hold newlines: `X="a<newline>b"`. A word that is no assignment changes nothing.)
def assign($v; $kv):
  ([$kv | capture("^(?<k>[A-Za-z_][A-Za-z0-9_]*)=(?<v>[\\s\\S]*)$")] | first) as $a
  | if $a == null then .
    # (a git_sha_subs substitution is kept apart, under \u0001<name>, for word_vars alone)
    elif ($a.v | test("`|\\$\\(")) then .[$a.k] = null | .["\u0001" + $a.k] = (if ($a.v | test("\\A" + git_sha_subs + "\\z")) then $a.v else null end)
    else .[$a.k] = ($a.v | expand_vars($v)) | .["\u0001" + $a.k] = null end;
# The names a command may give a value the line does not show (for, select, read, printf -v,
# mapfile, getopts, let, unset, and declare, typeset or local with a flag: -n makes a name another's)
# lose what the line assigned them before. A sourced file or eval may set any: all are lost.
def var_sets:
  .head as $h | .args as $a
  # (an element sets the name too: printf -v 'F[0]' sets F, which is F[0])
  | if ($h | IN("for", "select", "read", "mapfile", "readarray", "getopts", "unset", "vared", "zparseopts", "wait")) then [$a[] | select(test("^[A-Za-z_][A-Za-z0-9_]*(\\[[\\s\\S]*\\])?$")) | sub("\\[[\\s\\S]*$"; "")]
    elif ($h | IN("declare", "typeset", "local")) then
      (if ($a | any(test("^[-+]"))) then [$a[] | capture("^(?<n>[A-Za-z_][A-Za-z0-9_]*)(=|\\[|$)").n] else [$a[] | select(test("^[A-Za-z_][A-Za-z0-9_]*$"))] end)
    elif $h == "let" then [$a[] | scan("[A-Za-z_][A-Za-z0-9_]*")]
    elif ($h | IN("printf", "print")) then [range(0; $a | length) as $i | $a[$i] | if . == "-v" then ($a[$i + 1] // empty) elif test("^-v[A-Za-z_]") then .[2:] else empty end | sub("\\[[\\s\\S]*$"; "")]
    # (zsh's set -A NAME words, or +A, sets the array NAME: $NAME is its first word)
    elif $h == "set" then [range(0; $a | length) as $i | select($a[$i] | test("^[-+][A-Za-z]*A")) | ($a[$i + 1] // empty) | select(test("^[A-Za-z_][A-Za-z0-9_]*$"))]
    else [] end;
# A command that may set a name the line does not show, one an expansion gives where a name goes
# (export $(cat f), declare "$X", printf -v "$N" ..., read $N, for $N in ...): it may be any.
def sets_hidden:
  .head as $h | .args as $a
  | if ($h | IN("export", "declare", "typeset", "local", "readonly", "integer", "float")) then any($a[]; test("[$`]") and (test("^[A-Za-z_][A-Za-z0-9_]*\\+?=") | not))
    elif ($h | IN("for", "select")) then (($a[0] // "") | test("[$`]"))
    elif ($h | IN("printf", "print")) then any(range(0; $a | length) as $i | $a[$i] | if . == "-v" then ($a[$i + 1] // "") elif startswith("-v") then .[2:] else "" end; test("[$`]"))
    elif ($h | IN("read", "mapfile", "readarray", "getopts", "vared", "zparseopts")) then any($a[]; test("[$`]") and (startswith("-") | not))
    elif $h == "set" then any(range(0; $a | length) as $i | select($a[$i] | test("^[-+][A-Za-z]*A")) | ($a[$i + 1] // ""); test("^[A-Za-z_][A-Za-z0-9_]*$") | not)
    else false end;
def forget($s):
  if ($s.head | IN(".", "source", "eval")) or ($s | sets_hidden) or ($s | name_unread) then map_values(null)
  else reduce ($s | var_sets[]) as $n (.; .[$n] = null | .["\u0001" + $n] = null) end;
# zsh's arrays tied to the variable of the same name in capitals: path=(/x) sets PATH.
def tied_names: ["PATH", "CDPATH", "FPATH", "MANPATH", "MAILPATH", "MODULE_PATH", "FIGNORE", "PSVAR", "WATCH", "ZSH_EVAL_CONTEXT"];
# A line's text with each backslash-newline (a line continuation: the shell joins the two lines, so
# F\<newline>=x is F=x) as \u0002, for the counts below (assign_count, sure_names), which let one
# stand anywhere inside what they count. Not dropped: one in a comment or in single quotes joins
# nothing, and dropped it would glue a word onto the name (# X\<newline>F=x would read XF=x).
def cont_mark: if test("\\\\\n") then gsub("\\\\\n"; "\u0002") else . end;
# The regex for a literal <s> (a name, letters, digits and _) where a cont_mark may stand between
# any two of its characters (<f>, the text holds one), and what goes between the parts of a form.
def cont_lit($f): if $f then [explode[] | [.] | implode] | join("\u0002*") else . end;
def cont_gap($f): if $f then "\u0002*" else "" end;
# How often a line's text assigns <name>: NAME=, NAME+=, NAME[...]=, ${NAME=...}, ${NAME:=...} and
# zsh's ${NAME::=...}, anywhere (in quotes, a $(...), a heredoc, a comment), and for a tied name,
# its zsh array too. On a line's cont_mark text, one split by a line continuation counts.
def assign_count($n):
  contains("\u0002") as $f | cont_gap($f) as $j
  | (if ($n | IN(tied_names[])) then "(?:" + ($n | cont_lit($f)) + "|" + ($n | ascii_downcase | cont_lit($f)) + ")" else ($n | cont_lit($f)) end) as $p
  | (if $f then "(?:\\([^)]*\\)|[=^~\u0002])*" else zsh_sub_pfx end) as $z
  | [match("(?<![A-Za-z0-9_])" + $p + "(?:" + $j + "\\[[^\\]]*\\])?" + $j + "\\+?" + $j + "=|\\$" + $j + "\\{" + $z + $p + "(?:" + $j + "\\[[^\\]]*\\])?" + $j + "(?::" + $j + "){0,2}="; "g")] | length;
# The variables of <sure> (sure_names) whose value is a word as written (not empty, and no blank,
# glob, quote, paren or expansion) or a git_sha_subs substitution: what a word that holds one is.
def word_vars($sure):
  . as $v
  | reduce ($sure[] | select($v[.] != null or ($v["\u0001" + .] // null) != null)) as $k ({};
      if ($v["\u0001" + $k] // null) != null then .[$k] = $v["\u0001" + $k]
      elif ($v[$k] | type) == "string" and ($v[$k] | test("\\A[^\\s*?\\[\\]()$`'\"\\\\]+\\z")) then .[$k] = $v[$k]
      else . end);
# Heads that never set a variable of the line's shell: the read-only tools but the builtins among
# them that may (printf -v, read, export, set -A, wait -p, zsh's test and [[ evaluating arithmetic,
# a loop, and stat, a zsh builtin with -A once zsh/stat is loaded), and cd, which sets only PWD and
# OLDPWD (shell_names).
def sure_heads:
  (ro_heads - ["printf", "export", "unset", "set", "local", "read", "wait", "exit", "return", "break", "continue", "shift", "for", "case", "esac", "in", "done", "fi", "then", "do", "test", "[", "[[", "]]", "stat"])
  + ["", "cd"];
# Names the shell sets on its own (`_` after every command, PWD on cd, REPLY on read, ...).
def shell_names:
  ["_", "PWD", "OLDPWD", "REPLY", "OPTARG", "OPTIND", "IFS", "SECONDS", "RANDOM", "SRANDOM", "LINENO", "HISTCMD", "COLUMNS", "LINES", "BASH_REMATCH", "MATCH", "MBEGIN", "MEND", "EPOCHSECONDS", "EPOCHREALTIME", "BASHPID", "PPID", "UID", "EUID", "SHLVL", "ERRNO", "TTYIDLE", "STATUS", "ARGV", "PIPESTATUS"];
# The names whose value a line's own assignments tell, for the tracking that resolves its
# redirects, paths and cd targets (bash_tracked_writes, bash_local_wr): {NAME: true} for each
# whose every assignment on the line (assign_count) always runs, in the line's own shell, before
# what follows it. Such an assignment is a command of assignments alone (or export, declare,
# typeset or readonly with NAME=value words and no flag) at the start of a list on the line's top
# level (its start, or after ; & or a newline), followed by ; && || a newline or the end. So none
# of these is:
# - one that may not run: after && or || (`false && F=x`), in an if, a loop, a case, a { } group or
#   a function's body;
# - one that runs in another shell: in (...) or $(...), in a pipe (`F=x | true`; zsh runs a pipe's
#   last part in the line's shell, bash does not) or in the background (`F=x &`);
# - one that only a command sees (`F=x cmd`, `F=x sh -c '...'`), or one in text a builtin runs
#   later or elsewhere (eval's or a trap's, a heredoc);
# - +=, an array or an element (F=(...), F[1]=x), ${F:=x} or arithmetic ((F=1)).
# Nor is a name the line makes read-only (readonly F, declare -r F: a later F=x fails and leaves
# the value), nor one the shell sets itself (shell_names: PWD). HOME, CHARTROOM_HOME, CR_HOME and
# PWD keep the value the policy starts them with only while the line never assigns them.
# (<l>: the line read, sh_read)
def var_trust($l; $cmd):
  if ($cmd | test("=") | not) then {HOME: true, CHARTROOM_HOME: true, CR_HOME: true, PWD: true}
  else
    ($l | sh_groups) as $gs
    | reduce range(0; $gs | length) as $j ({d: 0, lost: false, n: {}, ro: []};
        $gs[$j] as $g | (($gs[$j + 1] // {sep: ""}).sep) as $next | (($g.t[0] // "") | unq) as $h
        # (past a backtick, a function's definition, f() ..., whose body runs when it is called,
        # or a case, whose patterns end in ): nothing is sure)
        | (if ($g.sep | test("`|\\(\\)")) or ($h | IN("case", "esac", "function", "coproc")) then .lost = true else . end)
        | .d += ([$g.sep | scan("[({]")] | length) - ([$g.sep | scan("[)}]")] | length)
        | (if .d < 0 then .lost = true else . end)
        | ((.lost | not) and .d == 0
           and ($g.sep | gsub("[(){}\n]"; "") | test("\\||&&") | not)
           and ($next | test("\\A(;(?!;)|&&|\\|\\||\\n|\\z)"))) as $ok
        | (if $ok and ($g.t | length) > 0 and ($g.t | all(test("\\A[A-Za-z_][A-Za-z0-9_]*="))) then [$g.t[] | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)=").k]
           elif $ok and ($h | IN("export", "declare", "typeset", "readonly")) and ($g.t[1:] | all(unq | test("\\A[A-Za-z_][A-Za-z0-9_]*="))) then [$g.t[1:][] | unq | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)=").k]
           else [] end) as $ks
        | reduce $ks[] as $k (.; .n[$k] += 1)
        | (if $h == "readonly" or (($h | IN("declare", "typeset", "local", "export", "integer", "float")) and any($g.t[1:][]; unq | test("^-[A-Za-z]*r")))
           then .ro += [$g.t[1:][] | unq | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)(=|\\z)").k] else . end)
        | (if ($h | IN("if", "while", "until", "for", "select")) then .d += 1 elif ($h | IN("fi", "done")) then .d -= 1 else . end))
    | . as $st | ($cmd | cont_mark) as $ct
    | reduce ((($st.n | keys[]), "HOME", "CHARTROOM_HOME", "CR_HOME", "PWD") | select(IN($st.ro[]) | not)) as $k ({};
        ($ct | assign_count($k)) as $c
        | if ($k | IN(shell_names[])) then (if $c == 0 then .[$k] = true else . end)
          elif $c == ($st.n[$k] // 0) then .[$k] = true else . end)
  end;
# A line's tracked variables with no value for the names var_trust does not trust.
def untrust($vt): with_entries(if $vt[.key | ltrimstr("\u0001")] == true then . else .value = null end);
# var_trust counts the assignments the text shows; the tracking forgets a name a builtin sets
# (var_sets: printf -v F, read F, for F in, unset F, ...) only from that builtin on. A loop runs its
# body again, and a function runs where it is called, so the builtin may run before a read the
# text puts first: F=/tmp/x; for i in 1 2; do echo hi > $F; printf -v F %s ~/.zshrc; done. So a
# name any command of the line sets so is trusted nowhere on it, and none is on a line where one
# may set a name it does not show (., source, eval, sets_hidden, name_unread) or a nameref may set
# another (declare -n r=F; r=~/.zshrc). <segs>: all the line's commands.
def trust_builtins($segs):
  if any($segs[]; (.head | IN(".", "source", "eval")) or sets_hidden or name_unread
                  or ((.head | IN("declare", "typeset", "local")) and any(.args[]; test("^-[A-Za-z]*n")))) then {}
  else ([$segs[] | var_sets[]] | unique) as $b | with_entries(select(.key | IN($b[]) | not)) end;
# var_trust counts the NAME= its text shows; the tracking assigns from the words the reader takes,
# quotes removed and $'...' decoded, and the shell sees past a quote too. So a name stays trusted
# only while neither shows more: no more of <segs>' words (every command's, a $(...)'s and a
# script's too) set it than the text's NAME= (F"="x, "F"=x, F\=x, F$'\x3d'x and F""=x are each a
# word F=x that the text does not show as F=, and none is the shell's assignment), and the text with
# its quotes and backslashes taken out and its $'...' decoded shows as many NAME= as it does.
# (<cmd>: the line's text)
def trust_words($segs; $cmd):
  if length == 0 then . else
  ($cmd | cont_mark) as $ct
  | ($ct | gsub("\\$'(?<b>(?:[^'\\\\]|\\\\[\\s\\S])*)'"; .b | ansi_val) | gsub("[\"'\\\\]"; "")) as $ft
  | [$segs[] | ((.env // [])[], (.path // ""), (.args // [])[]) | strings | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)(?:\\[[^\\]]*\\])?\\+?=").k] as $wk
  | with_entries(.key as $k
      | ($ct | assign_count($k)) as $c
      | select(([$wk[] | select(. == $k or (($k | IN(tied_names[])) and . == ($k | ascii_downcase)))] | length) <= $c
               and ($ft | assign_count($k)) == $c))
  end;
# The names whose value the line's tracking is sure of where they are used, for rule (b): ones the
# line assigns once, in a command of their own at the start of a list (the line's start, or after ;
# or a newline) that runs in the line's shell (no | or & after it), to a value with no $ but a whole
# git_sha_subs substitution; and HOME and the like when the line assigns none. "Once" is read from
# the text: any NAME=, NAME+= or NAME[...]= anywhere (in a quote, a $(...), a trap's text, another
# letter case for zsh's tied path/PATH) counts. None on a line where something else may set one:
# - a command other than a read-only tool that sets nothing (sure_heads);
# - a group, a subshell, a function, a loop, an if or a case, whose bodies may run or not
#   (`false && F=x`, `(F=x)`, `F=x | true`, `if ...; then F=x; fi` leave F as it was);
# - ${F:=x}, ${F::=x}, bash's ${ cmd; }, arithmetic ($((F=1)), ((...)), $[...]) and an array or
#   element assignment (=(...), A[i]=x, whose subscript is arithmetic).
def sure_names($cmd; $segs):
  # (counted on the text as written, a line continuation anywhere in the form: cont_mark)
  ($cmd | cont_mark) as $ct | ($ct | contains("\u0002")) as $f | cont_gap($f) as $j
  | def sets($n): [$ct | match("(?<![A-Za-z0-9_])" + ($n | cont_lit($f)) + "(?:" + $j + "\\[[^\\]]*\\])?" + $j + "\\+?" + $j + "="; "gi")] | length;
  ($cmd | sh_read | sh_groups) as $gs
  | if ($gs | any(.sep | test("[(){}`]")))
       or ($gs | any((.t[0] // "") | IN("if", "then", "elif", "else", "fi", "while", "until", "do", "done", "case", "esac", "for", "select", "function", "coproc", "{", "}", "!")))
       or ($segs | any((.head // null) as $h | ($h | IN(sure_heads[])) | not))
       or any($cmd, ($ct | gsub("\u0002"; "")); test("\\$\\(\\(|\\(\\(|\\$\\[|\\$\\{[^}]*=|\\$\\{[\\s|]|=\\(|[A-Za-z_][A-Za-z0-9_]*\\[[^\\]]*\\]\\+?="))
    then []
    else
      [range(0; $gs | length) as $j | $gs[$j] as $g | ($gs[$j + 1].sep // "") as $next
       | select(($g.sep | test("\\A;?\\n*\\z")) and ($next | test("\\A(;|&&|\\|\\|)?\\n*\\z")) and ($g.t | length) > 0
                and ($g.t | all(test("\\A[A-Za-z_][A-Za-z0-9_]*=") and (capture("\\A[A-Za-z_][A-Za-z0-9_]*=(?<v>[\\s\\S]*)\\z").v | (test("[$`]") | not) or test("\\A" + git_sha_subs + "\\z")))))
       | $g.t[] | capture("\\A(?<k>[A-Za-z_][A-Za-z0-9_]*)=").k] as $gn
      | ([$gn[] | select(sets(.) == 1)] + [("HOME", "CHARTROOM_HOME", "CR_HOME") | select(sets(.) == 0)])
      | [.[] | select((ascii_upcase | IN(shell_names[])) | not)] | unique
    end;
# A line on which a word's variables (word_vars) and git's ref substitutions (git_sha_subs) read as
# they look: one that defines no function (a function called later may set any variable, and one
# named git prints what it likes).
def line_words_ok: test("(^|[^A-Za-z0-9_$])function[ \\t]|[A-Za-z0-9_.:-][ \\t]*\\([ \\t]*\\)") | not;
# A command's words with the line's variables in: args by expand_vars; with <ok> (line_words_ok, and
# no IFS set on the line, which would split them), refs for word_mark, and each word as written
# (rargs) by word_vars(<sure>), with its value (vargs) to match, but for one with a ' or a \ in it
# (`S=/tmp/scr; sort -o $S/out x` reads its word as /tmp/scr/out; `N=5; sed -n "${N}p" x` as 5p).
def seg_vars($vars; $ok; $sure):
  .args |= map(expand_vars($vars))
  | ($ok and ($vars | has("IFS") | not)) as $ok
  | .refs = $ok
  | if $ok and .rargs != null then
      ($vars | word_vars($sure)) as $wv | (.vargs != null and (.vargs | length) == (.rargs | length)) as $hv
      | [range(0; .rargs | length) as $i | .rargs[$i] as $r
         | if ($r | test("['\\\\]")) or ($r | test("[$`]") | not) then {r: $r, v: (if $hv then .vargs[$i] else null end)}
           else ($r | expand_vars($wv)) as $n
             | {r: $n, v: (if $hv | not then null elif $n == $r then .vargs[$i] else ($n | gsub("\""; "")) end)} end] as $x
      | .rargs = [$x[].r] | (if $hv then .vargs = [$x[].v] else . end)
    else . end;
# Which directories each command of a line may run in. For each of the line's first commands:
# "start" for the first of a list (the line's start, or after ; & or a newline), "and" for one
# joined to the one before by && alone, "no" past a list's first || or pipe. A cd at "start" or
# "and" moves the "and" commands after it there; any other cd may or may not have moved the shell
# (`true || cd x && w`, `a | cd x && w`), and so may one not written as a plain cd or pushd
# (`env cd x` runs /usr/bin/cd, `! cd x && w` runs w when cd failed): it is "no". The steps stop
# at the first group, subshell or nested command ($(...), sh -c, eval), and every command past
# them, or past the steps, is "no": it may run in any directory the line has named. (They read the
# line as segments does: `echo \; cd x` and a comment's `; cd x` are not lists.)
def cd_steps_read:
  sh_groups
  | reduce .[] as $g ({out: [], run: false, stop: false};
      if .stop then .
      else
        ($g | segments(0)) as $ss
        | (if (.out | length) == 0 then (if $g.sep == "" then "start" else null end)
           elif ($g.sep | test("[(){}`]")) then null
           elif ($g.sep | test("^&&\n*$")) then (if .run then "and" else "no" end)
           elif ($g.sep | test("^[;&\n]\n*$")) then "start"
           else "no" end) as $k
        | if $k == null or ($ss | length) == 0 then .stop = true
          else
            (if ($ss[0].head | IN("cd", "pushd")) and ($g.t[0] | IN("cd", "pushd") | not) then "no" else $k end) as $k
            | .out += [$k] | .run = ($k != "no")
            | if ($ss | length) > 1 then .stop = true else . end
          end
      end)
  | .out;
def cd_steps: sh_read | cd_steps_read;
# A Bash call's line, read once for the whole decision: its commands and cd steps.
def bash_read: (.input.command // "") as $c | ($c | sh_read) as $l | {segs: ($l | line_segments), steps: ($l | cd_steps_read), trust: var_trust($l; $c)};
# The most directories a line may name before its directory is unknown: each relative cd after a
# ; or || runs from every one named before it, so they could double with each cd.
def cd_most: 16;
# Where a cd or pushd goes, or null when the line cannot tell: $X or $(...), a quoted backslash, -, ~- or ~user, a stack entry
# (+1, -2), a pushd that swaps, two operands (zsh's `cd old new` swaps words of the path), or a
# CDPATH anywhere on the line.
def cd_target($cdpath):
  [.args[] | select(startswith("-") | not)] as $o
  | if $cdpath or ($o | length) > 1 or (.args | any(. == "-" or test("^[+-][0-9]+$"))) or (.head == "pushd" and ($o | length) == 0) then null
    else ($o[0] // "~") | if test("[$`\\\\]") or test("^~[^/]") then null else . end end;

def cr_home($R):
  if (($R.permits // "") | test("/permits/?$")) then ($R.permits | sub("/permits/?$"; "")) else "" end;
def init_vars($R):
  cr_home($R) as $ch
  | {HOME: $R.user_home} + (if $ch != "" then {CHARTROOM_HOME: $ch, CR_HOME: $ch} else {} end);

# Every command of the line is local, except the <covered> ones a grant already answers for (their
# redirects are still checked). <wr> is the allowed work roots (work_roots($R), or widened by a
# standing ruling's allow_roots). A relative path must be inside them from every directory the
# command may run in (cd_steps). A cd whose candidates leave the roots does not fail the line unless
# a non-readonly command or redirect actually runs there.
def bash_local_wr($R; $covered; $wr):
  (.input.command // "") as $cmd
  | ($cmd | line_words_ok) as $wok
  # (A soft command, what bare pnpm, yarn or bun or a launcher may run (launched), counts only by
  # the classes above the local rule when the policy does not list its program: a script name or
  # an unlisted tool stays local. One it lists (rw_heads: git, rm, curl, ...) meets its rules here
  # as if typed: npx git branch -D main is not local.)
  | (._bash.segs // ($cmd | segments)) as $all_segs
  | [$all_segs[] | select(((.soft // false) and (.head as $hd | rw_heads | index($hd)) == null) | not)] as $segs
  # (a line with no $ has no word that reads a variable: skip reading the line again)
  | (if ($cmd | test("[$]")) then sure_names($cmd; $all_segs) else [] end) as $sure
  | (._bash.steps // ($cmd | cd_steps)) as $steps
  | ((._bash.trust // var_trust($cmd | sh_read; $cmd)) | trust_builtins($all_segs) | trust_words($all_segs; $cmd)) as $vt
  # (a package a fetching launcher runs under a wrapper's name, npx time npm test: never local)
  # (nor a command past a prefix that is not NAME=value, A+=1 npm test or env 'x y=1' npm test, nor
  # one on its own, HISTFILE+=x; ls: the reader takes it as the assignment it is, to read the
  # command after it, and it stays unlisted, as before the reader took it)
  | ($R.cwd | under_any($wr)) and ($segs | length) > 0 and ($segs | all((.pkg // false) | not))
    and ($segs | all((.env // []) | all(test("\\A[A-Za-z_][A-Za-z0-9_]*="))))
    and (reduce range(0; $segs | length) as $i ({cwds: [$R.cwd], seen: [$R.cwd], ok: true, v: (init_vars($R) | untrust($vt))};
      $segs[$i] as $s | ($steps[$i] // "no") as $st
      | (if $st == "and" then . else .cwds = .seen end)
      | .v.PWD = (if $vt.PWD == true and (.cwds | length) == 1 then .cwds[0] else null end)
      # assignments: VAR=value on its own (not a VAR=value prefix, which its own words do not see),
      # or after export/declare/typeset/local/readonly
      | reduce (($s.env[]? | select($s.head == "")), (if ($s.head | IN("export", "declare", "typeset", "local", "readonly")) then $s.args[] | select(test("^[A-Za-z_][A-Za-z0-9_]*=")) else empty end)) as $kv (.; .v = (.v | assign(.; $kv) | untrust($vt)))
      | .v = (.v | forget($s))
      | (.v) as $vars | (.cwds) as $cs
      # its redirects, and the files a read-only command's words write (sort -o), with the line's
      # variables
      | if (.ok | not) then .
        elif (($s.redirs | map(expand_vars($vars))) + ($s | seg_vars($vars; $wok; $sure) | ro_writes)
              | any(. as $p | ($p | test("[$`]")) or ($cs | all(. as $c | $p | resolve($c; $R.user_home) | under_any($wr + dev_roots)) | not))) then .ok = false
        elif $s.head == "" or $s.head == "export" then .
        # A command a grant covers runs where the task works, from every directory it may run in:
        # git and gh act on the repository there (push-branch, open-pr, merge-auto, comment-pr), so
        # only in the task's worktree; a production read in the work roots. Then only the files it
        # writes are still checked (curl -o).
        elif any($covered[]; . == $s) then
          (if (($s.head | IN("git", "gh")) and ($cs | all(under($R.worktree // "")) | not)) or ($cs | all(under_any($wr)) | not) then .ok = false
           elif ($s | curl_out_files | all(expand_vars($vars) as $p | ($p | test("[$`]") | not) and ($cs | all(. as $c | $p | resolve($c; $R.user_home) | under_any($wr + dev_roots))))) then . else .ok = false end)
        else
          ($s | .path |= expand_vars($vars) | seg_vars($vars; $wok; $sure)) as $s
          | if false then .
      elif ($s.head | IN("cd", "pushd")) then
        ($s | cd_target($cmd | test("cdpath"; "i"))) as $d
        | if $d == null then .ok = false
          else ([$cs[] | . as $c | $d | resolve($c; $R.user_home)] | unique) as $ns
            | if ((.seen + $ns | unique | length) <= cd_most) then .seen = (.seen + $ns | unique) | .cwds = (if $st == "no" then .seen else $ns end) else .ok = false end end
      elif ($s.head == "popd") or ($s.path | test("[$`]")) then .ok = false
      # Any command (including reads) running when a candidate directory lies outside the work roots
      # is not local (a trailing `cd ..` with nothing after it stays allowed).
      elif ($cs | all(under_any($wr)) | not) then .ok = false
      elif ($s | seg_readonly) then .
      # A command that changes things, given a word the line cannot resolve ($X, $(...)): unknown.
      elif ($s.args | any(test("[$`]") and (test("[[:space:]]") | not))) then .ok = false
      # A script or binary inside the work roots (scripts/check.sh, ./gradlew, bin/tool): the
      # worktree's own code, like `node script.js`; its path arguments are still checked below.
      # (Not a scoped package a runner launches, @scope/pkg, which only looks like a path.)
      elif (($s.path | test("/")) and ($s.path | startswith("@") | not) and ($cs | all(. as $c | $s.path | resolve($c; $R.user_home) | under_any($wr))) and ($R.worktree != "")) | not and (rw_heads | index($s.head)) == null then .ok = false
      elif $s.xargs and (mutating | index($s.head)) then .ok = false
      # Code given inline (python3 -c, node -e, a heredoc or stdin) is code this policy cannot read:
      # it could push or deploy as easily as a script could. (A script file in the worktree still
      # passes, like the tests the brief allows: that is the worktree's own code.)
      elif ($s.head | test("^(python[0-9.]*|node|nodejs|deno|bun|tsx|ts-node|ruby|perl|php|lua|osascript|Rscript)$"))
           and (($s.args | any(test("^(-c|-e|-E|-p|--eval|--print|-r|--require|-|eval|-pe|-ne|-lne|-le)$") or startswith("<<")))
                or ($s.args | length) == 0)
        then .ok = false
      # git told to run something else (an alias, a config, an environment override), or deleting
      # what other worktrees share: refs and the stash.
      elif $s.head == "git" and (($s.args | any(test("^(-c($|.*=)|--config-env(=|$)|--exec-path(=|$))") or startswith("--git-dir") or startswith("--work-tree")))
           or ($s.env | any(test("^GIT_"))))
        then .ok = false
      elif $s.head == "git" and ($s | git_sub | (.sub == "branch" and (.sargs | any(test("^(-d|-D|--delete|-m|-M|--move|-f|--force)$"))))
           or (.sub == "stash" and ((.sargs[0] // "") | IN("drop", "pop", "clear")))
           or (.sub == "tag" and (.sargs | any(test("^(-d|--delete|-f|--force)$"))))
           or (.sub == "worktree" and ((.sargs[0] // "") | IN("remove", "prune", "move")))
           or (.sub | IN("update-ref", "reflog", "gc", "prune", "replace", "notes")))
        then .ok = false
      elif $s.head == "git" and ($s | git_sub | .sub | test("^(push|remote|config|send-email|request-pull|credential|filter-branch|filter-repo|lfs|daemon|svn|p4)$")) then .ok = false
      elif $s | pm_publishes then .ok = false
      elif ($s | npm_stage_kind) != null then .ok = false
      elif ($s | (publish_kind // publish_kind_extra)) != null then .ok = false
      elif ($s.head | IN("curl", "wget")) and (($s | urls) as $u | ($u | length) == 0 or ($u | all(is_local_url) | not)) then .ok = false
      elif $s.head == "open" and ($s.args | all(startswith("-") or is_local_url) | not) then .ok = false
      elif ($s | path_args | all(. as $p | ($p | test("[$`]") | not) and ($cs | all(. as $c | $p | resolve($c; $R.user_home) | under_any($wr + dev_roots))))) | not then .ok = false
      else . end
        end) | .ok);
def bash_local($R; $covered): bash_local_wr($R; $covered; work_roots($R));
def bash_local($R): bash_local($R; []);

# ---------------------------------------------------------------- "always" by words

# The commander's "always" for a Bash line covers each of its commands by the program and its fixed
# leading words (`gh run view:*`), not the whole line, so the next run with another id or flag
# matches. It reads only plain lines: no $(...), backticks, < or >(...), redirects only to
# /dev/null and the like, no VAR=value, sudo or xargs, and no shell or eval running a script; a
# read-only command's own words write nowhere else either (sort -o, git diff --output: ro_writes).
# Nor what the word reader could take for one command where the shell sees several: $'...',
# a quote escaped outside quotes, ${...} other than a plain name, a wrapper given flags (env -S).
def plain_line($cmd; $segs):
  ($cmd | test("`|\\$\\(|<|>\\(|\\$'|\\\\[\"']|\\$\\{(?![A-Za-z_][A-Za-z0-9_]*\\})") | not)
  and ($cmd | test("(^|[[:space:];&|(])(env|sudo|doas|exec|command|builtin|nohup|nice|time|timeout|gtimeout|setsid|caffeinate|stdbuf|noglob|nocorrect)[[:space:]]+-") | not)
  and ($segs | length) > 0
  and ($segs | all(.unread != true and (.valx // []) == [] and (.env | length) == 0 and (.sudo | not) and (.xargs | not) and .head != ""
                   and (.head | IN(shells[], "eval", "source", ".") | not)
                   and (.redirs | all(IN(dev_roots[]) or startswith("/dev/fd/")))
                   and ro_writes_plain));
# Read-only filters a pipe ends in: their name alone is the pattern (`grep:*`).
# (Not rg, sort or uniq: `rg --pre`, `sort --compress-program` run a program; `sort -o`, `uniq in out` write.)
def filters: ["grep", "egrep", "fgrep", "head", "tail", "wc", "cut", "tr", "jq", "column", "cat", "ls", "echo", "printf", "nl", "diff", "true"];
# Programs whose next word is a script, a host or a package to run: never widened, only exact.
def no_widen: ["python", "python3", "node", "ruby", "perl", "php", "deno", "bun", "bunx", "npx", "pnpx", "osascript", "ssh", "scp", "sftp", "mosh", "awk", "gawk", "sed", "find", "exec", "command"];
# Verbs whose target is the part a prefix would leave open (the branch, the API method, what is
# deleted or merged): a command naming one is offered exactly.
def no_widen_verbs: ["push", "api", "delete", "destroy", "drop", "rm", "remove", "merge", "publish", "deploy", "apply", "release", "secret", "auth", "reset", "purge", "terminate", "revoke", "rotate", "force"];
# One command's offer: up to four leading words, the program then plain words (no flag, path, id,
# number, quote or `=`); two or more, or a filter alone; else the command exactly.
def word_offer:
  ([.path] + .args) as $w
  | ([$w[0]] + ($w[1:4] | until(all(test("^[A-Za-z][A-Za-z0-9_-]*$")); .[:-1]))) as $p
  | if ($w[0] | test("[$*?\\[]|^-")) or (.head | IN(no_widen[])) or ($p[1:] | any(IN(no_widen_verbs[]))) then {words: $w, exact: true}
    elif ($p | length) >= 2 or (.head | IN(filters[])) then {words: $p, exact: false}
    else {words: $w, exact: true} end;
def always_offer($cmd; $segs):
  if plain_line($cmd; $segs) then [$segs[] | word_offer] | unique else null end;
def offer_text: (.words | join(" ")) + (if .exact then "" else ":*" end);
def covers($w): if .exact then .words == $w else (.words | length) as $n | ($w | length) >= $n and $w[0:$n] == .words end;
# The always records that cover every command of the line, or null. A record covers a call of the
# kind the commander answered: the policy's verdict without "always" must allow it, or card it
# under the same rule and reason as the answered card (`gh api` answered for a read never carries
# a `gh api -X DELETE`).
def always_words($rs; $cmd; $segs; $rest):
  if ($rs | length) == 0 or (plain_line($cmd; $segs) | not) then null
  else [$segs[] | ([.path] + .args) as $w | [$rs[] | select(covers($w))]] as $cov
    | if ($cov | all(length > 0))
         and ($rest.verdict != "card" or any($cov[][]; .rule == $rest.rule and .why == $rest.why))
      then {from: ([$cov[][] | .from] | unique | join(",")),
            by: ([$cov[][] | (.by // "commander")] | unique | join(","))}
      else null end
  end;
def always_who($by):
  if $by == "xo" then "the XO"
  elif $by == "second-mate" then "the second mate"
  elif $by == "commander" or $by == "app" or $by == "" then "the commander"
  else $by end;

# ---------------------------------------------------------------- ruling-backed policy rules
#
# A live standing ruling (rulings.log) may carry a narrow deterministic permit rule in
# $CR_HOME/permits/rulings.ndjson (protected by guard:store). Guards always run first;
# ruling rules never allow secrets, money, controls, production writes, push, merge, deploy,
# publish, remote machines, sudo or unrooted writes. Only --grant prod-read|comment-pr can
# cover production/flags reads or PR comments.

def ruling_has_forbidden($m):
  $m | any((.class | IN("secrets", "money", "controls", "production", "flags", "outward"))
           or (.class == "elsewhere" and (.kind | IN("a file outside the worktree", "a write outside the worktree") | not)));
def unsafe_root($R):
  . as $r | cr_home($R) as $ch
  | $r == "" or $r == "/" or $r == ($R.user_home // "")
  or (($R.permits // "") != "" and (($r | under($R.permits)) or ($R.permits | under($r))))
  or ($ch != "" and (($r | under($ch)) or ($ch | under($r))))
  or ($r | test("^/(etc|usr|bin|sbin|opt|System|Library|Applications)(/|$)"))
  or ($r | test("^/(var|Users|home|private|private/var)$"))
  or ($r | test("^/private/(?!tmp(/|$)|var/tmp(/|$)|var/folders(/|$))"))
  or ($r | test("/\\.(ssh|aws|kube|gnupg|claude|codex|agents|gemini|grok|config|local)(/|$)"))
  or (($R.user_home // "") != "" and ($r | under($R.user_home + "/Library")));
def safe_allow_roots($roots; $R):
  [$roots[]? | strings | select(. != "" and (contains("..") | not) and (test("[*?\\[]") | not))
   | (if ($R.user_home // "") != "" then gsub("^\\$HOME(?=/|$)"; $R.user_home) else . end)
   | select(startswith("/") or startswith("~/") or . == "~")
   | expand($R.user_home) | normpath | select(unsafe_root($R) | not)];
def ruling_for_task($q):
  (.match // {}) as $mt
  | (($mt.task_kind // []) | length == 0
      or any(.[]; . == ($q.task_kind // "") or (. == "review" and ($q.is_review == true))))
    and (($mt.project // []) | length == 0
         or (($q.task_project // "" | lc) as $tp | $tp != "" and any($mt.project[]; lc == $tp)));
def ruling_class_ok($rc; $q; $rest):
  $rc == null
  or ($rest.verdict == "card" and $rest.rule == $rc)
  or ($q.event == "pre-tool" and $rest.verdict == "none" and $rc == "commander:unlisted");
def script_runners: ["python","python3","node","nodejs","deno","bun","tsx","ts-node","ruby","perl","php","lua","osascript","Rscript","npx","bunx","pnpx"];
def inline_code_flag: test("^(-c|-e|-E|-p|--eval|--print|-r|--require|-|eval|-pe|-ne|-lne|-le)$") or startswith("<<");
def ruling_seg_match($p):
  ($p | type == "array" and length > 0)
  and (([.path] + .args) as $w
       | ($p | length) as $n
       | ($w | length) >= $n
       and (.head == $p[0] or .path == $p[0])
       and ($w[1:$n] == $p[1:])
       and (.head | IN(shells[], "eval", "source", ".") | not)
       and ($w[$n:] | any(IN(no_widen_verbs[])) | not)
       and (.head != "git"
            or ((.args | any(test("^(-c($|.*=)|-C($|/|~|\\.\\.?(/|$))|--config-env(=|$)|--exec-path(=|$))") or startswith("--git-dir") or startswith("--work-tree")) | not)
                and (.env | any(test("^GIT_")) | not)))
       and (((.head | IN(script_runners[])) | not)
            or ($n >= 2
                and ($p[1:] | any(inline_code_flag) | not)
                and (($n >= 3 and $p[1] == "-m") or (.args | any(inline_code_flag) | not)))));
def exec_env_var: "^((GIT|LD|DYLD)_[A-Za-z0-9_]*|HOME|XDG_CONFIG_HOME|PYTHONPATH|PYTHONSTARTUP|NODE_OPTIONS|RUBYOPT|PERL5OPT|BASH_ENV|ZDOTDIR|PS4|SHELLOPTS|BASHOPTS|EDITOR|VISUAL|ENV|IFS|PATH|CDPATH)([+]?=|$)";
# Network clients that stay forbidden to the second mate (must go to the XO).
def sm_net_clients: ["curl","wget","http","https","xh","httpie","nc","ncat","socat","telnet","ftp","sftp","ssh","scp","rsync","tsh","rclone","s3cmd","azcopy"];
# Explicit known-safe allowlist for second-mate commander:unlisted / commander:elsewhere Bash cards:
# only programs that cannot execute arbitrary subcommands or recipes and (for ro_heads tools) cannot
# write to a path given as a flag or operand (read-only tools, plain shell / local file utilities
# guarded by bad_write/unreadable/wrappers, direct test runners, linters, formatters, type checkers).
# Recipe runners, command-executing tools, and file-writing read-only tools (awk, gawk, sed, zip,
# sort, uniq, xxd, tree, yq, base64, file, make, cmake, ninja, gradle, mvn, npm/yarn/pnpm/bun, etc.)
# stay OFF this list and go to the XO.
def sm_safe_ro_util_heads: [
  "ls","cat","head","tail","wc","grep","egrep","fgrep","rg","diff","cmp","comm","stat",
  "du","df","od","hexdump","strings","md5","md5sum","shasum","sha1sum",
  "sha256sum","find","fd","which","type","basename","dirname","realpath","readlink","echo","printf",
  "test","[","[[","]]","jq","cut","tr","paste","join","column",
  "fold","nl","rev","tac","lsof","ps","pgrep","whoami","id","hostname","uname","sw_vers","nproc",
  "date","sleep","pwd","true","false",":","seq","bc","expr","uptime","envsubst","yes",
  "cd","pushd","popd","export","unset","set","local","read","wait","exit","return","break","continue",
  "shift","for","case","esac","in","done","fi","then","do","declare","typeset","readonly",
  "mkdir","touch","cp","mv","rm","rmdir","ln","chmod","tee","tar","zcat","mktemp"
];
def sm_safe_dev_heads: [
  "pytest","bats","vitest","jest","mocha","ava","playwright","cypress","rspec","minitest","phpunit",
  "ctest",
  "shellcheck","shfmt","eslint","prettier","biome","oxlint","stylelint","tsc","tslint","ruff",
  "flake8","pylint","mypy","pyright","black","isort","bandit","rubocop","standardrb","golangci-lint",
  "staticcheck","gofmt","goimports","rustfmt","clippy","hadolint","yamllint","markdownlint",
  "actionlint","checkmake","ktlint","detekt","swiftlint","swiftformat","clang-format","clang-tidy",
  "cppcheck","buf","sqlfluff"
];
def sm_safe_seg:
  if .head == "" then true
  elif (.path | test("/")) then false
  elif .head == "git" then
    git_readonly and (.args | any(test("^--(out|ext|exec|textconv|no-in|upload-pack)"; "i")) | not)
  elif (.head | test("^python[0-9.]*$")) then
    (.args[0] // "") == "-m"
    and ((.args[1] // "") | IN("pytest","unittest","mypy","ruff","flake8","pylint","black","isort","pyright","compileall"))
    and (.args | any(inline_code_flag) | not)
  elif .head == "find" then
    (.args | any(test("^-(delete|exec|execdir|ok|okdir|fprint|fprint0|fprintf|fls)$")) | not)
  elif .head == "fd" then
    (.args | any(test("^(-x|-X|--exec|--exec-batch)$")) | not)
  elif .head == "rg" then
    (.args | any(test("^--pre(=|$)")) | not)
  elif .head == "tar" then
    (.args | any(test("^(--to-command|--checkpoint-action|--use-compress-program|--rsh-command|-I)(=|$)")) | not)
  elif (.head | IN(sm_safe_ro_util_heads[])) then true
  elif (.head | IN(sm_safe_dev_heads[])) then (publish_kind == null)
  else false end;
def second_mate_unreadable($cmd; $segs; $tw; $R):
  work_roots($R) as $wr
  | if ($segs | any(.unread == true)) then
      "command line could not be reliably parsed by the policy"
    elif ($cmd | test("`|\\$\\(|<\\(|>\\(|<<|\\$'|\\\\[\"']|\\$\\{(?![A-Za-z_][A-Za-z0-9_]*\\})")) then
      "command uses shell substitution, heredoc or unreadable quoting"
    elif ($cmd | test("(^|[[:space:];&|(])(env|sudo|doas|exec|command|builtin|nohup|nice|time|timeout|gtimeout|setsid|caffeinate|stdbuf|noglob|nocorrect)[[:space:]]+-")) then
      "command passes flags to a shell wrapper"
    elif ($segs | any(.xargs or (.head | IN(shells[], "eval", "source", ".")))) then
      "command invokes a shell, eval, source or xargs that the policy cannot read"
    elif ($segs | any((.head | test("^(python[0-9.]*|node|nodejs|deno|bun|tsx|ts-node|ruby|perl|php|lua|osascript|Rscript)$"))
                      and ((.args | any(inline_code_flag)) or (.args | length) == 0))) then
      "command runs inline interpreter code that the policy cannot read"
    elif ($segs | any(.head == "git" and ((.args | any(test("^(-c($|.*=)|--config-env(=|$)|--exec-path(=|$))") or startswith("--git-dir") or startswith("--work-tree")))
                                          or (.env | any(test("^GIT_")))))) then
      "command overrides git config, alias or environment (GIT_*)"
    elif ($segs | any((.env | any(test(exec_env_var)))
                      or ((.head | IN("export", "declare", "typeset", "local", "readonly", "unset"))
                          and (.args | any(test(exec_env_var) or ((split("=")[0]) | contains("$")))))
                      or ((.head | IN("declare", "typeset", "local"))
                          and (.args | any(test("^-[^-]*n"))))
                      or ((.head | IN("printf", "read", "mapfile", "readarray"))
                          and (.args | any(test(exec_env_var) or (sub("^-[A-Za-z]*[va]"; "") | test(exec_env_var)))))
                      or ((.head | IN("read", "mapfile", "readarray"))
                          and (.args | any(contains("$"))))
                      or (.head == "printf" and (.args as $a
                          | ($a | any(test("^-[^-]*v.*\\$")))
                            or ([range(0; ($a | length) - 1) | select(($a[.] | test("^-[^-]*v$")) and ($a[. + 1] | contains("$")))] | length > 0)))
                      or (.head == "for" and ((.args[0] // "") | test(exec_env_var) or contains("$")))
                      or (.head == "set" and (.args | any(test("^-[^-]*[ak]") or . == "allexport" or . == "keyword"))))) then
      "command overrides execution-altering environment variables"
    elif ($tw.exec_paths | any(under_any($wr) | not)) then
      "command invokes a script or binary outside the task's work roots"
    elif ($tw.outside_exec == true) then
      "command runs outside the task's work roots"
    else null end;
def ruling_match_one($q; $R; $tool; $paths; $cmd; $segs; $m; $rest):
  . as $rr | (.match // {}) as $mt
  | if ($mt.tool // null) != null and $mt.tool != $tool then null
    # 1. ruling-backed read-only/comment grant (prod-read or comment-pr only)
    elif ($mt.grant // null) | IN("prod-read", "comment-pr") then
      $mt.grant as $g
      | if ($m | length) > 0 then
          [$m[] | if .class == "outward" then {g: grant_for($R; [$g]; $segs), segs: [.seg]}
            elif $tool == "Bash" and $g == "prod-read" and (.class | IN("production", "flags"))
                 and (match_segs($segs) as $ms | ($ms | length) > 0 and ($ms | all(seg_reads)))
              then {g: "prod-read", segs: match_segs($segs)}
            else {g: null} end] as $c
          | if ($c | all(.g != null)) and ($tool != "Bash" or ($q | bash_local($R; [$c[].segs[]] + (if $g == "prod-read" then cloud_reads($segs) else [] end))))
              then {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
            else null end
        elif $g == "prod-read" and $tool == "Bash" and (cloud_reads($segs) | length) > 0 and ($q | bash_local($R; cloud_reads($segs)))
          then {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
        else null end
    elif ruling_has_forbidden($m) then null
    elif (ruling_class_ok($mt.rule_class // null; $q; $rest) | not) then null
    # 2. extra work roots (e.g., review checks in a dedicated temp copy)
    elif (($mt.allow_roots // []) | length) > 0 then
      safe_allow_roots($mt.allow_roots; $R) as $er
      | if ($er | length) == 0 then null
        elif ($m | all(.class == "elsewhere" and (.kind | IN("a file outside the worktree", "a write outside the worktree"))) | not) then null
        else
          (work_roots($R) + $er) as $wr_ext
          | if (write_tools | index($tool)) and (($mt.cmd_words // []) | length) == 0
               and ($paths | length) > 0 and ($paths | all(under_any($wr_ext))) and ($paths | any(under_any($er)))
              then {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
            elif $tool == "Bash" and ($rest.verdict == "card" or ($q | bash_local($R) | not)) and ($q | bash_local_wr($R; []; $wr_ext))
                 and ((($mt.cmd_words // []) | length) == 0
                      or (plain_line($cmd; $segs) and ($segs | any(. as $s | any($mt.cmd_words[]; . as $p | $s | ruling_seg_match($p))))))
              then {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
            else null end
        end
    # 3. plain Bash command prefixes (only when local:bash would not already cover the call;
    # enforces the same cwd and path-argument containment to work_roots($R) as local:bash)
    elif (($mt.cmd_words // []) | length) > 0 then
      work_roots($R) as $wr
      | [$segs[] | select(. as $s | any($mt.cmd_words[]; . as $p | $s | ruling_seg_match($p)))] as $matched
      | if $tool != "Bash" or (plain_line($cmd; $segs) | not) or ($matched | length) == 0 then null
        elif ($rest.verdict != "card" and ($q | bash_local($R))) then null
        elif ($R.cwd | under_any($wr) | not) then null
        elif ($q | bash_local_wr($R; $matched; $wr) | not) then null
        elif ($segs | all(. as $s | any($mt.cmd_words[]; . as $p | $s | ruling_seg_match($p)) or ($s | seg_readonly) or ($s.head | IN("", "export"))))
             and ($matched | all(. as $s
                   | ($s.args | any(test("[$`]") and (test("[[:space:]]") | not)) | not)
                   and ($s | path_args | all(. as $pa | ($pa | test("[$`]") | not) and ($pa | resolve($R.cwd; $R.user_home) | under_any($wr + dev_roots))))))
          then {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
        else null end
    # 4. explicit non-Bash, non-write tool allow (e.g., an approved read-only MCP tool; write tools require --root)
    elif ($mt.tool // null) != null and $mt.tool != "Bash" and ((write_tools | index($tool)) == null) then
      {verdict: "allow", rule: "ruling:\($rr.ruling)", why: "covered by standing ruling \($rr.ruling)"}
    else null end;
def ruling_allow($q; $R; $tool; $paths; $cmd; $segs; $m; $rest):
  first(($q.ruling_rules // [])[] | select(type == "object" and (.ruling | type) == "string" and ruling_for_task($q))
        | ruling_match_one($q; $R; $tool; $paths; $cmd; $segs; $m; $rest) | select(. != null)) // null;

# A word a command runs (unquoted, its variables in) whose name the line does not pin down: what
# of it does, {p: the text before its first wild part, t: the text after its last, lead: it starts
# with an expansion (so p is no directory)}, or null for a word with nothing wild. Wild: a glob or
# brace character, a parenthesis, and an expansion, $NAME, ${...}, $(...), `...`.
# (test/*.js: {p: "test/", t: ".js"}; $(git rev-parse --show-toplevel)/scripts/x.py: {lead, t:
# "/scripts/x.py"})
# Each pins the word only where nothing may move it, and fails closed to "" (anywhere) otherwise:
# - p, only when what follows it cannot climb out of its directory: no . or .. segment, no
#   expansion, brace or group (sub/$(echo ..)/a.py, .{,}., zsh's (..|x)), and no segment that starts
#   with a . and is wild (bash 3.2's .* and .? match ..);
# - t, only with no empty, . or .. segment (/tmp/sc*/./a.py, //a.py, */../a.py), and no leading part
#   of dots alone, which the wild part before it may join into a .. ($(echo /tmp/scr/.)./a.py); and
#   only when no expansion in the word may split it into words, since the script is then the first
#   word and t ends the last ($(echo /tmp/scr/a.py x)/scripts/x.py runs /tmp/scr/a.py), nor past a
#   blank a value put there (X='/tmp/scr/a.py x'; python3 $X/$(git rev-parse HEAD)/s.py). <one>: the
#   substitutions that give one word may be read as one (one_word_subs).
# The substitutions main already resolves that give one word without a blank or glob, on a line
# that leaves IFS and git's repository variables alone and runs where the path has no blank or glob
# character (wild_pat's <one>): the working directory, $(pwd); the repository's top, $(git rev-parse
# --show-toplevel), which is it or a directory above it; and a commit's id (git_sha_subs).
def one_word_subs:
  "\\$\\([ \\t]*(?:git[ \\t]+rev-parse[ \\t]+--show-toplevel|pwd(?:[ \\t]+-L)?)[ \\t]*\\)"
  + "|`[ \\t]*(?:git[ \\t]+rev-parse[ \\t]+--show-toplevel|pwd(?:[ \\t]+-L)?)[ \\t]*`|" + git_sha_subs;
def wild_pat($one):
  "[*?\\[\\]{}()<>$`\u0005\u0006\u0007]" as $w
  | (if $one then gsub(one_word_subs; "\u0007") else . end)
  | gsub("\\$\\{[^}]*\\}?|\\$[A-Za-z_][A-Za-z0-9_]*|\\$[0-9#?@*!$-]|`[^`]*`?"; "\u0005")
  | until(test("\\([^()]*\\)") | not; gsub("\\([^()]*\\)"; "\u0006"))
  | if test($w) | not then null
    else capture("\\A(?<p>[^*?\\[\\]{}()<>$`\u0005\u0006\u0007]*)(?<r>[\\s\\S]*)\\z") as $c
      | capture("(?<t>[^*?\\[\\]{}()<>$`\u0005\u0006\u0007]*)\\z").t as $t
      | (($c.r | test("(^|/)\\.\\.?(/|$)|[{}()<>$`\u0005\u0006\u0007]") | not)
         and (test("(^|/)\\.[^/]*[*?\\[\\]{}()<>$`\u0005\u0006\u0007]") | not)) as $pok
      | {p: (if $pok then $c.p else "" end),
         t: (if test("[$`\u0005[:space:]]") or ($t | test("//|/\\.\\.?(/|$)|\\A\\.+(/|$)")) then "" else $t end),
         lead: (($pok | not) or test("\\A[$`\u0005\u0006\u0007(]"))} end;
# The interpreters that run a script file their words name: python3 x.py, node x.js, ruby x.rb, and
# the compilers that run a source file they are given (java A.java, swift a.swift, go run x.go).
def interp_re: "^(python[0-9.]*|node|nodejs|deno|bun|tsx|ts-node|ruby|perl|php|lua|osascript|Rscript|java|swift|go)$";
# The values a command's .args give the options <opts>: -o FILE or a short one glued, -oFILE; a long
# one as --output FILE or --output=FILE.
def opt_vals($opts):
  .args as $a
  | [range(0; $a | length) as $i | $a[$i] as $x | $opts[] as $o
     | if $x == $o then ($a[$i + 1] // empty)
       elif ($o | startswith("--")) then (if ($x | startswith($o + "=")) then $x[(($o | length) + 1):] else empty end)
       elif ($x | startswith("--") | not) and ($x | startswith($o)) and ($x | length) > ($o | length) then $x[($o | length):]
       else empty end];
# The words an interpreter may run as its script (a seg, its args expanded): its first operand,
# or the next too when an option just before may take that one as its value (python3 -W ignore
# x.py, perl -I lib x.pl, node --import tsx x.ts, php -f x.php), and so on: every operand up to the
# first that no option just before may take. Past --, the next word. python's options are known:
# only -W, -X and --check-hash-based-pycs take the next word (as -c and -m do, which end the list:
# code, or a module, runner_files), so python3 -u x.py out.txt runs x.py alone. deno's permission
# flags take a value only after =. deno run, serve, test and bench, and bun run and test, take
# theirs past the verb, and go run its .go files (each of them), past run; go's other verbs none.
# An option's value is one too, past its = or glued to a short one (node --require=x.js y.js,
# ruby -rx.rb y.rb: a file it loads first). script_scan says too whether one of them is surely
# the script (def): an operand no option before it may take, or the word past --; with none, it may
# read its program from stdin (node -r ./lib.js, ruby -rdate). And for python, whether an option
# gives it code or a module, or asks a question, instead (ask: -c, -m, in a cluster too, -Bc; -V,
# -h, --version, --help; never a word -W or -X takes, python3 -W -c).
def script_scan:
  .head as $h | .args as $a0
  | ($h | test("^python")) as $py
  | (if ($h | IN("deno", "bun", "go")) then
       (first(range(0; $a0 | length) as $i | select($a0[$i] | startswith("-") | not) | $i) // null) as $vi
       | if $vi != null and ($a0[$vi] | IN("run", "serve", "test", "bench")) and ($h != "go" or $a0[$vi] == "run") then $a0[($vi + 1):]
         elif $h == "go" then []
         else $a0 end
     else $a0 end) as $a
  | reduce range(0; $a | length) as $i ({out: [], pf: false, skip: false, end: false, dd: false, def: false, ask: false};
      $a[$i] as $x
      | if .end then .
        elif .dd then .out += [$x] | .end = true | .def = true
        elif .skip then .skip = false
        elif $x == "--" then .dd = true
        elif ($x | startswith("-")) and $x != "-" then
          if $py then
            if ($x | startswith("--")) then .skip = ($x == "--check-hash-based-pycs") | .ask = (.ask or ($x | IN("--version", "--help")))
            else ($x[1:] | capture("^(?<p>[^cmWX]*)(?<o>[cmWX]?)(?<r>[\\s\\S]*)$")) as $c
              | .ask = (.ask or ($c.p | test("[Vh?]")))
              | if $c.o == "" then . elif ($c.o | IN("c", "m")) then .end = true | .ask = true else .skip = ($c.r == "") end
            end
          # (deno's permission flags and the like name what it may touch or watch, not code it runs)
          elif $h == "deno" and ($x | test("^(-A|--allow-[a-z-]+|--deny-[a-z-]+|-q|--quiet|--check|--no-check|--watch|--reload|-r)(=[\\s\\S]*)?$")) then .pf = false
          elif ($x | contains("=")) then .out += [$x | sub("\\A[^=]*="; "")] | .pf = false
          else (if ($x | test("\\A-[A-Za-z].")) then .out += [$x[2:]] else . end) | .pf = true end
        elif .pf then .out += [$x] | .pf = false
        else .out += [$x] | .end = true | .def = true end)
  | {out: (.out + (if $h == "go" then [$a[] | select(endswith(".go"))] else [] end)), def, ask};
def script_words: script_scan.out;
# The values make's short option <o> (C or f) takes, in a cluster too (make -sf mk, -sC dir,
# -sCdir): the rest of the word past it, or else the next word. A letter before it that takes a
# value (C, f, I, o, W, and j, l and O glued) takes the rest of the word first.
def make_short($o):
  .args as $a
  | [range(0; $a | length) as $i | $a[$i] as $x
     | select($x | test("\\A-[A-Za-z]"))
     | (($x[1:] | capture("\\A[^CfIoWjlO]*(?<c>[CfIoWjlO])(?<r>[\\s\\S]*)\\z")) // empty)
     | select(.c == $o)
     | if .r != "" then .r else ($a[$i + 1] // empty) end];
# The files a runner runs that its words name, besides an interpreter's script: make's makefiles
# (-f FILE, in a cluster too, -sf FILE; or else GNUmakefile, makefile and Makefile; and those
# MAKEFILES lists; in -C DIR when it is given; - is the file it reads on stdin); the package.json
# whose scripts npm, pnpm, yarn or bun run (run, test, install's lifecycle scripts...), in the
# directory it runs in or --prefix, -C, --dir or --cwd DIR, and npm's -w DIR's; the program a
# JavaScript launcher runs from node_modules/.bin there (npx eslint, npm exec, pnpm exec, bunx:
# launched); the module python3 -m runs (from the directory it runs in, which comes first: -m evil
# runs evil.py, a package's __main__.py or __init__.py, and -m pytest a pytest.py there too); and the
# test files a test runner is given (pytest x.py, npx jest x.test.js, python3 -m pytest x.py). A
# directory it is given holds any file the line wrote under it (runs_made: pytest . > out.txt); a
# glob it is given, and the files it finds itself (conftest.py, a config file), are not read.
def runner_files:
  .head as $h | .args as $a
  | def under($d): map(if $d != "" and (startswith("/") or IN("-", "/dev/stdin", "/dev/fd/0") | not) then $d + "/" + . else . end);
    if ($h | IN("make", "gmake", "bmake")) then
      (make_short("C") + opt_vals(["--directory"]) | reduce .[] as $x (""; if . == "" or ($x | startswith("/")) then $x else . + "/" + $x end)) as $d
      | (make_short("f") + opt_vals(["--file", "--makefile"]) | if length > 0 then . else ["GNUmakefile", "makefile", "Makefile"] end)
        + [(.env // [])[] | select(startswith("MAKEFILES=")) | .[10:] | splits("[ \\t\\n]+") | select(. != "")]
      | under($d)
    elif ($h | IN("npm", "pnpm", "yarn", "bun", "npx", "pnpx", "bunx")) then
      ((opt_vals(["-C", "--prefix", "--dir", "--cwd"]) | last) // ".") as $p
      | (if ($h | IN("npx", "pnpx", "bunx")) then [] else [$p + "/package.json"] end)
        + (if $h == "npm" then [opt_vals(["-w", "--workspace"])[] | $p + "/" + . + "/package.json"] else [] end)
        + ((([.path] + $a) as $w | [($w | launched | .at[]) as $k | $w[$k] // empty | select(contains("/") | not) | sub("(?<=.)@[^@]*\\z"; "")])
           | map($p + "/node_modules/.bin/" + .))
    # (uv run x.py runs x.py as python's script, past --directory DIR; and the first word past its
    # options, whatever its name, with --script, -s or --gui-script, or as a directory: uv run d)
    elif $h == "uv" then
      (first(range(0; $a | length) as $i | select($a[$i] | startswith("-") | not) | $i) // null) as $vi
      | ((opt_vals(["--directory"]) | last) // "") as $d
      | if $vi == null or $a[$vi] != "run" then []
        else ($a[($vi + 1):] | map(select(startswith("-") | not))) as $o
          # (and its first word past run, whatever its name: uv run d runs a directory d's __main__.py)
          | ([$o[] | select(test("\\.pyw?\\z"))] + $o[:1])
          | unique | under($d)
        end
    elif ($h | IN("pytest", "py.test", "jest", "vitest", "mocha", "ava", "bats", "rspec", "phpunit", "tap", "jasmine")) then [$a[] | select(startswith("-") | not)]
    elif ($h | test("^python")) then
      (first(range(0; $a | length) as $i | select($a[$i] | test("^-[A-Za-z]*m")) | $i) // null) as $mi
      | (if $mi == null then null elif ($a[$mi] | test("m$")) then {m: ($a[$mi + 1] // ""), at: ($mi + 2)} else {m: ($a[$mi] | sub("^-[A-Za-z]*?m"; "")), at: ($mi + 1)} end) as $mm
      | if $mm == null then []
        else ($mm.m | gsub("\\."; "/")) as $mp
          | [$mp + ".py", $mp + "/__main__.py", $mp + "/__init__.py", ($mp | split("/")[0]) + ".py", ($mp | split("/")[0]) + "/__init__.py"]
            + (if ($mm.m | IN("pytest", "unittest", "nose2")) then [$a[$mm.at:][] | select(startswith("-") | not)] else [] end)
        end
    else [] end;
# The runners whose files runner_files reads: fed by xargs or find -exec, the file may be any.
def runner_heads: ["make", "gmake", "bmake", "npm", "pnpm", "yarn", "bun", "npx", "pnpx", "bunx", "uv", "pytest", "py.test", "jest", "vitest", "mocha", "ava", "bats", "rspec", "phpunit", "tap", "jasmine"];
# An interpreter that may read its program from stdin, from a pipe when no file is fed in (cat
# /tmp/scr/a.py | python3; cat a.js | node -r ./lib.js, whose ./lib.js is -r's): no script word
# (<sc>, script_scan), or none that is surely its script on a line where something may feed its
# stdin (<infeed>: node --no-warnings x.js > log stays local), no stdin file, and no option that gives it code
# or a module, or asks a question, instead: python's (script_scan's ask); node -e, -p, -c, --test,
# --version; ruby -e and perl -e or -E, alone or past flags that take no value (-ne, -lane); php
# -r, -v; lua -e, -v; Rscript and osascript -e. An option that takes a value glued is no such one
# (perl -Mstrict, ruby -rdate, python3 -Wmodule), nor php -a, which reads its code from stdin.
# deno and swift with no word at all. (A heredoc or a <<< string may hold what the line wrote,
# python3 <<< "$(cat a.py)": no file is fed in.)
def stdin_prog($sc; $infeed):
  .head as $h | .args as $a
  | (($sc.out | length) == 0 or (($sc.def | not) and $infeed)) and ((.ins // []) | length) == 0
    and (if ($h | test("^python")) then ($sc.ask | not)
         elif ($h | IN("node", "nodejs", "tsx", "ts-node")) then ($a | any(test("\\A-(e|p|pe|ep|c|v|h)\\z|\\A--(eval|print|test|version|help|check)(=|\\z)")) | not)
         elif $h == "ruby" then ($a | any(test("\\A-[acdlnpswy]*e\\z|\\A-[vh]\\z|\\A--(version|help)\\z")) | not)
         elif $h == "perl" then ($a | any(test("\\A-[acnlpsStTuUwWX]*[eE]\\z|\\A-[vh]\\z|\\A-V(:|\\z)")) | not)
         elif $h == "php" then ($a | any(test("\\A-[rvhmil]\\z|\\A-r|\\A--(version|help)\\z")) | not)
         elif $h == "lua" then ($a | any(test("\\A-[ev]")) | not)
         elif ($h | IN("Rscript", "osascript")) then ($a | any(test("\\A-e|\\A--(version|help)\\z")) | not)
         elif ($h | IN("deno", "swift")) then ($a | length) == 0
         else false end);
# The files a command writes that its options name: base64, uudecode, patch and curl's -o or
# --output, openssl's -out, wget's -O, dd's of=, and a decompressor's output (gunzip x.sh.gz, or
# gzip, xz, bzip2 or zstd -d, writes x.sh).
def out_files:
  .head as $h | .args as $a
  | if ($h | IN("base64", "gbase64", "patch", "curl")) then opt_vals(["-o", "--output"])
    elif $h == "uudecode" then opt_vals(["-o"])
    elif $h == "openssl" then opt_vals(["-out"])
    elif $h == "wget" then opt_vals(["-O", "--output-document"])
    elif $h == "dd" then [$a[] | select(startswith("of=")) | .[3:]]
    elif (($h | IN("gunzip", "unxz", "bunzip2", "unzstd", "unlzma", "uncompress"))
          or (($h | IN("gzip", "xz", "bzip2", "zstd", "lzma")) and ($a | any(test("^(-[A-Za-z0-9]*d|--decompress|--uncompress)$")))))
         and ($a | any(test("^(-[A-Za-z0-9]*c|--stdout|--to-stdout)$")) | not) then
      [$a[] | select(startswith("-") | not) | sub("\\.(gz|bz2|xz|zst|lzma|Z|z)$"; "")]
    else [] end;
# Track cwd across cd/pushd, CDPATH and VAR=value assignments so relative redirects, mutating
# path arguments and executed scripts resolve against every directory the command may run in
# (cd_steps), failing closed with /__unresolved__/... if one becomes unknown.
def bash_tracked_writes($segs; $R):
  (.input.command // "") as $cmd
  | ($cmd | line_words_ok) as $wok
  | (if ($cmd | test("[$]")) then sure_names($cmd; $segs) else [] end) as $sure
  | (._bash.steps // ($cmd | cd_steps)) as $steps
  | ((._bash.trust // var_trust($cmd | sh_read; $cmd)) | trust_builtins($segs) | trust_words($segs; $cmd)) as $vt
  | work_roots($R) as $wr
  # (one_word_subs read as one word only on a line that leaves IFS and git's repository alone)
  | ($cmd | test("IFS|GIT_|--git-dir|--work-tree|core\\.worktree") | not) as $oneok
  # (whether anything on the line may feed a command's stdin: a pipe, a < redirect, a heredoc or
  # <<< string, >(...) or a coprocess; with none, stdin is the line's own)
  | ($cmd | test("[|<]|>\\(|coproc")) as $infeed
  | (if ($R.cwd // "") != "" then [$R.cwd] else [] end) as $init
  | reduce range(0; $segs | length) as $i (
      {cwds: $init, seen: $init, ok_cwd: (($R.cwd // "") != ""), lost: (($R.cwd // "") == ""),
       v: (init_vars($R) | untrust($vt)), redirs: [], wpaths: [], non_ro_paths: [], all_paths: $init,
       cd_dirs: [], cd_arg_paths: [], exec_paths: [], outside_exec: false, unresolved_cwd: false,
       made: [], made_trees: [], runs: [], wilds: []};
      $segs[$i] as $s | ($steps[$i] // "no") as $st
      | (if $st == "and" then . else .cwds = .seen | .ok_cwd = (.lost | not) end)
      | .v.PWD = (if $vt.PWD == true and (.cwds | length) == 1 then .cwds[0] else null end)
      | reduce (($s.env[]? | select($s.head == "")), (if ($s.head | IN("export", "declare", "typeset", "local", "readonly")) then $s.args[] | select(test("^[A-Za-z_][A-Za-z0-9_]*=")) else empty end)) as $kv (.; .v = (.v | assign(.; $kv) | untrust($vt)))
      | .v = (.v | forget($s))
      | (.v) as $vars | (.cwds) as $cs | (.ok_cwd) as $okc
      | ($s | .path |= expand_vars($vars) | seg_vars($vars; $wok; $sure)) as $sx
      # its redirects, and the files a read-only command's words write (sort -o)
      | [ (($s.redirs[] | expand_vars($vars)), ($sx | ro_writes[] | if test("[$`]") then "/__unresolved__/(write)/" + . else . end)) | . as $rp
          | if ($rp | test("[$`]")) and ($rp | startswith("/__unresolved__/") | not) then "/__unresolved__/" + $rp
            elif ($rp | startswith("/") or startswith("~/") or . == "~") then ($rp | resolve("/"; $R.user_home))
            elif $okc and ($cs | length) > 0 then ($cs[] | . as $c | $rp | resolve($c; $R.user_home))
            else "/__unresolved__/" + $rp end ] as $seg_redirs
      | [ ($sx | path_args[]) | . as $ap
          | if ($ap | test("[$`]")) then "/__unresolved__/" + $ap
            elif ($ap | startswith("/") or startswith("~/") or . == "~") then ($ap | resolve("/"; $R.user_home))
            elif $okc and ($cs | length) > 0 then ($cs[] | . as $c | $ap | resolve($c; $R.user_home))
            else "/__unresolved__/" + $ap end ] as $seg_apaths
      | (if ($sx.path != "" and ($sx.path | test("/"))) then
           [ ($sx.path) as $ep
             | if ($ep | test("[$`]")) then "/__unresolved__/" + $ep
               elif ($ep | startswith("/") or startswith("~/") or . == "~") then ($ep | resolve("/"; $R.user_home))
               elif $okc and ($cs | length) > 0 then ($cs[] | . as $c | $ep | resolve($c; $R.user_home))
               else "/__unresolved__/" + $ep end ]
         else [] end) as $seg_epaths
      | (if ($s.head | IN("rm", "mv", "cp", "ln", "chmod", "chown", "tee", "touch", "mkdir", "rmdir", "patch", "truncate", "dd", "install", "rsync", "tar", "unzip"))
            or ($s.head == "sed" and ($s.args | any(test(sed_in_place))))
            or ($s.head == "perl" and ($s.args | any(test("^-[a-zA-Z]*i"))))
            or ($s.head == "find" and ($s.args | any(test(find_writes))))
            or ($s.head == "fd" and ($s.args | any(test("^-[A-Za-z0-9]*[xX]|^--exec"))))
         then
           [($sx | path_args[]), ($sx.args[] | select((startswith("-") or test("[[:space:]/]")) | not))]
           | unique
           | [.[] | . as $wp
              | if ($wp | test("[$`]")) then "/__unresolved__/" + $wp
                elif ($wp | startswith("/") or startswith("~/") or . == "~") then ($wp | resolve("/"; $R.user_home))
                elif $okc and ($cs | length) > 0 then ($cs[] | . as $c | $wp | resolve($c; $R.user_home))
                else "/__unresolved__/" + $wp end]
         else [] end) as $seg_wpaths
      # What it writes or makes executable (made: files; made_trees: places under which it may
      # write any file), and the files it runs (runs): a file the line made and runs is code the
      # policy never read, as inline code is (python3 -c). Its runs: its program's path, a script a
      # shell, source or . runs (any operand: bash -o pipefail x.sh), or an interpreter's (its first
      # operand, or the file it reads on stdin with none: bash < x.sh).
      | def rp: if test("[$`]") then "/__unresolved__/" + .
                elif (startswith("/") or startswith("~/") or . == "~") then resolve("/"; $R.user_home)
                elif $okc and ($cs | length) > 0 then ($cs[] as $c | resolve($c; $R.user_home))
                else "/__unresolved__/" + . end;
        [$sx.args[] | select(startswith("-") | not)] as $ops
      | ((if ($s.head | IN("tee", "touch", "chmod", "truncate", "install", "cp", "mv", "ln", "rsync"))
             or ($s.head == "sed" and ($s.args | any(test(sed_in_place))))
             or ($s.head == "perl" and ($s.args | any(test("^-[a-zA-Z0-9]*i"))))
          then $seg_wpaths else [] end)
         + ($sx | out_files | map(rp))) as $seg_made
      # (a copy, move or link puts each source at <dest>/<its name> when <dest> is a directory, and
      # a recursive one, or chmod -R, anything under it; an archive or a patch writes any file under
      # the directory it is given, -C, -d or --directory, or else the one it runs in)
      | (if ($s.head | IN("cp", "mv", "ln", "install", "rsync")) and ($ops | length) >= 2 then
           ($ops[-1]) as $dst
           | [($ops[:-1][] | $dst + "/" + ([split("/")[] | select(. != "")] | last // "") | rp),
              (if ($s.args | any(test("^(-[A-Za-z]*[rRa]|--recursive|--archive)"))) then ($dst | rp) else empty end)]
         elif $s.head == "chmod" and ($s.args | any(test("^(-[A-Za-z]*R|--recursive)"))) then [$ops[] | rp]
         elif ($s.head == "tar" and (($s.args | any(test("^(--extract|--get|-[A-Za-z]*x)"))) or (($s.args[0] // "") | test("^[A-Za-wyz]*x"))))
              or ($s.head | IN("unzip", "patch", "bsdtar", "gtar")) then
           ([range(0; $sx.args | length) as $i | $sx.args[$i]
             | if IN("-C", "-d", "--directory") then ($sx.args[$i + 1] // empty) elif test("^--directory=") then sub("^--directory="; "") elif test("^-[Cd].") then .[2:] else empty end] | first // ".") as $dir
           | [$dir | rp]
         else [] end) as $seg_trees
      # (/dev/stdin, /dev/fd/0 or - as the script is the file the command reads on stdin, by its
      # path resolved: /dev/./stdin too)
      | def run_word: (if . == "-" then "/dev/stdin" else rp end) as $r
          | if ($r | ascii_downcase | IN("/dev/stdin", "/dev/fd/0")) then (($s.ins // [])[] | expand_vars($vars) | rp) else $r end;
        # (a value the line resolves with a blank in it is split by bash: each part may be the
        # script, X='/tmp/scr/a.py x'; python3 $X)
        # (a word with an expansion left in it is wild_pat's, which pins nothing past a blank)
        def wsp: ., (select(test("[ \\t\\n]") and (test("[$`]") | not)) | splits("[ \\t\\n]+") | select(. != ""));
        ($sx | script_scan) as $sc | $sc.out as $sw
      | ($seg_epaths
         + (if ($s.head | IN(shells[], "source", ".")) then [$ops[] | wsp | run_word]
            elif ($s.head | test(interp_re)) then
              [$sw[] | wsp | run_word] + (if $sc.def then [] else [($s.ins // [])[] | expand_vars($vars) | rp] end)
            else [] end)
         + (if ($s.head | IN(shells[], "source", ".")) and ($ops | length) == 0 then [($s.ins // [])[] | expand_vars($vars) | rp] else [] end)
         + [$sx | runner_files[] | wsp | run_word]
         # (and the makefiles MAKEFILES lists when the line exported it: export MAKEFILES=x; make)
         + (if ($s.head | IN("make", "gmake", "bmake")) and ($vars.MAKEFILES | type) == "string" then [$vars.MAKEFILES | splits("[ \\t\\n]+") | select(. != "") | rp] else [] end)) as $seg_runs
      # (and a file it runs whose name the line does not pin down, which may be one the line made:
      # a glob, a brace, $X or $(...) the line does not resolve, <(...), or a shell that reads its
      # script from a pipe, cat x.sh | bash. A shell's -c script is read as commands. Each is kept
      # as where it may be, {p: the start of its path, t: the end of its name} (wild_pat, its
      # directory resolved: test/*.js is {p: "/w/wt/test/", t: ".js"}), for runs_made to match
      # what the line made against; p is "" when it may be anywhere, <(...), a pipe or $X/x.py.)
      | ($oneok and $okc and ($cs | length) > 0 and ($cs | all(test("[[:space:]*?\\[\\]{}$`]") | not))) as $one
      | (def wpats:
           if test("<\\(") then [{p: "", t: ""}]
           else wild_pat($one) as $x
             | if $x == null then []
               elif $x.lead then [{p: "", t: $x.t}]
               elif ($x.p | startswith("/") or startswith("~/") or . == "~") then [{p: ($x.p | resolve("/"; $R.user_home)), t: $x.t}]
               elif $okc and ($cs | length) > 0 then [$cs[] as $c | {p: (if $x.p == "" then $c + "/" else $x.p | resolve($c; $R.user_home) end), t: $x.t}]
               else [{p: "", t: $x.t}] end
             # (one that may be a file descriptor's path, /dev/fd/$N, ${D}stdin or $X3: one that may
             # start under /dev or /proc and end as such a path ends, in a digit or as /dev/stdin
             # does, may be any file)
             | map((.p | ascii_downcase) as $q | (.t | ascii_downcase) as $e
                   | if ($q == "" or ($q | startswith("/dev/") or startswith("/proc/")) or ("/dev/" | startswith($q)) or ("/proc/" | startswith($q)))
                        and ($e == "" or ($e | test("[0-9]\\z")) or ("/dev/stdin" | endswith($e)))
                     then {p: "", t: ""} else . end)
           end;
        # (a script on a file descriptor other than stdin's, /dev/fd/3 3< a.py or exec 3< a.py, and
        # stdin's when no file is fed in, cat a.py | python3 /dev/stdin, may be any file)
        # (each by its path resolved, /dev/./fd/3 and /dev/fd//3 too)
        def fdw: (if . == "-" then "/dev/stdin" else rp end | ascii_downcase) as $r
                 | select(($r | test("\\A/dev/(fd/[0-9]+|stdin)\\z|\\A/proc/[^/]+/fd/[0-9]+\\z"))
                          and ((($r | IN("/dev/stdin", "/dev/fd/0")) and (($s.ins // []) | length) > 0) | not))
                 | {p: "", t: ""};
         [ (if ($s.head | IN(shells[], "source", ".")) and ($s.args | any(test("^-[A-Za-z]*c")) | not) then
              (if ($ops | length) > 0 then ($ops[] | wsp | (wpats[], fdw))
               elif (($s.ins // []) | length) == 0 then {p: "", t: ""}
               else (($s.ins // [])[] | expand_vars($vars) | wpats[]) end)
            else empty end),
           (if ($s.head | test(interp_re)) then
              ($sw[] | wsp | (wpats[], fdw)), (if $sc.def then empty else (($s.ins // [])[] | expand_vars($vars) | wpats[]) end)
            else empty end),
           ($sx | runner_files[] | fdw),
           # (an interpreter, shell or runner fed by xargs or find -exec runs what it is fed, and
           # one that reads its program from a pipe runs what comes down it: either may be any file)
           (if $s.xargs and (($s.head | test(interp_re)) or ($s.head | IN(shells[], runner_heads[]))) then {p: "", t: ""} else empty end),
           (if ($s.head | test(interp_re)) and ($s | stdin_prog($sc; $infeed)) then {p: "", t: ""} else empty end) ]) as $seg_wild
      # (what it makes: not /dev/null and the like, which no line runs as a program)
      | .made += [($seg_redirs + $seg_made)[] | select((IN(dev_roots[]) or startswith("/dev/fd/")) | not)]
      | .made_trees += $seg_trees
      | .runs += $seg_runs
      | .wilds += $seg_wild
      | .redirs += $seg_redirs
      | .wpaths += $seg_wpaths
      | .exec_paths += $seg_epaths
      | .cd_arg_paths += (
          if $okc and ($cs | length) > 0 and ($cs | any(. != ($R.cwd // "")))
          then
            # the files it reads with < (any command, a bare `<f` too), and its arguments
            [(($s.ins // []) | map(expand_vars($vars)))[],
             (if $s.head != "" and ($s.head | IN("cd", "pushd", "popd", "export", "declare", "typeset", "local", "readonly", "unset") | not) then $sx.args[] else empty end)
             | select(. != "" and (startswith("-") | not) and (test("[[:space:]$`]") | not))
             | . as $ra
             | if ($ra | startswith("/") or startswith("~/") or . == "~") then ($ra | resolve("/"; $R.user_home))
               else ($cs[] | . as $c | $ra | resolve($c; $R.user_home)) end]
          else [] end)
      | .all_paths += ($seg_redirs + $seg_apaths + $seg_wpaths + $seg_epaths)
      | .non_ro_paths += (if ($s | seg_readonly) or ($s.head | IN("", "export", "cd", "pushd", "popd")) then $seg_redirs else ($seg_redirs + $seg_apaths + $seg_wpaths) end)
      | (if ($s.head != "" and ($s.head | IN("cd", "pushd", "export", "declare", "typeset", "local", "readonly", "unset") | not))
            and (($okc | not) or ($cs | length) == 0 or ($cs | all(under_any($wr)) | not))
         then .outside_exec = true else . end)
      | if ($s.head | IN("cd", "pushd")) then
          # (a CDPATH the line assigns but whose value it cannot tell, var_trust: CDPATH=~; false &&
          # CDPATH=/w; cd .config, is any, and so is where a relative cd goes)
          ([$s.env[]? | select(startswith("CDPATH=")) | sub("^CDPATH="; "") | expand_vars($vars)] | last)
          // (if ($vars | has("CDPATH")) and $vars.CDPATH == null then "$CDPATH" else $vars.CDPATH end) as $cdpath
          | ($sx | cd_target(false)) as $de
          | if $de == null then
              .ok_cwd = false | .lost = true | .unresolved_cwd = true
            elif ($de | startswith("/") or startswith("~/") or . == "~") then
              [($de | resolve("/"; $R.user_home))] as $ns
              | if ((.seen + $ns | unique | length) > cd_most) then .ok_cwd = false | .lost = true | .unresolved_cwd = true
                else .seen = (.seen + $ns | unique) | .cd_dirs += $ns | .all_paths += $ns
                  | if $st == "no" then .cwds = .seen | .ok_cwd = (.lost | not) else .cwds = $ns | .ok_cwd = true end end
            elif $okc and ($cs | length) > 0 then
              ([$cs[] | . as $c | $de | resolve($c; $R.user_home)]) as $base_ns
              | if $cdpath != null and ($de | test("^\\.\\.?(/|$)") | not) then
                  if ($cdpath | test("[$`]")) then
                    .ok_cwd = false | .lost = true | .unresolved_cwd = true
                  else
                    ([$cdpath | split(":")[] | select(. != "") | . as $cp | $cs[] | . as $c | (($cp | resolve($c; $R.user_home)) + "/" + $de) | normpath]) as $cp_ns
                    | (($base_ns + $cp_ns) | unique) as $ns
                    | if ((.seen + $ns | unique | length) > cd_most) then .ok_cwd = false | .lost = true | .unresolved_cwd = true
                      else .seen = (.seen + $ns | unique) | .cd_dirs += $ns | .all_paths += $ns
                        | if $st == "no" then .cwds = .seen | .ok_cwd = (.lost | not) else .cwds = $ns | .ok_cwd = true end end
                  end
                else
                  ($base_ns | unique) as $ns
                  | if ((.seen + $ns | unique | length) > cd_most) then .ok_cwd = false | .lost = true | .unresolved_cwd = true
                    else .seen = (.seen + $ns | unique) | .cd_dirs += $ns | .all_paths += $ns
                      | if $st == "no" then .cwds = .seen | .ok_cwd = (.lost | not) else .cwds = $ns | .ok_cwd = true end end
                end
            else .ok_cwd = false | .lost = true | .unresolved_cwd = true end
        elif $s.head == "popd" then .ok_cwd = false | .lost = true | .unresolved_cwd = true
        else . end
  )
  | {redirs: (.redirs | unique), wpaths: ((.redirs + .wpaths) | unique),
     non_ro_paths: ((.redirs + .wpaths + .non_ro_paths) | unique),
     all_paths: ((.redirs + .wpaths + .all_paths + .cd_dirs) | unique),
     cd_dirs: (.cd_dirs | unique), cd_arg_paths: (.cd_arg_paths | unique),
     exec_paths: (.exec_paths | unique), outside_exec, unresolved_cwd,
     # (macOS's /tmp, /var and /etc are links to /private/tmp, /private/var and /private/etc: one
     # file under two names, so the compare folds them, as it folds case)
     runs_made: (.made as $m | .made_trees as $t
                 | def fold: lc | sub("^/private(?=/(?:tmp|var|etc)(?:/|$))"; "");
                 # (and a directory it runs that holds a file it made: python3 d runs d/__main__.py,
                 # node d d/index.js, uv run d)
                 [.runs[] | select((. | fold) as $r | (($r | rtrimstr("/")) + "/") as $rd
                   | any($m[]; fold | . == $r or startswith($rd)) or any($t[]; fold as $d | $r | under_ci($d)))]
                   # (a wild one: a file it made whose path starts and ends as it does, or a place it made under
                   # which one may)
                   + (if any(.wilds[] | {p: (.p | fold), t: (.t | lc)};
                             . as $w
                             | any($m[] | fold; startswith($w.p) and endswith($w.t) and length >= (($w.p | length) + ($w.t | length)))
                               or any($t[] | fold; . as $d | $w.p == $d or ($w.p | startswith($d + "/")) or (($d + "/") | startswith($w.p))))
                      then ["a file whose name the line does not pin down"] else [] end) | unique)};

# ---------------------------------------------------------------- the decision

def decide:
  . as $q
  | (.roots + {cwd: (.cwd // .roots.worktree), branch: (.branch // ""), current_branch: (.current_branch // ""),
               branch_prefix: (.branch_prefix // ""), base_branch: (.base_branch // ""), repo: (.repo // ""), prs: (.prs // [])}) as $R
  | (.tool // "") as $tool | (.input // {}) as $in
  | ($q | tool_paths($R)) as $paths
  | (if $tool == "Bash" then ($in.command // "") else "" end) as $cmd
  | (if $tool == "Bash" then (._bash.segs // ($cmd | segments)) else [] end) as $segs
  | (if $tool == "Bash" then bash_tracked_writes($segs; $R) else {redirs: [], wpaths: [], non_ro_paths: [], all_paths: [], cd_dirs: [], cd_arg_paths: [], exec_paths: [], outside_exec: false, unresolved_cwd: false} end) as $tw
  | $tw.redirs as $redir
  | $tw.wpaths as $wpaths
  # What the text checks (secrets, flags, money) read: for Bash the commands, their words,
  # URLs, redirects, and relative args resolved against tracked cd directories (so `cd ~/.aws &&
  # cat credentials` still matches secret_text), never quoted phrases or heredoc bodies.
  | (if $tool == "Bash" then ([$segs[] | .path, (.args[] | select(test("[[:space:]]") | not)), .redirs[], (.ins // [])[]] + $tw.cd_arg_paths) | join(" ")
     elif (file_tools | index($tool)) then $paths | join(" ")
     elif ($tool | startswith("mcp__")) then ($in | tostring)
     else "" end) as $text
  # The flag service is reached by its CLI, its API's URL or an MCP tool, not by a path, a search
  # pattern or a read-only MCP tool's input that names it.
  | (if $tool == "Bash" then [$segs[] | .head, (urls[])] | join(" ")
     elif ($tool | startswith("mcp__")) and ($tool | mcp_read_only | not) then $text
     else "" end) as $utext
  # A script that names a control file (python3 - <<EOF ... meta.json): the commander's look.
  | ($tool == "Bash" and ($segs | any(.head | test("^(python3?|node|ruby|perl|bash|sh|zsh|jq)$")))) as $interp
  | ((($q.grants // []) | index("prod-read")) != null) as $prodread
  # 1. guards (case-insensitive on paths so APFS/macOS capitalisations cannot bypass them)
  | if $R.agy and (($cmd | lc | contains(($R.task_dir + "/.agents") | lc)) or ($paths | any(under_ci($R.task_dir + "/.agents"))) or ($wpaths | any(under_ci($R.task_dir + "/.agents"))))
      then {verdict: "deny", rule: "guard:controls", why: "touches the task's agy permission hooks"}
    elif ($R.permits // "") != "" and (($cmd | lc | contains($R.permits | lc)) or ($paths | any(under_ci($R.permits))) or ($tw.all_paths | any(under_ci($R.permits))) or (($tool | startswith("mcp__")) and ($text | lc | contains($R.permits | lc))))
      then {verdict: "deny", rule: "guard:store", why: "touches chartroom's permit store"}
    elif $segs | any(.args as $a | ([.head] + $a) as $w
      | any(range(0; ($w | length) - 1);
          ($w[.] == "permit" and ($w[. + 1] | IN("answer", "grant", "revoke", "escalate")))
          or ($w[.] == "rule" and ($w[. + 1] | IN("permit", "add", "retire", "import")))))
      then {verdict: "deny", rule: "guard:self-answer", why: "answers, grants or alters chartroom permissions or rulings"}
    # Only the second mate acts as the second mate: a worker never writes its notes, escalations or
    # acks, starts or stops it, or signs a steer or an answer with its name.
    elif $segs | any(([.head] + .args) as $w
      | any(range(0; ($w | length) - 1);
          ($w[.] == "second-mate" and ($w[. + 1] | IN("ack", "note", "escalate", "stop", "start", "run", "service")))
          or ($w[.] == "--by" and $w[. + 1] == "second-mate"
              and (any(range(0; ($w | length) - 1); $w[.] == "permit" and $w[. + 1] == "audit") | not))))
      then {verdict: "deny", rule: "guard:self-answer", why: "acts as chartroom's second mate"}
    elif ((write_tools | index($tool)) and ($paths | any(in_ci(control_files($R)) or under_ci($R.task_dir + "/.sm-lock"))))
      or ($wpaths | any(in_ci(control_files($R)) or under_ci($R.task_dir + "/.sm-lock")))
      then {verdict: "deny", rule: "guard:controls", why: "rewrites the task's own control files"}
    elif ($tool | IN("AskUserQuestion", "ExitPlanMode")) then {verdict: "none", rule: "question", why: "a question, not a permission"}
    elif $q.event == "denied" then {verdict: "none", rule: "denied", why: "recorded"}
    # 2. a one-time pre-approval
    elif $q.pre != null then {verdict: "allow", rule: "preapproved:\($q.pre)", why: "the commander allowed exactly this call"}
    else
      # 4. commander classes
      ( [$segs[] | seg_classes($cmd)[]]
        + text_classes($text; $utext)
        + (if ($tool | startswith("mcp__")) then ($q | mcp_classes) else [] end)
        + (if (write_tools | index($tool)) and ($paths | any(under_any_ci(control_tree($R)))) then [{class: "controls", kind: "the worker's own settings or hooks"}] else [] end)
        + (if ($wpaths | any(under_any_ci(control_tree($R)))) then [{class: "controls", kind: "the worker's own settings or hooks"}] else [] end)
        + (if $interp and (control_files($R) | any(. as $f | $cmd | lc | contains($f | lc))) and ($cmd | test(">|write|dump|open\\([^)]*[\"']w")) then [{class: "controls", kind: "a script that may rewrite the task's control files"}] else [] end)
        # The machine's task store (lib/store.sh), which holds a store task's record.
        # (Its own path, or that path under ~: never the bare name, which code and tests use.)
        + (if $tool == "Bash" and ($R.db // "") != "" and (($cmd | lc | contains($R.db | lc))
             or (($R.user_home // "") != "" and ($R.db | lc | startswith(($R.user_home + "/") | lc))
                 and (($R.db[($R.user_home | length):]) as $rel
                      | ($cmd | lc | contains(("~" + $rel) | lc)) or ($cmd | lc | contains(("~" + ($R.user_home | split("/") | last) + $rel) | lc)))))
           then [{class: "controls", kind: "chartroom's task store"}] else [] end)
        + (if (write_tools | index($tool)) and ($paths | any(under_any(work_roots($R)) | not)) then [{class: "elsewhere", kind: "a file outside the worktree"}] else [] end)
        + ([$redir[] | select(under_any(work_roots($R) + dev_roots) | not)] as $out
           | [($out | map(select(unres_kind == null)) | if length > 0 then {class: "elsewhere", kind: "a write outside the worktree"} else empty end),
              ($out | map(unres_kind | select(. != null)) | unique[] | {class: "elsewhere", kind: .})])
        # A file the line writes or makes executable and runs (printf ... > x.sh; chmod +x x.sh;
        # ./x.sh, or bash x.sh): code the policy never read, as inline code is (bash_tracked_writes).
        + (if ($tw.runs_made // []) != [] then [{class: "elsewhere", kind: "a program the line wrote or made executable"}] else [] end)
        # A value slot read as one word by $PWD, $(pwd) or $HOME (inh_ok): only while that
        # directory's path holds no blank or glob character, which would split it.
        + (if $tool == "Bash" and ((($cmd | test("\\$\\{?PWD|\\$\\(pwd|`pwd")) and (($R.cwd // "") | test("[[:space:]*?\\[]")))
                                   or (($cmd | test("\\$\\{?HOME")) and (($R.user_home // "") | test("[[:space:]*?\\[]"))))
           then [{class: "elsewhere", kind: "a value the policy cannot read"}] else [] end)
      ) as $m
      | (
          if ($m | length) > 0 then
              # Each match needs a grant that covers it: an outward one by its own grant, a production
              # or flags one by prod-read when its commands only read. Then the line's other
              # commands must be ones the local rule would pass, so a grant never carries an
              # unread command along (`git push origin <branch>; rm -rf ~/x`).
              [$m[] | if .class == "outward" then {g: grant_for($R; $q.grants // []; $segs), segs: [.seg]}
                elif $tool == "Bash" and (.class | IN("production", "flags")) and (($q.grants // []) | index("prod-read"))
                     and (match_segs($segs) as $ms | ($ms | length) > 0 and ($ms | all(seg_reads)))
                  then {g: "prod-read", segs: match_segs($segs)}
                else {g: null} end] as $c
              | if ($c | all(.g != null)) and ($tool != "Bash" or ($q | bash_local($R; [$c[].segs[]] + (if $prodread then cloud_reads($segs) else [] end))))
                  then {verdict: "allow", rule: "grant:\([$c[].g] | unique | join(","))", why: "the task's grant covers it"}
                else ([$m[] | select(.class != "outward")] + [$m[] | select(.class == "outward")] | first) as $f
                  | {verdict: "card", rule: "commander:\($f.class)", why: $f.kind}
                end
            # 5. local, only for a prompt Claude would show
            elif $q.event == "pre-tool" then {verdict: "none", rule: "none", why: ""}
            elif (file_tools | index($tool)) and ($paths | length) > 0 and ((write_tools | index($tool)) == null or ($paths | all(under_any(work_roots($R)))))
              then {verdict: "allow", rule: "local:files", why: "inside the worktree"}
            elif $tool == "Bash" and ($q | bash_local($R)) then {verdict: "allow", rule: "local:bash", why: "inside the worktree"}
            elif $tool == "Bash" and $prodread and (cloud_reads($segs) | length) > 0 and ($q | bash_local($R; cloud_reads($segs)))
              then {verdict: "allow", rule: "grant:prod-read", why: "the task's grant covers it"}
            # agy_tool is the original name, set by the adapter after the arguments, so a raw
            # tool called own-steps cannot take the agy:own-steps allow.
            elif $R.agy and $tool == "agy:own-task" and $in.agy_tool == "manage_task" then {verdict: "allow", rule: "local:own-task", why: "manages this conversation's own background task"}
            elif $R.agy and $tool == "agy:own-steps" and $in.agy_tool == "update_steps" then {verdict: "allow", rule: "local:own-steps", why: "updates the worker's own checklist"}
            elif $R.agy and $tool == "agy:own-focus" and $in.agy_tool == "update_focus" then {verdict: "allow", rule: "local:own-focus", why: "updates the worker's own displayed focus"}
            elif $tool == "WebSearch" then {verdict: "allow", rule: "local:search", why: "a web search reads only"}
            else {verdict: "card", rule: "commander:unlisted", why: "no rule covers it"}
            end
      ) as $rest
      | ([$q.always[]? | select(.tool == $tool and .words == null) | select(
          # A prefix or glob pattern covers one plain command only: never a line that chains,
          # substitutes or redirects another command onto it (`npm test && git push ...`), nor one
          # whose own words write a file (`git diff --output=f`: ro_writes) as a redirect would.
          if $tool == "Bash" then (.pattern as $p
            | (($cmd | test("[;&|`\n<>]|\\$\\(") | not) and ($segs | all(ro_writes_plain))) as $plain
            | if ($p | endswith(":*")) then $plain and ($segs | length) == 1 and ($cmd == $p[:-2] or ($cmd | startswith($p[:-2] + " ")))
              elif ($p | contains("*")) then $plain and ($segs | length) == 1 and ($cmd | test("^" + ($p | split("*") | map(esc) | join(".*")) + "$"))
              else $cmd == $p end)
          # Bind the pattern first: past `$paths |`, `.` is the path list, not the always entry.
          elif (file_tools | index($tool)) then (.pattern as $p | $paths | any(.[]; . == $p))
          else .pattern == "sig:\($q.sig)" end)] | first) as $a
      | (if $a == null and $tool == "Bash" then always_words([$q.always[]? | select(.tool == "Bash" and (.words | type) == "array")]; $cmd; $segs; $rest) else null end) as $aw
      # 3. always for this task
      | (if $a != null then ($a.by // "commander") as $aby | {verdict: "allow", rule: "always:\($a.from)", why: "\(always_who($aby)) said always for this task", always_by: $aby}
         elif $aw != null then {verdict: "allow", rule: "always:\($aw.from)", why: "\(always_who($aw.by)) said always for this task", always_by: $aw.by}
         elif $rest.verdict == "allow" then $rest
         else (ruling_allow($q; $R; $tool; $paths; $cmd; $segs; $m; $rest) // $rest) end)
      | if $q.inspect_classes == true then . + {classes: [$m[] | {class, kind}], wpaths: $wpaths, non_ro_paths: $tw.non_ro_paths, all_paths: $tw.all_paths, tool_write_paths: (if (write_tools | index($tool)) then $paths else [] end), tool_all_paths: (if (file_tools | index($tool)) then $paths else [] end), unresolved_cwd: ($tw.unresolved_cwd // false), unreadable: (if $tool == "Bash" then second_mate_unreadable($cmd; $segs; $tw; $R) else null end), wrappers: ([$segs[] | .wrappers[]?] | unique), sm_net_clients: (if $tool == "Bash" then ([$segs[] | select(.head | IN(sm_net_clients[])) | .head] | unique) else [] end), sm_disallowed: (if $tool == "Bash" then ([$segs[] | select(sm_safe_seg | not) | (if .path != "" then .path else .head end)] | unique) else [] end), sm_risky: (if $tool == "Bash" then ([$segs[] as $s | ($s.args | join(" ")) as $al | if ($s.head == "find" and ($s.args | any(test("^-(exec|execdir|ok|okdir)$")))) then "find -exec executes an arbitrary subcommand" elif ($s.head == "fd" and ($s.args | any(test("^(-x|-X|--exec|--exec-batch)$")))) then "fd -exec executes an arbitrary subcommand" elif ($s.head == "git" and (($s | git_sub) as $g | ($g.sub == "rebase" and ($g.sargs | any(test("^(-x|--exec)(=|$)")))) or ($g.sub == "submodule" and ($g.sargs[0] // "") == "foreach") or ($g.sub == "bisect" and ($g.sargs[0] // "") == "run") or (($g.sub | IN("difftool", "mergetool")) and ($g.sargs | any(test("^(-x|--extcmd)(=|$)")))))) then "git subcommand runs an arbitrary shell command" elif (($s.env // []) | any(prod_word)) then "command sets a production environment variable" elif ($al | test("(postgres|postgresql|mysql|mariadb|mongodb|mongodb\\+srv|redis|rediss|mssql|sqlserver)://"; "i")) and ($al | test("localhost|127\\.0\\.0\\.1|::1|0\\.0\\.0\\.0"; "i") | not) then "command connects to a remote database URI" else empty end] | first // null) else null end), unknown: ([$segs[] | select((.soft // false) | not) | .head as $h | select($h != "" and (.path | test("/") | not) and ((ro_heads + rw_heads + infra_heads + known_heads) | index($h)) == null) | $h] | unique)} else . end
    end;

# The guards a Bash line meets by its text alone, for a line the policy failed to read: its
# words split crudely at blanks, quotes and operators. So an error in the reader never turns a
# guard's deny into a card the commander could approve. Null when none applies.
def guard_text:
  .roots as $R | (.input.command // "") as $cmd
  | [$cmd | scan("[^[:space:];&|()<>`\"']+")] as $w
  | if $R.agy and ($R.task_dir // "") != "" and ($cmd | contains($R.task_dir + "/.agents"))
      then {verdict: "deny", rule: "guard:controls", why: "touches the task's agy permission hooks"}
    elif ($R.permits // "") != "" and ($cmd | contains($R.permits))
      then {verdict: "deny", rule: "guard:store", why: "touches chartroom's permit store"}
    elif any(range(0; ($w | length) - 1);
           ($w[.] == "permit" and ($w[. + 1] | IN("answer", "grant", "revoke", "escalate")))
           or ($w[.] == "rule" and ($w[. + 1] | IN("permit", "add", "retire", "import"))))
      then {verdict: "deny", rule: "guard:self-answer", why: "answers, grants or alters chartroom permissions or rulings"}
    elif any(range(0; ($w | length) - 1);
           ($w[.] == "second-mate" and ($w[. + 1] | IN("ack", "note", "escalate", "stop", "start", "run", "service")))
           or ($w[.] == "--by" and $w[. + 1] == "second-mate"))
      then {verdict: "deny", rule: "guard:self-answer", why: "acts as chartroom's second mate"}
    elif ($R.task_dir // "") != "" and (control_files($R) | any(. as $f | $cmd | contains($f)))
      then {verdict: "deny", rule: "guard:controls", why: "names the task's own control files"}
    else null end;

# The verdict, and for Bash what an "always" answer would cover. A Bash line the policy fails on
# is the commander's to look at: with no verdict the hook would say nothing, and the line would run.
# The guards it meets by its text alone still deny it (guard_text).
(if .tool == "Bash" then . + {_bash: (try bash_read catch null)} else . end) as $q
| (try ($q | decide)
   catch (if $q.tool == "Bash" and $q.event != "denied"
          then ((try ($q | guard_text) catch null) // {verdict: "card", rule: "commander:elsewhere", why: "a command line the policy cannot read"})
          else error end))
| if $q.tool == "Bash" then . + {offer: (try (($q.input.command // "") as $c | always_offer($c; $q._bash.segs // ($c | segments))) catch null)} else . end
