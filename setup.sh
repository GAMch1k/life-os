#!/usr/bin/env bash
# Life OS setup helper: writes the .env for the published images, then starts,
# checks, and updates Life OS. It runs from the directory that holds the
# release's compose.yaml, .env.example, and this script. Bash 4.4 or newer; see
# docs/install/README.md.
#
#   ./setup.sh [options]        first-time setup: checks, then a complete .env
#   ./setup.sh env [options]    only a complete .env, on any machine: for
#                               Portainer, Dockge, or Unraid (no Docker)
#   ./setup.sh up               start Life OS and wait until it answers
#   ./setup.sh update           back up, pull this release's images, restart
#   ./setup.sh status           what runs, and what is set up (never values)
#   ./setup.sh modules [on|off ID...]
#                               the optional modules: list, turn on, turn off
#   ./setup.sh setup-code       a one-time code for the first account
#   ./setup.sh email [test|off] sending email through your SMTP provider
#   ./setup.sh restore [DAY]    put Life OS back as a backup has it
#   ./setup.sh help             every command and option
#
# It never prints a password, key, or token, and never overwrites an existing
# .env without --force-new (which keeps a backup and the database passwords).

set -euo pipefail

# Associative arrays, name references, and mapfile need Bash 4.4; a Mac's own
# Bash is 3.2.
if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  printf 'setup: this needs Bash 4.4 or newer, not %s. On a Mac: brew install bash openssl, then run it with that Bash (docs/install/manual.md).\n' "$BASH_VERSION" >&2
  exit 1
fi

# The release this copy belongs to: the image version a release may write
# over the placeholder on the next line, else the LIFE_OS_VERSION the
# release's .env.example names, else the moving "preview" images.
release_version='__LIFE_OS_VERSION__'
case $release_version in __*) release_version= ;; esac
# The version a release wrote into this script itself, if any.
script_version=$release_version

min_engine=25.0
min_compose=2.27

cd "$(dirname "${BASH_SOURCE[0]}")"
umask 077

# The release a file names: compose.yaml's "# Life OS release:" line (the
# release bundle's, from v0.1.0-preview.7 on) and .env.example's
# LIFE_OS_VERSION, without its quotes. Empty when it names none. A file
# saved with Windows line ends (CRLF), or edited by hand with spaces or tabs
# around the value, names the same release (check_release_files).
compose_release() { tr -d '\r' <compose.yaml 2>/dev/null | sed -n 's/^# Life OS release: \([^[:space:]]*\)[[:space:]]*$/\1/p' | head -n 1; }
example_release() { tr -d '\r' <.env.example 2>/dev/null | sed -n "s/^LIFE_OS_VERSION=[[:space:]]*['\"]*\([^'\"[:space:]]*\)['\"]*[[:space:]]*$/\1/p" | head -n 1; }

if [[ -z $release_version && -f .env.example ]]; then
  release_version=$(example_release)
fi
[[ $release_version =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || release_version=preview

# The install guide of this release: the docs at its own tag, which say what
# this script does. A version that is not a published release's tag (the
# moving preview, a copy from the repository, a dry run) links master's.
docs_ref=master
if [[ $release_version =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ && $release_version != v0.0.0-* ]]; then
  docs_ref=$release_version
fi
docs=https://github.com/GAMch1k/life-os/blob/$docs_ref/docs/install

assume_yes=0
force_new=0
skip_checks=0
skip_backup=0
skip_access_check=0
reset_2fa=0
keep_devices=0
allow_public_bind=0
allow_http_login=0
bind_flag=
port_flag=
public_url_flag=
trusted_proxies_flag=
trusted_proxies_given=0
timezone_flag=
currency_flag=
# ./setup.sh env only: print the .env, and the server's side of it.
env_stdout=0
env_mode=0
dir_flag=
uid_flag=
docker_gid_flag=
# ./setup.sh email only: the SMTP settings without questions. The password is
# never a flag (ps and docker inspect show arguments): it comes from
# LIFE_OS_SETUP_SMTP_SECRET in the environment.
smtp_host_flag=
smtp_port_flag=
smtp_tls_flag=
smtp_user_flag=
smtp_user_given=0
smtp_from_flag=
smtp_from_name_flag=
test_to_flag=

# ---------- Output ----------

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
die() {
  printf 'setup: %s\n' "$*" >&2
  exit 1
}
usage_error() {
  printf 'setup: %s\n' "$*" >&2
  printf "Run './setup.sh help' to see the commands and options.\n" >&2
  exit 2
}

preview_banner() {
  cat <<EOF
Life OS early preview ($release_version)
  * Life OS has a login, and it is new. The first account, the owner's, is
    made with a one-time setup code from this server. While legacy access is
    on (after an update from before accounts), whoever reaches it is the owner.
  * By default it answers only on this server (127.0.0.1). Reach it over an
    SSH tunnel, a VPN, or Cloudflare Access, never straight from the internet.
  * Previews have rough edges and may change between releases. Back up before
    you update (./setup.sh update does it for you).
EOF
}

# ---------- Questions ----------

# ask VAR QUESTION [DEFAULT]: sets VAR to the answer, or to DEFAULT when the
# answer is empty or the run is non-interactive (--yes).
ask() {
  local -n ask_result=$1
  local question=$2 default=${3-} answer
  if ((assume_yes)); then
    ask_result=$default
    return
  fi
  [[ -z $default ]] || question+=" [$default]"
  read -r -p "$question: " answer || die 'no answer (end of input); for a run without questions, use --yes'
  # shellcheck disable=SC2034 # a name reference: sets the caller's variable
  ask_result=${answer:-$default}
}

# ask_secret VAR QUESTION: reads without echo.
ask_secret() {
  local -n secret_result=$1
  local answer
  read -r -s -p "$2: " answer || die 'no answer (end of input); for a run without questions, use --yes'
  printf '\n' >&2
  # shellcheck disable=SC2034 # a name reference: sets the caller's variable
  secret_result=$answer
}

# confirm QUESTION DEFAULT(y|n): yes or no; --yes takes the default.
confirm() {
  local question=$1 default=$2 answer hint='[y/N]'
  [[ $default != y ]] || hint='[Y/n]'
  if ((assume_yes)); then
    [[ $default == y ]]
    return
  fi
  while true; do
    read -r -p "$question $hint " answer || die 'no answer (end of input); for a run without questions, use --yes'
    case ${answer:-$default} in
      [Yy] | [Yy][Ee][Ss]) return 0 ;;
      [Nn] | [Nn][Oo]) return 1 ;;
    esac
  done
}

# ---------- Random values ----------

random_hex() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$1"
  else
    od -An -v -N "$1" -tx1 /dev/urandom | tr -d ' \n'
    printf '\n'
  fi
}

random_base64() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 "$1"
  else
    head -c "$1" /dev/urandom | base64 | tr -d '\n'
    printf '\n'
  fi
}

# ---------- .env ----------

# The value of KEY in FILE (default .env), without its quotes. Fails when
# the file has no such uncommented line.
env_get() {
  local key=$1 file=${2:-.env} line value found=1
  [[ -f $file ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$key="* ]]; then
      value=${line#*=}
      found=0
    fi
  done <"$file"
  ((found == 0)) || return 1
  if [[ $value == \'*\' && ${#value} -ge 2 ]]; then
    value=${value:1:${#value}-2}
  elif [[ $value == \"*\" && ${#value} -ge 2 ]]; then
    value=${value:1:${#value}-2}
  fi
  printf '%s\n' "$value"
}

# A value as a .env line takes it: bare when it is plain, else in single
# quotes, which Compose reads literally (bcrypt hashes contain $). env_write
# has refused values that .env cannot hold.
env_format() {
  local value=$1
  if [[ $value =~ ^[A-Za-z0-9_./:@,+=%-]*$ ]]; then
    printf '%s' "$value"
  else
    printf "'%s'" "$value"
  fi
}

declare -A env_values=()

# Writes TARGET from SOURCE with env_values applied: a key's first uncommented
# line gets the new value, later duplicates are dropped, and keys SOURCE does
# not have are added at the end. The file is replaced at once, mode 600.
env_write() {
  local source=$1 target=$2 line key tmp
  local -A done_keys=()
  for key in "${!env_values[@]}"; do
    [[ ${env_values[$key]} != *$'\n'* && ${env_values[$key]} != *"'"* ]] \
      || die "the value for $key has a newline or a single quote, which .env cannot hold"
  done
  tmp=$(mktemp "$target.XXXXXX")
  {
    while IFS= read -r line || [[ -n $line ]]; do
      key=${line%%=*}
      if [[ $line == *=* && $key =~ ^[A-Z][A-Z0-9_]*$ && -v env_values[$key] ]]; then
        [[ -v done_keys[$key] ]] && continue
        printf '%s=%s\n' "$key" "$(env_format "${env_values[$key]}")"
        done_keys[$key]=1
      else
        printf '%s\n' "$line"
      fi
    done <"$source"
    local header_written=0
    if grep -q '^# ---------- Set by setup.sh ----------$' "$source"; then header_written=1; fi
    for key in $(printf '%s\n' "${!env_values[@]}" | sort); do
      [[ -v done_keys[$key] ]] && continue
      if ((!header_written)); then
        printf '\n# ---------- Set by setup.sh ----------\n'
        header_written=1
      fi
      printf '%s=%s\n' "$key" "$(env_format "${env_values[$key]}")"
    done
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$target"
}

# Applies env_values to the existing .env.
env_update() {
  ((${#env_values[@]})) || return 0
  env_write .env .env
  env_values=()
}

require_env() {
  [[ -f .env ]] || die "there is no .env here yet; run ./setup.sh first"
}

# The comma-separated list in KEY (such as COMPOSE_PROFILES): as a pending
# change has it (env_values), else as .env has it.
list_current() {
  if [[ -v env_values[$1] ]]; then
    printf '%s\n' "${env_values[$1]}"
  else
    env_get "$1" || true
  fi
}

# Adds NAME to the comma-separated list in KEY.
list_add() {
  local key=$1 name=$2 current
  current=$(list_current "$key")
  if [[ ,$current, == *",$name,"* ]]; then
    env_values[$key]=$current
  else
    env_values[$key]=${current:+$current,}$name
  fi
}

# Removes NAME from the comma-separated list in KEY.
list_remove() {
  local key=$1 name=$2 item result=''
  local -a items=()
  IFS=, read -r -a items <<<"$(list_current "$key")"
  for item in "${items[@]}"; do
    [[ -z $item || $item == "$name" ]] || result+=${result:+,}$item
  done
  env_values[$key]=$result
}

list_has() {
  [[ ,$(list_current "$1"), == *",$2,"* ]]
}

# A value that a generated secret still is: set, and not a template example.
is_set() {
  local value
  value=$(env_get "$1" "${2:-.env}" 2>/dev/null) || return 1
  [[ -n $value && $value != replace-with-* ]]
}

# ---------- Where things are ----------

# A clone of the repository (developers, and the reference server) builds its
# images from source and is set up with SETUP.md; the release files only run
# images.
is_checkout() {
  [[ -e .git ]] || { [[ -f compose.yaml ]] && grep -Eq '^[[:space:]]+build:' compose.yaml; }
}

require_release_dir() {
  if is_checkout; then
    die "this is a clone of the repository, which builds its own images: start and update it as SETUP.md says (redeploy with 'docker compose up -d --no-build --no-deps <service>'). ./setup.sh $1 is for the release files (docs/install)."
  fi
  [[ -f compose.yaml ]] || die "compose.yaml is missing here: download it from the same release as this script (see $docs/README.md)"
}

gateway_bind() { env_get LIFE_OS_GATEWAY_BIND_ADDRESS 2>/dev/null || printf '127.0.0.1\n'; }
gateway_port() { env_get LIFE_OS_GATEWAY_PORT 2>/dev/null || printf '3000\n'; }

# The address this script itself uses to reach the gateway.
gateway_url() {
  local bind
  bind=$(gateway_bind)
  [[ $bind != 0.0.0.0 && -n $bind ]] || bind=127.0.0.1
  printf 'http://%s:%s\n' "$bind" "$(gateway_port)"
}

apply_hint() {
  if is_checkout; then
    say "Apply it with: docker compose up -d --no-build --no-deps $*"
  else
    say "Apply it with: ./setup.sh up"
  fi
}

# ---------- Checks ----------

# version_at_least HAVE WANT: whether HAVE (such as 2.29.1) is WANT or newer.
version_at_least() {
  local have=${1#v} want=$2 h w i
  local -a hs ws
  IFS=. read -r -a hs <<<"$have"
  IFS=. read -r -a ws <<<"$want"
  for ((i = 0; i < ${#ws[@]}; i++)); do
    h=${hs[i]:-0}
    h=${h%%[!0-9]*}
    w=${ws[i]}
    if ((10#${h:-0} > 10#$w)); then return 0; fi
    if ((10#${h:-0} < 10#$w)); then return 1; fi
  done
  return 0
}

check_docker() {
  local out engine compose
  command -v docker >/dev/null 2>&1 \
    || die 'Docker is not installed. Install Docker Engine with the Compose plugin (https://docs.docker.com/engine/install/), then run this again.'
  if ! out=$(docker info --format '{{.ServerVersion}}' 2>&1); then
    case $out in
      *[Pp]ermission\ denied*)
        die "$(id -un) cannot talk to Docker. Add yourself to the docker group (sudo usermod -aG docker $(id -un)), log out and back in, and run this again. Members of that group can control every container, so it is as powerful as root." ;;
      *) die "Docker is not running or cannot be reached: $out" ;;
    esac
  fi
  engine=$out
  compose=$(docker compose version --short 2>/dev/null) \
    || die "Docker Compose v2 is missing: install the docker-compose-plugin package ('docker compose', not the old 'docker-compose')."
  compose=${compose#v}
  version_at_least "$engine" "$min_engine" \
    || warn "Docker Engine $engine is older than $min_engine, the oldest that has every feature Life OS uses. Update Docker if 'up' fails."
  version_at_least "$compose" "$min_compose" \
    || warn "Docker Compose $compose is older than $min_compose, the oldest that has every feature Life OS uses. Update Docker if 'up' fails."
  say "Docker Engine $engine, Docker Compose $compose."
}

check_host() {
  local mem_kib free_kib root arch
  # Docker's own architecture, which picks the images: a 32-bit Docker on a
  # 64-bit kernel (32-bit Raspberry Pi OS on a Pi 4 or 5) says arm, though
  # uname -m says aarch64.
  arch=$(docker version --format '{{.Server.Arch}}' 2>/dev/null) || arch=
  case ${arch:-$(uname -m)} in
    amd64 | x86_64 | arm64 | aarch64) ;;
    *) warn "Docker on this server runs ${arch:-$(uname -m)} images. Life OS's images are built for amd64 (64-bit x86) and arm64 (64-bit ARM) only, so 'up' will not find images for this machine. On a Raspberry Pi, install a 64-bit OS, such as Raspberry Pi OS (64-bit), and Docker for it." ;;
  esac
  if (($(id -u) == 0)); then
    warn 'you are running as root. It works, but the containers that use your files (backups, the AI sign-in, a bank key) then run as root too. A normal user in the docker group is better.'
  fi
  if [[ -r /proc/meminfo ]]; then
    mem_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    if ((mem_kib < 2 * 1024 * 1024)); then
      warn "this server has $((mem_kib / 1024)) MiB of memory. Life OS uses about 0.5 GB when idle, but Whisper may use up to 2 GB while it transcribes a voice note, and each AI run a few hundred MB. 2 GB is the least; 4 GB is comfortable. A smaller Whisper model helps: ./setup.sh whisper."
    fi
  fi
  free_kib=$(df -Pk . 2>/dev/null | awk 'NR == 2 {print $4}')
  if [[ -n $free_kib ]] && ((free_kib < 10 * 1024 * 1024)); then
    warn "only $((free_kib / 1024 / 1024)) GB are free here. The images take about 3 GB, the Whisper model 0.5 GB (small) to 1.6 GB, and your data and nightly backups grow from there. Keep at least 10 GB free."
  fi
  root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)
  if [[ -n $root && $root != "$PWD" ]]; then
    free_kib=$(df -Pk "$root" 2>/dev/null | awk 'NR == 2 {print $4}')
    if [[ -n $free_kib ]] && ((free_kib < 10 * 1024 * 1024)); then
      warn "only $((free_kib / 1024 / 1024)) GB are free for Docker ($root). The images alone take about 3 GB."
    fi
  fi
}

check_tools() {
  command -v openssl >/dev/null 2>&1 || [[ -r /dev/urandom ]] \
    || die 'neither openssl nor /dev/urandom is available to generate passwords'
  command -v curl >/dev/null 2>&1 \
    || warn "curl is not installed. 'up', 'status', and some set-up steps use it to check Life OS: install it (sudo apt install curl)."
  command -v jq >/dev/null 2>&1 \
    || warn "jq is not installed. ./setup.sh restore needs it to read the backups: install it now (sudo apt install jq), not when you need a restore."
}

check_port() {
  local port=$1
  command -v ss >/dev/null 2>&1 || return 0
  if [[ -n $(ss -Htln "sport = :$port" 2>/dev/null) ]]; then
    warn "something on this server already listens on port $port. If it is not Life OS, choose another one with --port <port>."
  fi
}

run_checks() {
  step 'Checking this server'
  check_tools
  check_docker
  check_host
}

# ---------- One Life OS per machine ----------

# Every Life OS is the Compose project lifeos (compose.yaml's name), with the
# same lifeos-* volumes and networks, so a machine runs one. other_install
# describes the containers of a lifeos project started from another
# directory, such as "37 containers of the Compose project lifeos, started
# from /srv/life-os"; nothing when there are none. It fails when Docker cannot
# list its containers.
other_install() {
  local listing line dir where=
  local -i count=0
  local -A dirs=()
  listing=$(docker ps -a --filter label=com.docker.compose.project=lifeos \
    --format '{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.service"}}' 2>/dev/null) || return 1
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    dir=${line%%|*}
    # This directory, also when reached through a symbolic link, is this install.
    [[ -n $dir && $dir -ef . ]] && continue
    count+=1
    dirs[${dir:-an unknown directory}]=1
  done <<<"$listing"
  ((count)) || return 0
  for dir in "${!dirs[@]}"; do where+=${where:+, }$dir; done
  printf '%d container%s of the Compose project lifeos, started from %s\n' "$count" "$( ((count == 1)) || printf s)" "$where"
}

# Refuses a command that runs Compose here while another directory's Life OS
# runs on this machine: Compose would take that install over and recreate its
# containers with this directory's .env, passwords and all.
require_own_install() {
  local found
  found=$(other_install) \
    || die "Docker cannot list its containers, so this cannot check that no other Life OS runs on this machine. Is Docker running? (./setup.sh check)"
  [[ -z $found ]] || die "another Life OS runs on this machine: Docker has $found. Every Life OS is that same Compose project, with the same lifeos-* volumes, so ./setup.sh $1 here would take that install over: Compose would recreate its containers with this directory's .env and passwords. Nothing was changed. Manage that install from its own directory; one machine runs one Life OS. If you moved it here from there, remove its old containers first (docker ps -a --filter label=com.docker.compose.project=lifeos lists them; the data stays in the lifeos-* volumes), then run this again."
}

# Says so when another directory's Life OS runs on this machine.
warn_other_install() {
  local found
  found=$(other_install 2>/dev/null) || return 0
  [[ -z $found ]] || warn "another Life OS runs on this machine: Docker has $found. One machine runs one Life OS: up, update, restore, codex, rotate-keys, and modules off refuse to run here while it does."
}

# ---------- Gateway address ----------

# The class of an IPv4 address: loopback, private (LAN, VPN, Tailscale's
# 100.64.0.0/10), or public (everything else, 0.0.0.0 too).
address_class() {
  local a b c d
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || {
    printf 'invalid\n'
    return
  }
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
  if ((a > 255 || b > 255 || c > 255 || d > 255)); then
    printf 'invalid\n'
  elif ((a == 127)); then
    printf 'loopback\n'
  elif ((a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127))); then
    printf 'private\n'
  else
    printf 'public\n'
  fi
}

# Validates a gateway address, and says what it means.
check_bind() {
  local bind=$1
  case $(address_class "$bind") in
    loopback) return 0 ;;
    invalid) usage_error "--bind needs an IPv4 address such as 127.0.0.1 or your VPN address, not '$bind'" ;;
    private)
      warn "Life OS will answer at $bind, over plain HTTP, to every device that can reach that address: they get its login page, and while legacy access is on (after an update from before accounts), they act as the owner without signing in. On a LAN that other people share, put HTTPS in front ($docs/access.md#choose-a-way-in)." ;;
    public)
      if ((!allow_public_bind)); then
        die "$bind is a public address (or every address). Life OS would answer the whole internet over plain HTTP, where passwords cross the network unencrypted, so it refuses to listen there: keep 127.0.0.1 and use Cloudflare Access, a VPN, an SSH tunnel, or HTTPS through your own reverse proxy ($docs/access.md). If a firewall in front really keeps everyone else out, add --allow-public-bind."
      fi
      cat >&2 <<EOF

!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
!! Life OS will listen on $bind, a public address, over PLAIN HTTP.
!! Anyone who reaches it gets its login page, and every password and session
!! crosses the network unencrypted; while legacy access is on, anyone acts as
!! the owner without signing in. Only do this when a firewall in front of it
!! keeps everyone else out.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!

EOF
      ;;
  esac
}

check_port_number() {
  if [[ ! $1 =~ ^[0-9]+$ ]] || (($1 < 1 || $1 > 65535)); then
    usage_error "the port must be a number from 1 to 65535, not '$1'"
  fi
}

# Normalizes a public URL (http(s)://host[:port], no path) or fails.
normalize_url() {
  local url=${1%/}
  [[ $url =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || return 1
  printf '%s\n' "$url"
}

# The host of a URL when it is a name the gateway must answer: not an IPv4
# address, not localhost.
url_hostname() {
  local host=${1#*://}
  host=${host%%:*}
  if [[ $host == localhost || $(address_class "$host") != invalid ]]; then
    return 0
  fi
  printf '%s\n' "$host"
}

# Puts the gateway settings into env_values: from the options, the answers,
# or what .env has.
gateway_values() {
  local bind port url default_url current_url
  bind=${bind_flag:-${LIFE_OS_GATEWAY_BIND_ADDRESS:-$(gateway_bind)}}
  port=${port_flag:-${LIFE_OS_GATEWAY_PORT:-$(gateway_port)}}
  check_bind "$bind"
  check_port_number "$port"
  # Not for env, which may run on another machine than the server.
  [[ -e .env ]] || ((env_mode)) || check_port "$port"
  if [[ $bind == 0.0.0.0 || $(address_class "$bind") == loopback ]]; then
    default_url=http://127.0.0.1:$port
  else
    default_url=http://$bind:$port
  fi
  current_url=$(env_get LIFE_OS_PUBLIC_URL 2>/dev/null || true)
  # Keep an https address already set (Cloudflare or a reverse proxy); an
  # http one follows the gateway's address.
  if [[ $current_url == https://* && $current_url != https://lifeos.example.com ]]; then
    default_url=$current_url
  fi
  [[ -z ${LIFE_OS_PUBLIC_URL:-} ]] || default_url=$LIFE_OS_PUBLIC_URL
  url=$public_url_flag
  if [[ -z $url ]]; then
    if ((!assume_yes)); then
      say ''
      say 'Life OS needs the address you will open it at. Keep the default if you will use an'
      say 'SSH tunnel or a VPN. Enter an https:// address only if a Cloudflare Tunnel or your'
      say 'own reverse proxy (with a login) will serve it, such as https://lifeos.example.com.'
    fi
    ask url 'Life OS address' "$default_url"
  fi
  url=$(normalize_url "$url") || usage_error "the address must look like http://127.0.0.1:3000 or https://lifeos.example.com (no path)"
  env_values[LIFE_OS_GATEWAY_BIND_ADDRESS]=$bind
  env_values[LIFE_OS_GATEWAY_PORT]=$port
  env_values[LIFE_OS_PUBLIC_URL]=$url
  env_values[LIFE_OS_PUBLIC_HOSTNAME]=$(url_hostname "$url")
  http_login_values "$bind" "$url"
}

# ---------- Signing in over plain HTTP ----------

# The hosts where a browser would sign in over plain HTTP with this gateway:
# its LAN or VPN address, and the host of an http:// address that is not
# this server's loopback (such as a LAN name). None for a loopback or a
# public bind: loopback (an SSH tunnel) needs nothing, and a public address
# never gets a plain-HTTP sign-in. One a line.
plain_http_hosts() {
  local bind=$1 url=$2 host
  [[ $(address_class "$bind") == private ]] || return 0
  printf '%s\n' "$bind"
  [[ $url == http://* ]] || return 0
  host=${url#http://}
  host=${host%%:*}
  host=${host,,}
  [[ $host != "$bind" && $host != localhost ]] || return 0
  case $(address_class "$host") in
    private | invalid) printf '%s\n' "$host" ;;
  esac
}

# Whether LIFE_OS_INSECURE_LOGIN_HOSTS (as a pending change has it, else as
# .env has it) lists HOST.
http_login_allowed() {
  local item
  local -a items=()
  IFS=, read -r -a items <<<"$(list_current LIFE_OS_INSECURE_LOGIN_HOSTS)"
  for item in "${items[@]}"; do
    item=${item//[[:space:]]/}
    [[ ${item,,} != "$1" ]] || return 0
  done
  return 1
}

# A LAN or VPN address over plain HTTP: the login refuses a plain-HTTP page
# unless its host is in LIFE_OS_INSECURE_LOGIN_HOSTS (docs/install/accounts.md).
# Explains the trade-off and offers to allow it there; --allow-http-login
# allows it without asking. With --yes and without the flag, only says how.
http_login_values() {
  local bind=$1 url=$2 host
  local -a hosts=() missing=()
  mapfile -t hosts < <(plain_http_hosts "$bind" "$url")
  if ((${#hosts[@]} == 0)); then
    ((!allow_http_login)) \
      || usage_error "--allow-http-login is for a LAN or VPN address (--bind), not $bind: through an SSH tunnel, http://127.0.0.1 signs in as it is"
    return 0
  fi
  for host in "${hosts[@]}"; do
    http_login_allowed "$host" || missing+=("$host")
  done
  ((${#missing[@]})) || return 0
  if ((!allow_http_login)); then
    say ''
    say "Signing in over plain HTTP at ${missing[*]} sends your password and session across that network unencrypted."
    say "HTTPS is better: tailscale serve, or a reverse proxy with a certificate ($docs/access.md)."
    if ((assume_yes)) || ! confirm "Allow signing in over plain HTTP at ${missing[*]}?" n; then
      say "Signing in there stays off; through an SSH tunnel, http://127.0.0.1 always works. To allow it later: ./setup.sh gateway --allow-http-login"
      return 0
    fi
  fi
  for host in "${missing[@]}"; do list_add LIFE_OS_INSECURE_LOGIN_HOSTS "$host"; done
  say "Signing in over plain HTTP is allowed at ${missing[*]} (LIFE_OS_INSECURE_LOGIN_HOSTS in .env)."
}

# ---------- Modules ----------

# Life OS's core always runs: the Dashboard, Tasks, Calendar, Inbox, Food,
# Finance, notifications in Life OS, and backups. Every other part is an
# optional module (docs/install/modules.md), a Compose profile of its own
# name: it runs when COMPOSE_PROFILES in .env lists it. A first setup turns
# none on. Off, a module has no containers; its data (its database and
# volumes) stays, so turning it on again picks up where it was.

# BEGIN generated by tools/modules from modules/*.yaml: do not edit here
# The optional modules (modules/*.yaml), in the order setup.sh offers them:
# each is the Compose profile of its id, and runs when COMPOSE_PROFILES
# lists it. The core always runs.
# shellcheck disable=SC2034 # read where this is used
module_ids=(ai voice google-calendar banking cloudflare ntfy server-health)
declare -A module_name=(
  [ai]='AI processing'
  [voice]='Voice notes'
  [google-calendar]='Google Calendar'
  [banking]='Bank sync'
  [cloudflare]='Cloudflare Tunnel'
  [ntfy]='ntfy push'
  [server-health]='Server health'
)
declare -A module_summary=(
  [ai]='files your notes with OpenAI Codex or Claude Code (your own plan)'
  [voice]='record notes; Whisper transcribes them on this server (up to 2 GB of memory while it does)'
  [google-calendar]='two-way sync with Google Calendar (your own Google Cloud OAuth client)'
  [banking]='your bank account in Finance, read-only, through Enable Banking'
  [cloudflare]='reach Life OS from anywhere through Cloudflare Tunnel and Access'
  [ntfy]='push notifications through your own ntfy server'
  [server-health]='memory, disks, load, and containers of this server on the Status page'
)
declare -A module_caution=(
  [ai]='Your notes, and the tasks and events the AI looks at to understand them, are sent to OpenAI or Anthropic.'
  [server-health]='It reads the host'\''s Docker socket (through a read-only gateway), which lists every container on this server.'
)
declare -A module_requires=(
  [ntfy]='cloudflare'
)
declare -A module_setup=(
  [ai]='codex'
  [voice]='whisper'
  [google-calendar]='google'
  [banking]='banking'
  [cloudflare]='cloudflare'
  [ntfy]='ntfy'
)
declare -A module_services=(
  [ai]='mcp processor'
  [voice]='voice-migrate voice voice-worker whisper'
  [google-calendar]='google-calendar-migrate google-calendar'
  [banking]='banking-migrate banking'
  [cloudflare]='cloudflared'
  [ntfy]='ntfy'
  [server-health]='host-health host-health-docker'
)
# END generated by tools/modules

module_known() { [[ -v module_name[$1] ]]; }

# The optional modules that are on, in setup.sh's order, one a line.
modules_on() {
  local id
  for id in "${module_ids[@]}"; do
    if module_is_on "$id"; then printf '%s\n' "$id"; fi
  done
}

module_is_on() { list_has COMPOSE_PROFILES "$1"; }

# The modules on, as "ai, voice", or "none".
modules_on_text() {
  local list
  list=$(modules_on | paste -sd, - | sed 's/,/, /g')
  printf '%s\n' "${list:-none}"
}

require_module() {
  module_known "$1" || usage_error "there is no module '$1': the modules are ${module_ids[*]}"
}

# Turns module ID on in env_values (applied with env_update): after the
# modules it requires, which must be on.
module_enable() {
  local id=$1 required home
  require_module "$id"
  for required in ${module_requires[$id]:-}; do
    module_is_on "$required" \
      || die "the $id module needs the $required module: turn that on first (./setup.sh ${module_setup[$required]:-modules on $required})"
  done
  module_is_on "$id" && return 0
  list_add COMPOSE_PROFILES "$id"
  [[ -z ${module_caution[$id]:-} ]] || say "Note: ${module_caution[$id]}"
  # The AI sign-in's directory, which the processor mounts.
  if [[ $id == ai ]] && ! is_checkout; then
    home=$(env_get LIFE_OS_CODEX_HOME_HOST_PATH 2>/dev/null) || home=
    [[ $home != /* ]] || make_dir "$home" 700
  fi
  return 0
}

# Turns module ID off in env_values; refuses while a module that needs it
# is on.
module_disable() {
  local id=$1 other
  require_module "$id"
  for other in $(modules_on); do
    [[ $other == "$id" || " ${module_requires[$other]:-} " != *" $id "* ]] \
      || die "the $other module needs the $id module: turn $other off first (./setup.sh modules off $other $id)"
  done
  list_remove COMPOSE_PROFILES "$id"
  # Notifications must not publish to an ntfy that is not there.
  [[ $id != ntfy ]] || ! list_has LIFE_OS_NOTIFICATIONS_CHANNELS ntfy || list_remove LIFE_OS_NOTIFICATIONS_CHANNELS ntfy
}

# This install's containers, by service, one a line: those of the Compose
# project lifeos started from this directory.
install_services() {
  local listing line dir
  listing=$(docker ps -a --filter label=com.docker.compose.project=lifeos \
    --format '{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.service"}}' 2>/dev/null) || return 1
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    dir=${line%%|*}
    [[ -n $dir && $dir -ef . ]] && printf '%s\n' "${line#*|}"
  done <<<"$listing" | sort -u
}

# Removes the containers of the modules that are off (a module's containers
# are the services its manifest lists). Volumes and databases stay. Only in
# the release files: a clone says what to run instead.
modules_remove_off() {
  local id service running
  local -a gone=()
  running=$(install_services) || return 0
  for id in "${module_ids[@]}"; do
    module_is_on "$id" && continue
    for service in ${module_services[$id]}; do
      grep -qxF "$service" <<<"$running" && gone+=("$service")
    done
  done
  ((${#gone[@]})) || return 0
  docker compose rm --stop --force "${gone[@]}" >/dev/null \
    || die "could not remove the containers of the modules that are off: ${gone[*]}"
  say "Removed the containers of the modules that are off: ${gone[*]}. Their data stays."
}

# How to apply a change of modules: in the release files, ./setup.sh up; in
# a clone, the Compose commands.
modules_apply_hint() {
  local -a started=() stopped=() services=()
  local id
  for id in "$@"; do
    if module_is_on "$id"; then
      read -r -a services <<<"${module_services[$id]}"
      started+=("${services[@]}")
    else
      read -r -a services <<<"${module_services[$id]}"
      stopped+=("${services[@]}")
    fi
  done
  if ! is_checkout; then
    say 'Apply it with: ./setup.sh up'
    return 0
  fi
  ((!${#started[@]})) || say "Start it with: docker compose up -d --no-build --no-deps ${started[*]} (build them first if needed), then recreate the dashboard and gateway"
  ((!${#stopped[@]})) || say "Remove its containers with: docker compose rm --stop --force ${stopped[*]}, then recreate the dashboard and gateway"
}

# Turns modules on as ./setup.sh modules on does: a module that needs
# setting up first is set up (the tunnel checks Access, ntfy needs its
# accounts, AI needs a sign-in); the others are switched on, and say what
# else they need.
module_turn_on() {
  local id=$1 choice
  require_module "$id"
  case $id in
    cloudflare | ntfy)
      "setup_${module_setup[$id]}"
      return
      ;;
    voice) module_is_on voice || require_voice_cpu ;;
    ai)
      if ! ai_ready; then
        ((!assume_yes)) || die 'AI processing needs a sign-in first: ./setup.sh codex (OpenAI Codex) or ./setup.sh claude (Claude Code)'
        if is_checkout && [[ $(ai_provider) == codex ]]; then
          die 'AI processing needs a sign-in first: in a clone, sign in with the Codex CLI on the server itself (SETUP.md, step 5), or use ./setup.sh claude'
        fi
        say 'AI processing needs a sign-in: OpenAI Codex (1, with your ChatGPT plan) or Claude Code (2, with your Claude plan or an Anthropic API key).'
        choice=1
        [[ $(ai_provider) != claude ]] || choice=2
        ask choice 'Use (1 or 2)' "$choice"
        case $choice in
          1 | codex) setup_codex ;;
          2 | claude) setup_claude ;;
          *) usage_error "answer 1 (Codex) or 2 (Claude Code), not '$choice'" ;;
        esac
        return
      fi
      ;;
  esac
  module_enable "$id"
  env_update
  say "${module_name[$id]} ($id) is on."
  case $id in
    google-calendar) is_set LIFE_OS_GOOGLE_CLIENT_ID || say 'Set it up: ./setup.sh google' ;;
    banking) is_set LIFE_OS_ENABLE_BANKING_APP_ID || say 'Set it up: ./setup.sh banking' ;;
  esac
}

cmd_modules() {
  local action=${1:-list} id
  require_env
  case $action in
    list)
      step 'Modules'
      status_line 'Core (always on)' 'Dashboard, Tasks, Calendar, Inbox, Food, Finance, notifications, backups'
      for id in "${module_ids[@]}"; do
        if module_is_on "$id"; then
          status_line "${module_name[$id]} ($id)" "on: $(module_detail "$id")"
        else
          status_line "${module_name[$id]} ($id)" "off: ${module_summary[$id]}"
        fi
      done
      say ''
      say 'Turn one on: ./setup.sh modules on <id>; off: ./setup.sh modules off <id>.'
      say "Off, a module's containers are removed; its data stays. Guide: $docs/modules.md"
      ;;
    on | off)
      shift
      (($#)) || usage_error "name the modules to turn $action, such as ./setup.sh modules $action voice"
      for id in "$@"; do require_module "$id"; done
      if [[ $action == on ]]; then
        for id in "$@"; do module_turn_on "$id"; done
        modules_apply_hint "$@"
      else
        # The containers go at once in the release files: first make sure
        # they are this directory's Life OS.
        local remove=0
        if ! is_checkout && command -v docker >/dev/null 2>&1; then
          require_own_install modules
          remove=1
        fi
        for id in "$@"; do
          if module_is_on "$id"; then
            module_disable "$id"
            env_update
            say "${module_name[$id]} ($id) is off. Its data stays: turning it on again picks it up."
          else
            say "${module_name[$id]} ($id) is already off."
          fi
        done
        if ((remove)); then
          modules_remove_off
          say 'Apply the rest (the Dashboard and gateway learn of it) with: ./setup.sh up'
        else
          modules_apply_hint "$@"
        fi
      fi
      ;;
    *) usage_error "unknown modules command '$action': use ./setup.sh modules, modules on <id>, or modules off <id>" ;;
  esac
}

# What a module that is on has set up, for status and modules (never a value).
module_detail() {
  case $1 in
    ai)
      if [[ $(ai_provider) == claude ]]; then
        printf 'Claude Code, %s' "$(claude_status)"
      elif codex_signed_in; then
        printf 'Codex, signed in'
      else
        printf 'Codex, not signed in: ./setup.sh codex'
      fi
      ;;
    voice)
      printf 'Whisper %s, language %s' "$(whisper_model)" "$(whisper_language)"
      whisper_language_known || printf ' (unknown: ./setup.sh whisper)'
      ;;
    google-calendar) on_off is_set LIFE_OS_GOOGLE_CLIENT_ID; is_set LIFE_OS_GOOGLE_CLIENT_ID || printf ': ./setup.sh google' ;;
    banking) on_off is_set LIFE_OS_ENABLE_BANKING_APP_ID; is_set LIFE_OS_ENABLE_BANKING_APP_ID || printf ': ./setup.sh banking' ;;
    cloudflare) on_off is_set LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN ;;
    ntfy) if list_has LIFE_OS_NOTIFICATIONS_CHANNELS ntfy; then printf 'set up, a notification channel'; else printf 'not a notification channel: ./setup.sh ntfy'; fi ;;
    *) printf '%s' "${module_summary[$1]}" ;;
  esac
}

# An .env from before modules has no LIFE_OS_MODULES_LISTED: every module
# ran. This turns on those the install used, so that the update changes
# nothing it relied on: the tunnel and ntfy as COMPOSE_PROFILES had them,
# voice notes and server health, which needed nothing set up, AI processing
# when it is signed in, and Google Calendar and bank sync when they are set
# up. The AI processor without a sign-in only restarted again and again: it
# stays off.
modules_migrate() {
  local id
  local -a off=()
  [[ -z $(env_get LIFE_OS_MODULES_LISTED 2>/dev/null || true) ]] || return 0
  step 'Optional modules'
  # Whisper never ran without AVX2: voice notes stay off then.
  skip_voice || list_add COMPOSE_PROFILES voice
  list_add COMPOSE_PROFILES server-health
  ! ai_ready || list_add COMPOSE_PROFILES ai
  ! is_set LIFE_OS_GOOGLE_CLIENT_ID || list_add COMPOSE_PROFILES google-calendar
  ! is_set LIFE_OS_ENABLE_BANKING_APP_ID || list_add COMPOSE_PROFILES banking
  env_values[LIFE_OS_MODULES_LISTED]=yes
  env_update
  for id in "${module_ids[@]}"; do
    module_is_on "$id" || off+=("$id")
  done
  say 'Life OS now has optional modules: the core always runs, and each module runs only when it is on.'
  say "Kept on, as this install used them: $(modules_on_text)."
  ((!${#off[@]})) || say "Off: ${off[*]} (not set up here)."
  say "Turn one on or off with ./setup.sh modules (guide: $docs/modules.md)."
}

# ---------- First-time setup ----------

detect_timezone() {
  local tz=
  if [[ -r /etc/timezone ]]; then tz=$(head -n 1 /etc/timezone | tr -d '[:space:]'); fi
  if [[ -z $tz ]] && command -v timedatectl >/dev/null 2>&1; then
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  fi
  if [[ -z $tz && -L /etc/localtime ]]; then
    tz=$(readlink /etc/localtime)
    tz=${tz##*zoneinfo/}
  fi
  case $tz in '' | Etc/UTC | Etc/Universal | Universal | Zulu | Etc/Zulu) tz=UTC ;; esac
  valid_timezone "$tz" || tz=UTC
  printf '%s\n' "$tz"
}

valid_timezone() {
  [[ $1 =~ ^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$ ]] || return 1
  [[ $1 == UTC || ! -d /usr/share/zoneinfo || -f /usr/share/zoneinfo/$1 ]]
}

# Every database login's password the stack needs: those .env.example lists,
# and those compose.yaml requires.
password_keys() {
  {
    sed -n 's/^\(LIFE_OS_[A-Z0-9_]*_PASSWORD\)=.*/\1/p' .env.example
    printf '%s\n' LIFE_OS_POSTGRES_PASSWORD
  } | sort -u
}

# Keys whose old values a new .env keeps (--force-new): the data depends on
# them. The database passwords, the keys that encrypt the stored Google and
# bank sessions, the web push key pair, and the accounts' secret and keys
# (two-factor secrets are encrypted with LIFE_OS_AUTH_SECRET).
kept_keys() {
  password_keys
  printf '%s\n' LIFE_OS_GOOGLE_TOKEN_KEY LIFE_OS_BANKING_TOKEN_KEY \
    LIFE_OS_WEBPUSH_VAPID_PUBLIC_KEY LIFE_OS_WEBPUSH_VAPID_PRIVATE_KEY \
    LIFE_OS_AUTH_SECRET LIFE_OS_IDENTITY_SIGNING_KEY LIFE_OS_TRUSTED_KEYS
}

make_dir() {
  local dir=$1 mode=$2
  [[ -d $dir ]] || { mkdir -p -- "$(dirname -- "$dir")" && mkdir -m "$mode" -- "$dir"; }
}

# The answers of a new .env into env_values: the timezone, the currency,
# the gateway's address and your reverse proxies (from the options, the
# environment, or the questions), and the images' version and registry.
answer_values() {
  local tz=$timezone_flag currency=$currency_flag version
  [[ -n $tz ]] || ask tz 'Timezone (IANA name)' "${LIFE_OS_TIMEZONE:-$(detect_timezone)}"
  valid_timezone "$tz" || usage_error "'$tz' is not a timezone name such as Europe/Berlin or America/New_York"
  [[ -n $currency ]] || ask currency 'Currency of the Cash account' "${LIFE_OS_FINANCE_CURRENCY:-EUR}"
  currency=${currency^^}
  [[ $currency =~ ^[A-Z]{3}$ ]] || usage_error "the currency must be a three-letter code such as EUR or USD, not '$currency'"
  gateway_values
  # Your reverse proxies, as ./setup.sh gateway takes them; a new .env has
  # none without the option (an old one's are not kept by --force-new).
  if ((trusted_proxies_given)); then
    trusted_proxies_values
    require_host_proxy_on_loopback
  fi
  version=${LIFE_OS_VERSION:-$release_version}
  [[ $version =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || usage_error "LIFE_OS_VERSION '$version' is not an image tag"
  env_values[LIFE_OS_VERSION]=$version
  [[ -z ${LIFE_OS_IMAGE_REGISTRY:-} ]] || env_values[LIFE_OS_IMAGE_REGISTRY]=$LIFE_OS_IMAGE_REGISTRY
  env_values[LIFE_OS_TIMEZONE]=$tz
  env_values[LIFE_OS_FINANCE_CURRENCY]=$currency
  env_values[LIFE_OS_POSTGRES_USER]=lifeos_admin
}

# The server's side of a new .env into env_values: BACKUP_DIR and CODEX_HOME
# (absolute paths), the user ID UID that the containers which write files
# there run as, the group GID of the Docker socket (empty: .env.example's),
# and what a new install starts with: the core alone, no ntfy example host.
server_values() {
  local backup_dir=$1 codex_home=$2 uid=$3 gid=$4
  [[ $backup_dir == /* && $codex_home == /* ]] || usage_error 'LIFE_OS_BACKUP_DIR and LIFE_OS_CODEX_HOME_HOST_PATH must be absolute paths'
  env_values[LIFE_OS_BACKUP_DIR]=$backup_dir
  env_values[LIFE_OS_BACKUP_RUNTIME_UID]=$uid
  env_values[LIFE_OS_CODEX_HOME_HOST_PATH]=$codex_home
  env_values[LIFE_OS_CODEX_RUNTIME_UID]=$uid
  env_values[LIFE_OS_BANKING_RUNTIME_UID]=$uid
  [[ -z $gid ]] || env_values[LIFE_OS_DOCKER_GID]=$gid
  # The template's example hosts must not stay: ntfy is set up on its own.
  env_values[LIFE_OS_NTFY_PUBLIC_URL]=
  # The core alone: every optional module is off until it is turned on.
  env_values[COMPOSE_PROFILES]=
  env_values[LIFE_OS_MODULES_LISTED]=yes
}

# The group of this machine's Docker socket, or nothing.
docker_socket_gid() {
  local docker_sock=/var/run/docker.sock
  [[ ${DOCKER_HOST:-} != unix://* ]] || docker_sock=${DOCKER_HOST#unix://}
  stat -c %g "$docker_sock" 2>/dev/null || true
}

# The passwords and keys of a new .env into env_values: those set in OLD (the
# .env it replaces; none when empty) kept, the database passwords and the
# accounts' secret and keys new. Counts them in secrets_kept and
# secrets_generated.
declare -i secrets_kept=0 secrets_generated=0
secret_values() {
  local old=$1 key
  while IFS= read -r key; do
    if [[ -n $old ]] && is_set "$key" "$old"; then
      env_values[$key]=$(env_get "$key" "$old")
      secrets_kept+=1
    elif [[ $key == *_PASSWORD ]]; then
      env_values[$key]=$(random_hex 24)
      secrets_generated+=1
    fi
  done < <(kept_keys)
  # The accounts' secret and keys, unless kept.
  if account_keys_needed; then secrets_generated+=1; fi
}

# What a new .env (FILE) says, never a secret.
env_summary() {
  local file=$1 proxies
  printf '  %-17s %s\n' \
    version "$(env_get LIFE_OS_VERSION "$file")" \
    address "$(env_get LIFE_OS_PUBLIC_URL "$file")" \
    timezone "$(env_get LIFE_OS_TIMEZONE "$file")" \
    currency "$(env_get LIFE_OS_FINANCE_CURRENCY "$file")" \
    backups "$(env_get LIFE_OS_BACKUP_DIR "$file")"
  proxies=$(env_get LIFE_OS_TRUSTED_PROXIES "$file" 2>/dev/null || true)
  [[ -z $proxies ]] || printf '  %-17s %s\n' 'trusted proxies' "$proxies"
  ((secrets_generated == 0)) || printf '  %-17s %s\n' passwords "$secrets_generated generated (never shown)"
}

# A copy of the .env that --force-new replaces, mode 600: prints its name.
env_backup() {
  local backup
  backup=.env.backup-$(date -u +%Y%m%dT%H%M%SZ)
  cp -p .env "$backup"
  chmod 600 "$backup"
  printf '%s\n' "$backup"
}

cmd_init() {
  local backup='' backup_dir codex_home android_dir
  preview_banner
  if [[ -e .env ]] && ((!force_new)); then
    die "a .env already exists here, so nothing was changed. To change one part, run ./setup.sh gateway, ./setup.sh modules, ./setup.sh <integration>, or edit .env. To start over, run ./setup.sh --force-new (it keeps a copy of the old .env and its database passwords)."
  fi
  [[ -f .env.example ]] || die ".env.example is missing here: download it from the same release as this script (see $docs/README.md)"
  check_release_files
  if ((skip_checks)); then
    warn 'skipping the server checks (--skip-checks)'
  else
    run_checks
    warn_other_install
  fi
  if is_checkout; then
    say ''
    say 'This is a clone of the repository: .env is written for it, and SETUP.md describes the rest.'
  fi

  step 'Settings'
  answer_values

  # The host directories: in the release directory, next to this script; in
  # a clone, where SETUP.md puts them.
  if is_checkout; then
    backup_dir=${LIFE_OS_BACKUP_DIR:-$HOME/life-os.backups}
    codex_home=${LIFE_OS_CODEX_HOME_HOST_PATH:-$HOME/.codex}
    android_dir=$HOME/life-os.android
  else
    backup_dir=${LIFE_OS_BACKUP_DIR:-$PWD/backups}
    codex_home=${LIFE_OS_CODEX_HOME_HOST_PATH:-$PWD/codex-home}
  fi
  server_values "$backup_dir" "$codex_home" "$(id -u)" "$(docker_socket_gid)"
  [[ -n ${env_values[LIFE_OS_DOCKER_GID]:-} ]] \
    || warn "cannot read the group of the Docker socket: the Status page's server card may not see the containers (LIFE_OS_DOCKER_GID in .env)."

  # Passwords: kept from the old .env with --force-new, else new.
  [[ ! -e .env ]] || backup=$(env_backup)
  secret_values "$backup"

  step 'Writing .env'
  make_dir "$backup_dir" 700
  # The AI sign-in's directory comes when AI processing is turned on.
  # Only the owner's server serves Android releases; the release's
  # compose.yaml has no such mount.
  if is_checkout; then
    make_dir "$android_dir" 755
  fi
  env_write .env.example .env
  env_values=()
  say "Wrote .env (mode 600: only $(id -un) can read it)."
  [[ -z $backup ]] || say "The old one is in $backup; $secrets_kept passwords and keys were kept from it, so the existing data still opens."
  env_summary .env
  say 'Keep a copy of .env in a password manager or another safe place: backups do not include it.'

  setup_modules_now
  printf '  %-17s %s\n' modules "the core, and: $(modules_on_text)"

  step 'Next'
  if is_checkout; then
    say 'Build and start Life OS as SETUP.md describes.'
  else
    say 'Start Life OS:  ./setup.sh up'
  fi
}

# env: a complete .env, and nothing else: no Docker, no checks of this
# machine, no containers, no directories (docs/install/manual.md). For a
# server where Portainer, Dockge, Unraid's Compose Manager, or docker compose
# itself starts Life OS from the release's compose.yaml; it runs on any
# machine with Bash and openssl. It asks the first setup's questions (or
# takes their options), and the server's side: the directory for the backups
# and the AI sign-in, and the user its containers write them as. The
# passwords and keys come from the same code as the first setup's. With
# --stdout it prints the .env instead of writing it.
cmd_env() {
  local dir=$dir_flag uid=$uid_flag gid=$docker_gid_flag backup='' old='' file tmp='' backup_dir
  env_mode=1
  # With --stdout, only the .env goes to the output (fd 3 from here on);
  # the questions and everything else go to stderr.
  if ((env_stdout)); then exec 3>&1 1>&2; fi
  preview_banner
  ! is_checkout || die "this is a clone of the repository: write its .env with ./setup.sh (SETUP.md). ./setup.sh env is for the release's files ($docs/manual.md)."
  if [[ -e .env ]] && ((!force_new)); then
    die "a .env already exists here, so nothing was changed. To see it: cat .env. To write a new one, run ./setup.sh env --force-new (it keeps a copy of the old .env, and its passwords and keys)."
  fi
  [[ -f .env.example && -f compose.yaml ]] \
    || die "this needs the release's .env.example and compose.yaml next to it: download all of the release's files ($docs/manual.md)"
  check_release_files env
  [[ -z $uid || $uid =~ ^(0|[1-9][0-9]{0,9})$ ]] || usage_error "--uid takes a number, such as 1000, not '$uid'"
  [[ -z $gid || $gid =~ ^(0|[1-9][0-9]{0,9})$ ]] || usage_error "--docker-gid takes a number, such as 999, not '$gid'"

  step 'Settings'
  answer_values
  if ((!assume_yes)) && [[ -z $dir || -z $uid ]]; then
    say ''
    say 'Life OS keeps its backups (and the AI sign-in) in a directory on the server, owned by'
    say 'the user its containers write them as. On the server itself, the defaults fit; for'
    say 'another server, give its own (on Unraid: /mnt/user/appdata/lifeos and 99).'
  fi
  [[ -n $dir ]] || ask dir 'Directory on the server for backups/ and codex-home/' "$PWD"
  [[ $dir == / ]] || dir=${dir%/}
  [[ $dir == /* && $dir != *[[:space:]]* ]] || usage_error "the directory must be an absolute path without spaces, such as /srv/life-os, not '$dir'"
  [[ -n $uid ]] || ask uid 'User ID on the server that owns it (id -u there)' "$(id -u)"
  [[ $uid =~ ^(0|[1-9][0-9]{0,9})$ ]] || usage_error "the user ID must be a number, such as 1000, not '$uid'"
  ((uid != 0)) || warn 'the backup service, the AI processor, and bank sync will run as root (user ID 0). It works, but a normal user is better.'
  [[ -n $gid ]] || gid=$(docker_socket_gid)
  backup_dir=${LIFE_OS_BACKUP_DIR:-${dir%/}/backups}
  server_values "$backup_dir" "${LIFE_OS_CODEX_HOME_HOST_PATH:-${dir%/}/codex-home}" "$uid" "$gid"

  # --force-new: the passwords and keys of the .env here stay.
  if [[ -e .env ]]; then
    old=.env
    if ((!env_stdout)); then
      backup=$(env_backup)
      old=$backup
    fi
  fi
  secret_values "$old"

  if ((env_stdout)); then
    tmp=$(mktemp -d)
    file=$tmp/.env
    env_write .env.example "$file"
    cat >&2 <<'EOF'

!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
!! The .env follows, with EVERY PASSWORD AND KEY of this Life OS in it.
!! Paste it into your stack's environment (Portainer: Advanced mode) or save
!! it as the stack's .env, keep a copy in a password manager, then clear
!! this terminal. Never paste it into a chat, an issue, or a log.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!

EOF
    cat "$file" >&3
    say ''
    say 'That was the whole .env. Nothing was written here.'
    [[ -z $old ]] || say "$secrets_kept passwords and keys were kept from the .env here (--force-new)."
  else
    step 'Writing .env'
    file=.env
    env_write .env.example .env
    say "Wrote .env (mode 600: only $(id -un) can read it), and did nothing else."
    [[ -z $backup ]] || say "The old one is in $backup; $secrets_kept passwords and keys were kept from it, so the existing data still opens."
  fi
  env_summary "$file"
  printf '  %-17s %s\n' 'user ID' "$uid (the backups, AI processing, and bank sync run as it)"
  env_values=()
  [[ -z $tmp ]] || rm -rf "$tmp"

  step 'Next, on the server'
  cat <<EOF
  1. The backup directory, private to user $uid:
       sudo install -d -m 700 -o $uid $backup_dir
  2. Start Life OS from the release's compose.yaml and this .env, as a stack
     named lifeos: in Portainer, Dockge, or Unraid's Compose Manager, or with
     docker compose up -d in a directory that holds the two.
  3. Once it runs, the one-time setup code for the first account:
       docker exec lifeos-dashboard-1 node scripts/lifeos-auth.mjs setup-code
Keep a copy of .env in a password manager or another safe place: backups do
not include it. The optional modules, and what ./setup.sh up and update would
do for you: $docs/manual.md
EOF
}

# After a first setup: each optional module, and push to the phone app, now
# or later.
setup_modules_now() {
  local id
  local -a requested=()
  if ((assume_yes)); then
    # Without questions: the modules LIFE_OS_SETUP_MODULES names, and each
    # integration whose settings are in the environment (which turns its
    # module on).
    IFS=', ' read -r -a requested <<<"${LIFE_OS_SETUP_MODULES:-}"
    for id in "${requested[@]}"; do
      [[ -z $id ]] || require_module "$id"
    done
    for id in "${requested[@]}"; do
      [[ -z $id ]] && continue
      [[ $id == voice ]] && skip_voice && continue
      module_turn_on "$id"
    done
    [[ -z ${LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN:-}${LIFE_OS_ANTHROPIC_API_KEY:-} ]] || setup_claude
    [[ -z ${LIFE_OS_SETUP_WHISPER_MODEL:-}${LIFE_OS_WHISPER_LANGUAGE:-} ]] || skip_voice || setup_whisper
    [[ -z ${LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN:-} ]] || setup_cloudflare
    [[ -z ${LIFE_OS_GOOGLE_CLIENT_ID:-} ]] || setup_google
    [[ -z ${LIFE_OS_ENABLE_BANKING_APP_ID:-} ]] || setup_banking
    [[ -z ${LIFE_OS_NTFY_PUBLIC_URL:-} ]] || setup_ntfy
    [[ ${LIFE_OS_SETUP_WEBPUSH:-} != on ]] || setup_webpush
    return 0
  fi
  step 'Optional modules'
  say 'Life OS runs its core: the Dashboard, Tasks, Calendar, Inbox, Food, Finance,'
  say 'notifications, and backups. Each optional module can be turned on now, or later'
  say 'with ./setup.sh modules on <id>:'
  for id in "${module_ids[@]}"; do
    printf '  %-16s %s\n' "$id" "${module_summary[$id]}"
  done
  if confirm 'Turn some on now?' n; then
    for id in "${module_ids[@]}"; do
      # ntfy needs the tunnel: offered only once that is on.
      [[ -z ${module_requires[$id]:-} ]] || module_is_on "${module_requires[$id]}" || continue
      # Whisper does not run without AVX2: not offered then.
      [[ $id == voice ]] && skip_voice && continue
      if confirm "Turn on ${module_name[$id]} ($id)?" n; then
        # A module with settings is set up at once; module_turn_on sets up
        # those that need it before they run.
        case $id in
          voice) setup_whisper ;;
          google-calendar) setup_google ;;
          banking) setup_banking ;;
          *) module_turn_on "$id" ;;
        esac
      fi
    done
  else
    say 'Later: ./setup.sh modules lists them; ./setup.sh modules on <id> turns one on.'
  fi
  if confirm 'Set up notifications on your phone through the Life OS app (web push) now?' n; then
    setup_webpush
  fi
}

# ---------- Integrations ----------

intro() {
  step "$1"
  say "Guide: $docs/$2"
}

# Asks whether to change an integration that is already set up.
change_existing() {
  ((!assume_yes)) || return 0
  confirm "$1 is already set up. Change it?" n
}

setup_codex() {
  local home mount
  intro 'AI processing (Codex)' ai-processing.md
  if is_checkout; then
    die "in a clone of the repository, sign in with the Codex CLI on the server itself (SETUP.md, step 5)"
  fi
  require_env
  [[ -f compose.yaml ]] || die "compose.yaml is missing here: download it from the same release as this script"
  # The sign-in runs in the processor's container, from compose.yaml.
  check_release_files codex
  ((!assume_yes)) || die 'the Codex sign-in needs you at a terminal: run ./setup.sh codex'
  cat <<'EOF'
Life OS's AI reads each note you capture and files it as a task, an event, a
shopping item, or an expense. It runs OpenAI's Codex with your ChatGPT sign-in:
  * You need a ChatGPT plan that includes Codex. Each note uses a little of
    that plan's Codex allowance; no API key and no separate bill.
  * Your notes, and the tasks and events the AI looks at to understand them,
    are sent to OpenAI. Leave this off if you don't want that.
The sign-in works without a browser on this server: open the link it shows on
any device, sign in, and type the code it shows.
EOF
  confirm 'Sign in to Codex now?' y || return 0
  check_docker
  require_own_install codex
  home=$(env_get LIFE_OS_CODEX_HOME_HOST_PATH) || die 'LIFE_OS_CODEX_HOME_HOST_PATH is missing from .env'
  if [[ $home == /* ]]; then
    make_dir "$home" 700
  fi
  mount=$home:/codex-login
  # The processor's own image and user, with the sign-in written to the
  # directory the processor reads (read-only) at every start. The release's
  # image, not a local one with Claude Code (LIFE_OS_PROCESSOR_IMAGE).
  LIFE_OS_PROCESSOR_IMAGE='' docker compose run --rm --no-deps --entrypoint codex -e CODEX_HOME=/codex-login -v "$mount" \
    processor login --device-auth || die 'the Codex sign-in did not finish; run ./setup.sh codex to try again'
  LIFE_OS_PROCESSOR_IMAGE='' docker compose run --rm --no-deps -T --entrypoint codex -e CODEX_HOME=/codex-login -v "$mount" \
    processor login status || die 'Codex says it is not signed in; run ./setup.sh codex to try again'
  if ! module_is_on ai; then
    module_enable ai
    env_update
    say 'AI processing (the ai module) is on.'
  fi
  if [[ $(ai_provider) != codex ]]; then
    env_values[LIFE_OS_AI_PROVIDER]=codex
    # The processor runs the release's image again; ./setup.sh up removes
    # the local one with Claude Code.
    env_values[LIFE_OS_PROCESSOR_IMAGE]=
    env_update
    say 'AI processing now uses Codex instead of Claude Code (LIFE_OS_AI_PROVIDER=codex).'
    apply_hint processor
  elif [[ -n $(docker compose ps -q processor 2>/dev/null) ]]; then
    docker compose restart processor >/dev/null
    say 'Restarted the processor with the new sign-in.'
  else
    apply_hint mcp processor
  fi
  say 'AI processing is set up. The Status page shows the Codex allowance that is left.'
}

# Claude Code instead of Codex, signed in with the owner's choice: their
# Claude plan (the long-lived token claude setup-token prints on any
# computer) or an Anthropic API key, billed per use by Anthropic. Never both.
# On a release install it also adds Claude Code to the processor image on
# this server (claude_image_build), as the published images never contain
# it; a clone builds it from source (LIFE_OS_AI_PROVIDERS).
setup_claude() {
  local kind current token='' key='' model version providers rebuild=0
  intro 'AI processing (Claude Code)' ai-processing.md#claude-code-instead-of-codex
  require_env
  is_checkout || [[ -f compose.yaml ]] || die "compose.yaml is missing here: download it from the same release as this script"
  current=$(claude_sign_in)
  if [[ $(ai_provider) == claude && $current != none ]]; then
    change_existing 'AI processing with Claude Code' || return 0
  fi
  cat <<'EOF'
Instead of Codex, Life OS's AI can run Claude Code, Anthropic's AI agent, with
your own Claude plan or Anthropic API key:
  * Your notes, and the tasks and events the AI looks at to understand them,
    are sent to Anthropic. Leave this off if you don't want that.
  * Claude Code is Anthropic's software, and your use of it is under
    Anthropic's terms: https://code.claude.com/docs/en/legal-and-compliance
EOF
  if ! is_checkout; then
    cat <<'EOF'
  * Life OS's images do not include Claude Code. This step downloads it from
    Anthropic's official npm package (@anthropic-ai/claude-code, the version
    this release pins, checked against its sha512) and adds it, unmodified,
    to a copy of the processor image on this server: about 330 MB.
EOF
  fi
  if ((assume_yes)); then
    token=${LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN:-}
    key=${LIFE_OS_ANTHROPIC_API_KEY:-}
    [[ -z $token || -z $key ]] \
      || usage_error 'set LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN (your Claude plan) or LIFE_OS_ANTHROPIC_API_KEY (an Anthropic API key), not both'
    if [[ -n $key ]]; then kind=api-key; else kind=plan; fi
  else
    confirm 'Use Claude Code for AI processing?' y || return 0
    cat <<'EOF'

How should Claude Code sign in?
  1  your Claude plan (Pro or Max): on any computer with Claude Code, run
     claude setup-token, sign in, and paste the token it prints. Each note
     uses a little of the plan's usage limits; no separate bill.
  2  an Anthropic API key (sk-ant-api...), from the Claude Console. API use
     is billed per use by Anthropic.
EOF
    kind=1
    [[ $current != api-key ]] || kind=2
    ask kind 'Sign in with (1 or 2)' "$kind"
    case $kind in
      1 | plan) kind=plan ;;
      2 | api | key | api-key) kind=api-key ;;
      *) usage_error "answer 1 (your Claude plan) or 2 (an Anthropic API key), not '$kind'" ;;
    esac
    if [[ $kind == plan ]]; then
      ask_secret token 'Token from claude setup-token (input is hidden)'
    else
      ask_secret key 'Anthropic API key (input is hidden)'
    fi
  fi
  if [[ $kind == plan ]]; then
    [[ $token != sk-ant-api* ]] \
      || usage_error 'that is an Anthropic API key, which bills the API per use: to use it, choose the API key (2; with --yes, set LIFE_OS_ANTHROPIC_API_KEY); for your plan, paste the token claude setup-token prints'
    [[ -n $token && $token =~ ^[A-Za-z0-9_-]+$ ]] \
      || usage_error 'the token is missing or has unexpected characters: paste what claude setup-token prints (or, with --yes, set LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN or LIFE_OS_ANTHROPIC_API_KEY)'
  else
    [[ $key != sk-ant-oat* ]] \
      || usage_error "that is a Claude plan token from claude setup-token, not an API key: choose your Claude plan (1; with --yes, set LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN)"
    [[ $key =~ ^sk-ant-api[A-Za-z0-9_-]+$ ]] \
      || usage_error 'that does not look like an Anthropic API key (sk-ant-api...): create one in the Claude Console'
  fi
  model=$(claude_model)
  if ((!assume_yes)); then
    cat <<EOF

Which Claude model should Life OS use? Enter keeps the current one ($model).
  sonnet  balanced, the default
  opus    the most capable; uses your plan's limits or API credit faster
  haiku   the fastest
  or a full model name, such as claude-sonnet-4-5
EOF
  fi
  ask model 'Model' "${LIFE_OS_CLAUDE_MODEL:-$model}"
  model=${model,,}
  valid_claude_model "$model" \
    || usage_error "unknown Claude model '$model': choose sonnet, opus, or haiku, or a full model name such as claude-sonnet-4-5"

  if is_checkout; then
    # A clone builds Claude Code into its processor image from source, when
    # LIFE_OS_AI_PROVIDERS names it.
    providers=$(env_get LIFE_OS_AI_PROVIDERS 2>/dev/null) || providers=
    providers=${providers:-codex}
    if [[ ,$providers, != *,claude,* ]]; then
      env_values[LIFE_OS_AI_PROVIDERS]=$providers,claude
      rebuild=1
    fi
  else
    version=$(env_get LIFE_OS_VERSION 2>/dev/null) || version=$release_version
    check_docker
    if claude_image_current "$version"; then
      say "Claude Code $(claude_code_pinned) is already in this server's processor image for $version ($(claude_image_tag "$version"))."
    else
      claude_image_build "$version"
    fi
    env_values[LIFE_OS_PROCESSOR_IMAGE]=$(claude_image_tag "$version")
  fi
  env_values[LIFE_OS_AI_PROVIDER]=claude
  env_values[LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN]=$token
  env_values[LIFE_OS_ANTHROPIC_API_KEY]=$key
  env_values[LIFE_OS_CLAUDE_MODEL]=$model
  module_enable ai
  env_update
  if [[ $kind == plan ]]; then
    say "AI processing uses Claude Code with your Claude plan, model $model. To go back to Codex: ./setup.sh codex."
  else
    say "AI processing uses Claude Code with your Anthropic API key (billed per use by Anthropic), model $model. To go back to Codex: ./setup.sh codex."
  fi
  ((!rebuild)) \
    || say "This clone's processor image gets Claude Code now (LIFE_OS_AI_PROVIDERS=$providers,claude): build it first with docker compose build processor."
  apply_hint mcp processor
}

# The Claude models setup accepts: an alias, or a full model name.
valid_claude_model() {
  [[ $1 == sonnet || $1 == opus || $1 == haiku || $1 =~ ^claude-[a-z0-9.-]+$ ]]
}

# The Claude model .env names (default sonnet).
claude_model() {
  local model
  model=$(env_get LIFE_OS_CLAUDE_MODEL 2>/dev/null) || model=
  printf '%s\n' "${model:-sonnet}"
}

# How Claude Code signs in, as .env says: plan, api-key, both (which the
# processor refuses), or none.
claude_sign_in() {
  if is_set LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN && is_set LIFE_OS_ANTHROPIC_API_KEY; then
    printf 'both\n'
  elif is_set LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN; then
    printf 'plan\n'
  elif is_set LIFE_OS_ANTHROPIC_API_KEY; then
    printf 'api-key\n'
  else
    printf 'none\n'
  fi
}

# ---------- Claude Code on this server ----------

# Writes the files of the local Claude Code build (services/mcp/claude-code in
# the repository: its Dockerfile, install.sh, package.json, and
# package-lock.json, which pins the npm package's version and sha512) into the
# directory $1. tools/build-install-bundle writes them in here when it makes a
# release's setup.sh; a copy from the repository has none, and fails.
claude_build_files() {
  : __LIFE_OS_CLAUDE_CODE_FILES__
  return 1
}

# The Claude Code version this script's build pins, or nothing.
claude_code_pinned() {
  local dir
  dir=$(mktemp -d)
  if claude_build_files "$dir"; then
    sed -n 's/^ *"@anthropic-ai\/claude-code": *"\([^"]*\)".*/\1/p' "$dir/package.json"
  fi
  rm -rf "$dir"
}

# The local image with Claude Code of a Life OS version.
claude_image_tag() { printf 'lifeos-processor-claude:%s\n' "$1"; }

# The release's processor image of a version, as compose.yaml names it.
release_processor_image() {
  local registry=${LIFE_OS_IMAGE_REGISTRY:-}
  [[ -n $registry ]] || registry=$(env_get LIFE_OS_IMAGE_REGISTRY 2>/dev/null) || registry=
  printf '%s/life-os-processor:%s\n' "${registry:-ghcr.io/gamch1k}" "$1"
}

# What the local build starts FROM: the release image this server has, by its
# registry digest (exactly that image), else by name.
release_processor_base() {
  local image=$1 digest
  digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null \
    | grep -m 1 -F "${image%:*}@") || digest=
  printf '%s\n' "${digest:-$image}"
}

# Builds lifeos-processor-claude:VERSION: the release's processor image of
# VERSION, as this server has it (else downloaded), with Claude Code's native
# binary added, from Anthropic's npm package at the version and integrity this
# script pins. Needs the network for npm (and the registry, for a missing
# release image).
claude_image_build() {
  local version=$1 release base tag dir pinned
  release=$(release_processor_image "$version")
  tag=$(claude_image_tag "$version")
  dir=$(mktemp -d)
  if ! claude_build_files "$dir"; then
    rm -rf "$dir"
    die "this setup.sh has no Claude Code build: it is a copy from the repository. Use the setup.sh of a release ($docs/README.md)"
  fi
  pinned=$(sed -n 's/^ *"@anthropic-ai\/claude-code": *"\([^"]*\)".*/\1/p' "$dir/package.json")
  step "Adding Claude Code $pinned to the processor image ($version)"
  say "Downloading Claude Code from Anthropic's npm package; this takes a minute."
  if ! docker image inspect "$release" >/dev/null 2>&1; then
    docker pull "$release" >/dev/null || {
      rm -rf "$dir"
      die "could not download $release; nothing was changed"
    }
  fi
  base=$(release_processor_base "$release")
  if ! docker build --tag "$tag" --build-arg "LIFE_OS_PROCESSOR_BASE=$base" \
    --label "life-os.processor-base=$base" --label "life-os.version=$version" \
    --label "life-os.claude-code=$pinned" "$dir"; then
    rm -rf "$dir"
    die "adding Claude Code to the processor image failed (above); nothing was changed. Run ./setup.sh claude to try again."
  fi
  rm -rf "$dir"
  say "Built $tag: the $version processor with Claude Code $pinned."
}

# Whether the local image of VERSION is there, built on the release image
# this server has now, with the Claude Code this script pins.
claude_image_current() {
  local tag built pinned
  tag=$(claude_image_tag "$1")
  built=$(docker image inspect --format '{{index .Config.Labels "life-os.processor-base"}}' "$tag" 2>/dev/null) || return 1
  pinned=$(docker image inspect --format '{{index .Config.Labels "life-os.claude-code"}}' "$tag" 2>/dev/null) || return 1
  [[ -n $built && $built == "$(release_processor_base "$(release_processor_image "$1")")" && $pinned == "$(claude_code_pinned)" ]]
}

# Whether this install runs Claude Code from a local image: the release
# files, with LIFE_OS_AI_PROVIDER=claude.
claude_local() {
  ! is_checkout && [[ $(ai_provider) == claude ]]
}

# Before up: with Claude Code, the processor must run the local image of the
# version in .env. A missing one is built again; one of another version, or
# none, is refused, as the processor would run without Claude Code or on
# another version than the rest of Life OS. With Codex, a leftover image
# setting goes.
claude_image_check_up() {
  local version image tag
  # The processor runs only with AI processing on.
  module_is_on ai || return 0
  version=$(env_get LIFE_OS_VERSION 2>/dev/null) || version=$release_version
  image=$(env_get LIFE_OS_PROCESSOR_IMAGE 2>/dev/null) || image=
  tag=$(claude_image_tag "$version")
  if ! claude_local; then
    if [[ -n $image ]]; then
      env_values[LIFE_OS_PROCESSOR_IMAGE]=
      env_update
      say 'AI processing uses Codex, so the processor runs the release image again (LIFE_OS_PROCESSOR_IMAGE cleared in .env).'
    fi
    return 0
  fi
  [[ -n $image ]] \
    || die "AI processing is set to Claude Code, but Claude Code is not on this server yet: run ./setup.sh claude (or ./setup.sh codex). Nothing was started."
  [[ $image == "$tag" ]] \
    || die "LIFE_OS_PROCESSOR_IMAGE in .env is $image, but Life OS is $version: the processor would run another version. Run ./setup.sh claude to add Claude Code to $version (or ./setup.sh codex). Nothing was started."
  if ! docker image inspect "$tag" >/dev/null 2>&1; then
    warn "$tag is missing on this server; building it again."
    claude_image_build "$version"
  fi
}

# Removes the local Claude Code images the processor no longer runs: those of
# other versions, and all of them once AI processing uses Codex. An image a
# container still uses stays.
claude_images_prune() {
  local keep image removed=0
  keep=$(env_get LIFE_OS_PROCESSOR_IMAGE 2>/dev/null) || keep=
  while IFS= read -r image; do
    [[ -n $image && $image != "$keep" && $image == lifeos-processor-claude:* ]] || continue
    docker image rm "$image" >/dev/null 2>&1 && removed=1
  done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' lifeos-processor-claude 2>/dev/null || true)
  # Earlier builds of the same tag (an update of a moving tag such as preview).
  while IFS= read -r image; do
    [[ -n $image ]] || continue
    docker image rm "$image" >/dev/null 2>&1 && removed=1
  done < <(docker image ls --quiet --filter dangling=true --filter label=life-os.claude-code 2>/dev/null || true)
  ((!removed)) || say 'Removed the local Claude Code images the processor no longer runs.'
}

# The Claude Code sign-in and model, as status reports them (never a value).
claude_status() {
  case $(claude_sign_in) in
    plan) printf 'set up: your Claude plan, model %s' "$(claude_model)" ;;
    api-key) printf 'set up: Anthropic API key (billed per use), model %s' "$(claude_model)" ;;
    both) printf 'two sign-ins in .env; keep one: ./setup.sh claude' ;;
    *) printf 'not set up: ./setup.sh claude' ;;
  esac
}

# The local Claude Code image, as status reports it.
claude_image_status() {
  local version image tag pinned
  version=$(env_get LIFE_OS_VERSION 2>/dev/null) || version=$release_version
  image=$(env_get LIFE_OS_PROCESSOR_IMAGE 2>/dev/null) || image=
  tag=$(claude_image_tag "$version")
  if [[ -z $image ]]; then
    printf 'not on this server: ./setup.sh claude'
  elif [[ $image != "$tag" ]]; then
    printf '%s, not for %s: ./setup.sh claude' "$image" "$version"
  elif ! pinned=$(docker image inspect --format '{{index .Config.Labels "life-os.claude-code"}}' "$tag" 2>/dev/null); then
    printf '%s is missing: ./setup.sh up builds it again' "$tag"
  elif ! claude_image_current "$version"; then
    printf 'Claude Code %s, built on another %s image or Claude Code than this setup.sh has: ./setup.sh claude builds it again' "$pinned" "$version"
  else
    printf 'Claude Code %s in %s, matches %s' "$pinned" "$tag" "$version"
  fi
}

# The language codes whisper.cpp knows: services/voice/whisper/languages.txt
# in the repository, which the release does not ship (tools/test-setup checks
# that this copy is the same). Whisper itself refuses a code not in it.
whisper_languages='af am ar as az ba be bg bn bo br bs ca cs cy da de el en es et eu fa fi fo fr gl gu ha haw he hi hr ht hu hy id is it ja jw ka kk km kn ko la lb ln lo lt lv mg mi mk ml mn mr ms mt my ne nl nn no oc pa pl ps pt ro ru sa sd si sk sl sn so sq sr su sv sw ta te tg th tk tl tr tt uk ur uz vi yi yo yue zh'

# Whether a Whisper language is auto or one code whisper.cpp knows.
valid_whisper_language() {
  [[ $1 == auto ]] || [[ $1 =~ ^[a-z]+$ && " $whisper_languages " == *" $1 "* ]]
}

# Whether this server's processor has what Whisper needs: AVX2 on x86-64
# (the voice module's whisper.cpp is built for it; without it Whisper stops
# at every start with "Illegal instruction"), NEON (asimd) on arm64, which
# every 64-bit ARM processor has. yes, no, or unknown (another architecture,
# or nothing to read). LIFE_OS_SETUP_CPUINFO reads another file than
# /proc/cpuinfo (tools/test-setup).
cpu_avx2() {
  local cpuinfo=${LIFE_OS_SETUP_CPUINFO:-/proc/cpuinfo} flags
  if [[ -z ${LIFE_OS_SETUP_CPUINFO:-} && $(uname -m) != x86_64 && $(uname -m) != aarch64 ]]; then
    printf 'unknown\n'
  elif flags=$(grep -m 1 '^flags' "$cpuinfo" 2>/dev/null); then
    if [[ " ${flags#*:} " == *[[:space:]]avx2[[:space:]]* ]]; then
      printf 'yes\n'
    else
      printf 'no\n'
    fi
  elif grep -Eq '^Features[[:space:]]*:(.*[[:space:]])?asimd([[:space:]]|$)' "$cpuinfo" 2>/dev/null; then
    printf 'yes\n'
  else
    printf 'unknown\n'
  fi
}

no_avx2_message() {
  local model
  model=$(sed -n 's/^model name[[:space:]]*:[[:space:]]*//p' "${LIFE_OS_SETUP_CPUINFO:-/proc/cpuinfo}" 2>/dev/null | head -n 1)
  printf "this server's processor (%s) has no AVX2, which Whisper needs to transcribe voice notes: it would stop at every start, and voice notes would wait forever. Text and photo captures work without it (%s/voice.md)." \
    "${model:-model unknown}" "$docs"
}

# Before voice notes go on: refuses a processor without AVX2; warns when it
# cannot tell.
require_voice_cpu() {
  case $(cpu_avx2) in
    yes) ;;
    no) die "$(no_avx2_message) Voice notes stay off; nothing was changed." ;;
    *) warn "cannot tell whether this server's processor has AVX2, which Whisper needs. If voice notes are never transcribed and docker compose logs whisper says 'Illegal instruction', turn them off again: ./setup.sh modules off voice" ;;
  esac
}

# Whether a first setup or an update leaves voice notes off for want of
# AVX2; says so once.
voice_skip_warned=0
skip_voice() {
  [[ $(cpu_avx2) == no ]] || return 1
  ((voice_skip_warned)) || warn "$(no_avx2_message) Voice notes stay off."
  voice_skip_warned=1
}

setup_whisper() {
  local model memory current language
  intro 'Voice: the Whisper model' voice.md
  require_env
  require_voice_cpu
  current=$(whisper_model)
  cat <<'EOF'
Voice notes are transcribed on this server by whisper.cpp. Bigger models are
more accurate, slower, and need more memory. All of them understand many
languages. Download size, and memory while transcribing (whisper.cpp's figures):
  tiny            75 MB    about 0.3 GB
  base           142 MB    about 0.4 GB
  small          466 MB    about 0.9 GB   (default)
  medium         1.5 GB    about 2.1 GB
  large-v3-turbo 1.6 GB    more than medium
EOF
  ask model 'Model' "${LIFE_OS_SETUP_WHISPER_MODEL:-$current}"
  case $model in
    tiny | base | small) memory=2g ;;
    medium | large-v3-turbo) memory=3g ;;
    *) usage_error "unknown Whisper model '$model': choose tiny, base, small, medium, or large-v3-turbo" ;;
  esac
  if ((!assume_yes)); then
    cat <<EOF

Whisper guesses the language of each voice note (auto), and short notes are
sometimes guessed wrong. If you speak one language only, name it: that is more
accurate, and a bit faster. Codes such as en, de, ru, uk, fr, es, it, or pl
(every one: $docs/voice.md#language).
EOF
  fi
  ask language 'Language (auto, or a code)' "${LIFE_OS_WHISPER_LANGUAGE:-$(whisper_language)}"
  language=${language,,}
  valid_whisper_language "$language" \
    || usage_error "unknown Whisper language '$language': use auto or one of whisper.cpp's codes, such as de, ru, or en (every one: $docs/voice.md#language)"
  env_values[LIFE_OS_WHISPER_MODEL_PATH]=/models/ggml-$model.bin
  env_values[LIFE_OS_WHISPER_MODEL_URL]=https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-$model.bin
  env_values[LIFE_OS_WHISPER_MEMORY]=$memory
  env_values[LIFE_OS_WHISPER_LANGUAGE]=$language
  module_enable voice
  env_update
  say "Voice notes are on. Whisper uses the $model model (memory cap $memory); it downloads it at its next start."
  if [[ $language == auto ]]; then
    say 'Language: auto (guessed for each voice note).'
  else
    say "Language: $language (every voice note is transcribed as $language)."
  fi
  apply_hint voice-migrate whisper voice voice-worker
}

setup_cloudflare() {
  local url host token result code location
  intro 'Cloudflare Tunnel and Access' access.md#cloudflare-tunnel-and-access
  require_env
  if is_set LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN && module_is_on cloudflare; then
    change_existing 'The Cloudflare Tunnel' || return 0
  fi
  cat <<'EOF'
Before this step, in Cloudflare Zero Trust (the guide shows each click):
  1. Access: a self-hosted application for your Life OS hostname, with an
     Allow policy for your own email address.
  2. Networks > Tunnels: a tunnel, and a published application route from
     that hostname to HTTP gateway:80, with Enforce Access JSON Web Token
     (JWT) validation turned on for your Access application (required: the
     gateway only sees that Access's token is there; the connector checks
     it). ./setup.sh status checks it once the tunnel runs.
Access must protect the hostname before the tunnel runs: it is the outer gate,
and Life OS's own login comes on top.
EOF
  url=$(env_get LIFE_OS_PUBLIC_URL 2>/dev/null || true)
  [[ $url == https://* ]] || url=
  [[ -z ${LIFE_OS_PUBLIC_URL:-} || ${LIFE_OS_PUBLIC_URL:-} != https://* ]] || url=$LIFE_OS_PUBLIC_URL
  ask url 'Life OS address on Cloudflare (https://...)' "$url"
  if ! url=$(normalize_url "$url") || [[ $url != https://* ]]; then
    usage_error 'the address must be https://<hostname>, such as https://lifeos.example.com'
  fi
  host=$(url_hostname "$url")
  [[ -n $host ]] || usage_error 'the Cloudflare address needs a hostname, not an IP address'
  if ((assume_yes)); then
    token=${LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN:-}
  else
    ask_secret token 'Tunnel token (Networks > Tunnels > your tunnel > install command: the long value after --token; input is hidden)'
  fi
  token=${token#*--token }
  token=${token//[[:space:]]/}
  [[ $token =~ ^[A-Za-z0-9+/=_-]{40,}$ ]] || usage_error 'that does not look like a tunnel token (a long base64 value starting with eyJ)'

  if ((skip_access_check)); then
    warn 'not checking that Cloudflare Access protects the hostname (--skip-access-check)'
  else
    command -v curl >/dev/null 2>&1 || die 'curl is needed to check that Cloudflare Access protects the hostname'
    result=$(curl -sS -o /dev/null -m 20 -w '%{http_code} %{redirect_url}' "https://$host/" 2>/dev/null || true)
    code=${result%% *}
    location=${result#* }
    if [[ $code != 302 || $location != https://*.cloudflareaccess.com/* ]]; then
      env_values[LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN]=$token
      env_update
      die "https://$host/ is not protected by Cloudflare Access yet (an anonymous request must be redirected to <team>.cloudflareaccess.com; got '${code:-no answer}'). The token is saved, but the tunnel stays off. Set up Access as the guide says, then run ./setup.sh cloudflare again."
    fi
    say "Cloudflare Access protects https://$host/."
  fi
  env_values[LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN]=$token
  env_values[LIFE_OS_PUBLIC_URL]=$url
  env_values[LIFE_OS_PUBLIC_HOSTNAME]=$host
  module_enable cloudflare
  env_update
  say "The tunnel starts with Life OS; it serves https://$host."
  apply_hint cloudflared gateway notifications
}

setup_google() {
  local id secret redirect
  intro 'Google Calendar' google-calendar.md
  require_env
  if is_set LIFE_OS_GOOGLE_CLIENT_ID; then
    change_existing 'Google Calendar' || return 0
  fi
  redirect=$(env_get LIFE_OS_GOOGLE_REDIRECT_URI 2>/dev/null) || redirect=$(env_get LIFE_OS_PUBLIC_URL)/calendar/google/callback
  cat <<EOF
You need an OAuth client of type "Web application" from your own Google Cloud
project, with the Google Calendar API on and the consent screen in production.
Its authorized redirect URI must be exactly:
  $redirect
EOF
  if [[ $redirect != https://* && $redirect != http://127.0.0.1[:/]* && $redirect != http://localhost[:/]* ]]; then
    warn 'Google accepts a plain http redirect URI only on 127.0.0.1 or localhost. The guide shows how to connect through an SSH tunnel instead.'
  fi
  if ((assume_yes)); then
    id=${LIFE_OS_GOOGLE_CLIENT_ID:-}
    secret=${LIFE_OS_GOOGLE_CLIENT_SECRET:-}
  else
    ask id 'Client ID'
    ask_secret secret 'Client secret (input is hidden)'
  fi
  [[ $id =~ ^[A-Za-z0-9._-]+\.apps\.googleusercontent\.com$ ]] || usage_error 'the client ID ends in .apps.googleusercontent.com'
  [[ -n $secret && $secret =~ ^[A-Za-z0-9_-]+$ ]] || usage_error 'the client secret is missing or has unexpected characters'
  env_values[LIFE_OS_GOOGLE_CLIENT_ID]=$id
  env_values[LIFE_OS_GOOGLE_CLIENT_SECRET]=$secret
  is_set LIFE_OS_GOOGLE_TOKEN_KEY || env_values[LIFE_OS_GOOGLE_TOKEN_KEY]=$(random_base64 32)
  module_enable google-calendar
  env_update
  say 'Google Calendar is set up, and its module is on. Connect your account in Life OS: Calendar > Google Calendar > Connect Google.'
  apply_hint google-calendar-migrate google-calendar
}

setup_banking() {
  local id key redirect
  intro 'Bank sync (Enable Banking)' bank-sync.md
  require_env
  if is_set LIFE_OS_ENABLE_BANKING_APP_ID; then
    change_existing 'Bank sync' || return 0
  fi
  redirect=$(env_get LIFE_OS_BANKING_REDIRECT_URI 2>/dev/null) || redirect=$(env_get LIFE_OS_PUBLIC_URL)/finance/bank/callback
  cat <<EOF
You need an Enable Banking application in production, with account
information only, and its private key file (.pem) on this server. Its
redirect URL must be exactly:
  $redirect
EOF
  if ((assume_yes)); then
    id=${LIFE_OS_ENABLE_BANKING_APP_ID:-}
    key=${LIFE_OS_ENABLE_BANKING_KEY_FILE:-}
  else
    ask id 'Application ID'
    ask key 'Path to its private key file (.pem)'
  fi
  [[ $id =~ ^[A-Za-z0-9-]{8,}$ ]] || usage_error 'the application ID is missing or has unexpected characters'
  [[ -n $key ]] || usage_error 'the private key file is missing'
  key=$(realpath -- "$key" 2>/dev/null) || usage_error 'the private key file does not exist'
  [[ -f $key && -r $key ]] || usage_error "cannot read the private key file $key"
  grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$key" || usage_error "$key is not a PEM private key"
  [[ $(stat -c %u "$key") == "$(id -u)" ]] \
    || warn "$key is not yours: the bank service runs as $(id -un) and must be able to read it"
  [[ $(stat -c %a "$key") =~ ^[0-7]00$ ]] \
    || warn "others can read $key: make it private with chmod 600 '$key'"
  env_values[LIFE_OS_ENABLE_BANKING_APP_ID]=$id
  env_values[LIFE_OS_ENABLE_BANKING_KEY_FILE]=$key
  env_values[LIFE_OS_BANKING_RUNTIME_UID]=$(id -u)
  is_set LIFE_OS_BANKING_TOKEN_KEY || env_values[LIFE_OS_BANKING_TOKEN_KEY]=$(random_base64 32)
  module_enable banking
  env_update
  say 'Bank sync is set up, and its module is on. Connect your bank in Life OS: Finance > Bank connection.'
  apply_hint banking-migrate banking
}

# The ntfy image compose.yaml runs.
ntfy_image() {
  docker compose --profile ntfy config --images 2>/dev/null | grep -m 1 -E '(^|/)ntfy[:@]' || true
}

# The bcrypt hash of the password on stdin (ntfy's own tool, offline).
ntfy_hash() {
  local image=$1 password=$2 hash
  # shellcheck disable=SC2016 # the $ signs are bcrypt's, not variables
  hash=$(printf '%s\n%s\n' "$password" "$password" | docker run --rm -i --network none "$image" user hash 2>/dev/null \
    | grep -o -m 1 -E '\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}') || true
  [[ -n $hash ]] || die "ntfy's image ($image) did not hash the password"
  printf '%s\n' "$hash"
}

setup_ntfy() {
  local url host password again image
  intro 'Push notifications with ntfy' notifications.md#ntfy
  require_env
  # The password's hash comes from a container of compose.yaml's ntfy image.
  check_release_files ntfy
  module_is_on cloudflare \
    || die 'ntfy is reached only through the Cloudflare Tunnel: run ./setup.sh cloudflare first'
  if is_set LIFE_OS_NTFY_PHONE_PASSWORD_HASH && module_is_on ntfy; then
    change_existing 'ntfy' || return 0
  fi
  cat <<'EOF'
ntfy gets a hostname of its own in the same tunnel, WITHOUT Cloudflare Access
(the ntfy app cannot log in through it): a published application route from
that hostname to HTTP ntfy:80. ntfy itself refuses everyone but two accounts:
Life OS, which may only post, and your phone, which may only read.
EOF
  url=$(env_get LIFE_OS_NTFY_PUBLIC_URL 2>/dev/null || true)
  [[ -z ${LIFE_OS_NTFY_PUBLIC_URL:-} ]] || url=$LIFE_OS_NTFY_PUBLIC_URL
  ask url 'ntfy address (https://...)' "$url"
  if ! url=$(normalize_url "$url") || [[ $url != https://* ]]; then
    usage_error 'the ntfy address must be https://<hostname>, such as https://ntfy.example.com'
  fi
  host=$(url_hostname "$url")
  [[ -n $host && $host != "$(env_get LIFE_OS_PUBLIC_HOSTNAME 2>/dev/null || true)" ]] \
    || usage_error "ntfy needs a hostname of its own, not Life OS's"
  if ((assume_yes)); then
    password=${LIFE_OS_SETUP_NTFY_PHONE_PASSWORD:-}
    [[ -n $password ]] || usage_error 'set LIFE_OS_SETUP_NTFY_PHONE_PASSWORD to the password the ntfy app will use'
  else
    say 'Choose the password the ntfy app on your phone will use (user lifeos-phone);'
    say 'keep it in your password manager. Only its hash is stored.'
    ask_secret password 'Phone password (input is hidden)'
    ask_secret again 'The same password again'
    [[ $password == "$again" ]] || die 'the two passwords differ; nothing was changed'
  fi
  ((${#password} >= 12)) || usage_error 'use a phone password of at least 12 characters'
  check_docker
  image=$(ntfy_image)
  [[ -n $image ]] || die 'compose.yaml has no ntfy service'
  say "Hashing with $image..."
  env_values[LIFE_OS_NTFY_PHONE_PASSWORD_HASH]=$(ntfy_hash "$image" "$password")
  is_set LIFE_OS_NTFY_PUBLISHER_PASSWORD_HASH \
    || env_values[LIFE_OS_NTFY_PUBLISHER_PASSWORD_HASH]=$(ntfy_hash "$image" "$(random_hex 24)")
  is_set LIFE_OS_NTFY_PUBLISHER_TOKEN \
    || env_values[LIFE_OS_NTFY_PUBLISHER_TOKEN]=tk_$(random_hex 15 | cut -c 1-29)
  env_values[LIFE_OS_NTFY_PUBLIC_URL]=$url
  module_enable ntfy
  list_add LIFE_OS_NOTIFICATIONS_CHANNELS ntfy
  env_update
  say "ntfy is set up. In the ntfy app: add the user lifeos-phone for $url, then subscribe to the topic $(env_get LIFE_OS_NTFY_TOPIC 2>/dev/null || printf lifeos) on that server."
  apply_hint ntfy notifications cloudflared
}

# A new VAPID key pair as two lines, public then private: an uncompressed
# P-256 point and its 32-byte scalar, base64url without padding.
vapid_keys() {
  local dir der
  command -v openssl >/dev/null 2>&1 || die 'openssl is needed to make the web push keys'
  dir=$(mktemp -d)
  der=$dir/key.der
  openssl ecparam -name prime256v1 -genkey -noout -outform DER -out "$der" 2>/dev/null \
    || {
      rm -rf "$dir"
      die 'openssl could not make a P-256 key'
    }
  # SEC1 DER of a P-256 key: the scalar at byte 8, the point at byte 57.
  if [[ $(head -c 7 "$der" | od -An -v -tx1 | tr -d ' \n') != 30770201010420 ]] \
    || [[ $(tail -c +40 "$der" | head -c 17 | od -An -v -tx1 | tr -d ' \n') != a00a06082a8648ce3d030107a144034200 ]]; then
    rm -rf "$dir"
    die 'openssl wrote a key in an unexpected layout'
  fi
  tail -c +57 "$der" | head -c 65 | base64 | tr -d '\n=' | tr '+/' '-_'
  printf '\n'
  tail -c +8 "$der" | head -c 32 | base64 | tr -d '\n=' | tr '+/' '-_'
  printf '\n'
  rm -rf "$dir"
}

setup_webpush() {
  local url subject keys
  intro 'Push notifications to the phone app' notifications.md#the-life-os-phone-app
  require_env
  if is_set LIFE_OS_WEBPUSH_VAPID_PRIVATE_KEY && list_has LIFE_OS_NOTIFICATIONS_CHANNELS webpush; then
    change_existing 'Push to the phone app' || return 0
  fi
  cat <<'EOF'
The Life OS phone app shows Life OS's notifications as pushes. They travel,
end-to-end encrypted, through the phone's push service (Google's FCM).
EOF
  url=$(env_get LIFE_OS_PUBLIC_URL)
  subject=$(env_get LIFE_OS_WEBPUSH_SUBJECT 2>/dev/null || true)
  [[ -z ${LIFE_OS_WEBPUSH_SUBJECT:-} ]] || subject=$LIFE_OS_WEBPUSH_SUBJECT
  if [[ $url != https://* && -z $subject ]]; then
    say 'Push services want a way to reach the sender: an email address, since Life OS has no https address.'
    ask subject 'Your email address'
    [[ -z $subject || $subject == mailto:* ]] || subject=mailto:$subject
  fi
  if [[ -n $subject ]]; then
    [[ $subject =~ ^mailto:[^@[:space:]]+@[^@[:space:]]+$ || $subject =~ ^https://[^[:space:]]+$ ]] \
      || usage_error "the contact must be an email address or an https URL, not '$subject'"
    env_values[LIFE_OS_WEBPUSH_SUBJECT]=$subject
  elif [[ $url != https://* ]]; then
    usage_error 'without an https address, set LIFE_OS_WEBPUSH_SUBJECT to mailto:<your address>'
  fi
  if ! is_set LIFE_OS_WEBPUSH_VAPID_PRIVATE_KEY; then
    keys=$(vapid_keys)
    env_values[LIFE_OS_WEBPUSH_VAPID_PUBLIC_KEY]=${keys%%$'\n'*}
    env_values[LIFE_OS_WEBPUSH_VAPID_PRIVATE_KEY]=${keys#*$'\n'}
  fi
  list_add LIFE_OS_NOTIFICATIONS_CHANNELS webpush
  env_update
  say 'Push to the phone app is set up. Turn on notifications in the app (Settings).'
  apply_hint notifications
}

# The calendar-feeds integration's API, called from inside the Dashboard's
# container, on Life OS's private network: the gateway's routes need a
# sign-in (legacy access is off on a new install), and whoever runs this
# script on the server is the owner anyway (as for setup-code). Arguments:
# the method, the path under /v1/feeds, and "list" to print the feeds one a
# line (id, name, last success, error) instead of the body. The JSON body
# comes on stdin, never as an argument: a feed's address can hold a token,
# and arguments show in ps and docker inspect. Prints "@@status <code>"
# (000 when calendar-feeds does not answer), then the body. Control
# characters in what calendar-feeds answers (a feed's name, or the error a
# feed's server caused) become spaces, so they never reach the terminal.
# Writes are attributed to dev:setup.
# shellcheck disable=SC2016 # JavaScript, run by node
feeds_script='const [method, path, format] = process.argv.slice(1);
const clean = (value) => String(value ?? "").replace(/[\u0000-\u001f\u007f-\u009f]/g, " ");
const body = require("fs").readFileSync(0, "utf8").trim();
fetch(`http://calendar-feeds:8080/v1/feeds${path}`, {
  method,
  headers: { "content-type": "application/json", "x-life-os-actor": "dev:setup" },
  body: body || undefined,
  signal: AbortSignal.timeout(60000),
}).then(async (response) => {
  let text = await response.text();
  if (format === "list" && response.ok) {
    text = JSON.parse(text).items.map((feed) => [feed.id, feed.name, feed.refresh?.lastSuccessAt ?? "never", feed.refresh?.lastError ?? ""].map(clean).join("\t")).join("\n");
  } else {
    text = text.split("\n").map(clean).join("\n");
  }
  console.log(`@@status ${response.status}`);
  if (text) console.log(text);
}, (error) => {
  console.log("@@status 000");
  console.log(clean(error.message));
});'

# feeds_call METHOD PATH [BODY] [list]: sets feeds_status and feeds_body.
# Only the script's own "@@status" line counts: Compose's warnings go to
# stderr, which is kept apart and shown only when no status came, so a
# write that went through is never taken for one that did not.
feeds_call() {
  local out err
  err=$(mktemp)
  out=$(docker compose exec -T dashboard node -e "$feeds_script" "$1" "$2" "${4:-}" <<<"${3:-}" 2>"$err") || true
  feeds_status=$(sed -n 's/^@@status \([0-9]\{3\}\)$/\1/p' <<<"$out" | head -n 1)
  if [[ -n $feeds_status ]]; then
    feeds_body=$(awk 'seen { print } /^@@status [0-9][0-9][0-9]$/ { seen = 1 }' <<<"$out")
  else
    feeds_status=000
    feeds_body=$(tr -d '\000-\010\013-\037\177' <"$err")
  fi
  rm -f "$err"
}

# feed [add | list | remove ID]: calendar feeds (ICS), from the server.
setup_feed() {
  local action=${1:-add} name url feeds_status feeds_body
  require_dashboard
  case $action in
    add) ;;
    list)
      feeds_call GET '' '' list
      [[ $feeds_status == 200 ]] || die "calendar feeds did not answer (HTTP $feeds_status): $feeds_body"
      if [[ -z $feeds_body ]]; then
        say 'No calendar feeds yet: ./setup.sh feed adds one.'
      else
        printf '%s\n' "$feeds_body" | awk -F '\t' 'BEGIN { printf "%-36s  %-24s  %-24s  %s\n", "ID", "NAME", "LAST REFRESH", "ERROR" } { printf "%-36s  %-24s  %-24s  %s\n", $1, $2, $3, $4 }'
      fi
      return 0
      ;;
    remove)
      [[ ${2:-} =~ ^[0-9a-fA-F-]{36}$ ]] || usage_error 'name the feed to remove by its id: ./setup.sh feed list shows them'
      feeds_call DELETE "/$2"
      case $feeds_status in
        204) say "Removed the feed $2 and its events." ;;
        404) die "there is no feed $2: ./setup.sh feed list shows them" ;;
        *) die "calendar feeds refused (HTTP $feeds_status): $feeds_body" ;;
      esac
      return 0
      ;;
    *) usage_error "unknown feed command '$action': use ./setup.sh feed, feed list, or feed remove <id>" ;;
  esac
  intro 'Calendar feeds (ICS)' calendar-feeds.md
  if ((assume_yes)); then
    name=${LIFE_OS_SETUP_FEED_NAME:-}
    url=${LIFE_OS_SETUP_FEED_URL:-}
  else
    say 'A feed is an https:// or webcal:// address of an .ics calendar (holidays, sports, school, waste pickup...).'
    ask name 'Name in Life OS'
    ask url 'Feed address'
  fi
  [[ -n $name && ${#name} -le 100 && ! $name =~ [\"\\[:cntrl:]] ]] || usage_error 'the name is missing, too long, or has quotes or backslashes'
  [[ $url =~ ^(https|webcal)://[^[:space:]\"\\]+$ ]] || usage_error 'the feed address must start with https:// or webcal://'
  feeds_call POST '' "$(printf '{"name":"%s","url":"%s"}' "$name" "$url")"
  if [[ $feeds_status == 201 ]]; then
    say "Subscribed to \"$name\". Life OS downloads it now and every night; see Calendar."
  elif [[ $feeds_status == 000 ]]; then
    die "calendar feeds do not answer; is Life OS running? (./setup.sh status): $feeds_body"
  else
    say "Life OS refused the feed (HTTP $feeds_status):"
    printf '%s\n' "$feeds_body" >&2
    exit 1
  fi
}

# ---------- Email ----------

# The notifications service's email API (docs/install/email.md), called from
# inside the Dashboard's container, on Life OS's private network, as
# feeds_call does. The action is the one argument: ready (waits up to a
# minute for the service to answer, after a restart), status (the state and
# its times, one field a line: state, last sent, failing since, the last
# error, the settings' problem; times in UTC), or test (the JSON body
# {"to": …} on stdin, never as an argument). Prints "@@status <code>" (000
# when notifications does not answer), then the answer: for an error, its
# message and code. Control characters become spaces. It never sees the
# SMTP password, which only the notifications service reads from .env.
# shellcheck disable=SC2016 # JavaScript, run by node
email_script='const [action] = process.argv.slice(1);
const clean = (value) => String(value ?? "").replace(/[\u0000-\u001f\u007f-\u009f]/g, " ");
const base = "http://notifications:8080";
const time = (value) => (value ? new Date(value).toISOString().slice(0, 16).replace("T", " ") + " UTC" : "");
const down = (error) => {
  console.log("@@status 000");
  console.log(clean(error.message));
};
const call = (method, path, body) => fetch(base + path, {
  method,
  headers: { "content-type": "application/json", "x-life-os-actor": "dev:setup" },
  body: body || undefined,
  signal: AbortSignal.timeout(60000),
});
const answer = async (response) => {
  const text = await response.text();
  console.log(`@@status ${response.status}`);
  if (response.ok && action === "status") {
    const s = JSON.parse(text);
    console.log([s.state, time(s.lastSuccessAt), time(s.failingSince), s.lastError, s.problem].map(clean).join("\n"));
    return;
  }
  if (response.ok) return;
  let line = text;
  try {
    const error = JSON.parse(text).error;
    if (error) line = `${error.message} (${error.code})`;
  } catch {}
  console.log(clean(line));
};
if (action === "ready") {
  const deadline = Date.now() + 60000;
  const poll = () => fetch(`${base}/ready`, { signal: AbortSignal.timeout(4000) }).then((r) => r.ok, () => false).then((ok) => {
    if (ok) return console.log("@@status 200");
    if (Date.now() > deadline) return console.log("@@status 000");
    return new Promise((resolve) => setTimeout(resolve, 2000)).then(poll);
  });
  poll();
} else if (action === "status") {
  call("GET", "/v1/email/status").then(answer, down);
} else if (action === "test") {
  call("POST", "/v1/email/test", require("fs").readFileSync(0, "utf8").trim()).then(answer, down);
}'

email_status=
email_body=

# email_call ACTION [BODY]: sets email_status and email_body, as feeds_call
# does: only the script's own "@@status" line counts; Compose's warnings on
# stderr show only when no status came.
email_call() {
  local out err
  err=$(mktemp)
  out=$(docker compose exec -T dashboard node -e "$email_script" "$1" <<<"${2:-}" 2>"$err") || true
  email_status=$(sed -n 's/^@@status \([0-9]\{3\}\)$/\1/p' <<<"$out" | head -n 1)
  if [[ -n $email_status ]]; then
    email_body=$(awk 'seen { print } /^@@status [0-9][0-9][0-9]$/ { seen = 1 }' <<<"$out")
  else
    email_status=000
    email_body=$(tr -d '\000-\010\013-\037\177' <"$err")
  fi
  rm -f "$err"
}

# The settings ./setup.sh email writes; email off empties them.
email_keys=(LIFE_OS_SMTP_HOST LIFE_OS_SMTP_PORT LIFE_OS_SMTP_TLS LIFE_OS_SMTP_USERNAME
  LIFE_OS_SMTP_SECRET LIFE_OS_SMTP_FROM LIFE_OS_SMTP_FROM_NAME)

# An address one email goes to or comes from: name@domain, without spaces,
# quotes, or backslashes (it goes into JSON and .env as it is).
valid_email() {
  [[ ${#1} -le 254 && $1 =~ ^[^@[:space:][:cntrl:]\"\'\\]+@[^@[:space:][:cntrl:]\"\'\\]+\.[^@[:space:][:cntrl:]\"\'\\]+$ ]]
}

# The port an SMTP server usually listens on for a TLS mode.
email_default_port() {
  case $1 in
    tls) printf '465\n' ;;
    none) printf '25\n' ;;
    *) printf '587\n' ;;
  esac
}

# Recreates the notifications service alone (--no-deps), so it reads the new
# settings, and waits until it answers. Returns 1, with what to do instead,
# when Life OS is not running here.
email_restart() {
  if ! command -v docker >/dev/null 2>&1 || ! dashboard_running; then
    if is_checkout; then
      say 'Apply it with: docker compose up -d --no-build --no-deps notifications'
    else
      say 'Life OS is not running: start it with ./setup.sh up.'
    fi
    return 1
  fi
  step 'Restarting the notifications service'
  if is_checkout; then
    docker compose up -d --no-build --no-deps notifications || die 'restarting the notifications service failed (above)'
  else
    docker compose up -d --no-deps notifications || die 'restarting the notifications service failed (above)'
  fi
  email_call ready
  [[ $email_status == 200 ]] \
    || die 'the notifications service did not answer within a minute: see docker compose logs notifications'
}

# Sends the test email to $1 and says how it went; exits 1 when it did not
# go out.
email_send_test() {
  local to=$1
  valid_email "$to" || usage_error "'$to' is not an email address such as you@example.com"
  email_call test "{\"to\":\"$to\"}"
  case $email_status in
    204)
      say "Test email sent to $to: check its inbox (and spam folder)."
      ;;
    000) die "the notifications service does not answer; is Life OS running? (./setup.sh status): $email_body" ;;
    409) die 'the notifications service runs without the email settings: run ./setup.sh email again, which restarts it with them' ;;
    *)
      printf 'setup: the test email did not go out: %s\n' "${email_body:-HTTP $email_status}" >&2
      printf 'The settings stay in .env. Change them with ./setup.sh email (%s).\n' "$docs/email.md" >&2
      exit 1
      ;;
  esac
}

# email [test [ADDRESS] | off]: sending email through your SMTP provider.
setup_email() {
  local action=${1:-}
  case $action in
    '') ;;
    test)
      email_test "${2:-}"
      return
      ;;
    off)
      email_off
      return
      ;;
    *) usage_error "unknown email command '$action': use ./setup.sh email, email test [ADDRESS], or email off" ;;
  esac
  local host tls port user secret from from_name to current_port current_tls
  intro 'Email' email.md
  require_env
  host=$(env_get LIFE_OS_SMTP_HOST 2>/dev/null || true)
  if [[ -n $host && -z $smtp_host_flag$smtp_port_flag$smtp_tls_flag$smtp_from_flag$smtp_from_name_flag && $smtp_user_given == 0 ]]; then
    change_existing 'Email' || {
      say 'Nothing was changed. ./setup.sh email test you@example.com sends a test email.'
      return 0
    }
  fi
  cat <<'EOF'
Life OS sends its account emails (verifying your address, password reset
links, sign-in codes, security alerts) through your SMTP provider: Resend,
Postmark, Brevo, Mailgun, Amazon SES, Fastmail, Gmail with an app password,
or your own mail server. The password stays in .env.
EOF
  ask host 'SMTP server (host name)' "${smtp_host_flag:-$host}"
  [[ -n $host ]] || usage_error 'the SMTP server is missing (./setup.sh email off turns email off)'
  [[ ${#host} -le 253 && $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
    || usage_error "'$host' is not a host name such as smtp.example.com"
  current_tls=$(env_get LIFE_OS_SMTP_TLS 2>/dev/null || true)
  current_tls=${current_tls:-starttls}
  ask tls 'TLS: starttls (port 587), tls (port 465), or none (a relay on your own network)' "${smtp_tls_flag:-$current_tls}"
  tls=${tls,,}
  case $tls in
    tls | starttls | none) ;;
    *) usage_error "the TLS mode is tls, starttls, or none, not '$tls'" ;;
  esac
  # The current port while the mode stays, else the mode's usual one.
  current_port=$(env_get LIFE_OS_SMTP_PORT 2>/dev/null || true)
  [[ $tls == "$current_tls" && -n $current_port ]] || current_port=$(email_default_port "$tls")
  ask port 'Port' "${smtp_port_flag:-$current_port}"
  if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || ((port > 65535)); then
    usage_error "the port must be a number from 1 to 65535, not '$port'"
  fi
  if [[ $tls == none ]]; then
    # Without TLS a password would cross the network in the clear: a relay
    # on your own network takes mail without one.
    if [[ -n $smtp_user_flag || -n ${LIFE_OS_SETUP_SMTP_SECRET:-} ]]; then
      usage_error 'with --smtp-tls none Life OS sends no password: use starttls or tls, or leave the user empty for a relay that needs none'
    fi
    user='' secret=''
  else
    user=$(env_get LIFE_OS_SMTP_USERNAME 2>/dev/null || true)
    ((!smtp_user_given)) || user=$smtp_user_flag
    ((smtp_user_given)) || ask user 'User name (empty if the server needs none)' "$user"
    [[ ! $user =~ [[:space:][:cntrl:]\"\'\\] && ${#user} -le 254 ]] || usage_error 'the user name has spaces, quotes, or backslashes'
    secret=''
    if [[ -n $user ]]; then
      secret=${LIFE_OS_SETUP_SMTP_SECRET:-}
      if [[ -z $secret ]] && ((!assume_yes)); then
        ask_secret secret 'Password or API key (input is hidden; empty keeps the current one)'
      fi
      [[ -n $secret ]] || secret=$(env_get LIFE_OS_SMTP_SECRET 2>/dev/null || true)
      [[ -n $secret ]] || usage_error 'a user needs its password or API key: type it, or set LIFE_OS_SETUP_SMTP_SECRET with --yes'
      [[ ! $secret =~ [[:cntrl:]\'] ]] || usage_error 'the password has a quote or a control character, which .env cannot hold'
    fi
  fi
  from=$(env_get LIFE_OS_SMTP_FROM 2>/dev/null || true)
  ask from 'From address (one your provider lets you send from)' "${smtp_from_flag:-$from}"
  valid_email "$from" || usage_error "the From address must be an address such as lifeos@example.com, not '$from'"
  from_name=$(env_get LIFE_OS_SMTP_FROM_NAME 2>/dev/null || true)
  ask from_name 'From name' "${smtp_from_name_flag:-${from_name:-Life OS}}"
  [[ ${#from_name} -le 64 && ! $from_name =~ [[:cntrl:]\"\'\\\<\>] ]] \
    || usage_error 'the From name has quotes, backslashes, angle brackets, or more than 64 characters'
  env_values[LIFE_OS_SMTP_HOST]=$host
  env_values[LIFE_OS_SMTP_PORT]=$port
  env_values[LIFE_OS_SMTP_TLS]=$tls
  env_values[LIFE_OS_SMTP_USERNAME]=$user
  env_values[LIFE_OS_SMTP_SECRET]=$secret
  env_values[LIFE_OS_SMTP_FROM]=$from
  env_values[LIFE_OS_SMTP_FROM_NAME]=$from_name
  env_update
  say "Email settings written to .env: $host, port $port, $tls, from $from."
  if ! email_restart; then
    say 'Then send a test email: ./setup.sh email test you@example.com'
    return 0
  fi
  to=$test_to_flag
  if [[ -z $to ]]; then
    if ((assume_yes)); then
      say 'Send a test email with: ./setup.sh email test you@example.com'
      return 0
    fi
    ask to 'Send a test email to (your address)'
  fi
  email_send_test "$to"
}

# email test [ADDRESS]: a test email with the settings the notifications
# service runs with.
email_test() {
  local to=${1:-$test_to_flag}
  require_env
  [[ -n $(env_get LIFE_OS_SMTP_HOST 2>/dev/null || true) ]] || die 'email is not set up: run ./setup.sh email first'
  require_dashboard
  if [[ -z $to ]]; then
    ((!assume_yes)) || usage_error 'email test needs the address to send to: ./setup.sh email test you@example.com'
    ask to 'Send a test email to (your address)'
  fi
  email_send_test "$to"
}

# email off: every SMTP setting empty, and the notifications service told.
email_off() {
  local key
  require_env
  for key in "${email_keys[@]}"; do
    env_values[$key]=
  done
  env_update
  say 'Email is off: the SMTP settings in .env are empty, and Life OS offers no email option.'
  say 'Accounts whose only second factor is a sign-in code by email sign in with a recovery code, or the owner with ./setup.sh recover-owner --reset-2fa.'
  email_restart || true
}

# The Email line of ./setup.sh status: never the user or password.
email_status_text() {
  local -a fields=()
  if [[ -z $(env_get LIFE_OS_SMTP_HOST 2>/dev/null || true) ]]; then
    printf 'not set up'
    return
  fi
  if ! command -v docker >/dev/null 2>&1 || ! dashboard_running; then
    printf 'set up (Life OS is not running)'
    return
  fi
  email_call status
  if [[ $email_status != 200 ]]; then
    printf 'set up (the notifications service does not answer)'
    return
  fi
  mapfile -t fields <<<"$email_body"
  case ${fields[0]:-} in
    ok) printf 'set up: works (last sent %s)' "${fields[1]:-}" ;;
    idle) printf 'set up: nothing sent yet' ;;
    failing) printf 'set up: FAILING since %s: %s' "${fields[2]:-}" "${fields[3]:-}" ;;
    invalid) printf 'settings are wrong: %s' "${fields[4]:-}" ;;
    off)
      if is_checkout; then
        printf 'set up in .env, not applied yet (docker compose up -d --no-build --no-deps notifications)'
      else
        printf 'set up in .env, not applied yet (./setup.sh up)'
      fi
      ;;
    *) printf 'set up (the notifications service did not say how it goes)' ;;
  esac
}

# Whether $1 is an IPv4 address: four numbers 0 to 255, no leading zeros.
proxy_ipv4() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  [[ $1 =~ ^$octet\.$octet\.$octet\.$octet$ ]]
}

# Whether $1 is an IPv6 address: groups of 1 to 4 hex digits, eight of them,
# or fewer around one ::.
proxy_ipv6() {
  local address=$1 side total=0
  local -a sides=() groups=()
  [[ $address == *:* && $address =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  if [[ $address == *::* ]]; then
    [[ ${address#*::} != *::* ]] || return 1
    sides=("${address%%::*}" "${address#*::}")
  else
    sides=("$address")
  fi
  for side in "${sides[@]}"; do
    [[ -n $side ]] || continue
    [[ $side =~ ^[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4})*$ ]] || return 1
    IFS=: read -r -a groups <<<"$side"
    total=$((total + ${#groups[@]}))
  done
  if ((${#sides[@]} == 2)); then ((total <= 7)); else ((total == 8)); fi
}

# Whether ADDRESS/PREFIX lies wholly in a private range: 10/8, 172.16/12,
# 192.168/16, 100.64/10 (Tailscale's), 127/8, 169.254/16; fc00::/7,
# fe80::/10, ::1.
proxy_private() {
  local address=$1 prefix=$2 a b head
  if [[ $address == *:* ]]; then
    head=${address%%:*}
    head=${head,,}
    [[ $address != ::1 ]] || return 0
    [[ ! $head =~ ^f[cd][0-9a-f]{2}$ ]] || ((prefix < 7)) || return 0
    [[ ! $head =~ ^fe[89ab][0-9a-f]$ ]] || ((prefix < 10)) || return 0
    return 1
  fi
  IFS=. read -r a b _ <<<"$address"
  { ((a == 10 && prefix >= 8)) || ((a == 172 && b >= 16 && b <= 31 && prefix >= 12)) ||
    ((a == 192 && b == 168 && prefix >= 16)) || ((a == 100 && b >= 64 && b <= 127 && prefix >= 10)) ||
    ((a == 127 && prefix >= 8)) || ((a == 169 && b == 254 && prefix >= 16)); }
}

# Puts --trusted-proxies into env_values: LIFE_OS_TRUSTED_PROXIES, the
# reverse proxies whose X-Forwarded-For the gateway believes, as addresses or
# networks, or host for one on this server outside Docker
# (docs/install/access.md#your-own-reverse-proxy). Empty: none. Checked as
# the gateway checks them (infra/nginx/trusted-proxies.envsh): a network
# wider than /8 (IPv4) or /16 (IPv6) is refused, a wide public one warned
# about.
trusted_proxies_values() {
  local entry address prefix max min narrow result=''
  local -a entries=()
  IFS=', ' read -r -a entries <<<"$trusted_proxies_flag"
  for entry in "${entries[@]}"; do
    [[ -n $entry ]] || continue
    if [[ $entry != host ]]; then
      address=${entry%/*} prefix=
      [[ $address == "$entry" ]] || prefix=${entry##*/}
      if proxy_ipv4 "$address"; then
        max=32 min=8 narrow=24
      elif proxy_ipv6 "$address"; then
        max=128 min=16 narrow=48
      else
        usage_error "--trusted-proxies takes your proxies' addresses or networks, such as 10.255.249.48/28, or host; not '$entry'"
      fi
      if [[ -z $prefix ]]; then
        prefix=$max
      elif [[ ! $prefix =~ ^(0|[1-9][0-9]{0,2})$ ]] || ((prefix > max)); then
        usage_error "--trusted-proxies: '$entry' is not a network (/$min to /$max)"
      fi
      ((prefix >= min)) || usage_error "--trusted-proxies: '$entry' would let far too many addresses claim to be a client: list your proxies' own addresses (/$min at the widest)"
      if ! proxy_private "$address" "$prefix" && ((prefix < narrow)); then
        warn "--trusted-proxies: '$entry' is a wide public network: every address in it may tell Life OS a client's address. List your proxies' own addresses, unless all of these are yours."
      fi
    fi
    result+=${result:+,}$entry
  done
  env_values[LIFE_OS_TRUSTED_PROXIES]=$result
}

# Refuses the trusted proxy host (LIFE_OS_TRUSTED_PROXIES, as the pending
# change has it, else .env) with a gateway that is not on loopback: host is
# a proxy on this server, and a gateway published on another address than
# 127.0.0.1 sees other containers, and with some Docker setups every
# client, coming from the same address. After gateway_values.
require_host_proxy_on_loopback() {
  if [[ ,$(list_current LIFE_OS_TRUSTED_PROXIES), == *,host,* &&
    $(address_class "${env_values[LIFE_OS_GATEWAY_BIND_ADDRESS]}") != loopback ]]; then
    usage_error "the trusted proxy host works only with the gateway on 127.0.0.1 (the default), not on ${env_values[LIFE_OS_GATEWAY_BIND_ADDRESS]}: other containers, and with some Docker setups every client, would reach it from the same address as this server's own programs. Keep --bind 127.0.0.1, or name your proxy otherwise (--trusted-proxies)."
  fi
}

cmd_gateway() {
  require_env
  step 'Gateway address'
  gateway_values
  ((!trusted_proxies_given)) || trusted_proxies_values
  require_host_proxy_on_loopback
  env_update
  say "Life OS: $(env_get LIFE_OS_PUBLIC_URL) (listening on $(gateway_bind):$(gateway_port))."
  [[ -z $(env_get LIFE_OS_TRUSTED_PROXIES 2>/dev/null || true) ]] \
    || say "Client addresses from the proxies: $(env_get LIFE_OS_TRUSTED_PROXIES)."
  # The Dashboard reads LIFE_OS_INSECURE_LOGIN_HOSTS and the address too.
  apply_hint gateway dashboard notifications
}

# ---------- Accounts ----------

# A new Ed25519 key pair as two lines of JSON: the private JWK (with its kid)
# for LIFE_OS_IDENTITY_SIGNING_KEY, and the public one for
# LIFE_OS_TRUSTED_KEYS. Needs openssl 1.1.1 or newer.
identity_key_pair() {
  local kid=$1 dir d x
  command -v openssl >/dev/null 2>&1 || die 'openssl is needed to make the sign-in keys'
  dir=$(mktemp -d)
  if ! openssl genpkey -algorithm ed25519 -outform DER -out "$dir/key.der" 2>/dev/null \
    || ! openssl pkey -inform DER -in "$dir/key.der" -pubout -outform DER -out "$dir/pub.der" 2>/dev/null; then
    rm -rf "$dir"
    die 'openssl could not make an Ed25519 key (it needs openssl 1.1.1 or newer)'
  fi
  # PKCS#8 of an Ed25519 key: the 32-byte seed after a 16-byte prefix;
  # SubjectPublicKeyInfo: the 32-byte key after a 12-byte prefix.
  if [[ $(head -c 16 "$dir/key.der" | od -An -v -tx1 | tr -d ' \n') != 302e020100300506032b657004220420 ]] \
    || [[ $(head -c 12 "$dir/pub.der" | od -An -v -tx1 | tr -d ' \n') != 302a300506032b6570032100 ]]; then
    rm -rf "$dir"
    die 'openssl wrote an Ed25519 key in an unexpected layout'
  fi
  d=$(tail -c 32 "$dir/key.der" | base64 | tr -d '\n=' | tr '+/' '-_')
  x=$(tail -c 32 "$dir/pub.der" | base64 | tr -d '\n=' | tr '+/' '-_')
  rm -rf "$dir"
  printf '{"kty":"OKP","crv":"Ed25519","kid":"%s","x":"%s","d":"%s"}\n' "$kid" "$x" "$d"
  printf '{"kty":"OKP","crv":"Ed25519","kid":"%s","x":"%s","use":"sig","alg":"EdDSA"}\n' "$kid" "$x"
}

# A new key id, such as auth-20261114-3fa2.
identity_kid() { printf 'auth-%s-%s\n' "$(date -u +%Y%m%d)" "$(random_hex 2)"; }

# The public JWK of a private one (drops "d").
public_jwk() {
  sed -E 's/,"d":"[^"]*"//; s/\}$/,"use":"sig","alg":"EdDSA"}/' <<<"$1"
}

# The value a key has: a pending change (env_values), else .env's.
current_value() {
  if [[ -v env_values[$1] ]]; then printf '%s\n' "${env_values[$1]}"; else env_get "$1" 2>/dev/null || true; fi
}

# Whether a setting has no value yet: empty, or still the example's
# replace-with-* placeholder. A value someone set is never replaced, even
# one in another format than setup.sh writes.
unset_value() { [[ -z $1 || $1 == replace-with-* ]]; }

# A new key pair in key_pair_private and key_pair_public, or the script
# stops: identity_key_pair runs in a subshell, where its die only ends the
# subshell, and a caller in an || or && list runs without set -e.
new_key_pair() {
  local pair
  pair=$(identity_key_pair "$(identity_kid)") || die 'could not make a signing key'
  key_pair_private=${pair%%$'\n'*}
  key_pair_public=${pair#*$'\n'}
  [[ $key_pair_private == '{"kty":"OKP"'*'"d":"'*'}' && $key_pair_public == '{"kty":"OKP"'*'}' && $key_pair_public != *'"d":'* ]] \
    || die 'could not make a signing key: openssl wrote something unexpected'
}

# A JWKS with one more key: the list in $1 (empty, or {"keys":[...]}) and
# the public JWK $2.
jwks_with() {
  local list=$1 key=$2 end=']}'
  if [[ -z $list || $list == '{"keys":[]}' ]]; then
    printf '{"keys":[%s]}' "$key"
  else
    printf '%s,%s]}' "${list%"$end"}" "$key"
  fi
}

# Sets the accounts' secret and keys that are missing (or still the
# example's placeholder): LIFE_OS_AUTH_SECRET, and the signing key with the
# trusted keys that list it. Values that are set stay as they are. Fails
# (returns 1) when nothing was missing.
account_keys_needed() {
  local -i made=0
  local signing trusted key_pair_private key_pair_public
  if unset_value "$(current_value LIFE_OS_AUTH_SECRET)"; then
    env_values[LIFE_OS_AUTH_SECRET]=$(random_hex 32)
    made=1
  fi
  signing=$(current_value LIFE_OS_IDENTITY_SIGNING_KEY)
  trusted=$(current_value LIFE_OS_TRUSTED_KEYS)
  unset_value "$trusted" && trusted=
  if unset_value "$signing"; then
    new_key_pair
    env_values[LIFE_OS_IDENTITY_SIGNING_KEY]=$key_pair_private
    env_values[LIFE_OS_TRUSTED_KEYS]=$(jwks_with "$trusted" "$key_pair_public")
    made=1
  elif [[ -z $trusted ]]; then
    [[ $signing == '{'*'"x":"'*'}' ]] \
      || die 'LIFE_OS_IDENTITY_SIGNING_KEY is not a JWK, so its public key cannot go into LIFE_OS_TRUSTED_KEYS: fix it in .env (docs/install/accounts.md#keys)'
    env_values[LIFE_OS_TRUSTED_KEYS]=$(jwks_with '' "$(public_jwk "$signing")")
    made=1
  fi
  ((made))
}

# account-keys: the accounts' settings an .env from before accounts lacks,
# made here: the auth_db password, the secret, the signing key with the
# trusted keys, and legacy access on, so that the install keeps working as
# it did. ./setup.sh update does this for a release install; this is for a
# clone of the repository, which update leaves alone. Never prints a value.
cmd_account_keys() {
  local key
  local -a added=()
  require_env
  is_set LIFE_OS_AUTH_DB_PASSWORD || env_values[LIFE_OS_AUTH_DB_PASSWORD]=$(random_hex 24)
  account_keys_needed || true
  env_get LIFE_OS_LEGACY_ACCESS >/dev/null 2>&1 || env_values[LIFE_OS_LEGACY_ACCESS]=on
  for key in LIFE_OS_INSECURE_LOGIN_HOSTS LIFE_OS_REQUIRE_CLOUDFLARE_ACCESS; do
    env_get "$key" >/dev/null 2>&1 || env_values[$key]=
  done
  for key in "${!env_values[@]}"; do added+=("$key"); done
  if ((${#added[@]} == 0)); then
    say 'The accounts are set up in .env already: nothing to add.'
    return 0
  fi
  env_update
  say "Added to .env: $(printf '%s\n' "${added[@]}" | sort | tr '\n' ' ')"
  say 'Keep a copy of .env with your backups: auth_db needs LIFE_OS_AUTH_SECRET.'
}

# What the fingerprint of LIFE_OS_AUTH_SECRET is an HMAC of. The Dashboard
# notes the same fingerprint in auth_db at start
# (apps/dashboard/src/lib/auth/secret-check.ts), so restore can tell
# whether the accounts it brings back were saved with .env's secret.
auth_secret_label='life-os auth secret fingerprint v1'

# The fingerprint of the accounts' secret $1: HMAC-SHA256 of
# auth_secret_label under it (without the spaces around it, as the
# Dashboard reads it), the first 32 hex digits. One-way: it gives nothing
# of the secret away. Plain bash and sha256sum rather than openssl -hmac,
# so that the secret is never on a command line, where other users of the
# server could read it in the process list.
auth_secret_fingerprint() {
  local key=$1 khex inner inner_bytes='' ipad='' opad='' escape byte i
  key=${key#"${key%%[![:space:]]*}"}
  key=${key%"${key##*[![:space:]]}"}
  khex=$(printf '%s' "$key" | od -An -v -tx1 | tr -d ' \n')
  # A key longer than SHA-256's 64-byte block is hashed first.
  ((${#khex} <= 128)) || khex=$(printf '%s' "$key" | sha256sum | cut -c 1-64)
  while ((${#khex} < 128)); do khex+='00'; done
  for ((i = 0; i < 128; i += 2)); do
    byte=$((16#${khex:i:2}))
    printf -v escape '\\x%02x' $((byte ^ 0x36))
    ipad+=$escape
    printf -v escape '\\x%02x' $((byte ^ 0x5c))
    opad+=$escape
  done
  inner=$({ printf '%b' "$ipad" && printf '%s' "$auth_secret_label"; } | sha256sum | cut -c 1-64)
  for ((i = 0; i < 64; i += 2)); do inner_bytes+="\\x${inner:i:2}"; done
  { printf '%b' "$opad" && printf '%b' "$inner_bytes"; } | sha256sum | cut -c 1-32
}

dashboard_running() {
  [[ -n $(docker compose ps -q --status running dashboard 2>/dev/null) ]]
}

# Runs one of the Dashboard's account commands (apps/dashboard/scripts/
# lifeos-auth.mjs) in its container, which has auth_db's address.
account_command() {
  docker compose exec -T dashboard node scripts/lifeos-auth.mjs "$@"
}

require_dashboard() {
  require_env
  command -v docker >/dev/null 2>&1 || die 'Docker is not installed here.'
  dashboard_running || die "the Dashboard is not running, so this cannot reach the accounts. Start Life OS first (./setup.sh up)."
}

# After up and update: while no account exists, a setup code for the first.
print_setup_code() {
  local out
  dashboard_running || return 0
  out=$(account_command setup-code --if-no-account 2>/dev/null) || return 0
  [[ -n $out ]] || return 0
  step 'The first account'
  printf '%s\n' "$out"
}

cmd_setup_code() {
  require_dashboard
  account_command setup-code
}

cmd_recover_owner() {
  require_dashboard
  local -a args=()
  ((!reset_2fa)) || args+=(--reset-2fa)
  account_command recover-owner "${args[@]}"
}

cmd_legacy_access() {
  require_dashboard
  case ${1:-} in
    '' | on | off) ;;
    *) usage_error "legacy-access takes on or off, not '$1'" ;;
  esac
  account_command legacy-access ${1:+"$1"}
}

cmd_sign_out_all() {
  local out
  local -a args=()
  require_dashboard
  ((!keep_devices)) || args+=(--keep-devices)
  if ((keep_devices)); then
    ((assume_yes)) || confirm 'Sign out every session, API token, and connected app of every account, yours too (paired phones and watches stay)?' n || die 'nothing was changed'
  else
    ((assume_yes)) || confirm 'Sign out every session, paired phone and watch, API token, and connected app of every account, yours too?' n || die 'nothing was changed'
  fi
  out=$(account_command sign-out-all "${args[@]}") || die "signing out failed: $out"
  printf '%s\n' "$out"
  # While legacy access is on, a request without a sign-in is the owner
  # anyway: offer to turn it off (with --yes, only say how).
  if [[ $out == *'Legacy access is on'* ]] && ((!assume_yes)); then
    if confirm 'Turn legacy access off too?' n; then
      account_command legacy-access off
    fi
  fi
  if module_is_on cloudflare; then
    say "Cloudflare Access keeps its own sessions: end them in Zero Trust as well (${docs%/install}/operations/cloudflare.md#sign-everyone-out)."
  fi
}

# rotate-keys [auth|all]: a new signing key. The services trust the new and
# the current key first, then the Dashboard signs with the new one; the
# key before the current one is dropped. Tokens live five minutes, so the
# overlap is enough. Service keys come with a later version (P21-07).
cmd_rotate_keys() {
  local target=${1:-auth} signing services key_pair_private key_pair_public
  require_env
  case $target in
    auth | all) ;;
    *) usage_error "rotate-keys rotates auth (or all), not '$target': services have no keys of their own yet" ;;
  esac
  # It recreates the services and the Dashboard from compose.yaml: in the
  # release files, only this directory's Life OS (not a stack that Portainer
  # or Unraid started from elsewhere, docs/install/manual.md).
  check_release_files rotate-keys
  is_checkout || require_own_install rotate-keys
  signing=$(env_get LIFE_OS_IDENTITY_SIGNING_KEY 2>/dev/null || true)
  [[ $signing == '{'*'"x":"'*'}' ]] || die 'there is no signing key (a JWK) to rotate: ./setup.sh update adds one'
  new_key_pair
  env_values[LIFE_OS_IDENTITY_SIGNING_KEY]=$key_pair_private
  env_values[LIFE_OS_TRUSTED_KEYS]=$(jwks_with "$(jwks_with '' "$(public_jwk "$signing")")" "$key_pair_public")
  env_update
  say "A new signing key is in .env; the services trust it and the previous one."
  services=$(docker compose ps --services --status running 2>/dev/null | grep -vxE 'dashboard|gateway|postgres|whisper|ntfy|cloudflared|host-health-docker' | tr '\n' ' ' || true)
  if is_checkout; then
    say 'Apply it: first the services, then the Dashboard:'
    say "  docker compose up -d --no-build --no-deps ${services:-<every running service but the Dashboard>}"
    say '  docker compose up -d --no-build --no-deps dashboard'
    return 0
  fi
  step 'Restarting the services, then the Dashboard'
  # shellcheck disable=SC2086 # one name a word
  [[ -z $services ]] || docker compose up -d --no-deps $services
  docker compose up -d --no-deps dashboard
  say 'Done: identity tokens are signed with the new key.'
}

# ---------- Running ----------

# Waits until the gateway and the core services answer; prints what is
# still starting or failing.
# Prints the services (the arguments) whose /ready answers, from inside the
# Dashboard's container.
# shellcheck disable=SC2016 # JavaScript, run by node
ready_probe='Promise.all(process.argv.slice(1).map((s) => fetch(`http://${s}:8080/ready`, { signal: AbortSignal.timeout(4000) }).then((r) => (r.ok ? s : ""), () => ""))).then((names) => console.log(names.filter(Boolean).join(" ")))'

wait_until_ready() {
  local gateway deadline service state health exit_code ready processor_seen=0 processor_down=0 whisper_starting=0
  local -a problems=() domains=(tasks inbox calendar finance food) waiting
  gateway=$(gateway_url)
  deadline=$((SECONDS + ${LIFE_OS_SETUP_WAIT_SECONDS:-300}))
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is not installed, so this cannot wait for Life OS: check ./setup.sh status in a minute."
    return 0
  fi
  step "Waiting for Life OS to answer at $gateway"
  while true; do
    waiting=()
    # The gateway and the Dashboard (the login page needs no sign-in), then
    # each core service from inside the Dashboard's container: their routes
    # at the gateway need a sign-in.
    if curl -fsS -o /dev/null -m 5 "$gateway/login" 2>/dev/null; then
      ready=" $(docker compose exec -T dashboard node -e "$ready_probe" "${domains[@]}" 2>/dev/null || true) "
      for service in "${domains[@]}"; do
        [[ $ready == *" $service "* ]] || waiting+=("$service")
      done
    else
      waiting+=(dashboard)
    fi
    ((${#waiting[@]})) || break
    if ((SECONDS >= deadline)); then
      warn "still not answering: ${waiting[*]}. See ./setup.sh status and docker compose logs <service>."
      return 1
    fi
    sleep 3
  done
  say 'Life OS answers.'
  while IFS='|' read -r service state health exit_code; do
    [[ -n $service ]] || continue
    case $service in
      # One-shot jobs: done once they exited with 0.
      postgres-provision | *-migrate) [[ $state != exited || $exit_code == 0 ]] || problems+=("$service (exit $exit_code)") ;;
      processor)
        processor_seen=1
        [[ $state == running ]] || processor_down=1
        ;;
      whisper) [[ $health == healthy ]] || whisper_starting=1 ;;
      *) [[ $state == running ]] || problems+=("$service ($state)") ;;
    esac
  done < <(docker compose ps --all --format '{{.Service}}|{{.State}}|{{.Health}}|{{.ExitCode}}' 2>/dev/null || true)
  # Without its sign-in, the processor stops at every start and Docker starts
  # it again, so ps may catch it running: AI is off either way.
  if ((processor_seen)) && ! ai_ready; then
    if [[ $(ai_provider) == claude ]]; then
      say "AI processing is off until Claude Code is set up (./setup.sh claude); notes wait in Inbox."
    else
      say 'AI processing is off until you sign in to Codex (./setup.sh codex); notes wait in Inbox.'
    fi
  elif ((processor_down)); then
    problems+=('processor (not running)')
  fi
  ((!whisper_starting)) || say 'Whisper is still starting (it downloads its model the first time); voice notes wait until it is ready.'
  if ((${#problems[@]})); then
    warn "not running: ${problems[*]}. Look at docker compose logs <service>."
  fi
  return 0
}

codex_signed_in() {
  local home
  home=$(env_get LIFE_OS_CODEX_HOME_HOST_PATH 2>/dev/null) || return 1
  [[ $home == /* && -s $home/auth.json ]]
}

# The AI provider .env names: codex (the default) or claude.
ai_provider() {
  local provider
  provider=$(env_get LIFE_OS_AI_PROVIDER 2>/dev/null) || provider=
  printf '%s\n' "${provider:-codex}"
}

# Whether that provider can run: Codex signed in, or Claude Code's one
# sign-in (the plan's token or an API key) set.
ai_ready() {
  if [[ $(ai_provider) == claude ]]; then
    [[ $(claude_sign_in) == plan || $(claude_sign_in) == api-key ]]
  else
    codex_signed_in
  fi
}

print_access() {
  local url bind port
  url=$(env_get LIFE_OS_PUBLIC_URL)
  bind=$(gateway_bind)
  port=$(gateway_port)
  step 'Open Life OS'
  if [[ $url == https://* ]]; then
    say "  $url"
    say "  (and on this server: http://127.0.0.1:$port)"
  elif [[ $(address_class "$bind") == loopback ]]; then
    cat <<EOF
  It answers only on this server: http://127.0.0.1:$port
  From your computer, open an SSH tunnel and keep it running:
      ssh -N -L $port:127.0.0.1:$port $(id -un)@<this server>
  then open http://127.0.0.1:$port in your browser.
EOF
  else
    say "  $url  (every device that reaches $bind can open it)"
    if [[ $url == http://* ]] && ! http_login_allowed "$bind"; then
      say "  Signing in there over plain HTTP is off: allow it with ./setup.sh gateway --allow-http-login,"
      say "  or sign in through an SSH tunnel (ssh -N -L $port:$bind:$port $(id -un)@<this server>) at http://127.0.0.1:$port"
    fi
  fi
  say "For everyday use from your phone and laptop, use a VPN or Cloudflare Access: $docs/access.md"
}

print_next_steps() {
  local -a next=()
  if ! module_is_on ai; then
    next+=('./setup.sh codex      turn on AI processing of your notes')
    next+=('./setup.sh claude     or with Claude Code and a Claude plan instead')
  elif [[ $(ai_provider) == claude ]]; then
    ai_ready || next+=('./setup.sh claude     sign in to Claude Code: AI processing waits for it')
  elif ! ai_ready; then
    next+=('./setup.sh codex      sign in to Codex: AI processing waits for it')
    next+=('./setup.sh claude     or with Claude Code and a Claude plan instead')
  fi
  next+=('./setup.sh modules    the optional modules: voice notes, Google Calendar, bank sync, ...')
  next+=('./setup.sh feed       subscribe to a calendar feed (ICS)')
  next+=('./setup.sh status     what runs and what is set up')
  step 'Next steps (all optional)'
  printf '  %s\n' "${next[@]}"
  say "Everything else: $docs/README.md"
}

cmd_up() {
  require_release_dir up
  require_env
  preview_banner
  ((skip_checks)) || run_checks
  check_bind "$(gateway_bind)"
  require_own_install up
  check_release_files up
  modules_migrate
  ! module_is_on voice || check_whisper_language
  ! module_is_on voice || [[ $(cpu_avx2) != no ]] \
    || warn "voice notes are on, but $(no_avx2_message) Turn them off: ./setup.sh modules off voice"
  claude_image_check_up
  step "Starting Life OS $(env_get LIFE_OS_VERSION 2>/dev/null || printf '%s' "$release_version")"
  say "Modules: the core, and $(modules_on_text)."
  modules_remove_off
  docker compose up -d --pull missing
  claude_images_prune
  wait_until_ready || true
  print_access
  print_setup_code
  print_next_steps
}

# Adds the settings a newer .env.example has and .env lacks: new passwords
# and the accounts' keys generated, legacy access on (an install updated from
# before accounts keeps working as it did, docs/install/accounts.md), and
# everything else as the example has it.
legacy_access_added=0
add_new_settings() {
  local line key
  local -a added=() lines=()
  [[ -f .env.example ]] || return 0
  mapfile -t lines <.env.example
  for line in "${lines[@]}"; do
    [[ $line =~ ^(LIFE_OS_[A-Z0-9_]*)= ]] || continue
    key=${BASH_REMATCH[1]}
    env_get "$key" >/dev/null 2>&1 && continue
    [[ -v env_values[$key] ]] && continue
    case $key in
      *_PASSWORD) env_values[$key]=$(random_hex 24) ;;
      LIFE_OS_AUTH_SECRET | LIFE_OS_IDENTITY_SIGNING_KEY | LIFE_OS_TRUSTED_KEYS) account_keys_needed || true ;;
      LIFE_OS_LEGACY_ACCESS)
        env_values[$key]=on
        legacy_access_added=1
        ;;
      *) env_values[$key]=$(env_get "$key" .env.example) ;;
    esac
    added+=("$key")
  done
  if ((${#added[@]})); then
    env_update
    say "New settings added to .env: ${added[*]}"
  fi
}

# The commands that download a release's files over these and update.
release_download_hint() {
  cat <<EOF

  release=https://github.com/GAMch1k/life-os/releases/download/$1
  for file in compose.yaml setup.sh SHA256SUMS; do curl -fsSLO "\$release/\$file"; done
  curl -fsSL -o .env.example "\$release/default.env.example"
  sha256sum -c SHA256SUMS && ./setup.sh update
EOF
}

# Refuses release files of two releases together: this script, compose.yaml,
# and .env.example must be one release's, as SHA256SUMS lists them. A newer
# release's images need its compose.yaml (new services, such as the
# accounts' database) and its .env.example (new settings). A release's
# script (stamped) needs both files to name its own version: a compose.yaml
# or .env.example that names none is from before v0.1.0-preview.7, which
# never runs this release's images. A copy from the repository (not
# stamped) only checks that the two files agree, where they name one.
check_release_files() {
  local compose example name version found='' first='' unnamed=''
  compose=$(compose_release)
  example=$(example_release)
  if [[ -n $script_version ]]; then
    [[ -n $compose ]] || unnamed=compose.yaml
    [[ -n $example ]] || unnamed+=${unnamed:+ and }.env.example
    if [[ -n $unnamed ]]; then
      die "this setup.sh is $script_version's, but no release is named in $unnamed here: such files are from before v0.1.0-preview.7, and cannot run $script_version's images (the accounts' database and settings would be missing, and Life OS would answer every request with an error). Download all of $script_version's files over these, check them, and run the new script:
$(release_download_hint "$script_version")

Nothing was changed. See $docs/updating.md"
    fi
  fi
  for name in setup.sh compose.yaml .env.example; do
    case $name in
      setup.sh) version=$script_version ;;
      compose.yaml) version=$compose ;;
      .env.example) version=$example ;;
    esac
    [[ -n $version ]] || continue
    found+="${found:+, }$name $version"
    [[ -n $first ]] || first=$version
    [[ $version == "$first" ]] || die "the release files here are from different releases ($found): download all of one release's files, check them with sha256sum -c SHA256SUMS, and run ./setup.sh${1:+ $1} again ($docs/updating.md):
$(release_download_hint "${script_version:-$first}")

Nothing was changed."
  done
}

cmd_update() {
  local target current
  require_release_dir update
  require_env
  if [[ -n ${1:-} && $1 != "$release_version" ]]; then
    [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || usage_error "'$1' is not a version"
    die "this setup.sh, compose.yaml, and .env.example are $release_version's, and update only to $release_version. A newer release needs its own files: they add services and settings these lack. Download $1's files over these, check them, and update with its setup.sh:
$(release_download_hint "$1")

Nothing was changed. See $docs/updating.md"
  fi
  preview_banner
  ((skip_checks)) || run_checks
  check_bind "$(gateway_bind)"
  require_own_install update
  check_release_files update
  current=$(env_get LIFE_OS_VERSION 2>/dev/null || printf 'preview')
  target=$release_version
  if [[ $target == "$current" ]]; then
    step "Updating the $current images"
  else
    step "Updating from $current to $target"
  fi
  modules_migrate
  add_new_settings

  ! module_is_on voice || check_whisper_language
  if ((skip_backup)); then
    warn 'not backing up first (--skip-backup)'
  else
    step 'Backing up first'
    [[ -n $(docker compose ps -q --status running backup 2>/dev/null) ]] \
      || die "Life OS is not running, so it cannot back up first. Start it with ./setup.sh up, or update without a backup: ./setup.sh update --skip-backup."
    docker compose exec -T backup /service now -actor dev:setup \
      || die 'the backup failed, so nothing was updated. The Status page says why; fix it, or update without a backup: ./setup.sh update --skip-backup.'
  fi

  step 'Downloading the new images'
  # The release's processor image too, not a local one with Claude Code.
  LIFE_OS_VERSION=$target LIFE_OS_PROCESSOR_IMAGE='' docker compose pull || die "could not download the $target images; nothing was changed"
  # With Claude Code, the processor needs it added to the new image too
  # (while AI processing is off, ./setup.sh up adds it once it is on).
  if claude_local; then
    if module_is_on ai; then
      claude_image_current "$target" || claude_image_build "$target"
    fi
    env_values[LIFE_OS_PROCESSOR_IMAGE]=$(claude_image_tag "$target")
  elif [[ -n $(env_get LIFE_OS_PROCESSOR_IMAGE 2>/dev/null || true) ]]; then
    env_values[LIFE_OS_PROCESSOR_IMAGE]=
  fi
  env_values[LIFE_OS_VERSION]=$target
  env_update
  step 'Restarting'
  modules_remove_off
  docker compose up -d --remove-orphans
  claude_images_prune
  wait_until_ready || true
  print_setup_code
  if ((legacy_access_added)); then
    step 'Legacy access is on'
    say 'Life OS works without a sign-in, as before accounts. Create your account with the'
    say 'setup code (at /setup), pair the phone app, then turn legacy access off in'
    say "Settings > Security, or with ./setup.sh legacy-access off ($docs/accounts.md#legacy-access)."
  fi
  say ''
  say "Life OS $target is running. Read what changed: https://github.com/GAMch1k/life-os/releases"
}

# Whether the running Cloudflare connector checks Access's token on the
# tunnel's route for HOST ("Enforce Access JSON Web Token (JWT) validation",
# docs/install/access.md#cloudflare-tunnel-and-access): the gateway only sees
# that the token is there. The connector serves its configuration on its own
# metrics address, 127.0.0.1:20241 in its network namespace, and its image
# has no shell: a throwaway container of the gateway's image (busybox wget),
# in that namespace, without capabilities, reads it, and jq judges it.
# Prints enforced, off, unrouted (no route for HOST), or unknown (why).
connector_access() {
  local host=$1 connector gateway image config
  [[ -n $host ]] || { printf 'unknown (LIFE_OS_PUBLIC_HOSTNAME is not set)'; return 0; }
  command -v jq >/dev/null 2>&1 || { printf 'unknown (install jq to check it)'; return 0; }
  connector=$(docker compose ps -q --status running cloudflared 2>/dev/null || true)
  gateway=$(docker compose ps -q --status running gateway 2>/dev/null || true)
  [[ -n $connector && -n $gateway ]] || { printf 'unknown (the connector or the gateway is not running)'; return 0; }
  image=$(docker inspect --format '{{.Image}}' "$gateway" 2>/dev/null || true)
  [[ -n $image ]] || { printf "unknown (the gateway's image is not known)"; return 0; }
  config=$(docker run --rm --network "container:$connector" --user 65534:65534 --read-only --cap-drop ALL \
    --security-opt no-new-privileges:true --entrypoint wget "$image" -q -T 10 -O - http://127.0.0.1:20241/config 2>/dev/null) \
    || { printf 'unknown (the connector did not show its configuration)'; return 0; }
  jq -r --arg host "$host" '
    [.config.ingress[]? | select(.hostname == $host)] as $routes
    | if ($routes | length) == 0 then "unrouted"
      elif all($routes[]; .originRequest.access.required == true
        and ((.originRequest.access.audTag // []) | length) > 0) then "enforced"
      else "off" end' <<<"$config" 2>/dev/null \
    || printf 'unknown (the connector showed an unexpected configuration)'
}

cmd_status() {
  local gateway answer id host access
  require_env
  step "Life OS $(env_get LIFE_OS_VERSION 2>/dev/null || printf '(no version set)') in $PWD"
  gateway=$(gateway_url)
  if command -v curl >/dev/null 2>&1 && curl -fsS -o /dev/null -m 5 "$gateway/" 2>/dev/null; then
    answer='answers'
  else
    answer='does not answer'
  fi
  say "Gateway $gateway $answer. Address: $(env_get LIFE_OS_PUBLIC_URL 2>/dev/null || printf 'not set')."
  if command -v docker >/dev/null 2>&1; then
    warn_other_install
    step 'Containers'
    docker compose ps --all --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' 2>/dev/null \
      || warn 'docker compose cannot read this project'
  fi
  step 'Modules (./setup.sh modules)'
  status_line 'Core' 'on (always)'
  for id in "${module_ids[@]}"; do
    if module_is_on "$id"; then
      status_line "${module_name[$id]} ($id)" "on: $(module_detail "$id")"
    else
      status_line "${module_name[$id]} ($id)" 'off'
    fi
  done
  if module_is_on ai && claude_local; then
    status_line 'Claude Code on this server' "$(claude_image_status)"
  fi
  if module_is_on cloudflare && command -v docker >/dev/null 2>&1; then
    host=$(env_get LIFE_OS_PUBLIC_HOSTNAME 2>/dev/null || true)
    access=$(connector_access "$host")
    case $access in
      enforced) status_line 'Access token at the connector' "checked: the route for $host enforces it" ;;
      off | unrouted)
        status_line 'Access token at the connector' 'NOT checked'
        warn "the tunnel's route for ${host:-LIFE_OS_PUBLIC_HOSTNAME} does not enforce Cloudflare Access's token$([[ $access == off ]] || printf ' (no route for that hostname)'): turn on Enforce Access JSON Web Token (JWT) validation on it ($docs/access.md#cloudflare-tunnel-and-access)"
        ;;
      *) status_line 'Access token at the connector' "$access" ;;
    esac
  fi
  [[ -n $(env_get LIFE_OS_MODULES_LISTED 2>/dev/null || true) ]] \
    || say 'This .env is from before modules: ./setup.sh up or update turns on the modules this install used.'
  step 'Set up'
  status_line 'Phone app push (webpush)' "$(on_off list_has LIFE_OS_NOTIFICATIONS_CHANNELS webpush)"
  status_line 'Email (./setup.sh email)' "$(email_status_text)"
  say "The Status page in Life OS ($gateway/status) has the details."
}

# The Whisper model .env names, such as small.
whisper_model() {
  local model
  model=$(env_get LIFE_OS_WHISPER_MODEL_PATH 2>/dev/null || printf 'ggml-small.bin')
  model=${model##*/}
  model=${model#ggml-}
  printf '%s\n' "${model%.bin}"
}

# The Whisper language .env names: auto (the default) or a code such as de.
whisper_language() {
  local language
  language=$(env_get LIFE_OS_WHISPER_LANGUAGE 2>/dev/null) || language=
  printf '%s\n' "${language:-auto}"
}

whisper_language_known() {
  local language
  language=$(whisper_language)
  valid_whisper_language "${language,,}"
}

# A language whisper.cpp does not know (a hand-edited .env) stops Whisper at
# its start: up says so, rather than that Whisper is still starting.
check_whisper_language() {
  whisper_language_known \
    || warn "LIFE_OS_WHISPER_LANGUAGE in .env is '$(whisper_language)', which whisper.cpp does not know: Whisper will not start, and voice notes wait. Choose another with ./setup.sh whisper."
}

on_off() { if "$@"; then printf 'set up'; else printf 'not set up'; fi; }
status_line() { printf '  %-36s %s\n' "$1" "$2"; }

cmd_check() {
  preview_banner
  run_checks
  warn_other_install
  [[ ! -f .env ]] || check_bind "$(gateway_bind)"
  say ''
  say 'Checks done.'
}

usage() {
  cat <<EOF
Life OS setup helper ($release_version). Run it from the directory with the
release's compose.yaml and .env.example.

  ./setup.sh [options]          first-time setup: checks this server, then
                                writes .env with new passwords
  ./setup.sh env [options]      only writes a complete .env, and nothing else:
                                no Docker, no checks, on any machine. For
                                Portainer, Dockge, or Unraid: $docs/manual.md
  ./setup.sh up                 start Life OS and wait until it answers
  ./setup.sh update             back up, download this release's images
                                ($release_version), restart. For a newer
                                release, download its files first:
                                $docs/updating.md
  ./setup.sh status             what runs, and which modules are on and set up
  ./setup.sh check              only check this server
  ./setup.sh gateway            change where Life OS listens and its address
                                (--trusted-proxies: your reverse proxies;
                                --allow-http-login: signing in over plain
                                HTTP on a LAN or VPN address)

Accounts (docs/install/accounts.md):
  ./setup.sh account-keys       add the accounts' settings to an older .env
                                (a clone of the repository; update does it
                                for a release install)
  ./setup.sh setup-code         a one-time code for the first account, while
                                none exists (also printed by up and update)
  ./setup.sh recover-owner [--reset-2fa]
                                a one-time link to set the owner's password;
                                --reset-2fa also turns off their two-factor
  ./setup.sh legacy-access [on|off]
                                show or change legacy access (sign-in-free
                                access as the first account)
  ./setup.sh sign-out-all [--keep-devices]
                                sign every account out, everywhere: sessions,
                                devices (unless --keep-devices), API tokens,
                                and connected apps
  ./setup.sh rotate-keys [auth|all]
                                a new key for the services' identity tokens

Backups (docs/install/backups.md):
  ./setup.sh restore [DAY|BACKUP]
                                put Life OS back as a backup has it: the
                                newest, a day's (2026-11-21), or one by its
                                name (20261121T021500Z). Backs up what Life OS
                                holds now first, unless --skip-backup
  ./setup.sh restore list       list the backups

Optional modules (the core always runs; none is on after a first setup):
  ./setup.sh modules            list them, on or off
  ./setup.sh modules on ID...   turn modules on (ai, voice, google-calendar,
                                banking, cloudflare, ntfy, server-health)
  ./setup.sh modules off ID...  turn modules off: their containers go, their
                                data stays

Set up a module (which turns it on), or another integration, any time:
  ./setup.sh codex              AI processing: sign in to OpenAI Codex
  ./setup.sh claude             AI processing: Claude Code instead of Codex,
                                with your Claude plan or an Anthropic API key
                                (downloads Claude Code onto this server)
  ./setup.sh whisper            choose the speech-to-text model and language
  ./setup.sh cloudflare         Cloudflare Tunnel (behind Cloudflare Access)
  ./setup.sh google             Google Calendar sync
  ./setup.sh banking            bank sync through Enable Banking
  ./setup.sh ntfy               push notifications through ntfy
  ./setup.sh webpush            push notifications to the Life OS phone app
  ./setup.sh feed               subscribe to a calendar feed (ICS); feed list
                                lists them, feed remove ID removes one
  ./setup.sh email              send email through your SMTP provider (account
                                emails: verifying addresses, password reset
                                links, sign-in codes, security alerts), then a
                                test email; email test [ADDRESS] sends one
                                again, email off turns email off

Options:
  -y, --yes                no questions: defaults, or values from the
                           environment (see $docs/README.md#without-questions);
                           a first setup turns on LIFE_OS_SETUP_MODULES
  --force-new              first setup and env: write a new .env over an
                           existing one; keeps a copy, and its passwords and keys
  --timezone ZONE          first setup and env: the timezone, such as
                           Europe/Berlin (instead of the question)
  --currency CODE          first setup and env: the Cash account's currency
  --dir DIR                env: the directory on the server for backups/ and
                           codex-home/ (default: this one)
  --uid UID                env: the user on the server who owns it; the
                           backups, AI processing, and bank sync run as it
                           (default: yours here)
  --docker-gid GID         env: the group of the server's Docker socket, for
                           server health (default: this machine's, or 999)
  --stdout                 env: print the .env instead of writing it; it holds
                           every password and key
  --bind ADDRESS           where the gateway listens (default 127.0.0.1)
  --allow-public-bind      allow a public --bind address
  --allow-http-login       allow signing in over plain HTTP at the LAN or VPN
                           --bind address (LIFE_OS_INSECURE_LOGIN_HOSTS)
  --port PORT              the gateway's port (default 3000)
  --public-url URL         the address you open Life OS at
  --trusted-proxies LIST   first setup and gateway: the reverse proxies whose
                           client address to believe: 10.255.249.48/28 (a
                           proxy in Docker), host (one on this server, with
                           the gateway on 127.0.0.1), comma-separated;
                           --trusted-proxies= for none (docs/install/access.md)
  --skip-checks            don't check Docker, memory, and disk first
  --skip-backup            update or restore without backing up first
  --skip-access-check      cloudflare: don't check that Access protects the hostname
  --smtp-host HOST         email: the SMTP server, such as smtp.example.com
  --smtp-port PORT         email: its port (default: 587, 465 for tls, 25 for none)
  --smtp-tls MODE          email: starttls (default), tls, or none (a relay on
                           your own network, without a user)
  --smtp-user USER         email: the user name (--smtp-user= for none); the
                           password comes from LIFE_OS_SETUP_SMTP_SECRET in
                           the environment, never from an option
  --smtp-from ADDRESS      email: the From address
  --smtp-from-name NAME    email: the From name (default Life OS)
  --test-to ADDRESS        email: where the test email goes

Guide: $docs/README.md
EOF
}

# ---------- Restore ----------

# ./setup.sh restore puts all of Life OS back as one backup holds it
# (docs/install/backups.md#restore): every database in it, and the Inbox
# images the volume lacks. Each database is restored by tools/restore-database
# (the images by tools/restore-media), as on a clone of the repository: a
# release's setup.sh carries both tools and the registry of the databases,
# which tools/build-install-bundle writes into restore_tool_files; a clone
# runs its own tools/.

# The actor of the backup restore takes first, in its manifest. Such a
# backup is restored only by its id, never as the newest or a day's.
restore_actor=dev:setup-restore

# Writes tools/restore-database, tools/restore-media, and the database
# registry (service-databases.conf) into the directory $1.
# tools/build-install-bundle writes them in here when it makes a release's
# setup.sh; a copy from the repository has none, and fails.
restore_tool_files() {
  : __LIFE_OS_RESTORE_FILES__
  return 1
}

restore_tmp=
restore_tools_dir=
restore_registry=
restore_dir=
restore_tz=UTC
declare -a restore_list=()

# Finds the restore tools: this script's own, else a clone's tools/.
# LIFE_OS_SETUP_RESTORE_TOOLS names a directory with stand-ins for them
# (tools/test-setup).
restore_find_tools() {
  restore_tmp=$(mktemp -d)
  trap 'rm -rf "$restore_tmp"' EXIT
  if [[ -n ${LIFE_OS_SETUP_RESTORE_TOOLS:-} ]]; then
    restore_tools_dir=$LIFE_OS_SETUP_RESTORE_TOOLS
    restore_registry=$restore_tools_dir/service-databases.conf
  elif restore_tool_files "$restore_tmp"; then
    restore_tools_dir=$restore_tmp
    restore_registry=$restore_tmp/service-databases.conf
  elif is_checkout && [[ -f tools/restore-database && -f tools/restore-media && -f infra/postgres/service-databases.conf ]]; then
    restore_tools_dir=$PWD/tools
    restore_registry=$PWD/infra/postgres/service-databases.conf
  else
    die "this setup.sh cannot restore: it is a copy from the repository, without the restore tools. Use the setup.sh of your release ($docs/README.md)."
  fi
}

# Runs restore-database, with the arguments, on this install. Through bash,
# so a temporary directory mounted noexec does not matter.
restore_database() {
  RESTORE_INSTALL_DIR=$PWD RESTORE_REGISTRY=$restore_registry bash "$restore_tools_dir/restore-database" "$@"
}

# LIFE_OS_BACKUP_DIR, as the backup service and restore-database read it.
restore_backup_dir() {
  local dir
  dir=$(env_get LIFE_OS_BACKUP_DIR 2>/dev/null) || dir=
  dir=${dir/#\~/${HOME:-}}
  # shellcheck disable=SC2016 # these words, literally
  dir=${dir//'${HOME}'/${HOME:-}}
  # shellcheck disable=SC2016
  dir=${dir//'$HOME'/${HOME:-}}
  printf '%s\n' "$dir"
}

# The backups restore can use, newest first: the runs of every database that
# succeeded (not failed runs, nor those of some databases), one a line:
# <id>|<databases>|<bytes: dumps and images>|<images>|<actor>.
restore_runs() {
  local id
  while IFS= read -r id; do
    # shellcheck disable=SC2016 # jq's variables
    jq -r --arg id "$id" 'select(.id == $id and .result == "succeeded" and (.scope // "all") == "all")
      | [$id, (.databases | length), (([.databases[].bytes // 0] | add // 0) + (.media.bytes // 0)), (.media.count // 0), (.actor // "")]
      | map(tostring) | join("|")' "$restore_dir/auto/$id/manifest.json" 2>/dev/null || true
  done < <(find "$restore_dir/auto" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | grep -E '^[0-9]{8}T[0-9]{6}Z$' | sort -r)
}

# A backup's start, from its id (UTC), in Life OS's timezone: 2026-11-21 03:15.
restore_time() {
  local id=$1
  TZ=$restore_tz date -d "${id:0:4}-${id:4:2}-${id:6:2}T${id:9:2}:${id:11:2}:${id:13:2}Z" '+%Y-%m-%d %H:%M' 2>/dev/null \
    || printf '%s-%s-%s %s:%s\n' "${id:0:4}" "${id:4:2}" "${id:6:2}" "${id:9:2}" "${id:11:2}"
}

restore_size() {
  awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ }; if (i == 1) printf "%d B", b; else printf "%.1f %s", b, u[i] }'
}

# A backup of the list, by its id, in words: its size (dumps and images),
# such as "4.2 MiB, 12 databases and 31 Inbox images".
restore_describe() {
  local line id databases bytes images
  for line in "${restore_list[@]}"; do
    IFS='|' read -r id databases bytes images _ <<<"$line"
    [[ $id == "$1" ]] || continue
    printf '%s, %s database%s and %s Inbox image%s' "$(restore_size "$bytes")" "$databases" \
      "$( ((databases == 1)) || printf s)" "$images" "$( ((images == 1)) || printf s)"
    return 0
  done
}

restore_print_list() {
  local line id actor
  step "Backups in $restore_dir/auto (newest first; times in $restore_tz)"
  for line in "${restore_list[@]}"; do
    IFS='|' read -r id _ _ _ actor <<<"$line"
    printf '  %s  %s  %s%s\n' "$(restore_time "$id")" "$id" "$(restore_describe "$id")" \
      "$([[ $actor != "$restore_actor" ]] || printf ', taken before a restore')"
  done
}

# The newest backup older than ID that is more than four times its size, if
# any. On a new server, the empty Life OS backs itself up a minute after its
# first start, and that backup is the newest; a much bigger older one is
# more likely the data to restore.
restore_bigger_older() {
  local chosen=$1 line id bytes size=''
  for line in "${restore_list[@]}"; do
    IFS='|' read -r id _ bytes _ _ <<<"$line"
    if [[ -z $size ]]; then
      [[ $id != "$chosen" ]] || size=$bytes
    elif ((bytes > 4 * size)); then
      printf '%s\n' "$id"
      return 0
    fi
  done
  return 1
}

# The backup ARG names: latest (the newest), a day (YYYY-MM-DD, in Life OS's
# timezone: that day's newest), or a backup's id. latest and a day pass over
# the backups taken before a restore.
restore_pick() {
  local arg=$1 line id actor
  for line in "${restore_list[@]}"; do
    IFS='|' read -r id _ _ _ actor <<<"$line"
    case $arg in
      latest) [[ $actor != "$restore_actor" ]] || continue ;;
      ????-??-??) [[ $actor != "$restore_actor" && $(restore_time "$id") == "$arg "* ]] || continue ;;
      *) [[ $id == "$arg" ]] || continue ;;
    esac
    printf '%s\n' "$id"
    return 0
  done
  return 1
}

# The backup taken first is the newest of its day, so the rotation after it
# deletes that day's older backups, maybe the one to restore, and the Inbox
# images only that one lists. restore_keep RUN keeps hard links to the run
# and its images (copies, where the file system has no hard links) in
# restore-kept/ of the backup directory; restore_put_back moves back what
# the rotation took, and removes restore-kept/ (also one an interrupted
# restore left).
restore_keep() {
  local run=$1 kept=$restore_dir/restore-kept list hash
  restore_put_back
  mkdir -p "$kept/auto" "$kept/media" || return 1
  cp -al "$restore_dir/auto/$run" "$kept/auto/" 2>/dev/null \
    || { rm -rf "${kept:?}/auto/$run" && cp -a "$restore_dir/auto/$run" "$kept/auto/"; } || return 1
  list=$(jq -r '.media.list // ""' "$restore_dir/auto/$run/manifest.json") || return 1
  [[ -n $list && $list == "${list##*/}" && -f $restore_dir/auto/$run/$list ]] || return 0
  while IFS= read -r hash; do
    [[ -f $restore_dir/media/${hash:0:2}/$hash ]] || continue
    mkdir -p "$kept/media/${hash:0:2}" || return 1
    ln -f "$restore_dir/media/${hash:0:2}/$hash" "$kept/media/${hash:0:2}/$hash" 2>/dev/null \
      || cp -p "$restore_dir/media/${hash:0:2}/$hash" "$kept/media/${hash:0:2}/$hash" || return 1
  done < <(jq -r '.[].sha256 | select(test("^[0-9a-f]{64}$"))' "$restore_dir/auto/$run/$list")
}

restore_put_back() {
  local kept=$restore_dir/restore-kept path name
  [[ -d $kept ]] || return 0
  for path in "$kept"/auto/*; do
    [[ -d $path ]] || continue
    name=${path##*/}
    [[ -e $restore_dir/auto/$name ]] || mv "$path" "$restore_dir/auto/$name"
  done
  for path in "$kept"/media/*/*; do
    [[ -f $path ]] || continue
    name=${path#"$kept/media/"}
    [[ -e $restore_dir/media/$name ]] || { mkdir -p "$restore_dir/media/${name%/*}" && mv "$path" "$restore_dir/media/$name"; }
  done
  rm -rf "$kept"
}

restore_start_hint() {
  if is_checkout; then printf 'docker compose start'; else printf './setup.sh up'; fi
}

# Before anything was restored: starts again what restore stopped, and stops.
restore_abort() {
  if ((${#writers[@]})); then
    docker compose start "${writers[@]}" || warn "starting Life OS again failed (above): $(restore_start_hint)"
  fi
  die "$1 Nothing was restored, and Life OS runs as before."
}

# Once restoring began: leaves Life OS stopped and says how to go on.
restore_failed() {
  {
    printf '\nsetup: %s\n' "$1"
    printf '%d of the %d databases are restored from backup %s%s.\n' "${#restored[@]}" "${#databases[@]}" "$run" \
      "$( ((${#restored[@]} == 0)) || printf ' (%s)' "${restored[*]}")"
    printf 'Life OS stays stopped (PostgreSQL runs), so that nothing uses it half restored. Then:\n'
    printf '  try again, without another backup first: ./setup.sh restore %s --skip-backup\n' "$run"
    [[ -z $safety ]] || printf '  or go back to what it held before:        ./setup.sh restore %s --skip-backup\n' "$safety"
    printf '  or start it as it is:                     %s\n' "$(restore_start_hint)"
  } >&2
  exit 1
}

# The fingerprint of LIFE_OS_AUTH_SECRET that auth_db holds (the Dashboard
# notes it at start); nothing when it holds none, as a backup from before
# the check does. Fails when it cannot be read.
restore_stored_fingerprint() {
  # shellcheck disable=SC2016 # expanded by sh in the container
  docker compose exec -T postgres sh -c 'exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d auth_db' \
    <<<"SELECT value #>> '{}' FROM server_settings WHERE key = 'auth_secret_fingerprint';"
}

# Once auth_db is restored, before Life OS starts again: whether the
# accounts were saved with .env's LIFE_OS_AUTH_SECRET. With another one,
# two-factor sign-in and the sessions cannot work ($docs/backups.md#the-accounts-secret),
# so Life OS stays stopped, as when a database fails, and restore says what
# to do. Never prints either secret, nor their fingerprints.
restore_check_auth_secret() {
  local stored
  if ! stored=$(restore_stored_fingerprint 2>/dev/null) || [[ -n $stored && ! $stored =~ ^[0-9a-f]{32}$ ]]; then
    warn 'which LIFE_OS_AUTH_SECRET the accounts were saved with could not be read, so it is not checked here. The Status page checks it once Life OS runs.'
    return 0
  fi
  if [[ -z $stored ]]; then
    say 'The accounts are from before Life OS noted its LIFE_OS_AUTH_SECRET: the Status page checks it once Life OS runs.'
    return 0
  fi
  if [[ $stored == "$(auth_secret_fingerprint "$(env_get LIFE_OS_AUTH_SECRET 2>/dev/null || true)")" ]]; then
    say 'LIFE_OS_AUTH_SECRET in .env is the one the accounts were saved with.'
    return 0
  fi
  {
    printf '\nsetup: the accounts in backup %s were saved with a different LIFE_OS_AUTH_SECRET than the one in .env.\n' "$run"
    printf 'With this .env, two-factor sign-in cannot work, so an account that has it cannot sign in, and existing sessions are void.\n'
    printf 'The %d databases are restored from backup %s, each checked against it. Life OS stays stopped (PostgreSQL runs), so that nothing uses the accounts with the wrong secret. Then:\n' "${#databases[@]}" "$run"
    printf "  1. copy the line LIFE_OS_AUTH_SECRET=... from the old server's .env into this .env, in place of the one there;\n"
    if is_checkout; then
      printf '  2. start Life OS: docker compose up -d --no-build --no-deps dashboard && docker compose start\n'
    else
      printf '  2. start Life OS: ./setup.sh up\n'
    fi
    [[ -z $safety ]] || printf '  or go back to what it held before: ./setup.sh restore %s --skip-backup\n' "$safety"
    printf "  only if the old .env is lost: start Life OS as in 2, then ./setup.sh recover-owner --reset-2fa turns the owner's two-factor sign-in off (turn it on again after signing in).\n"
    printf 'More: %s/backups.md#the-accounts-secret\n' "$docs"
  } >&2
  exit 1
}

cmd_restore() {
  local arg=${1:-latest} run manifest when db out line safety='' kept=0 images='' copied damaged bigger small_warning=''
  local -a databases=() running=() writers=() restored=() to_start=()
  (($# <= 1)) || usage_error 'restore takes one backup: a day such as 2026-11-21, or a backup such as 20261121T021500Z'
  case $arg in
    list | latest | [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) [[ $arg =~ ^[0-9]{8}T[0-9]{6}Z$ ]] \
      || usage_error "restore takes a day such as 2026-11-21, a backup such as 20261121T021500Z, latest, or list, not '$arg'" ;;
  esac
  require_env
  command -v jq >/dev/null 2>&1 || die 'restore needs jq to read the backups: install it (sudo apt install jq), then run this again.'
  restore_dir=$(restore_backup_dir)
  [[ $restore_dir == /* ]] || die 'LIFE_OS_BACKUP_DIR in .env names no backup directory (an absolute path), so there is nothing to restore.'
  [[ -d $restore_dir/auto ]] \
    || die "there are no backups yet: $restore_dir/auto does not exist. Life OS backs itself up a minute after its first start, then every night."
  [[ -r $restore_dir/auto && -x $restore_dir/auto && -w $restore_dir ]] \
    || die "$(id -un) cannot read and write the backups in $restore_dir: run this as the user they belong to."
  restore_tz=$(env_get LIFE_OS_TIMEZONE 2>/dev/null) || restore_tz=
  if ! valid_timezone "$restore_tz" || ! TZ=$restore_tz date -d 2026-01-01T00:00:00Z >/dev/null 2>&1; then
    restore_tz=UTC
  fi
  restore_put_back
  mapfile -t restore_list < <(restore_runs)
  ((${#restore_list[@]})) \
    || die "no backup in $restore_dir/auto can be restored yet: none of every database succeeded. The Status page says why."
  restore_print_list
  if [[ $arg == list ]]; then
    run=$(restore_pick latest) || run=${restore_list[0]%%|*}
    # Not a day whose backup is much smaller than an older one.
    if bigger=$(restore_bigger_older "$run"); then run=$bigger; fi
    say "Restore one with ./setup.sh restore <day or backup>, such as ./setup.sh restore $(restore_time "$run" | cut -d ' ' -f 1)."
    return 0
  fi
  if ! run=$(restore_pick "$arg"); then
    case $arg in
      latest) die 'every backup here was taken before a restore: name the one to restore, such as ./setup.sh restore <backup>.' ;;
      ????-??-??) die "there is no backup of $arg (in $restore_tz) to restore; the list is above." ;;
      *) [[ -d $restore_dir/auto/$arg ]] && die "backup $arg cannot be restored: it is not a backup of every database that succeeded. Those that are are listed above."
        die "there is no backup $arg in $restore_dir/auto; the list is above." ;;
    esac
  fi
  manifest=$restore_dir/auto/$run/manifest.json
  when=$(restore_time "$run")
  mapfile -t databases < <(jq -r '.databases[].name' "$manifest")
  # The newest backup much smaller than an older one: on a new server, the
  # empty Life OS's own. Warned before the question; with --yes, refused
  # unless the backup was named (a day or its name).
  if bigger=$(restore_bigger_older "$run"); then
    small_warning="backup $run ($when, $(restore_describe "$run")) is less than a quarter of the size of an older one, $bigger ($(restore_time "$bigger"), $(restore_describe "$bigger")). It may be the empty Life OS of a new server rather than your data. To restore the older one: ./setup.sh restore $bigger"
    if ((assume_yes)) && [[ $arg == latest ]]; then
      die "$small_warning --yes. To restore the newest all the same, name it: ./setup.sh restore $run --yes. Nothing was changed."
    fi
  fi

  command -v docker >/dev/null 2>&1 || die 'Docker is not installed here.'
  docker info >/dev/null 2>&1 || die 'Docker is not running or cannot be reached: ./setup.sh check says why.'
  require_own_install restore
  check_release_files restore
  restore_find_tools

  step "Checking the backup of $when ($run)"
  for db in "${databases[@]}"; do
    out=$(restore_database "$db" "$run" --verify 2>&1) || {
      printf '%s\n' "$out" >&2
      die "backup $run cannot be restored: its dump of $db does not match its manifest (above). Nothing was changed; choose another backup."
    }
  done
  say "The dumps of its ${#databases[@]} databases match its manifest."
  mapfile -t running < <(docker compose ps --services --status running 2>/dev/null || true)
  [[ " ${running[*]} " == *' postgres '* ]] \
    || die "PostgreSQL is not running, so there is nothing to restore into. Start Life OS first ($(restore_start_hint)), then run this again."
  if ((!skip_backup)) && [[ " ${running[*]} " != *' backup '* ]]; then
    die "the backup service is not running, so this cannot back up what Life OS holds now first. Start Life OS ($(restore_start_hint)), or restore without that backup: ./setup.sh restore $run --skip-backup"
  fi

  step 'Restore'
  say "This puts Life OS back as it was at $when ($restore_tz): backup $run, $(restore_describe "$run")."
  say 'Its databases replace those of Life OS, and the Inbox images it lists that are missing come back.'
  say 'What was written since then is lost.'
  [[ -z $small_warning ]] || warn "$small_warning"
  if ((skip_backup)); then
    say 'What Life OS holds now is not backed up first (--skip-backup): it is lost for good.'
  else
    say 'Life OS stops while it works. First it backs up what Life OS holds now, so you can go back.'
  fi
  ((assume_yes)) || confirm 'Restore it?' n || die 'nothing was changed'

  for line in "${running[@]}"; do
    [[ -z $line || $line == postgres || $line == backup ]] || writers+=("$line")
  done
  step 'Stopping Life OS'
  if ((${#writers[@]})); then
    say "Everything but PostgreSQL and the backup service: ${writers[*]}"
    docker compose stop "${writers[@]}" || restore_abort 'stopping Life OS failed (above).'
  else
    say 'Nothing but PostgreSQL and the backup service runs.'
  fi

  if ((!skip_backup)); then
    step 'Backing up what Life OS holds now'
    restore_keep "$run" || restore_abort "could not keep backup $run aside in $restore_dir/restore-kept while the backup runs."
    if ! out=$(docker compose exec -T backup /service now -actor "$restore_actor" 2>&1); then
      printf '%s\n' "$out" >&2
      restore_put_back
      restore_abort "the backup of what Life OS holds now failed (above). The Status page says why; fix it, or restore without that backup: ./setup.sh restore $run --skip-backup."
    fi
    printf '%s\n' "$out"
    safety=$(sed -n 's/^Backup \([0-9]\{8\}T[0-9]\{6\}Z\) succeeded.*/\1/p' <<<"$out" | head -n 1)
  fi

  step "Restoring the backup of $when ($run)"
  if [[ " ${running[*]} " == *' backup '* ]]; then
    docker compose stop backup || restore_failed 'stopping the backup service failed (above).'
  fi
  if [[ -d $restore_dir/restore-kept ]]; then
    [[ -d $restore_dir/auto/$run ]] || kept=1
    restore_put_back
  fi
  for db in "${databases[@]}"; do
    restore_database "$db" "$run" --confirm --no-fresh-dump >"$restore_tmp/restore.log" 2>&1 || {
      cat "$restore_tmp/restore.log" >&2
      restore_failed "restoring $db failed (above)."
    }
    restored+=("$db")
    # shellcheck disable=SC2016 # jq's variables
    say "  $(printf '%-20s' "$db") $(jq -r --arg db "$db" 'first(.databases[] | select(.name == $db))
      | ((.tables // []) | length) as $t | ([(.tables // [])[].rows] | add // 0) as $r
      | "\($t) table\(if $t == 1 then "" else "s" end), \($r) row\(if $r == 1 then "" else "s" end), as in the backup"' "$manifest")"
    if line=$(grep -m 1 '^Restored Inbox images from run ' "$restore_tmp/restore.log"); then
      copied=$(sed -n 's/.*: copied \([0-9]*\), damaged \([0-9]*\)\.$/\1/p' <<<"$line")
      damaged=$(sed -n 's/.*: copied \([0-9]*\), damaged \([0-9]*\)\.$/\2/p' <<<"$line")
      images="Inbox images: ${copied:-?} copied back onto the volume, which had the others."
      [[ ${damaged:-0} == 0 ]] || images+=" ${damaged} damaged in the backup were not."
    elif grep -q '^Nothing to copy\.$' "$restore_tmp/restore.log"; then
      images='Inbox images: the volume has every one the backup lists.'
    fi
    if grep -q 'some Inbox images were not copied back' "$restore_tmp/restore.log"; then
      sed -n '/^restore-media: /p' "$restore_tmp/restore.log" >&2
      warn 'some Inbox images were not copied back (above); the databases are restored all the same.'
    fi
  done
  [[ " ${databases[*]} " != *' auth_db '* ]] || restore_check_auth_secret

  step 'Starting Life OS again'
  for line in "${running[@]}"; do
    [[ -z $line || $line == postgres ]] || to_start+=("$line")
  done
  if ((${#to_start[@]})); then
    docker compose start "${to_start[@]}" || warn "starting Life OS again failed (above): run $(restore_start_hint), and see ./setup.sh status."
  fi
  if [[ " ${to_start[*]} " == *' dashboard '* && " ${to_start[*]} " == *' gateway '* ]]; then
    wait_until_ready || true
  fi

  step 'Restored'
  say "Life OS holds what it held at $when ($restore_tz): the ${#databases[@]} databases of backup $run, each checked against it."
  [[ -z $images ]] || say "$images"
  if [[ -n $safety ]]; then
    say "What it held before is backup $safety. To go back to it: ./setup.sh restore $safety"
    ((!kept)) || say "The backup service keeps that one as the day's backup now, instead of $run."
  elif ((!skip_backup)); then
    say 'What it held before is in the backup taken first (above).'
  fi
  say "Not restored, as backups do not hold them: .env and the AI sign-in, which stay as they are ($docs/backups.md)."
}

# ---------- Main ----------

command=
declare -a args=()
need_value() { [[ -n ${2-} && ${2-} != -* ]] || usage_error "$1 needs a value"; }
while (($#)); do
  case $1 in
    -y | --yes) assume_yes=1 ;;
    --force-new) force_new=1 ;;
    --skip-checks) skip_checks=1 ;;
    --skip-backup) skip_backup=1 ;;
    --skip-access-check) skip_access_check=1 ;;
    --reset-2fa) reset_2fa=1 ;;
    --keep-devices) keep_devices=1 ;;
    --allow-public-bind) allow_public_bind=1 ;;
    --allow-http-login) allow_http_login=1 ;;
    --bind) need_value "$@" && bind_flag=$2 && shift ;;
    --bind=*) bind_flag=${1#*=} ;;
    --port) need_value "$@" && port_flag=$2 && shift ;;
    --port=*) port_flag=${1#*=} ;;
    --public-url) need_value "$@" && public_url_flag=$2 && shift ;;
    --public-url=*) public_url_flag=${1#*=} ;;
    --trusted-proxies) need_value "$@" && trusted_proxies_flag=$2 && trusted_proxies_given=1 && shift ;;
    --trusted-proxies=*) trusted_proxies_flag=${1#*=} trusted_proxies_given=1 ;;
    --timezone) need_value "$@" && timezone_flag=$2 && shift ;;
    --timezone=*) timezone_flag=${1#*=} ;;
    --currency) need_value "$@" && currency_flag=$2 && shift ;;
    --currency=*) currency_flag=${1#*=} ;;
    --stdout) env_stdout=1 ;;
    --dir) need_value "$@" && dir_flag=$2 && shift ;;
    --dir=*) dir_flag=${1#*=} ;;
    --uid) need_value "$@" && uid_flag=$2 && shift ;;
    --uid=*) uid_flag=${1#*=} ;;
    --docker-gid) need_value "$@" && docker_gid_flag=$2 && shift ;;
    --docker-gid=*) docker_gid_flag=${1#*=} ;;
    --smtp-host) need_value "$@" && smtp_host_flag=$2 && shift ;;
    --smtp-host=*) smtp_host_flag=${1#*=} ;;
    --smtp-port) need_value "$@" && smtp_port_flag=$2 && shift ;;
    --smtp-port=*) smtp_port_flag=${1#*=} ;;
    --smtp-tls) need_value "$@" && smtp_tls_flag=$2 && shift ;;
    --smtp-tls=*) smtp_tls_flag=${1#*=} ;;
    --smtp-user) need_value "$@" && smtp_user_flag=$2 && smtp_user_given=1 && shift ;;
    --smtp-user=*) smtp_user_flag=${1#*=} smtp_user_given=1 ;;
    --smtp-from) need_value "$@" && smtp_from_flag=$2 && shift ;;
    --smtp-from=*) smtp_from_flag=${1#*=} ;;
    --smtp-from-name) need_value "$@" && smtp_from_name_flag=$2 && shift ;;
    --smtp-from-name=*) smtp_from_name_flag=${1#*=} ;;
    --test-to) need_value "$@" && test_to_flag=$2 && shift ;;
    --test-to=*) test_to_flag=${1#*=} ;;
    -h | --help) command=help ;;
    -*) usage_error "unknown option $1" ;;
    *)
      if [[ -z $command ]]; then command=$1; else args+=("$1"); fi
      ;;
  esac
  shift
done

# The options of the first setup's answers, and env's own: not for other
# commands, where they would do nothing (./setup.sh --stdout would write .env).
if [[ ${command:-init} != env ]] && { ((env_stdout)) || [[ -n $dir_flag$uid_flag$docker_gid_flag ]]; }; then
  usage_error '--stdout, --dir, --uid, and --docker-gid are for ./setup.sh env'
fi
if [[ ${command:-init} != init && ${command:-init} != env && -n $timezone_flag$currency_flag ]]; then
  usage_error '--timezone and --currency are for the first setup and ./setup.sh env'
fi
if [[ ${command:-init} != email ]] && { [[ -n $smtp_host_flag$smtp_port_flag$smtp_tls_flag$smtp_from_flag$smtp_from_name_flag$test_to_flag ]] || ((smtp_user_given)); }; then
  usage_error '--smtp-* and --test-to are for ./setup.sh email'
fi

case ${command:-init} in
  init) cmd_init ;;
  env) cmd_env ;;
  up) cmd_up ;;
  update) cmd_update "${args[@]}" ;;
  status) cmd_status ;;
  modules) cmd_modules "${args[@]}" ;;
  check) cmd_check ;;
  gateway) cmd_gateway ;;
  codex) setup_codex ;;
  claude) setup_claude ;;
  whisper) setup_whisper ;;
  cloudflare) setup_cloudflare ;;
  google) setup_google ;;
  banking) setup_banking ;;
  ntfy) setup_ntfy ;;
  webpush) setup_webpush ;;
  feed) setup_feed "${args[@]}" ;;
  email) setup_email "${args[@]}" ;;
  account-keys) cmd_account_keys ;;
  setup-code) cmd_setup_code ;;
  recover-owner) cmd_recover_owner ;;
  legacy-access) cmd_legacy_access "${args[@]}" ;;
  sign-out-all) cmd_sign_out_all ;;
  rotate-keys) cmd_rotate_keys "${args[@]}" ;;
  restore) cmd_restore "${args[@]}" ;;
  help) usage ;;
  *) usage_error "unknown command '$command'" ;;
esac
