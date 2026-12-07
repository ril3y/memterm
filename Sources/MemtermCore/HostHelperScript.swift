import CryptoKit
import Foundation

/// FR-68/69 (Hosts spec, "How the helper knows which session to sample"):
/// the POSIX sh helper memterm installs under the host store. It runs only
/// while memterm is connected, one request per short-lived SSH channel:
/// no daemon, no sudo, no rc edits, no architecture-specific binary.
///
/// Wire contract (version `protocolVersion`):
/// - Request on stdin: the operation name on the first line, then
///   `key=value` lines (fixed key set, values validated by the Mac and again
///   here: no control characters, so one value per line is unambiguous), a
///   blank line, then an optional payload of `len` bytes on one line.
///   Nothing variable ever travels in the SSH remote command string.
/// - Response on stdout: `B mth1`, then frames `F <key> <bytes>\n<value>\n`
///   (byte-counted under LC_ALL=C, so values may hold any byte but NUL),
///   then `E <frame count>`. Diagnostics go to stderr. Anything else (a
///   login banner, a truncated frame) makes the Mac discard the response.
public enum HostHelperScript {
    public static let protocolVersion = 1
    public static let helperVersion = 1

    /// The bytes memterm copies to the host; verified by readback digest.
    public static var digest: String { HostRecord.digest(of: Data(source.utf8)) }

    public static let source: String = #"""
#!/bin/sh
# memterm host helper (FR-68/69). Installed by memterm under <store>/helper/.
# Reads one request on stdin; writes framed output on stdout. Never runs
# anything it is sent, never edits rc files, never starts a background job.
LC_ALL=C
export LC_ALL
umask 077
PROC=${MTH_PROC:-/proc}
MTH_PROTO=1
MTH_HELPER=1
N=0
H='[0-9a-fA-F]'
UUIDPAT="$H$H$H$H$H$H$H$H-$H$H$H$H-$H$H$H$H-$H$H$H$H-$H$H$H$H$H$H$H$H$H$H$H$H"
D='[0-9]'
REVPAT="rev-$D$D$D$D$D$D$D$D$D.json"

out() { N=$((N + 1)); printf 'F %s %d\n%s\n' "$1" "${#2}" "$2"; }
finish() { printf 'E %d\n' "$N"; exit 0; }
fail() { out error "$1"; finish; }

# A command's exact output (command substitution would eat trailing
# newlines): capture_raw keeps every byte; capture_line drops just the one
# newline a line-printing tool (readlink) adds.
capture_raw() { _c=$("$@"; r=$?; echo .; exit $r) || return 1; _c=${_c%.}; }
capture_line() { capture_raw "$@" || return 1; _c=${_c%"
"}; }

is_uuid() { case $1 in $UUIDPAT) return 0 ;; esac; return 1; }
is_digits() { case $1 in '' | *[!0-9]*) return 1 ;; esac; return 0; }
has_cntrl() { case $1 in *[[:cntrl:]]*) return 0 ;; esac; return 1; }

# Absolute, no empty/./.. components, no trailing slash, no controls.
safe_abs() {
  case $1 in /) return 0 ;; /*) ;; *) return 1 ;; esac
  case $1 in */ | *//* | */./* | */../* | */. | */..) return 1 ;; esac
  has_cntrl "$1" && return 1
  return 0
}

uid=$(id -u)

# Directory owned by us, 0700, not a symlink.
# macOS: `ls -lde` lists one line per ACL entry after the item itself.
no_darwin_acl() { [ "$(ls -lde "$1" 2>/dev/null | wc -l | tr -d ' ')" = 1 ]; }

private_dir() {
  _pd=$1
  [ -L "$1" ] && return 1
  [ -d "$1" ] || return 1
  set -- $(ls -ldn "$1")
  [ "$3" = "$uid" ] || return 1
  # Exact mode; "." (SELinux label) grants nothing, "+" (an ACL) may, so
  # it is refused. macOS prints "@" (xattrs) in place of "+", so there the
  # ACL entries are checked directly.
  case $1 in drwx------ | drwx------.) return 0 ;; drwx------@) no_darwin_acl "$_pd" ;; *) return 1 ;; esac
}

private_file() {
  _pf=$1
  [ -L "$1" ] && return 1
  [ -f "$1" ] || return 1
  set -- $(ls -ln "$1")
  [ "$3" = "$uid" ] || return 1
  case $1 in -rw------- | -rw-------.) return 0 ;; -rw-------@) no_darwin_acl "$_pf" ;; *) return 1 ;; esac
}

# Create one directory level (never parents) or verify an existing one.
ensure_dir() {
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then
    mkdir "$1" 2>/dev/null || return 1
    chmod 700 "$1" || return 1
  fi
  private_dir "$1"
}

# No component of the store path may be a symlink (the Mac stores the
# physical path resolved at enrollment).
no_symlink_components() {
  _p=
  _rest=${1#/}
  while [ -n "$_rest" ]; do
    _part=${_rest%%/*}
    _p="$_p/$_part"
    [ -L "$_p" ] && return 1
    case $_rest in */*) _rest=${_rest#*/} ;; *) _rest= ;; esac
  done
  return 0
}

new_uuid() {
  _h=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ ${#_h} -eq 32 ] || return 1
  printf '%s\n' "$_h" | sed 's/^\(.\{8\}\)\(.\{4\}\).\(.\{3\}\).\(.\{3\}\)\(.\{12\}\)$/\1-\2-4\3-a\4-\5/'
}

r_root= r_ws= r_rev= r_len= r_path= r_names= r_pid= r_start= r_store= r_head= r_keep= r_digest= r_pdigest= r_tty=
read_request() {
  IFS= read -r op || fail "incomplete request"
  _terminated=no
  while IFS= read -r line; do
    if [ -z "$line" ]; then _terminated=yes; break; fi
    has_cntrl "$line" && fail "control character in request"
    k=${line%%=*}
    v=${line#*=}
    case $k in
      root) r_root=$v ;;
      ws) r_ws=$v ;;
      rev) r_rev=$v ;;
      len) r_len=$v ;;
      path) r_path=$v ;;
      pid) r_pid=$v ;;
      store) r_store=$v ;;
      head) r_head=$v ;;
      keep) r_keep=$v ;;
      digest) r_digest=$v ;;
      pdigest) r_pdigest=$v ;;
      tty) r_tty=$v ;;
      start) r_start=$v ;;
      name) r_names="$r_names$v
" ;;
      *) fail "unknown request key" ;;
    esac
  done
  # A request cut off before its blank terminator is never acted on.
  [ "$_terminated" = yes ] || fail "incomplete request"
}

store_paths() {
  safe_abs "$r_root" || fail "bad store root"
  [ "$r_root" = / ] && fail "bad store root"
  no_symlink_components "$r_root" || fail "symlink in store path"
  WSDIR="$r_root/hosts/v1/workspaces"
}

# Every operation after enrollment names the store it expects: the chain
# root → workspaces must be private real directories and store-id must
# match, so a remounted or replaced store is refused before any write.
enrolled_store() {
  store_paths
  is_uuid "$r_store" || fail "bad store id"
  for _d in "$r_root" "$r_root/hosts" "$r_root/hosts/v1" "$WSDIR"; do
    private_dir "$_d" || fail "store not private"
  done
  private_file "$r_root/store-id" || fail "store id not private"
  IFS= read -r _sid < "$r_root/store-id" || fail "store id unreadable"
  [ "$_sid" = "$r_store" ] || fail "different store"
}

ws_dir() {
  is_uuid "$r_ws" || fail "bad workspace id"
  WDIR="$WSDIR/$r_ws"
}

# Canonical positive decimal, at most nine digits (no leading zero: shell
# arithmetic would read it as octal).
canon_rev() {
  case $1 in '' | 0* | *[!0-9]*) return 1 ;; esac
  [ ${#1} -le 9 ]
}

rev_name() {
  canon_rev "$r_rev" || fail "bad revision"
  REVNAME=$(printf 'rev-%09d.json' "$r_rev")
}

# Flush one file or directory. A scoped sync that works elsewhere but fails
# on this path is a storage failure (status 1); where no scoped form exists
# a full sync stands in, and its own failure counts too.
sync_path() {
  sync -f "$1" 2>/dev/null && return 0
  sync -f / 2>/dev/null && return 1
  sync 2>/dev/null
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 < "$1" | sed 's/^.*= *//'
  else return 1
  fi
}

op_hello() {
  out proto "$MTH_PROTO"
  out helper "$MTH_HELPER"
  out os "$(uname -s 2>/dev/null)"
  out uid "$uid"
  safe_abs "$HOME" && out home "$HOME"
  if [ -r "$PROC/sys/kernel/random/boot_id" ]; then
    out boot_id "$(cat "$PROC/sys/kernel/random/boot_id" 2>/dev/null)"
  elif command -v sysctl >/dev/null 2>&1; then
    _b=$(sysctl -n kern.bootsessionuuid 2>/dev/null) && [ -n "$_b" ] && out boot_id "$_b"
  fi
  [ -r "$PROC/self/stat" ] && out cap procfs
  command -v ps >/dev/null 2>&1 && out cap ps
  command -v lsof >/dev/null 2>&1 && out cap lsof
  command -v readlink >/dev/null 2>&1 && out cap readlink
  finish
}

# Decode the octal escapes mountinfo uses in paths.
unescape_mount() { printf '%s' "$1" | sed 's/\\040/ /g; s/\\011/	/g; s/\\134/\\/g'; }

# macOS `mount` lines read "dev on <mountpoint> (type, opts…)". The mount
# point is compared as data, never used as a pattern. (A function, because
# some shells miscount parentheses in expansions inside $(...).)
bsd_mount_type() {
  mount 2>/dev/null | while IFS= read -r _l; do
    _r=${_l#* on }
    _mp=${_r% (*}
    if [ "$_mp" = "$1" ]; then
      printf '%s\n' "${_r##* (}" | cut -d, -f1 | tr -d ')'
      break
    fi
  done
}

op_storage() {
  safe_abs "$r_path" || fail "bad path"
  # A dangling link or a non-directory can't hold sessions: report it
  # instead of borrowing its parent's storage as evidence.
  if [ -L "$r_path" ] && [ ! -e "$r_path" ]; then out unusable dangling; finish; fi
  if [ -e "$r_path" ] && [ ! -d "$r_path" ]; then out unusable notdir; finish; fi
  _p=$r_path
  _exists=yes
  while [ ! -e "$_p" ]; do
    # A missing path below a dangling link or a file can never be created
    # as a directory there: unusable, not the parent's storage.
    if [ -L "$_p" ]; then out unusable dangling; finish; fi
    _exists=no
    _p=${_p%/*}
    [ -z "$_p" ] && _p=/
  done
  [ -d "$_p" ] || { out unusable notdir; finish; }
  _res=$(cd -P "$_p" 2>/dev/null && pwd -P) || fail "unreadable path"
  out resolved "$_res"
  out exists "$_exists"
  _best= _type=
  if [ -r "$PROC/self/mountinfo" ]; then
    while IFS= read -r _l; do
      set -- $_l
      _mp=$(unescape_mount "$5")
      _t=${_l#* - }
      _t=${_t%% *}
      case $_res/ in "$_mp"/* | "$_mp") ;; *) [ "$_mp" = / ] || continue ;; esac
      if [ ${#_mp} -ge ${#_best} ]; then _best=$_mp; _type=$_t; fi
    done < "$PROC/self/mountinfo"
  elif [ -r "$PROC/mounts" ]; then
    while IFS= read -r _l; do
      set -- $_l
      _mp=$(unescape_mount "$2")
      case $_res/ in "$_mp"/* | "$_mp") ;; *) [ "$_mp" = / ] || continue ;; esac
      if [ ${#_mp} -ge ${#_best} ]; then _best=$_mp; _type=$3; fi
    done < "$PROC/mounts"
  elif command -v df >/dev/null 2>&1; then
    _best=$(df -P "$_res" 2>/dev/null | sed -n '2s/.*%[[:space:]]*//p')
    if [ -n "$_best" ]; then
      _type=$(bsd_mount_type "$_best")
    fi
  fi
  [ -n "$_best" ] && out mountpoint "$_best"
  [ -n "$_type" ] && out fstype "$_type"
  finish
}

op_store_init() {
  store_paths
  _parent=${r_root%/*}
  [ -z "$_parent" ] && _parent=/
  # Never create the parent: an absent mount must not turn into a
  # directory on the RAM disk beneath it.
  [ -d "$_parent" ] || fail "store parent missing"
  ensure_dir "$r_root" || fail "store root not private"
  ensure_dir "$r_root/hosts" || fail "store not private"
  ensure_dir "$r_root/hosts/v1" || fail "store not private"
  ensure_dir "$WSDIR" || fail "store not private"
  _idf="$r_root/store-id"
  if [ ! -e "$_idf" ] && [ ! -L "$_idf" ]; then
    _id=$(new_uuid) || fail "no random source"
    _tmp="$r_root/.store-id.$$"
    printf '%s\n' "$_id" > "$_tmp" || fail "store not writable"
    ln "$_tmp" "$_idf" 2>/dev/null
    rm -f "$_tmp"
  fi
  private_file "$_idf" || fail "store id not private"
  IFS= read -r _sid < "$_idf"
  is_uuid "$_sid" || fail "bad store id"
  out store_id "$_sid"
  # Exclusive publication must hold here: a second hard link to a taken
  # name has to fail.
  # Exclusive publication must hold here: two different contenders race
  # for one name; the second must lose and the winner's bytes must survive
  # removal of its staging name.
  _a="$r_root/.linktest-a.$$"
  _b="$r_root/.linktest-b.$$"
  _w="$r_root/.linktest-w.$$"
  printf 'a' > "$_a" && printf 'b' > "$_b"
  if ln "$_a" "$_w" 2>/dev/null && ! ln "$_b" "$_w" 2>/dev/null; then
    rm -f "$_a"
    IFS= read -r _got < "$_w" || [ -n "$_got" ]
    [ "$_got" = a ] && [ -f "$_w" ] && [ ! -L "$_w" ] && out cap exclusive_link
  fi
  rm -f "$_a" "$_b" "$_w"
  finish
}

op_store_list() {
  enrolled_store
  _count=0
  for _d in "$WSDIR"/*; do
    [ -e "$_d" ] || continue
    _w=${_d##*/}
    is_uuid "$_w" || continue
    private_dir "$_d" || { out bad_workspace "$_w"; continue; }
    for _f in "$_d"/rev-*.json; do
      [ -e "$_f" ] || continue
      _n=${_f##*/}
      case $_n in $REVPAT) ;; *) continue ;; esac
      private_file "$_f" || continue
      _count=$((_count + 1))
      [ $_count -le 4096 ] || fail "too many revisions"
      out entry "$_w/$_n"
    done
  done
  finish
}

op_store_read() {
  enrolled_store
  ws_dir
  rev_name
  _f="$WDIR/$REVNAME"
  private_dir "$WDIR" || fail "workspace not private"
  [ -e "$_f" ] || fail "missing"
  private_file "$_f" || fail "revision not private"
  _sz=$(wc -c < "$_f" | tr -d ' ')
  [ "$_sz" -le 262144 ] || fail "too large"
  capture_raw cat "$_f" || fail "unreadable"
  # A shell variable can't hold NUL: if bytes went missing, refuse rather
  # than hand over different bytes under this name.
  [ ${#_c} -eq "$_sz" ] || fail "corrupt revision"
  out data "$_c"
  finish
}

op_store_publish() {
  enrolled_store
  ws_dir
  rev_name
  is_digits "$r_len" || fail "bad length"
  [ "$r_len" -le 262144 ] || fail "too large"
  # The payload line must arrive whole, newline included.
  IFS= read -r _payload || fail "incomplete payload"
  [ ${#_payload} -eq "$r_len" ] || fail "length mismatch"
  ensure_dir "$WDIR" || fail "workspace not private"
  _final="$WDIR/$REVNAME"
  # An existing name: a valid winner means we lost the race; anything else
  # (a directory, a link, a foreign file) is a storage fault.
  if [ -e "$_final" ] || [ -L "$_final" ]; then
    private_file "$_final" && { out result taken; finish; }
    fail "revision path occupied"
  fi
  _tmp="$WDIR/.stage-$$-$(od -An -tx1 -N4 /dev/urandom 2>/dev/null | tr -d ' \n')"
  printf '%s' "$_payload" > "$_tmp" || { rm -f "$_tmp"; fail "write failed"; }
  sync_path "$_tmp" || { rm -f "$_tmp"; fail "sync failed"; }
  if ln "$_tmp" "$_final" 2>/dev/null; then
    # Same inode at the final name, a private regular file: ours.
    if [ "$_tmp" -ef "$_final" ] && private_file "$_final"; then
      rm -f "$_tmp"
      # Linked but the directory entry may not be durable yet: keep the
      # file and let the Mac reconcile by reading it back.
      if sync_path "$WDIR"; then out result published; else out result uncertain; fi
      finish
    fi
    rm -f "$_tmp"
    fail "publish verification failed"
  fi
  rm -f "$_tmp"
  if [ -e "$_final" ] && private_file "$_final"; then out result taken; finish; fi
  fail "link failed"
}

# Prune is bound to the exact head bytes the Mac validated (digest) and,
# when two are kept, to the predecessor named by that head's parent digest.
# The Mac decides keep=1 only after decoding a top-level tombstone. Any
# revision-shaped entry that isn't a private regular file, or a retained
# file that is missing or different, stops the prune before anything goes.
op_store_prune() {
  enrolled_store
  ws_dir
  private_dir "$WDIR" || fail "workspace not private"
  case $r_head in $REVPAT) ;; *) fail "bad head" ;; esac
  case $r_keep in 1 | 2) ;; *) fail "bad keep" ;; esac
  case $r_digest in '' | *[!0-9a-f]*) fail "bad digest" ;; esac
  [ ${#r_digest} -eq 64 ] || fail "bad digest"
  if [ "$r_keep" = 2 ]; then
    case $r_pdigest in '' | *[!0-9a-f]*) fail "bad digest" ;; esac
    [ ${#r_pdigest} -eq 64 ] || fail "bad digest"
  fi
  printf '%s' "$r_names" | while IFS= read -r _n; do
    case $_n in $REVPAT) ;; *) exit 1 ;; esac
  done || fail "bad name"
  for _f in "$WDIR"/rev-*.json; do
    [ -e "$_f" ] || [ -L "$_f" ] || continue
    _n=${_f##*/}
    case $_n in $REVPAT) private_file "$_f" || fail "invalid revision entry" ;; esac
  done
  _all=$(revision_names "$WDIR")
  _latest=$(printf '%s\n' "$_all" | sed -n '$p')
  [ "$_latest" = "$r_head" ] || fail "head changed"
  _hd=$(sha256_of "$WDIR/$r_head") || fail "no digest tool"
  [ "$_hd" = "$r_digest" ] || fail "head changed"
  _protected=$r_head
  if [ "$r_keep" = 2 ]; then
    _hn=${r_head#rev-}
    _hn=${_hn%.json}
    while case $_hn in 0*) true ;; *) false ;; esac; do _hn=${_hn#0}; done
    [ -n "$_hn" ] && [ "$_hn" -gt 1 ] || fail "no predecessor"
    _prev=$(printf 'rev-%09d.json' $((_hn - 1)))
    [ -e "$WDIR/$_prev" ] || fail "predecessor missing"
    _pd=$(sha256_of "$WDIR/$_prev") || fail "no digest tool"
    [ "$_pd" = "$r_pdigest" ] || fail "predecessor changed"
    _protected="$_protected
$_prev"
  fi
  _result=$(printf '%s' "$r_names" | while IFS= read -r _n; do
    printf '%s\n' "$_protected" | grep -qxF "$_n" && { printf 'P %s\n' "$_n"; continue; }
    _f="$WDIR/$_n"
    [ -e "$_f" ] || continue
    if private_file "$_f" && rm -f "$_f" && [ ! -e "$_f" ]; then
      printf 'R %s\n' "$_n"
    else
      printf 'X %s\n' "$_n"
    fi
  done)
  _old_ifs=$IFS
  IFS='
'
  set -f
  for _r in $_result; do
    case $_r in
      'R '*) out removed "${_r#R }" ;;
      'P '*) out protected "${_r#P }" ;;
      'X '*) out failed "${_r#X }" ;;
    esac
  done
  set +f
  IFS=$_old_ifs
  finish
}

revision_names() {
  for _f in "$1"/rev-*.json; do
    [ -e "$_f" ] || continue
    _n=${_f##*/}
    case $_n in ($REVPAT) printf '%s\n' "$_n" ;; esac
  done | sort
}

# --- sample: the foreground job of one bound shell ------------------------
# Facts only, bounded, same account, same terminal. No argument text and no
# environment values leave the host except the two provider root variables
# (absolute paths) and fixed entry-point names this helper recognizes
# itself. Every member is re-checked (start, group, terminal, owner) after
# its facts are collected, and the shell, its foreground group and the set
# of members after the whole scan; any change voids the sample.

MAXMEMBERS=32
MAXFILES=16

session_file() {
  case $1 in
    */sessions/*/*/*/rollout-*.jsonl) return 0 ;;
    */projects/*/*.jsonl) return 0 ;;
  esac
  return 1
}

# NUL-separated proc entries, one per line, with any newline INSIDE an
# entry turned into \001 first (so it can't start a fake entry; such
# entries then fail the control-character check).
nul_lines() { tr '\n\000' '\001\n' < "$1" 2>/dev/null; }

# Linux: fields of <proc>/<pid>/stat after the "(comm)" part, which may
# itself hold spaces or parentheses.
read_stat() {
  _st=
  [ -r "$PROC/$1/stat" ] || return 1
  IFS= read -r _st < "$PROC/$1/stat" || [ -n "$_st" ] || return 1
  ST_COMM=${_st#*\(}
  ST_COMM=${ST_COMM%\)*}
  set -- ${_st##*\) }
  [ $# -ge 20 ] || return 1
  ST_PPID=$2 ST_PGRP=$3 ST_TTY=$5 ST_TPGID=$6 ST_START=${20}
  return 0
}

# Real, effective, saved and filesystem uid must all be ours; a process in
# a setuid transition (any of them different) counts as foreign.
proc_uid() {
  while IFS= read -r _l; do
    case $_l in
      Uid:*)
        set -- $_l
        [ "$2" = "$3" ] && [ "$2" = "$4" ] && [ "$2" = "$5" ] && { printf '%s\n' "$2"; return 0; }
        printf 'mixed\n'
        return 0
        ;;
    esac
  done < "$PROC/$1/status"
  return 1
}

file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# A recognized agent entry point: the native binary, or node running the
# package's own entry script (argv[1]). Nothing else counts.
entry_of() {
  # $1 = comm/exe base name, $2 = argv[1] full path (may be empty)
  case $1 in codex) echo codex; return ;; claude) echo claude; return ;; esac
  case $1 in node | nodejs) ;; *) return ;; esac
  case $2 in
    */@openai/codex/bin/codex.js) echo codex ;;
    */@anthropic-ai/claude-code/cli.js) echo claude ;;
  esac
}

# Claude Code's per-pid registry. Only a real JSON parser may read it (a
# Python 3 found on the host; duplicate keys at any level, by decoded name,
# make it ambiguous), the read itself is bounded, and the file must be
# unchanged (inode, size, mtime) across the read. Only the pid, the session
# UUID and the mtime leave the host. Without a capable parser no registry
# evidence is reported (an open transcript can still prove the session).
inode_size_mtime() { ls -lin "$1" 2>/dev/null | { read -r _i _m _n _u _g _sz _rest; printf '%s %s ' "$_i" "$_sz"; }; file_mtime "$1"; }

REGISTRY_PY='
import json, re, sys
def pairs(items):
    keys = [k for k, _ in items]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(items)
data = sys.stdin.buffer.read(8193)
if len(data) > 8192:
    sys.exit(1)
obj = json.loads(data.decode("utf-8"), object_pairs_hook=pairs)
pid, sid = obj.get("pid"), obj.get("sessionId")
if type(obj) is not dict or type(pid) is not int or pid <= 0 or type(sid) is not str:
    sys.exit(1)
if not re.fullmatch(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", sid):
    sys.exit(1)
sys.stdout.write("%d %s\n" % (pid, sid))
'

registry_facts() {
  # $1 = pid, $2 = config dir; sets RG_PID RG_SESSION RG_MTIME
  RG_PID= RG_SESSION= RG_MTIME=
  _rf="$2/sessions/$1.json"
  [ -f "$_rf" ] && [ ! -L "$_rf" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  _before=$(inode_size_mtime "$_rf")
  _fields=$(python3 -I -S -c "$REGISTRY_PY" < "$_rf" 2>/dev/null) || return 0
  _after=$(inode_size_mtime "$_rf")
  [ -n "$_before" ] && [ "$_before" = "$_after" ] || return 0
  set -- $_fields
  [ $# -eq 2 ] && is_digits "$1" && is_uuid "$2" || return 0
  _mt=${_after##* }
  is_digits "$_mt" || return 0
  RG_PID=$1 RG_SESSION=$2 RG_MTIME=$_mt
}

# One member's facts into M_* variables (nothing emitted yet). Ownership,
# terminal and foreground group are checked BEFORE anything sensitive (cwd,
# environment, open files, registry) is read.
lin_collect() {
  _m=$1
  read_stat "$_m" || return 1
  M_PID=$_m M_START=$ST_START M_PGRP=$ST_PGRP M_TTY=$ST_TTY M_COMM=$ST_COMM
  M_UID=$(proc_uid "$_m") || return 1
  [ "$M_UID" = "$uid" ] || return 2
  [ "$M_TTY" = "$S_TTY" ] && [ "$M_PGRP" = "$S_TPGID" ] || return 1
  M_EXE= M_CWD= M_ENTRY= M_CODEXHOME= M_CLAUDEDIR= M_FILES= M_NFILES=0 M_FILESMORE=
  if capture_line readlink "$PROC/$_m/exe" 2>/dev/null; then M_EXE=${_c##*/}; fi
  if capture_line readlink "$PROC/$_m/cwd" 2>/dev/null; then has_cntrl "$_c" || M_CWD=$_c; fi
  _arg1=$(nul_lines "$PROC/$_m/cmdline" | sed -n '2p')
  has_cntrl "$_arg1" && _arg1=
  M_ENTRY=$(entry_of "${M_EXE:-$M_COMM}" "$_arg1")
  [ -n "$M_ENTRY" ] || M_ENTRY=$(entry_of "$M_COMM" "$_arg1")
  if [ -n "$M_ENTRY" ] && [ -r "$PROC/$_m/environ" ]; then
    _e=$(nul_lines "$PROC/$_m/environ" | grep '^CODEX_HOME=/' | head -n 1)
    has_cntrl "$_e" || M_CODEXHOME=${_e#CODEX_HOME=}
    _e=$(nul_lines "$PROC/$_m/environ" | grep '^CLAUDE_CONFIG_DIR=/' | head -n 1)
    has_cntrl "$_e" || M_CLAUDEDIR=${_e#CLAUDE_CONFIG_DIR=}
    safe_abs "$M_CODEXHOME" || M_CODEXHOME=
    safe_abs "$M_CLAUDEDIR" || M_CLAUDEDIR=
  fi
  if [ -n "$M_ENTRY" ]; then
    for _fd in "$PROC/$_m"/fd/*; do
      capture_line readlink "$_fd" 2>/dev/null || continue
      session_file "$_c" || continue
      has_cntrl "$_c" && continue
      if [ "$M_NFILES" -ge $MAXFILES ]; then M_FILESMORE=yes; break; fi
      M_FILES="$M_FILES$_c
"
      M_NFILES=$((M_NFILES + 1))
    done
  fi
  M_EPOCH=
  if [ -n "$BTIME" ] && [ -n "$HZ" ]; then M_EPOCH=$((BTIME + M_START / HZ)); fi
  RG_PID= RG_SESSION= RG_MTIME=
  [ "$M_ENTRY" = claude ] && registry_facts "$_m" "${M_CLAUDEDIR:-$HOME/.claude}"
  lin_same "$_m" "$M_START" "$M_PGRP" "$M_TTY" || return 1
  return 0
}

# The same process, group, terminal and owner as captured.
lin_same() {
  read_stat "$1" || return 1
  [ "$ST_START" = "$2" ] && [ "$ST_PGRP" = "$3" ] && [ "$ST_TTY" = "$4" ] || return 1
  [ "$(proc_uid "$1")" = "$uid" ]
}

emit_member() {
  out member "$M_PID"
  out m_start "$M_START"
  [ -n "$M_EPOCH" ] && out m_epoch "$M_EPOCH"
  out m_comm "$M_COMM"
  [ -n "$M_EXE" ] && out m_exe "$M_EXE"
  [ -n "$M_CWD" ] && out m_cwd "$M_CWD"
  [ -n "$M_ENTRY" ] && out m_entry "$M_ENTRY"
  [ -n "$M_CODEXHOME" ] && out m_codex_home "$M_CODEXHOME"
  [ -n "$M_CLAUDEDIR" ] && out m_claude_dir "$M_CLAUDEDIR"
  _old_ifs=$IFS
  IFS='
'
  set -f
  for _f in $M_FILES; do out m_file "$_f"; done
  set +f
  IFS=$_old_ifs
  [ -n "$M_FILESMORE" ] && out m_incomplete files
  if [ -n "$RG_SESSION" ]; then
    out m_reg_pid "$RG_PID"
    out m_reg_session "$RG_SESSION"
    out m_reg_mtime "$RG_MTIME"
  fi
}

lin_group_members() {
  # $1 = pgrp; prints member pids, sorted.
  for _d in "$PROC"/[0-9]*; do
    _p=${_d##*/}
    is_digits "$_p" || continue
    read_stat "$_p" || continue
    [ "$ST_PGRP" = "$1" ] && printf '%s\n' "$_p"
  done | sort -n
}

op_sample_linux() {
  read_stat "$r_pid" || fail "shell gone"
  [ "$ST_START" = "$r_start" ] || fail "shell replaced"
  [ -z "$r_tty" ] || [ "$ST_TTY" = "$r_tty" ] || fail "shell replaced"
  _suid=$(proc_uid "$r_pid") || fail "shell gone"
  [ "$_suid" = "$uid" ] || fail "foreign shell"
  S_TTY=$ST_TTY S_PGRP=$ST_PGRP S_TPGID=$ST_TPGID
  [ "$S_TTY" != 0 ] && [ "$S_TPGID" -gt 0 ] 2>/dev/null || fail "no controlling terminal"
  # Without the real clock rate there is no start epoch (never a guess).
  HZ=$(getconf CLK_TCK 2>/dev/null)
  is_digits "$HZ" && [ "$HZ" -gt 0 ] || HZ=
  BTIME=$(sed -n 's/^btime \([0-9][0-9]*\)$/\1/p' "$PROC/stat" 2>/dev/null)
  is_digits "$BTIME" || BTIME=
  out shell_tty "$S_TTY"
  if capture_line readlink "$PROC/$r_pid/cwd" 2>/dev/null; then has_cntrl "$_c" || out shell_cwd "$_c"; fi
  out fg_pgid "$S_TPGID"
  if [ "$S_TPGID" = "$S_PGRP" ]; then
    out idle yes
  else
    _pids=$(lin_group_members "$S_TPGID")
    [ -n "$_pids" ] || fail "sample changed"
    _n=0
    _ids=
    for _p in $_pids; do
      _n=$((_n + 1))
      if [ $_n -gt $MAXMEMBERS ]; then out incomplete members; break; fi
      lin_collect "$_p"
      case $? in 0) ;; 2) fail "foreign member" ;; *) fail "sample changed" ;; esac
      _ids="$_ids$M_PID $M_START $M_PGRP $M_TTY
"
      emit_member
    done
    [ "$(lin_group_members "$S_TPGID")" = "$_pids" ] || fail "sample changed"
    # Every accepted member is still the same process, owner and group.
    _old_ifs=$IFS
    IFS='
'
    for _id in $_ids; do
      IFS=$_old_ifs
      set -- $_id
      lin_same "$1" "$2" "$3" "$4" || fail "sample changed"
    done
    IFS=$_old_ifs
  fi
  # The shell, its terminal and its foreground group are unchanged.
  read_stat "$r_pid" || fail "shell replaced"
  [ "$ST_START" = "$r_start" ] && [ "$ST_TTY" = "$S_TTY" ] && [ "$ST_TPGID" = "$S_TPGID" ] || fail "sample changed"
  out verified yes
  finish
}

bsd_epoch() { date -j -f '%a %b %e %T %Y' "$1" +%s 2>/dev/null; }

# BSD: one `ps` line for a pid → B_UID B_TTY B_TPGID B_PGID B_START.
bsd_row() {
  _r=$(ps -o ruid= -o uid= -o tty= -o tpgid= -o pgid= -o lstart= -p "$1" 2>/dev/null) || return 1
  [ -n "$_r" ] || return 1
  set -- $_r
  [ $# -ge 10 ] || return 1
  # Real and effective uid must agree, as on Linux.
  if [ "$1" = "$2" ]; then B_UID=$2; else B_UID=mixed; fi
  B_TTY=$3 B_TPGID=$4 B_PGID=$5
  shift 5
  B_START="$*"
}

bsd_same() {
  bsd_row "$1" || return 1
  [ "$B_START" = "$2" ] && [ "$B_PGID" = "$3" ] && [ "$B_TTY" = "$4" ] && [ "$B_UID" = "$uid" ]
}

bsd_group_members() {
  ps -A -o pid= -o pgid= 2>/dev/null | while read -r _p _g; do
    [ "$_g" = "$1" ] && printf '%s\n' "$_p"
  done | sort -n
}

bsd_collect() {
  _m=$1
  bsd_row "$_m" || return 1
  M_PID=$_m M_START=$B_START M_PGRP=$B_PGID M_TTY=$B_TTY M_UID=$B_UID
  [ "$M_UID" = "$uid" ] || return 2
  [ "$M_TTY" = "$S_TTY" ] && [ "$M_PGRP" = "$S_TPGID" ] || return 1
  _comm=$(ps -o comm= -p "$_m" 2>/dev/null)
  M_COMM=${_comm##*/}
  has_cntrl "$M_COMM" && M_COMM=
  M_EXE= M_CWD= M_CODEXHOME= M_CLAUDEDIR= M_FILES= M_NFILES=0 M_FILESMORE=
  _args=$(ps -o args= -p "$_m" 2>/dev/null)
  set -f
  set -- $_args
  set +f
  M_ENTRY=$(entry_of "$M_COMM" "${2:-}")
  if command -v lsof >/dev/null 2>&1; then
    _cwd=$(lsof -a -p "$_m" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
    has_cntrl "$_cwd" || M_CWD=$_cwd
    if [ -n "$M_ENTRY" ]; then
      _all=$(lsof -a -p "$_m" -Fn 2>/dev/null | sed -n 's/^n//p')
      _old_ifs=$IFS
      IFS='
'
      set -f
      for _f in $_all; do
        session_file "$_f" || continue
        if [ "$M_NFILES" -ge $MAXFILES ]; then M_FILESMORE=yes; break; fi
        M_FILES="$M_FILES$_f
"
        M_NFILES=$((M_NFILES + 1))
      done
      set +f
      IFS=$_old_ifs
    fi
  fi
  M_EPOCH=$(bsd_epoch "$M_START")
  RG_PID= RG_SESSION= RG_MTIME=
  [ "$M_ENTRY" = claude ] && registry_facts "$_m" "$HOME/.claude"
  bsd_same "$_m" "$M_START" "$M_PGRP" "$M_TTY"
}

op_sample_bsd() {
  command -v ps >/dev/null 2>&1 || fail "no process listing"
  set -- $r_start
  _want="$*"
  bsd_row "$r_pid" || fail "shell gone"
  [ "$B_START" = "$_want" ] || fail "shell replaced"
  [ -z "$r_tty" ] || [ "$B_TTY" = "$r_tty" ] || fail "shell replaced"
  [ "$B_UID" = "$uid" ] || fail "foreign shell"
  S_TTY=$B_TTY S_PGRP=$B_PGID S_TPGID=$B_TPGID
  case $S_TTY in '' | '??' | '-') fail "no controlling terminal" ;; esac
  [ "$S_TPGID" -gt 0 ] 2>/dev/null || fail "no controlling terminal"
  out shell_tty "$S_TTY"
  if command -v lsof >/dev/null 2>&1; then
    _cwd=$(lsof -a -p "$r_pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
    [ -n "$_cwd" ] && ! has_cntrl "$_cwd" && out shell_cwd "$_cwd"
  fi
  out fg_pgid "$S_TPGID"
  if [ "$S_TPGID" = "$S_PGRP" ]; then
    out idle yes
  else
    _pids=$(bsd_group_members "$S_TPGID")
    [ -n "$_pids" ] || fail "sample changed"
    _n=0
    _ids=
    for _p in $_pids; do
      _n=$((_n + 1))
      if [ $_n -gt $MAXMEMBERS ]; then out incomplete members; break; fi
      bsd_collect "$_p"
      case $? in 0) ;; 2) fail "foreign member" ;; *) fail "sample changed" ;; esac
      _ids="$_ids$M_PID|$M_START|$M_PGRP|$M_TTY
"
      emit_member
    done
    [ "$(bsd_group_members "$S_TPGID")" = "$_pids" ] || fail "sample changed"
    _old_ifs=$IFS
    IFS='
'
    for _id in $_ids; do
      IFS='|'
      set -- $_id
      IFS=$_old_ifs
      bsd_same "$1" "$2" "$3" "$4" || fail "sample changed"
      IFS='
'
    done
    IFS=$_old_ifs
  fi
  bsd_row "$r_pid" || fail "shell replaced"
  [ "$B_START" = "$_want" ] && [ "$B_TTY" = "$S_TTY" ] && [ "$B_TPGID" = "$S_TPGID" ] || fail "sample changed"
  out verified yes
  finish
}

op_sample() {
  is_digits "$r_pid" || fail "bad pid"
  [ -n "$r_start" ] || fail "missing start"
  if [ -r "$PROC/self/stat" ] || [ -n "${MTH_PROC:-}" ]; then op_sample_linux; else op_sample_bsd; fi
}

printf 'B mth1\n'
read_request
case $op in
  hello) op_hello ;;
  storage) op_storage ;;
  store-init) op_store_init ;;
  store-list) op_store_list ;;
  store-read) op_store_read ;;
  store-publish) op_store_publish ;;
  store-prune) op_store_prune ;;
  sample) op_sample ;;
  *) fail "unknown operation" ;;
esac
"""#
}
