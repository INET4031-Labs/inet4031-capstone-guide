#!/usr/bin/env bash
# install-capstone-tools.sh
#
# Installs the system tools INET 4031 needs: the core lab stack every team uses,
# plus the tools each capstone track lists in the capstone guide's TOOL-GUIDE.md.
# Meant for the Shared VM (RHEL), run once by the TA or professor; it also works
# on Ubuntu.
#
# Core tools (every team, every track):
#   docker (with the Compose and Buildx plugins), k3d, kubectl, helm,
#   ansible (ansible-core plus the community.docker and kubernetes.core collections),
#   prometheus and promtool, and a local copy of the Prometheus Helm chart
#   (/opt/inet4031/charts/prometheus-<version>.tgz) that teams can install from.
#
# What it does NOT install:
#   - Python packages (pandas, scikit-learn, checkov, pre-commit, yamllint, ...).
#     Students install those in their own virtualenv, as each track README says.
#   - Lynis. It is Local VM only and must never run on the Shared VM.
#   - A Prometheus server on the VM. Prometheus runs inside each team's cluster
#     (Week 5); the prometheus and promtool programs are for checking configs and rules.
#
# It never changes /etc/docker/daemon.json or the firewall.
#
# Usage (as root):
#   sudo ./install-capstone-tools.sh                 # core tools + every track
#   sudo ./install-capstone-tools.sh --tracks networking,cyber
#   sudo ./install-capstone-tools.sh --skip-core     # track tools only
#   sudo ./install-capstone-tools.sh --upgrade       # replace installed tools with the latest release (not Docker)
#   sudo ./install-capstone-tools.sh --upgrade-docker   # also upgrade Docker: RESTARTS DOCKER AND STOPS EVERY CLUSTER
#   sudo ./install-capstone-tools.sh --docker-users alice,bob   # add students to the docker group
#   ./install-capstone-tools.sh --check              # only report what is installed (no root needed)
#
# Tracks: networking, ml, ds, cyber, devsecops, all (default)
#
# Optional environment variables:
#   GITHUB_TOKEN           raises the GitHub API rate limit (60 requests/hour without it)
#   PREFIX                 install directory for single binaries (default /usr/local/bin)
#   KUBECTL_VERSION        e.g. v1.35.5 (default: the k3s version k3d uses, else the latest stable)
#   HELM_VERSION           e.g. v3.19.0 (default: the latest release)
#   PROM_CHART_VERSION     Prometheus chart version to cache (default 29.35.0, as pinned in Week 5)
#
# Versions are not pinned on purpose, except where the labs pin them: each run
# installs the newest release and prints what it installed, so the curriculum
# stays current.

set -euo pipefail

PREFIX="${PREFIX:-/usr/local/bin}"
# sudo on RHEL resets PATH to a secure_path without /usr/local/bin, which would
# hide tools that are installed there. Look there first.
export PATH="$PREFIX:/usr/local/bin:$PATH"
LOG="/var/log/inet4031-capstone-tools.log"
CHART_DIR="/opt/inet4031/charts"
PROM_CHART_VERSION="${PROM_CHART_VERSION:-29.35.0}"
TRACKS="all"
UPGRADE=0
UPGRADE_DOCKER=0
CHECK_ONLY=0
SKIP_PACKAGES=0
SKIP_CORE=0
DOCKER_USERS=""

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tracks) TRACKS="${2:?--tracks needs a value}"; shift 2 ;;
    --tracks=*) TRACKS="${1#*=}"; shift ;;
    --upgrade) UPGRADE=1; shift ;;
    --upgrade-docker) UPGRADE_DOCKER=1; shift ;;
    --docker-users) DOCKER_USERS="${2:?--docker-users needs a value}"; shift 2 ;;
    --docker-users=*) DOCKER_USERS="${1#*=}"; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --skip-packages) SKIP_PACKAGES=1; shift ;;
    --skip-core) SKIP_CORE=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown option: $1" >&2; usage 2 ;;
  esac
done

log()  { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '%s WARNING: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- platform ---

case "$(uname -m)" in
  x86_64|amd64)  ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "Unsupported CPU type: $(uname -m)" ;;
esac

if command -v dnf >/dev/null 2>&1; then
  PKG=dnf
elif command -v apt-get >/dev/null 2>&1; then
  PKG=apt
else
  PKG=none
fi

# ---------------------------------------------------------- track -> tools ---

# Single-binary tools installed from GitHub releases, per track.
declare -A TRACK_TOOLS=(
  [networking]="k6 tofu"
  [ml]=""
  [ds]="duckdb"
  [cyber]="trivy gitleaks kube-score"
  [devsecops]="gh shellcheck hadolint trivy k6 git-cliff"
)
# Distribution packages, per track (names are mapped per OS below).
declare -A TRACK_PKGS=(
  [networking]="dig"
  [ml]="python"
  [ds]="python psql"
  [cyber]="python"
  [devsecops]="python"
)

selected_tracks() {
  if [ "$TRACKS" = "all" ]; then
    echo "networking ml ds cyber devsecops"
  else
    echo "${TRACKS//,/ }"
  fi
}

for t in $(selected_tracks); do
  [ -n "${TRACK_TOOLS[$t]+x}" ] || die "Unknown track '$t'. Use networking, ml, ds, cyber, devsecops, or all."
done

wanted_tools() {
  local t
  for t in $(selected_tracks); do
    printf '%s\n' ${TRACK_TOOLS[$t]}
  done | awk 'NF && !seen[$0]++'
}

wanted_pkgs() {
  local t
  { echo "base"; for t in $(selected_tracks); do printf '%s\n' ${TRACK_PKGS[$t]}; done; } | awk 'NF && !seen[$0]++'
}

# ------------------------------------------------- GitHub release download ---

# Each entry: GitHub repo ; binary name(s, comma-separated) ; asset regex ; checksum asset regex
# CHECKSUM may be "SELF.sha256" or "SELF.sha512" (a file named after the asset),
# a regex for a combined checksum file, or "none".
tool_spec() {
  local x86=x86_64
  [ "$ARCH" = amd64 ] || x86=aarch64
  case "$1" in
    prometheus) echo "prometheus/prometheus;prometheus,promtool;^prometheus-[0-9.]+\.linux-${ARCH}\.tar\.gz$;^sha256sums\.txt$" ;;
    k6)         echo "grafana/k6;k6;^k6-v[0-9.]+-linux-${ARCH}\.tar\.gz$;checksums\.txt$" ;;
    tofu)       echo "opentofu/opentofu;tofu;^tofu_[0-9.]+_linux_${ARCH}\.zip$;_SHA256SUMS$" ;;
    trivy)      local t=64bit; [ "$ARCH" = amd64 ] || t=ARM64
                echo "aquasecurity/trivy;trivy;^trivy_[0-9.]+_Linux-${t}\.tar\.gz$;_checksums\.txt$" ;;
    gitleaks)   local t=x64; [ "$ARCH" = amd64 ] || t=arm64
                echo "gitleaks/gitleaks;gitleaks;^gitleaks_[0-9.]+_linux_${t}\.tar\.gz$;_checksums\.txt$" ;;
    kube-score) echo "zegl/kube-score;kube-score;^kube-score_[0-9.]+_linux_${ARCH}\.tar\.gz$;^checksums\.txt$" ;;
    hadolint)   local t=x86_64; [ "$ARCH" = amd64 ] || t=arm64
                echo "hadolint/hadolint;hadolint;^hadolint-[Ll]inux-${t}$;SELF.sha256" ;;
    git-cliff)  echo "orhun/git-cliff;git-cliff;^git-cliff-[0-9.]+-${x86}-unknown-linux-gnu\.tar\.gz$;SELF.sha512" ;;
    duckdb)     local t=amd64; [ "$ARCH" = amd64 ] || t=arm64
                echo "duckdb/duckdb;duckdb;^duckdb[-_]cli-linux-(${t}|${x86})\.(zip|gz|tar\.gz)$;none" ;;
    gh)         echo "cli/cli;gh;^gh_[0-9.]+_linux_${ARCH}\.tar\.gz$;_checksums\.txt$" ;;
    shellcheck) local t=x86_64; [ "$ARCH" = amd64 ] || t=aarch64
                echo "koalaman/shellcheck;shellcheck;^shellcheck-v[0-9.]+\.linux\.${t}\.tar\.xz$;none" ;;
    *) die "No spec for tool $1" ;;
  esac
}

github_api() {
  local auth=()
  [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  curl -fsSL "${auth[@]}" -H "Accept: application/vnd.github+json" "https://api.github.com/$1"
}

# Prints "name<TAB>url" for every asset of the latest release.
release_assets() {
  github_api "repos/$1/releases/latest" | jq -r '.tag_name as $t | .assets[] | "\(.name)\t\(.browser_download_url)"'
}

release_tag() {
  github_api "repos/$1/releases/latest" | jq -r '.tag_name'
}

fail() { printf '%s FAILED: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; return 1; }

verify_checksum() {
  # $1 file, $2 asset name, $3 checksum file (or empty). Returns 1 on mismatch.
  local file="$1" name="$2" sums="$3" expected actual
  if [ -z "$sums" ]; then
    warn "$name: the project publishes no checksum file; installed without verification."
    return 0
  fi
  expected="$(awk -v n="$name" '$2 == n || $2 == "*"n {print $1; exit} NF == 1 {print $1; exit}' "$sums")"
  if [ -z "$expected" ]; then
    # Single-hash files sometimes contain just the hash with another file name.
    expected="$(awk 'NR == 1 {print $1}' "$sums")"
  fi
  case "${#expected}" in
    64)  actual="$(sha256sum "$file" | awk '{print $1}')" ;;
    128) actual="$(sha512sum "$file" | awk '{print $1}')" ;;
    *)   fail "$name: could not read a checksum from the checksum file."; return 1 ;;
  esac
  if [ "$expected" != "$actual" ]; then
    fail "$name: checksum mismatch. The download may be damaged or tampered with. Not installed."
    return 1
  fi
  log "  checksum OK"
}

# Copies a downloaded binary into $PREFIX so every user can run it.
place_binary() {
  install -m 0755 "$1" "$PREFIX/$2" || { fail "$2: could not install to $PREFIX"; return 1; }
  if command -v restorecon >/dev/null 2>&1; then restorecon "$PREFIX/$2" 2>/dev/null || true; fi
}

# Installs one tool. Returns 1 (and installs nothing) on any problem, so the
# caller can carry on with the next tool.
install_tool() {
  local tool="$1" spec repo bins asset_re sum_re assets name url sum_name sum_url tmp found tag b
  spec="$(tool_spec "$tool")"
  IFS=';' read -r repo bins asset_re sum_re <<<"$spec"
  local first_bin="${bins%%,*}"

  if command -v "$first_bin" >/dev/null 2>&1 && [ "$UPGRADE" -eq 0 ]; then
    log "$tool: already installed ($(command -v "$first_bin")), skipping. Use --upgrade to replace it."
    return 0
  fi

  log "$tool: looking up the latest release of $repo"
  if ! assets="$(release_assets "$repo")" || [ -z "$assets" ]; then
    fail "$tool: could not read releases from GitHub (rate limit or network? set GITHUB_TOKEN and retry)."
    return 1
  fi
  tag="$(release_tag "$repo" 2>/dev/null || echo latest)"
  name="$(awk -F'\t' -v re="$asset_re" '$1 ~ re {print $1; exit}' <<<"$assets")"
  if [ -z "$name" ]; then
    fail "$tool: no file in release $tag matches /$asset_re/. Linux files in that release:"
    awk -F'\t' 'tolower($1) ~ /linux/ {print "    " $1}' <<<"$assets" >&2
    echo "    Update the pattern for $tool in tool_spec(), or install it by hand from https://github.com/$repo/releases" >&2
    return 1
  fi
  url="$(awk -F'\t' -v n="$name" '$1 == n {print $2; exit}' <<<"$assets")"

  case "$sum_re" in
    none) sum_name="" ;;
    SELF.*) sum_name="$(awk -F'\t' -v n="$name.${sum_re#SELF.}" '$1 == n {print $1; exit}' <<<"$assets")" ;;
    *) sum_name="$(awk -F'\t' -v re="$sum_re" '$1 ~ re {print $1; exit}' <<<"$assets")" ;;
  esac
  [ "$sum_re" = none ] || [ -n "$sum_name" ] || warn "$tool: expected a checksum file matching /$sum_re/ but found none."

  tmp="$WORKDIR/$tool"
  rm -rf "$tmp"; mkdir -p "$tmp/x"
  log "  downloading $name ($tag)"
  curl -fsSL -o "$tmp/$name" "$url" || { fail "$tool: download failed: $url"; return 1; }
  if [ -n "$sum_name" ]; then
    sum_url="$(awk -F'\t' -v n="$sum_name" '$1 == n {print $2; exit}' <<<"$assets")"
    curl -fsSL -o "$tmp/checksums" "$sum_url" || { fail "$tool: could not download $sum_name"; return 1; }
    verify_checksum "$tmp/$name" "$name" "$tmp/checksums" || return 1
  else
    verify_checksum "$tmp/$name" "$name" ""
  fi

  case "$name" in
    *.tar.gz|*.tgz) tar -xzf "$tmp/$name" -C "$tmp/x" ;;
    *.tar.xz)       tar -xJf "$tmp/$name" -C "$tmp/x" ;;
    *.zip)          unzip -q -o "$tmp/$name" -d "$tmp/x" ;;
    *.gz)           gunzip -c "$tmp/$name" > "$tmp/x/$first_bin" ;;
    *)              cp "$tmp/$name" "$tmp/x/$first_bin" ;;
  esac || { fail "$tool: could not unpack $name"; return 1; }

  for b in ${bins//,/ }; do
    found="$(find "$tmp/x" -type f -name "$b" | head -n 1)"
    [ -n "$found" ] || { fail "$tool: '$b' not found inside $name."; return 1; }
    place_binary "$found" "$b" || return 1
    log "  installed $PREFIX/$b ($tag)"
  done
  rm -rf "$tmp"
}

# ------------------------------------------------------------- core tools ---

install_docker() {
  local pkgs=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
  # RHEL can ship a "docker" command that is really Podman (the podman-docker package).
  # The labs need Docker CE (Compose plugin, BuildKit, the Docker daemon k3d talks to),
  # so treat the shim as "Docker not installed" and replace it.
  if command -v docker >/dev/null 2>&1 && docker --version 2>/dev/null | grep -qi podman; then
    warn "docker: the 'docker' command is Podman's compatibility shim ($(docker --version 2>/dev/null)). Replacing it with Docker CE."
    case "$PKG" in
      dnf) dnf remove -y podman-docker || return 1 ;;
      apt) DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq podman-docker || return 1 ;;
    esac
    hash -r
  fi
  if command -v docker >/dev/null 2>&1; then
    if [ "$UPGRADE_DOCKER" -eq 0 ]; then
      log "docker: already installed ($(docker --version)), skipping."
      log "  (Not upgraded: that restarts Docker and stops every team's cluster. Use --upgrade-docker on purpose.)"
      systemctl is-active --quiet docker || { log "  docker service is not running; starting it"; systemctl enable --now docker; }
      return 0
    fi
    warn "docker: upgrading. Docker will restart, and every running k3d cluster will stop."
    case "$PKG" in
      dnf) dnf upgrade -y "${pkgs[@]}" || return 1 ;;
      apt) apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --only-upgrade "${pkgs[@]}" || return 1 ;;
      *) fail "docker: no dnf or apt-get; upgrade Docker by hand"; return 1 ;;
    esac
    systemctl restart docker || return 1
    log "  upgraded to $(docker --version)"
    return 0
  fi

  log "docker: installing Docker CE from download.docker.com"
  case "$PKG" in
    dnf)
      dnf install -y dnf-plugins-core || return 1
      if [ ! -f /etc/yum.repos.d/docker-ce.repo ]; then
        dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo || return 1
      fi
      # podman-docker provides a "docker" command that conflicts with docker-ce.
      dnf remove -y podman-docker >/dev/null 2>&1 || true
      # --allowerasing lets dnf remove runc, which conflicts with containerd.io; Podman itself can stay.
      dnf install -y --allowerasing "${pkgs[@]}" || return 1
      ;;
    apt)
      local codename
      codename="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc || return 1
      chmod a+r /etc/apt/keyrings/docker.asc
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" \
        > /etc/apt/sources.list.d/docker.list
      apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" || return 1
      ;;
    *) fail "docker: no dnf or apt-get found; install Docker by hand"; return 1 ;;
  esac
  systemctl enable --now docker || return 1
  log "  installed $(docker --version)"
}

install_k3d() {
  if command -v k3d >/dev/null 2>&1 && [ "$UPGRADE" -eq 0 ]; then
    log "k3d: already installed ($(command -v k3d)), skipping. Use --upgrade to replace it."
    return 0
  fi
  log "k3d: installing with the official install script"
  # The install script puts k3d in K3D_INSTALL_DIR (default /usr/local/bin).
  curl -fsSL https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh \
    | K3D_INSTALL_DIR="$PREFIX" bash \
    || { fail "k3d: the install script failed (see its output above)"; return 1; }
  [ -f "$PREFIX/k3d" ] || { fail "k3d: install script finished but $PREFIX/k3d is missing"; return 1; }
  # root's umask can leave the file readable by root only; make it usable by everyone.
  chmod 0755 "$PREFIX/k3d"
  if command -v restorecon >/dev/null 2>&1; then restorecon "$PREFIX/k3d" 2>/dev/null || true; fi
  log "  installed $("$PREFIX/k3d" version | head -n 1)"
}

add_docker_users() {
  [ -n "$DOCKER_USERS" ] || return 0
  getent group docker >/dev/null || { warn "no docker group exists yet; skipping --docker-users"; return 0; }
  local u
  for u in ${DOCKER_USERS//,/ }; do
    if id "$u" >/dev/null 2>&1; then
      usermod -aG docker "$u" && log "docker: added $u to the docker group (they must log out and back in)"
    else
      warn "docker: user '$u' does not exist; skipped"
    fi
  done
}

install_kubectl() {
  if command -v kubectl >/dev/null 2>&1 && [ "$UPGRADE" -eq 0 ]; then
    log "kubectl: already installed ($(command -v kubectl)), skipping. Use --upgrade to replace it."
    return 0
  fi
  local ver="${KUBECTL_VERSION:-}" base tmp="$WORKDIR/kubectl"
  if [ -z "$ver" ] && command -v k3d >/dev/null 2>&1; then
    # kubectl is supported within one minor version of the cluster, so match the
    # Kubernetes version k3d creates clusters with ("k3s version v1.35.5-k3s1 (default)").
    ver="$(k3d version 2>/dev/null | sed -n 's/^k3s version \(v[0-9][0-9.]*\).*/\1/p' | head -n 1)"
    [ -n "$ver" ] && log "kubectl: matching the Kubernetes version k3d uses ($ver)"
  fi
  if [ -z "$ver" ]; then
    ver="$(curl -fsSL https://dl.k8s.io/release/stable.txt)" || { fail "kubectl: could not read the latest version"; return 1; }
  fi
  base="https://dl.k8s.io/release/$ver/bin/linux/$ARCH"
  mkdir -p "$tmp"
  log "kubectl: downloading $ver"
  curl -fsSL -o "$tmp/kubectl" "$base/kubectl" || { fail "kubectl: download failed: $base/kubectl"; return 1; }
  curl -fsSL -o "$tmp/kubectl.sha256" "$base/kubectl.sha256" || { fail "kubectl: could not download its checksum"; return 1; }
  if [ "$(tr -d '[:space:]' < "$tmp/kubectl.sha256")" != "$(sha256sum "$tmp/kubectl" | awk '{print $1}')" ]; then
    fail "kubectl: checksum mismatch. Not installed."
    return 1
  fi
  log "  checksum OK"
  place_binary "$tmp/kubectl" kubectl || return 1
  rm -rf "$tmp"
  log "  installed $PREFIX/kubectl ($ver)"
}

install_helm() {
  if command -v helm >/dev/null 2>&1 && [ "$UPGRADE" -eq 0 ]; then
    log "helm: already installed ($(command -v helm)), skipping. Use --upgrade to replace it."
    return 0
  fi
  local ver="${HELM_VERSION:-}" name url tmp="$WORKDIR/helm"
  if [ -z "$ver" ]; then
    ver="$(release_tag helm/helm)" || { fail "helm: could not read the latest release from GitHub"; return 1; }
  fi
  name="helm-$ver-linux-$ARCH.tar.gz"
  url="https://get.helm.sh/$name"
  mkdir -p "$tmp/x"
  log "helm: downloading $name"
  curl -fsSL -o "$tmp/$name" "$url" || { fail "helm: download failed: $url"; return 1; }
  curl -fsSL -o "$tmp/checksums" "$url.sha256sum" || { fail "helm: could not download its checksum"; return 1; }
  verify_checksum "$tmp/$name" "$name" "$tmp/checksums" || return 1
  tar -xzf "$tmp/$name" -C "$tmp/x" || { fail "helm: could not unpack $name"; return 1; }
  place_binary "$tmp/x/linux-$ARCH/helm" helm || return 1
  rm -rf "$tmp"
  log "  installed $PREFIX/helm ($ver)"
}

install_ansible() {
  if command -v ansible-playbook >/dev/null 2>&1 && [ "$UPGRADE" -eq 0 ]; then
    log "ansible: already installed ($(command -v ansible-playbook)), skipping the package."
  else
    case "$PKG" in
      dnf) log "dnf install: ansible-core"; dnf install -y ansible-core || return 1 ;;
      apt) log "apt-get install: ansible"; apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ansible || return 1 ;;
      *) fail "ansible: no dnf or apt-get found; install Ansible by hand"; return 1 ;;
    esac
  fi
  # Collections the lab roles use: community.docker (app-stack role, docker_compose_v2)
  # and kubernetes.core. Installed system-wide so every user's playbooks find them.
  local up=()
  [ "$UPGRADE" -eq 1 ] && up=(--upgrade)
  log "ansible: installing collections community.docker and kubernetes.core"
  ansible-galaxy collection install "${up[@]}" -p /usr/share/ansible/collections community.docker kubernetes.core \
    || { fail "ansible: could not install the collections"; return 1; }
  chmod -R a+rX /usr/share/ansible/collections 2>/dev/null || true
}

# Saves the Prometheus chart version the labs pin, so teams can install it
# without depending on the chart repository: helm install ... /opt/inet4031/charts/prometheus-<version>.tgz
cache_prometheus_chart() {
  command -v helm >/dev/null 2>&1 || { fail "prometheus chart: helm is not installed"; return 1; }
  local file="$CHART_DIR/prometheus-$PROM_CHART_VERSION.tgz"
  if [ -f "$file" ] && [ "$UPGRADE" -eq 0 ]; then
    log "prometheus chart: $file already saved, skipping."
    return 0
  fi
  mkdir -p "$CHART_DIR"
  log "prometheus chart: saving version $PROM_CHART_VERSION to $CHART_DIR"
  helm pull prometheus --repo https://prometheus-community.github.io/helm-charts \
    --version "$PROM_CHART_VERSION" -d "$CHART_DIR" \
    || { fail "prometheus chart: could not download version $PROM_CHART_VERSION"; return 1; }
  chmod -R a+rX /opt/inet4031
  log "  saved $file"
}

# ------------------------------------------------------ distribution packages ---

pkg_names() {
  # Maps a logical package to this OS's package names.
  case "$PKG:$1" in
    dnf:base)   echo "jq curl git unzip tar xz" ;;
    apt:base)   echo "jq curl git unzip tar xz-utils ca-certificates" ;;
    dnf:dig)    echo "bind-utils" ;;
    apt:dig)    echo "dnsutils" ;;
    dnf:psql)   echo "postgresql" ;;
    apt:psql)   echo "postgresql-client" ;;
    dnf:python) echo "python3 python3-pip" ;;
    apt:python) echo "python3 python3-venv python3-pip" ;;
  esac
}

install_packages() {
  local list=() p
  for p in $(wanted_pkgs); do
    # shellcheck disable=SC2207
    list+=($(pkg_names "$p"))
  done
  [ "${#list[@]}" -gt 0 ] || return 0
  case "$PKG" in
    dnf) log "dnf install: ${list[*]}"; dnf install -y "${list[@]}" ;;
    apt) log "apt-get install: ${list[*]}"; apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${list[@]}" ;;
    none) warn "No dnf or apt-get found. Install these yourself: ${list[*]}" ;;
  esac

  # Newer pandas and scikit-learn releases need a newer Python than RHEL 9's
  # default python3. Install python3.12 alongside it when the repos offer it.
  local pkgs
  pkgs="$(wanted_pkgs)"
  if [ "$PKG" = dnf ] && grep -qx python <<<"$pkgs"; then
    if dnf -q list --available python3.12 >/dev/null 2>&1 || rpm -q python3.12 >/dev/null 2>&1; then
      log "dnf install: python3.12 python3.12-pip (newer Python for student virtualenvs)"
      dnf install -y python3.12 python3.12-pip
    fi
  fi
}

# ----------------------------------------------------------------- report ---

version_of() {
  case "$1" in
    docker)     docker --version ;;
    compose)    docker compose version ;;
    k3d)        k3d version | head -n 1 ;;
    kubectl)    kubectl version --client 2>/dev/null | head -n 1 ;;
    helm)       helm version --short ;;
    ansible-playbook) ansible-playbook --version | head -n 1 ;;
    prometheus) prometheus --version 2>&1 | head -n 1 ;;
    promtool)   promtool --version 2>&1 | head -n 1 ;;
    git)        git --version ;;
    curl)       curl --version | head -n 1 ;;
    jq)         jq --version ;;
    k6)         k6 version | head -n 1 ;;
    tofu)       tofu version | head -n 1 ;;
    dig)        dig -v 2>&1 | head -n 1 ;;
    python3)    python3 --version ;;
    python3.12) python3.12 --version ;;
    psql)       psql --version ;;
    duckdb)     duckdb --version ;;
    trivy)      trivy --version | head -n 1 ;;
    gitleaks)   gitleaks version 2>&1 | head -n 1 ;;
    kube-score) kube-score version | head -n 1 ;;
    gh)         gh --version | head -n 1 ;;
    shellcheck) shellcheck --version | sed -n 's/^version: /shellcheck /p' ;;
    hadolint)   hadolint --version ;;
    git-cliff)  git-cliff --version ;;
  esac
}

report() {
  local checks=(docker k3d kubectl helm ansible-playbook prometheus promtool git curl jq) t p status v failed=0
  for t in $(wanted_tools); do checks+=("$t"); done
  for p in $(wanted_pkgs); do
    case "$p" in
      dig) checks+=(dig) ;;
      psql) checks+=(psql) ;;
      python) checks+=(python3); [ "$PKG" = dnf ] && command -v python3.12 >/dev/null 2>&1 && checks+=(python3.12) ;;
    esac
  done

  echo
  echo "Tracks: $(selected_tracks)"
  printf '%-17s %-8s %s\n' TOOL STATUS VERSION
  for t in $(printf '%s\n' "${checks[@]}" | awk '!seen[$0]++'); do
    if command -v "$t" >/dev/null 2>&1; then
      v="$(version_of "$t" 2>/dev/null | tr -s ' ' | head -c 70 || true)"
      status=OK
    else
      v="not found"; status=MISSING; failed=1
    fi
    printf '%-17s %-8s %s\n' "$t" "$status" "$v"
  done
  if command -v docker >/dev/null 2>&1; then
    if docker compose version >/dev/null 2>&1; then
      printf '%-17s %-8s %s\n' "docker compose" OK "$(docker compose version 2>/dev/null | head -c 70)"
    else
      printf '%-17s %-8s %s\n' "docker compose" MISSING "plugin not found"; failed=1
    fi
  fi
  if [ -f "$CHART_DIR/prometheus-$PROM_CHART_VERSION.tgz" ]; then
    printf '%-17s %-8s %s\n' "prometheus chart" OK "$CHART_DIR/prometheus-$PROM_CHART_VERSION.tgz"
  else
    printf '%-17s %-8s %s\n' "prometheus chart" MISSING "$CHART_DIR/prometheus-$PROM_CHART_VERSION.tgz"; failed=1
  fi
  echo
  echo "Not checked here: Python packages (students install them in their own virtualenv)."
  return "$failed"
}

# ------------------------------------------------------------------- main ---

if [ "$CHECK_ONLY" -eq 1 ]; then
  report && exit 0 || exit 1
fi

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo $0 ...). Use --check to only report versions."
mkdir -p "$PREFIX"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

exec > >(tee -a "$LOG") 2>&1
log "=== install-capstone-tools.sh on $(hostname) ($PKG, $ARCH), tracks: $(selected_tracks)"

if [ "$SKIP_PACKAGES" -eq 0 ]; then
  install_packages
fi
command -v jq >/dev/null 2>&1 || die "jq is required to read GitHub releases. Install it, or run without --skip-packages."

FAILED=()
if [ "$SKIP_CORE" -eq 0 ]; then
  install_docker         || FAILED+=(docker)
  add_docker_users
  install_k3d            || FAILED+=(k3d)
  install_kubectl        || FAILED+=(kubectl)
  install_helm           || FAILED+=(helm)
  install_ansible        || FAILED+=(ansible)
  install_tool prometheus || FAILED+=(prometheus)
  cache_prometheus_chart || FAILED+=(prometheus-chart)
else
  log "Skipping core tools (--skip-core)."
fi

for tool in $(wanted_tools); do
  install_tool "$tool" || FAILED+=("$tool")
done

report_ok=0
report || report_ok=1
if [ "${#FAILED[@]}" -gt 0 ]; then
  warn "These could not be installed: ${FAILED[*]}. The reason is above each FAILED line. Full log: $LOG"
  exit 1
elif [ "$report_ok" -ne 0 ]; then
  warn "Some tools are missing; see the table above. Full log: $LOG"
  exit 1
fi
log "Done. Full log: $LOG"
