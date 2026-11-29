#!/usr/bin/env bash
# Install Claude Code, OpenAI Codex CLI, Gemini CLI, Antigravity CLI (agy) and
# the Hugging Face CLI (hf) on this macOS or Linux machine, and register Hugging
# Face's MCP server with Codex and Gemini (Gemini on Linux only; elsewhere the
# entry is printed). Claude Code, Codex and agy are native
# binaries put in place by their official installers (npm is the fallback for
# Codex); Gemini CLI is an npm package, so Node.js 20+ is installed for it; hf
# comes from its official installer, which needs Python 3.10+. Idempotent: rerun
# to upgrade.
# Run it on the target, or push it to every host with run-remote.sh (add --tty
# there when sudo on the host asks for a password).
#
# The CLIs are put on the PATH of later shells, including a plain
# 'ssh <host> claude': zsh reads ~/.zshenv, and Debian/Ubuntu/Fedora bash read
# ~/.bashrc, where the line goes above the stock "not interactive: return"
# guard. A shell that reads neither for ssh commands (Arch's bash) gets links in
# /usr/local/bin instead.
#
# Exit: 0 when every requested CLI is installed and a plain ssh command finds
# it, 1 when something failed (the last line says what), 2 on bad arguments.
#
# Usage: bootstrap-ai-clis.sh [--skip-claude] [--skip-codex] [--skip-gemini] [--skip-agy] [--skip-node]
#                             [--with-node] [--skip-hf] [--with-claude-hf-mcp]
set -u

usage() {
  cat <<'EOF'
Usage: bootstrap-ai-clis.sh [--skip-claude] [--skip-codex] [--skip-gemini] [--skip-agy] [--skip-node]
                            [--with-node] [--skip-hf] [--with-claude-hf-mcp]
Installs or updates Claude Code, Codex CLI, Gemini CLI, Antigravity CLI (agy) and the Hugging Face
CLI (hf; Node.js 20+ for Gemini, Python 3.10+ for hf), and registers Hugging Face's MCP server with
Codex and Gemini (Gemini on Linux only; elsewhere it prints the entry to add by hand).
  --skip-claude|--skip-codex|--skip-gemini|--skip-agy   leave that CLI alone
  --skip-hf             no hf CLI and no Hugging Face MCP registration
  --with-claude-hf-mcp  also register the Hugging Face MCP server with Claude Code (see register_hf_mcp)
  --skip-node   never install Node.js (Gemini then needs Node 20+ already)
  --with-node   install Node.js 20+ even when Gemini is skipped (the trimurti-ops
                MCP server needs it on the admin machine)
  -h, --help    this text
Exit: 0 all requested CLIs installed and on the PATH of a plain 'ssh <host> <cli>',
      1 something failed (see the last line), 2 bad arguments.
EOF
}

SKIP_CLAUDE=0; SKIP_CODEX=0; SKIP_GEMINI=0; SKIP_AGY=0; SKIP_NODE=0; WITH_NODE=0; SKIP_HF=0; CLAUDE_HF_MCP=0
for a in "$@"; do
  case "$a" in
    --skip-claude) SKIP_CLAUDE=1 ;;
    --skip-codex)  SKIP_CODEX=1 ;;
    --skip-gemini) SKIP_GEMINI=1 ;;
    --skip-agy)    SKIP_AGY=1 ;;
    --skip-node)   SKIP_NODE=1 ;;
    --with-node)   WITH_NODE=1 ;;
    --skip-hf)     SKIP_HF=1 ;;
    --with-claude-hf-mcp) CLAUDE_HF_MCP=1 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "unknown flag: $a" >&2; usage >&2; exit 2 ;;
  esac
done
if [ "$SKIP_NODE" = 1 ] && [ "$WITH_NODE" = 1 ]; then
  echo "--skip-node and --with-node contradict each other" >&2; usage >&2; exit 2
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN\033[0m %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
OS="$(uname -s)"
HOST="$(uname -n)"; HOST="${HOST%%.*}"
ME="$(id -un)"
SUDO=""; [ "$(id -u)" -ne 0 ] && have sudo && SUDO="sudo"
FAILED=""
failed() { FAILED="$FAILED $1"; }
# hf prints a once-a-day update/skill hint on stderr before its output, which the version table
# would read instead of the version. This only silences the hints; `hf update` still checks PyPI.
export HF_HUB_DISABLE_UPDATE_CHECK=1
# An ssh command starts with a bare PATH: look where earlier runs, npm and Homebrew put things.
[ "$OS" = "Darwin" ] && PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"
if have npm; then
  p="$(npm prefix -g 2>/dev/null)/bin"
  case ":$PATH:" in *":$p:"*) ;; *) PATH="$PATH:$p" ;; esac
fi
# The PATH sshd hands a plain 'ssh <host> cmd' before the shell's own files run.
if [ "$OS" = "Darwin" ]; then SSH_PATH=/usr/bin:/bin:/usr/sbin:/sbin; else SSH_PATH=/usr/local/bin:/usr/bin:/bin; fi
LOGIN_SHELL="${SHELL:-}"
[ -n "$LOGIN_SHELL" ] || LOGIN_SHELL="$(getent passwd "$ME" 2>/dev/null | cut -d: -f7)"
[ -n "$LOGIN_SHELL" ] || LOGIN_SHELL="$(dscl . -read "/Users/$ME" UserShell 2>/dev/null | awk '{print $2}')"
[ -n "$LOGIN_SHELL" ] || LOGIN_SHELL=/bin/bash

# Root for package installs and links: fail fast when sudo would have to ask and cannot.
SUDO_RC=""
need_sudo() {
  [ -z "$SUDO_RC" ] || return "$SUDO_RC"
  SUDO_RC=0
  if [ "$(id -u)" -eq 0 ]; then :
  elif [ -z "$SUDO" ]; then warn "this step needs root and sudo is not installed on $HOST"; SUDO_RC=1
  elif sudo -n true 2>/dev/null || ( : </dev/tty ) 2>/dev/null; then :
  else warn "sudo needs a password on $HOST: rerun with --tty or run it locally"; SUDO_RC=1; fi
  return "$SUDO_RC"
}

# Download an installer, then run it: 'curl | sh' reports success when the download fails.
fetch_run() {   # url, then the command that runs the downloaded file
  local url="$1" f rc; shift
  f="$(mktemp "${TMPDIR:-/tmp}/trimurti-installer.XXXXXX")" || return 1
  if curl -fsSL "$url" -o "$f"; then "$@" "$f"; rc=$?; else warn "could not download $url"; rc=1; fi
  rm -f "$f"; return "$rc"
}

# Put a directory on PATH now and in the shell start files, at the top, once.
ensure_path() {
  local d="$1" line rc
  case ":$PATH:" in *":$d:"*) ;; *) PATH="$d:$PATH"; export PATH ;; esac
  case ":$SSH_PATH:" in *":$d:"*) return 0 ;; esac   # every shell has it already
  line="case \":\$PATH:\" in *\":$d:\"*) ;; *) export PATH=\"$d:\$PATH\" ;; esac  # added by bootstrap-ai-clis.sh"
  case "$LOGIN_SHELL" in */zsh) touch "$HOME/.zshenv" ;; */bash) touch "$HOME/.bashrc" ;; esac
  for rc in "$HOME/.zshenv" "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile"; do
    [ -f "$rc" ] || continue
    grep -qxF "$line" "$rc" && continue
    { printf '%s\n' "$line"; cat "$rc"; } > "$rc.trimurti-tmp" && cat "$rc.trimurti-tmp" > "$rc"
    rm -f "$rc.trimurti-tmp"
  done
}

# Would a fresh 'ssh <this host> ...' find these commands? Asks the login shell the way sshd starts it.
ssh_finds() {
  local c cmd="true"
  for c in "$@"; do cmd="$cmd && command -v $c"; done
  env -i HOME="$HOME" USER="$ME" LOGNAME="$ME" SHELL="$LOGIN_SHELL" PATH="$SSH_PATH" \
    SSH_CLIENT="127.0.0.1 22 22" SSH_CONNECTION="127.0.0.1 22 127.0.0.1 22" \
    "$LOGIN_SHELL" -c "$cmd" </dev/null >/dev/null 2>&1
}

# Make a plain 'ssh <host> <cli>' work: start-file PATH lines, or a /usr/local/bin link
# where the shell reads no start file for ssh commands (Arch's bash).
reach() {
  local c="$1" x p need="$1"
  [ "$c" = gemini ] && need="gemini node"
  for x in $need; do
    p="$(command -v "$x")" || continue
    p="$(dirname "$p")"
    case ":$SSH_PATH:" in *":$p:"*) ;; *) ensure_path "$p" ;; esac
  done
  # shellcheck disable=SC2086
  ssh_finds $need && return 0
  if [ "$OS" = "Linux" ] && [ -d /usr/local/bin ] && [ ! -e "/usr/local/bin/$c" ] && need_sudo; then
    log "linking $c into /usr/local/bin ($(basename "$LOGIN_SHELL") reads no start file for ssh commands here)"
    # shellcheck disable=SC2086
    $SUDO ln -sfn "$(command -v "$c")" "/usr/local/bin/$c" && ssh_finds $need && return 0
  fi
  warn "$c is installed, but a plain 'ssh $HOST $c' will not find it (login shell $LOGIN_SHELL)"
  return 1
}

node_ok() { have node && [ "$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)" -ge 20 ]; }

install_node() {
  local cand
  if node_ok; then log "node $(node --version) present"; return 0; fi
  log "installing Node.js 22 (Gemini CLI and the trimurti-ops MCP server need 20+)"
  if [ "$OS" = "Darwin" ]; then
    have brew || { warn "Homebrew is missing. Install it from https://brew.sh, then rerun."; return 1; }
    brew install node >/dev/null 2>&1 || brew upgrade node >/dev/null 2>&1 || true
  else
    need_sudo || return 1
    if have apt-get; then
      $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg >/dev/null
      # shellcheck disable=SC2086
      fetch_run https://deb.nodesource.com/setup_22.x $SUDO ${SUDO:+-E} bash >/dev/null \
        || warn "NodeSource setup failed; trying this release's own nodejs package"
      cand="$(apt-cache policy nodejs 2>/dev/null | awk '/Candidate:/ {print $2}')"; cand="${cand#*:}"; cand="${cand%%.*}"
      case "$cand" in
        ''|*[!0-9]*) warn "apt has no nodejs package"; return 1 ;;
      esac
      [ "$cand" -ge 20 ] || { warn "apt only offers nodejs $cand (20+ is needed); not installing it"; return 1; }
      $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs >/dev/null
    elif have dnf;    then $SUDO dnf install -y nodejs npm >/dev/null
    # No -y: installing against a freshly synced database without upgrading everything is a partial upgrade.
    elif have pacman; then $SUDO pacman -S --needed --noconfirm nodejs npm >/dev/null \
      || warn "pacman could not install nodejs from the current package database: update the system first (update-all.sh), then rerun"
    elif have zypper; then $SUDO zypper install -y nodejs22 npm22 >/dev/null
    elif have apk;    then $SUDO apk add nodejs npm >/dev/null
    else warn "no known package manager. Install Node 20+ from https://nodejs.org and rerun."; return 1; fi
  fi
  node_ok || { warn "node is still missing or older than 20 (have: $(node --version 2>/dev/null || echo none))"; return 1; }
  log "node $(node --version) installed"
}

# Node is installed at most once per run, and its failure is reported once.
NODE_RC=""
node_once() {
  if [ -z "$NODE_RC" ]; then install_node; NODE_RC=$?; [ "$NODE_RC" = 0 ] || failed node; fi
  return "$NODE_RC"
}

# Global npm installs without sudo: use ~/.npm-global when the default prefix is root-owned.
setup_npm_prefix() {
  local prefix nm; prefix="$(npm prefix -g 2>/dev/null || true)"; nm="$prefix/lib/node_modules"
  if [ -n "$prefix" ] && { [ -w "$nm" ] || { [ ! -e "$nm" ] && [ -w "$prefix/lib" ]; }; } \
     && { [ -w "$prefix/bin" ] || [ ! -e "$prefix/bin" ]; }; then
    ensure_path "$prefix/bin"; return 0
  fi
  log "npm global dir is not writable; switching to ~/.npm-global (never sudo npm)"
  mkdir -p "$HOME/.npm-global" && npm config set prefix "$HOME/.npm-global" || return 1
  ensure_path "$HOME/.npm-global/bin"
}

install_claude() {
  if have claude; then
    log "claude present ($(claude --version 2>/dev/null | head -1)); checking for an update"
    claude update >/dev/null 2>&1 || { warn "'claude update' failed"; return 1; }
    return 0
  fi
  log "installing Claude Code (native installer, auto-updates itself)"
  fetch_run https://claude.ai/install.sh bash || { warn "Claude Code install FAILED (https://claude.ai/install.sh)"; return 1; }
  ensure_path "$HOME/.local/bin"
  have claude || { warn "the Claude Code installer finished, but there is no claude in ~/.local/bin"; return 1; }
}

install_codex() {
  if have codex; then
    log "codex present ($(codex --version 2>/dev/null | head -1)); checking for an update"
    codex update >/dev/null 2>&1 || { warn "'codex update' failed"; return 1; }
    return 0
  fi
  log "installing Codex CLI (official installer, self-updates with 'codex update')"
  if fetch_run https://chatgpt.com/codex/install.sh env CODEX_NON_INTERACTIVE=1 sh; then
    ensure_path "$HOME/.local/bin"
  else
    warn "Codex installer failed; falling back to npm"
    have npm || [ "$SKIP_NODE" = 1 ] || node_once
    have npm || { warn "Codex install FAILED: the installer failed and npm is not available"; return 1; }
    setup_npm_prefix && npm install -g --no-fund --no-audit @openai/codex@latest >/dev/null \
      || { warn "Codex npm install FAILED"; return 1; }
  fi
  have codex || { warn "Codex install finished, but codex is not on PATH"; return 1; }
}

install_gemini() {
  [ "$SKIP_NODE" = 1 ] || node_once
  node_ok && have npm || { warn "Gemini CLI needs Node.js 20+ and npm; not installed"; return 1; }
  log "installing/updating Gemini CLI (npm)"
  setup_npm_prefix && npm install -g --no-fund --no-audit @google/gemini-cli@latest >/dev/null \
    || { warn "Gemini CLI npm install FAILED"; return 1; }
  have gemini || { warn "Gemini CLI installed, but gemini is not on PATH"; return 1; }
}

# Antigravity CLI (agy): Google's terminal agent for personal Google accounts, which Gemini CLI stopped
# serving on 2026-06-18. A native binary in ~/.local/bin, so no Node. Google's installer checks the
# download's SHA-512 against its manifest, then runs `agy install` for the shell setup; it stops,
# changing nothing, when ~/.local/bin/agy already exists, so a rerun updates with `agy update` instead.
install_agy() {
  if have agy; then
    log "agy present ($(agy --version 2>/dev/null | head -1)); checking for an update"
    agy update </dev/null >/dev/null 2>&1 || { warn "'agy update' failed"; return 1; }
    return 0
  fi
  log "installing Antigravity CLI (agy; official installer, updates itself)"
  fetch_run https://antigravity.google/cli/install.sh bash </dev/null \
    || { warn "Antigravity CLI install FAILED (https://antigravity.google/cli/install.sh)"; return 1; }
  [ -x "$HOME/.local/bin/agy" ] || { warn "the Antigravity CLI installer finished, but there is no executable ~/.local/bin/agy"; return 1; }
  ensure_path "$HOME/.local/bin"
  have agy || { warn "agy is in ~/.local/bin, but not on PATH after adding ~/.local/bin"; return 1; }
}

# The hf installer builds a venv, so it needs Python 3.10+ with venv and ensurepip, and installs
# neither. Debian/Ubuntu ship ensurepip in python3-venv, which desktop installs often lack.
py_ok() {
  local p
  for p in python3 python; do
    have "$p" && "$p" -c 'import sys, ensurepip, venv; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1 && return 0
  done
  return 1
}

# Hugging Face CLI through its official installer: a venv in ~/.hf-cli, hf linked into ~/.local/bin.
# The installer also runs `hf skills add hf-cli --global`, which writes the hf-cli agent skill to
# ~/.agents/skills (read by Codex and Gemini) and links it into ~/.claude/skills, so there is no
# separate skill step; `hf update` refreshes the skill with the CLI. No pip fallback: the installer
# is itself a venv plus pip, so whatever stops it stops pip too, and Debian/Ubuntu's system pip
# refuses global installs (PEP 668).
hf_installer() { bash "$1" --no-modify-path; }   # --no-modify-path: ensure_path owns the start files, as for the other CLIs
install_hf() {
  if have hf; then
    log "hf present ($(hf --version 2>/dev/null | head -1)); checking for an update"
    hf update >/dev/null 2>&1 || { warn "'hf update' failed"; return 1; }
    # hf update never re-adds a skill that was skipped or removed; a pip or brew install never had it.
    [ -d "$HOME/.agents/skills/hf-cli" ] || warn "the hf-cli agent skill is not installed; add it with: hf skills add --global"
    return 0
  fi
  if ! py_ok; then
    log "installing Python 3 with venv (the hf installer needs 3.10+)"
    if [ "$OS" = "Darwin" ]; then
      # the stock python3 is 3.9
      have brew || { warn "hf needs Python 3.10+ and Homebrew is missing. Install it from https://brew.sh, then rerun."; return 1; }
      brew install python >/dev/null 2>&1 || true
    else
      need_sudo || return 1
      if   have apt-get; then $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 python3-venv >/dev/null
      elif have dnf;     then $SUDO dnf install -y python3 >/dev/null
      elif have pacman;  then $SUDO pacman -S --needed --noconfirm python >/dev/null
      elif have zypper;  then $SUDO zypper install -y python3 >/dev/null
      elif have apk;     then $SUDO apk add python3 >/dev/null
      else warn "no known package manager. Install Python 3.10+ with venv and rerun."; return 1; fi
    fi
    py_ok || { warn "hf needs Python 3.10+ with venv (have: $(python3 --version 2>&1 || echo none)); install it and rerun"; return 1; }
  fi
  log "installing Hugging Face CLI (official installer; also installs the hf-cli agent skill)"
  fetch_run https://hf.co/cli/install.sh hf_installer || { warn "hf install FAILED (https://hf.co/cli/install.sh; needs access to hf.co and pypi.org)"; return 1; }
  ensure_path "$HOME/.local/bin"
  have hf || { warn "the hf installer finished, but there is no hf in ~/.local/bin"; return 1; }
}

# User-scope registration must not mistake this checkout's project entry for the user's.
# Codex parses a private candidate config outside the checkout before any append. Existing
# entries are preserved, but an incompatible URL/tool filter is an installation failure.
# Gemini gets a literal ${HF_TOKEN} reference, never the value, in the settings file it creates.
# Never `gemini mcp add` (or `remove`): Gemini 0.61 writes back the whole mcpServers map as loaded,
# with every ${VAR} already expanded, so another server's secret would be saved in the clear.
# Claude is opt-in because a local entry can mask a claude.ai connector.
HF_MCP_URL="https://huggingface.co/mcp"
HF_DENY="hf_jobs create_repo dynamic_space hf_sandbox hf_sandbox_exec hf_sandbox_fs"

# JSON checks use Python's standard library; hf itself needs Python 3.10+. No HF network calls.
json_python() {
  local p
  for p in python3 python; do
    if have "$p" && "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1; then
      printf '%s' "$p"; return 0
    fi
  done
  return 1
}
check_hf_json() {  # codex get --json on stdin
  local py
  py="$(json_python)" || return 1
  # Standard error is closed off around the command, so that bash is silent too: it reports an
  # interpreter that is missing, or killed by a signal, itself.
  { "$py" -I -c 'import json, sys
try:
    s = json.load(sys.stdin)
    required = set("hf_jobs create_repo dynamic_space hf_sandbox hf_sandbox_exec hf_sandbox_fs".split())
    valid = s.get("transport", {}).get("url") in ("https://huggingface.co/mcp", "https://huggingface.co/mcp?login") and s.get("enabled", True) is not False and required.issubset(s.get("disabled_tools") or [])
    sys.exit(0 if valid else 1)
except (ValueError, TypeError, AttributeError):
    sys.exit(1)' >/dev/null; } 2>/dev/null
}
register_codex_hf() (
  # Subshell confines cleanup/traps and config overrides to this operation.
  local cfg="${CODEX_HOME:-$HOME/.codex}/config.toml" stage list="" t out exists=0
  stage="$(mktemp -d "${TMPDIR:-/tmp}/trimurti-hf-mcp.XXXXXX")" || { warn "codex: could not create a staging directory under ${TMPDIR:-/tmp}"; return 1; }
  trap 'rm -rf "$stage"' EXIT
  if [ -e "$cfg" ]; then
    cp "$cfg" "$stage/config.toml" && cp "$cfg" "$stage/original.toml" || { warn "codex: cannot read $cfg; left unchanged"; return 1; }
    exists=1
  elif [ -L "$cfg" ]; then
    warn "codex: user config is a dangling symlink; left unchanged"; return 1
  fi
  # These commands only read config, never start MCP servers or OAuth. The child override
  # prevents project settings from making a missing user entry look already configured.
  if ! (cd "$stage" && CODEX_HOME="$stage" codex mcp list --json >/dev/null 2>&1); then
    warn "codex: user config could not be parsed; left unchanged"; return 1
  fi
  if out="$(cd "$stage" && CODEX_HOME="$stage" codex mcp get huggingface --json 2>/dev/null)"; then
    if printf '%s' "$out" | check_hf_json; then
      log "codex: compatible user huggingface MCP server already configured; left as is"; return 0
    fi
    warn "codex: existing user huggingface entry has an incompatible URL, disabled server, or missing blocked tools; left unchanged"; return 1
  fi
  for t in $HF_DENY; do list="${list:+$list, }\"$t\""; done
  printf '\n# Hugging Face MCP (ops/network bootstrap). Sign in once: codex mcp login huggingface\n[mcp_servers.huggingface]\nurl = "%s?login"\ndisabled_tools = [%s]\n' "$HF_MCP_URL" "$list" > "$stage/addition.toml" || { warn "codex: could not stage the addition; left unchanged"; return 1; }
  cat "$stage/addition.toml" >> "$stage/config.toml" || { warn "codex: could not stage the addition; left unchanged"; return 1; }
  if ! out="$(cd "$stage" && CODEX_HOME="$stage" codex mcp get huggingface --json 2>/dev/null)" || ! printf '%s' "$out" | check_hf_json; then
    warn "codex: cannot safely append to this user config; left unchanged. Add the Hugging Face entry manually."; return 1
  fi
  # Preserve all existing bytes, permissions and symlinks; refuse a config changed during validation.
  if [ "$exists" = 1 ]; then
    cmp -s "$cfg" "$stage/original.toml" || { warn "codex: user config changed during validation; rerun"; return 1; }
  elif [ -e "$cfg" ] || [ -L "$cfg" ]; then
    warn "codex: user config appeared during validation; rerun"; return 1
  fi
  mkdir -p "$(dirname "$cfg")" && cat "$stage/addition.toml" >> "$cfg" || { warn "codex: could not write user config"; return 1; }
  log "codex: added the user huggingface MCP server"
)
check_client_hf() {  # client; 0 compatible, 3 absent, 1 unsupported/incompatible; no secret output
  local py dir="${GEMINI_CLI_HOME:-$HOME}" cfg
  cfg="$dir/.gemini/settings.json"
  [ "$1" != claude ] || { dir="${CLAUDE_CONFIG_DIR:-$HOME}"; cfg="$dir/.claude.json"; }
  # A folder that is not a full path (or no folder at all) is not looked into: the client would look
  # for it from wherever it is started, not from here. A Windows drive or share path is a full one
  # only in a Windows shell (Git Bash, MSYS, Cygwin), which inherits them; elsewhere it is relative.
  case "$dir" in
    /*) ;;
    [A-Za-z]:[\\/]*|\\\\*) case "${OS:-}" in MINGW*|MSYS*|CYGWIN*) ;; *) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  py="$(json_python)" || return 1
  # -I: only the standard library is imported, never a json.py lying in the current directory or on
  # PYTHONPATH. Nothing is printed, whatever happens: the code below writes nothing, but an
  # interpreter may when it starts or dies, and bash itself reports one that is missing or killed by
  # a signal, so standard error is closed off around the command. Any status other than 0 and 3 is
  # manual review.
  { "$py" -I - "$cfg" "$1" >/dev/null <<'PYJSON'
import json, os, pathlib, sys
# The same rules, in the same order, as Read-HfClientState in bootstrap-ai-clis.ps1; both run the cases
# in ops/network/test/hf-client-cases.json. Names and values compare exactly, character for character.
def reject(constant):  # json.loads alone takes NaN and Infinity; JSON does not
    raise ValueError(constant)
def unique(pairs):  # a repeated key at any depth: json.loads keeps the last, the client may keep another
    if len({k for k, _ in pairs}) != len(pairs):
        raise ValueError("duplicate key")
    return dict(pairs)
def too_deep(root, limit=100):  # more than limit levels of nesting, the root object being level 1
    layer = [root]
    for _ in range(limit):  # each pass moves to the arrays and objects one level further in
        layer = [c for v in layer for c in (v.values() if isinstance(v, dict) else v) if isinstance(c, (dict, list))]
        if not layer:
            return False
    return True
try:
    # "No file" (3) only when nothing bears the name. A dangling link, or a folder that cannot be
    # entered, is something that cannot be read: manual review (1), as every other error is.
    try:
        os.lstat(sys.argv[1])
    except (FileNotFoundError, NotADirectoryError):
        sys.exit(3)
    # Numbers are never used. Reading every integer as 0 keeps Python's 4300-digit limit from sending
    # a valid file to manual review, which the .ps1 (it converts no numbers) would not do.
    text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8-sig")
    settings = json.loads(text, parse_constant=reject, object_pairs_hook=unique, parse_int=lambda digits: 0)
    if not isinstance(settings, dict) or too_deep(settings):
        sys.exit(1)
    servers = settings.get("mcpServers", {})
    if not isinstance(servers, dict):
        sys.exit(1)
    if "huggingface" not in servers:
        sys.exit(3)
    s = servers["huggingface"]
    # The entry is an object, and url, type and httpUrl are strings wherever they appear, for either client.
    if not isinstance(s, dict) or any(k in s and not isinstance(s[k], str) for k in ("url", "type", "httpUrl")):
        sys.exit(1)
    required = set("hf_jobs create_repo dynamic_space hf_sandbox hf_sandbox_exec hf_sandbox_fs".split())
    urls = ("https://huggingface.co/mcp", "https://huggingface.co/mcp?login")
    if sys.argv[2] == "claude":
        valid = s.get("url") in urls and s.get("type") == "http"
    else:
        # Gemini CLI 0.61 writes url + type "http"; older settings carry the deprecated httpUrl. Either
        # counts, and whichever of the two is present must be the Hugging Face URL.
        usable = "httpUrl" in s or ("url" in s and s.get("type") == "http")
        # excludeTools must be a list of strings: an object would pass issubset through its keys, and a
        # list must not hide an item of another shape.
        tools = s.get("excludeTools")
        valid = (usable and all(s[k] in urls for k in ("httpUrl", "url") if k in s)
                 and isinstance(tools, list) and all(isinstance(t, str) for t in tools) and required.issubset(tools))
    sys.exit(0 if valid else 1)
except (ValueError, OSError, TypeError, AttributeError, RecursionError):  # RecursionError: absurdly deep nesting
    sys.exit(1)
PYJSON
  } 2>/dev/null
  case $? in 0) return 0 ;; 3) return 3 ;; *) return 1 ;; esac
}
add_gemini_hf() {  # 0 created; 4 nothing written, snippet printed (settings.json exists, or not Linux); 1 could not create
  # Gemini's settings.json is only ever created, never edited: an existing file (which may hold other
  # servers' settings) is left byte-for-byte as it is and the entry is printed for a manual paste.
  # Never `gemini mcp add`/`remove`: they write every ${VAR} in mcpServers back expanded.
  local py manual=0 cfg="${GEMINI_CLI_HOME:-$HOME}/.gemini/settings.json"
  # Creation is verified on Linux (and Windows PowerShell 5.1 in the .ps1) only. Anywhere else (macOS,
  # BSD, Git Bash, Cygwin) the entry is printed for a manual setup until a native smoke test verifies it.
  [ "$OS" = Linux ] || manual=1
  py="$(json_python)" || return 1
  # shellcheck disable=SC2086
  "$py" - "$cfg" "$HF_MCP_URL" "$manual" $HF_DENY <<'PYJSON'
import json, os, sys
cfg, url, manual, deny = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4:]
entry = {"url": url, "type": "http", "headers": {"Authorization": "Bearer ${HF_TOKEN}"}, "excludeTools": deny}
doc = (json.dumps({"mcpServers": {"huggingface": entry}}, indent=2) + "\n").encode()
snippet = '"huggingface": ' + json.dumps(entry, indent=2)
if manual:
    print("gemini: automatic setup is verified on Linux and Windows PowerShell 5.1 only; nothing was written. "
          f'To finish, add this entry inside the top-level "mcpServers" object of {cfg} (create "mcpServers": {{ }} '
          f'if it has none; if the file does not exist, create it, readable only by you, as {{"mcpServers": {{ }}}} '
          f"with the entry inside), then rerun:\n{snippet}")
    sys.exit(4)
try:
    os.makedirs(os.path.dirname(cfg), exist_ok=True)
except OSError:  # e.g. a file or dangling link named .gemini: there is no settings.json to report
    sys.exit(1)
try:
    # O_EXCL: refuses any existing name, a symlink included, so nothing is ever overwritten.
    fd = os.open(cfg, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
except FileExistsError:
    print(f"gemini: {cfg} already exists and was left unchanged. To finish, add this entry inside its "
          f'top-level "mcpServers" object (create "mcpServers": {{ }} if it has none), then rerun:\n{snippet}')
    sys.exit(4)
except OSError:
    sys.exit(1)
try:
    try:
        done = 0
        while done < len(doc):  # os.write may take only part, as on a disk that is filling up
            n = os.write(fd, doc[done:])
            if n <= 0:
                raise OSError("settings.json: write made no progress")
            done += n
        os.fsync(fd)
    finally:
        os.close(fd)
except OSError:
    # The file is this run's own, half written: remove it, so neither Gemini nor the next run reads a
    # broken settings.json as the user's own.
    try:
        os.unlink(cfg)
    except OSError:
        print(f"gemini: could not remove the partly written {cfg}; delete it, then rerun", file=sys.stderr)
    sys.exit(1)
PYJSON
}
register_hf_mcp() {
  local state
  if { [ "$SKIP_CODEX" = 0 ] && have codex; } || { [ "$SKIP_GEMINI" = 0 ] && have gemini; } || { [ "$CLAUDE_HF_MCP" = 1 ] && [ "$SKIP_CLAUDE" = 0 ] && have claude; }; then
    json_python >/dev/null || { warn "Hugging Face MCP validation needs Python 3.10+ on PATH; user configs left unchanged"; failed hf-mcp-validation; return 1; }
  fi
  if [ "$SKIP_CODEX" = 0 ] && have codex; then register_codex_hf || failed hf-mcp-codex; fi
  if [ "$SKIP_GEMINI" = 0 ] && have gemini; then
    check_client_hf gemini; state=$?
    if [ "$state" = 0 ]; then
      log "gemini: compatible user huggingface MCP server already configured; left as is"
    elif [ "$state" = 3 ]; then
      add_gemini_hf; state=$?
      if [ "$state" = 0 ] && check_client_hf gemini; then
        log "gemini: created user settings with the huggingface MCP server"
      elif [ "$state" = 4 ]; then
        warn "gemini: huggingface entry not added (manual step above)"; failed hf-mcp-gemini
      else
        warn "gemini: could not create user settings"; failed hf-mcp-gemini
      fi
    else
      warn "gemini: user settings need manual review (commented/unsupported JSON, a repeated key, a wrongly shaped entry, an incompatible URL, missing blocked tools, a settings file that cannot be read, or a settings folder that is not a full path); left unchanged"; failed hf-mcp-gemini
    fi
  fi
  if [ "$CLAUDE_HF_MCP" = 1 ] && [ "$SKIP_CLAUDE" = 0 ] && have claude; then
    check_client_hf claude; state=$?
    if [ "$state" = 0 ]; then
      log "claude: compatible user huggingface MCP server already configured; left as is"
    elif [ "$state" = 3 ]; then
      if claude mcp add --scope user --transport http huggingface "$HF_MCP_URL?login" >/dev/null 2>&1 && check_client_hf claude; then
        log "claude: added the user huggingface MCP server"
      else
        warn "claude: Hugging Face MCP registration failed; check user settings"; failed hf-mcp-claude
      fi
    else
      warn "claude: user settings or the existing huggingface URL could not be validated; left unchanged"; failed hf-mcp-claude
    fi
    log "claude: verify account MCP tool restrictions before use; registration does not apply per-tool blocks"
  fi
}

have curl || { warn "curl is required"; exit 1; }
# AVX is an x86 feature: ARM machines (Raspberry Pi, Graviton) run the arm64 build without it.
if [ "$OS" = "Linux" ] && case "$(uname -m)" in x86_64|amd64|i?86) true ;; *) false ;; esac &&
   [ -r /proc/cpuinfo ] && ! grep -qw avx /proc/cpuinfo; then
  warn "this CPU has no AVX; Claude Code's native binary needs it (pre-2013 hardware). Skipping Claude Code on this machine."
  SKIP_CLAUDE=1; failed claude-needs-avx   # the job needs claude everywhere: this machine cannot have it
fi
[ "$SKIP_CLAUDE" = 1 ] || install_claude || failed claude
[ "$SKIP_CODEX" = 1 ]  || install_codex  || failed codex
[ "$SKIP_GEMINI" = 1 ] || install_gemini || failed gemini
[ "$SKIP_AGY" = 1 ]    || install_agy    || failed agy
[ "$SKIP_HF" = 1 ]     || install_hf     || failed hf
[ "$SKIP_HF" = 1 ]     || register_hf_mcp
[ "$WITH_NODE" = 0 ] || node_once || true   # node_once reports its own failure
for c in claude codex gemini agy hf; do
  case "$c" in claude) s=$SKIP_CLAUDE ;; codex) s=$SKIP_CODEX ;; gemini) s=$SKIP_GEMINI ;; agy) s=$SKIP_AGY ;; *) s=$SKIP_HF ;; esac
  [ "$s" = 0 ] && have "$c" || continue
  reach "$c" || failed "$c-path"
done

log "versions on $HOST ($OS):"
for c in node claude codex gemini agy hf; do
  skipped=0
  case "$c" in node) skipped=$SKIP_NODE ;; claude) skipped=$SKIP_CLAUDE ;; codex) skipped=$SKIP_CODEX ;; gemini) skipped=$SKIP_GEMINI ;; agy) skipped=$SKIP_AGY ;; hf) skipped=$SKIP_HF ;; esac
  if have "$c"; then printf '  %-7s %s\n' "$c" "$("$c" --version 2>&1 | head -1)"
  elif [ "$skipped" = 1 ]; then printf '  %-7s not installed (skipped)\n' "$c"
  else printf '  %-7s MISSING\n' "$c"; fi
done
[ "$SKIP_CLAUDE$SKIP_CODEX$SKIP_GEMINI$SKIP_AGY$SKIP_HF" = 11111 ] || cat <<'EOF'

Sign in once per machine, per user (open a NEW terminal first so PATH is fresh). Never type
a token or key into a command line: it lands in shell history. The routes below read it with
the terminal's echo off, and it lasts for that shell only.
  claude   run `claude` (or `claude auth login`). A browser opens; over SSH press `c` to copy the
           URL, open it on any machine, then paste the code back at "Paste code here if prompted".
           No browser anywhere: `claude setup-token` on any machine with a browser prints a one-year
           token (Pro/Max/Team/Enterprise; model requests only), then here:
           printf 'token: '; read -rs CLAUDE_CODE_OAUTH_TOKEN; echo; export CLAUDE_CODE_OAUTH_TOKEN
           Keeping it past this shell means a mode-600 file outside the repo, and only Sanjay decides
           that; prefer the browser sign-in, which Claude Code stores by itself.
           check:  claude auth status     install health:  claude doctor
           (Over SSH on a Mac the Keychain is locked, so the login lands in ~/.claude/.credentials.json
           with mode 600 instead. That is expected. If ANTHROPIC_API_KEY is set in the environment,
           Claude Code bills that key instead of the subscription: unset it on these machines.)
  codex    run `codex login` (browser). Over SSH: `codex login --device-auth` (turn on device-code
           sign-in under ChatGPT Settings > Security first), or forward the callback port from the
           machine with the browser:  ssh -L 1455:localhost:1455 <this-host>  then `codex login`.
           API key:  printf 'key: '; read -rs K; echo; printf '%s' "$K" | codex login --with-api-key; unset K
           (exporting OPENAI_API_KEY on its own is not a login)
           check:  codex login status     credentials: ~/.codex/auth.json
  gemini   run `gemini` and choose "Sign in with Google". Over SSH (with a terminal: ssh -t) run
           NO_BROWSER=true gemini  and paste the code back within 5 minutes. Google Workspace account (not personal Gmail): first
           export GOOGLE_CLOUD_PROJECT=<project-id>; personal Gmail must leave it unset.
           "no longer supported for Gemini Code Assist for individuals": that account's free tier is
           closed to Gemini CLI; the way in (API key, paid Workspace project, or agy below) is Sanjay's call.
           API key instead (this shell only; https://aistudio.google.com/app/apikey):
           printf 'key: '; read -rs GEMINI_API_KEY; echo; export GEMINI_API_KEY
  agy      Antigravity CLI. Run `agy` and sign in with the Google account: a browser opens. Over SSH
           (ssh -t) it prints a URL instead: open it on any machine, then paste the code the page shows
           back here. The sign-in is kept in the OS keyring; on Linux over SSH that needs a D-Bus
           session and an unlocked GNOME Keyring or KWallet (`export $(dbus-launch)` starts the session).
           API key instead: "modelProvider": "gemini" in ~/.gemini/antigravity-cli/settings.json, and
           GEMINI_API_KEY from the hidden prompt above (agy reads no other key variable).
           check:  agy -p "hi"     (signed in, it answers; if not, it prints "Authentication required"
                   and a sign-in URL, waits 60 seconds for the code, then exits 1)
           Leave "Use AI Credits" (useG1Credits in that settings.json) off, so agy never spends the
           account's purchased AI credits when the plan's quota runs out.
  hf       run `hf auth login` (over SSH: ssh -t). "Log in with your browser" prints a URL and a code:
           open the URL on any machine and enter the code. "Paste an access token" reads a token at a
           hidden prompt: make one per machine at https://huggingface.co/settings/tokens > New token,
           role Read (all that downloads and the MCP server need; never Write).
           check:  hf auth whoami     (HF_TOKEN in the environment overrides the stored login)
  HF MCP   codex   codex mcp login huggingface   (over SSH: ssh -t, add --no-browser, open the URL on
                   any machine, paste the redirect URL back)
           gemini  sends $HF_TOKEN as its bearer token. Give it to one Gemini run, from a hidden prompt:
                   printf 'HF token: '; read -rs t; echo; HF_TOKEN="$t" gemini; unset t
                   Never run `gemini mcp add` or `gemini mcp remove` with HF_TOKEN set: they save
                   every ${VAR} in its settings file as the value, this token included.
                   Gemini loads MCP servers only in folders it trusts (it asks on the first run there).
           agy     not registered by this script: `agy mcp add` has no per-tool block, so Jobs and
                   Sandboxes could not be kept out, and Google does not document ${VAR} in its headers.
           claude  the account's Hugging Face connector comes with the claude.ai login (/mcp lists it).
                   Signed in with setup-token or an API key? Rerun this script with --with-claude-hf-mcp,
                   then  claude mcp login huggingface   (--no-browser over SSH)
           Which tools every client sees is set per account at https://huggingface.co/settings/mcp:
           keep Jobs, Contribute Repos, Sandboxes and Dynamic Spaces off (they create repos, run code
           or can spend credits).
EOF
if [ -n "$FAILED" ]; then
  echo "INSTALL INCOMPLETE on $HOST, failed:$FAILED"
  exit 1
fi
echo "INSTALL OK on $HOST"
