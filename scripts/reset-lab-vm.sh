#!/usr/bin/env bash
# reset-lab-vm.sh - return an INET4031 lab VM to a clean slate between teams.
#
# Removes what students create while working through the labs and capstone tracks:
#   - kubectl port-forward / proxy and k6 processes
#   - every k3d cluster (and everything deployed inside it)
#   - workloads students added to a native k3s install (k3s itself stays installed)
#   - every Docker container, volume, and custom network
#   - Docker images built on this VM (images pulled from a registry are kept)
#   - Docker build cache
#   - known lab leftovers in /tmp
#   - per-user tool state: track venvs, ~/.kube, Helm/Trivy/pre-commit/pip caches, ~/deploy.log
#
# Keeps: installed tools (k3d, kubectl, helm, k6, restic, trivy, ...), pulled base images,
# Docker and firewall configuration, k3s itself, and students' repo clones.
#
# Usage:
#   sudo ./reset-lab-vm.sh          dry run: lists everything it would remove, changes nothing
#   sudo ./reset-lab-vm.sh --yes    removes it, and logs every action to /root/reset-lab-vm-<time>.log

set -uo pipefail
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

YES=0
for arg in "$@"; do
    case "$arg" in
        --yes|-y) YES=1 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg (use --yes, or --help)"; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this with sudo: sudo $0 $*"
    exit 1
fi
if ! command -v docker >/dev/null 2>&1; then
    echo "docker not found on PATH"
    exit 1
fi

# Leftovers named in the labs and track READMEs
TRACK_VENVS=(data-science-venv ml-ai-venv devsecops-pm-venv networking-cloud-venv cybersecurity-governance-venv)
HOME_ITEMS=(.kube .config/helm .cache/helm .local/share/helm .cache/trivy .cache/pre-commit .cache/pip deploy.log)
TMP_GLOBS=(/tmp/infer.tar /tmp/restore /tmp/restore-* /tmp/kompose-test /tmp/team*.yaml /tmp/kc-*.yaml
           /tmp/compose.bak /tmp/week-2-team* /tmp/k6.tar.gz /tmp/k6-v* /tmp/restic /tmp/restic.bz2)
PORT_PATTERN=':(80[89][0-9]|909[0-9]|919[0-9]|929[0-9]|930[0-9]) '

LOG="/root/reset-lab-vm-$(date +%Y%m%d-%H%M%S).log"
if [ "$YES" -eq 1 ]; then
    echo "Logging to $LOG"
    : > "$LOG"
else
    echo "DRY RUN: nothing will be changed. Rerun with --yes to remove the items below."
fi

run() {
    if [ "$YES" -eq 1 ]; then
        echo "  + $*" | tee -a "$LOG"
        "$@" >>"$LOG" 2>&1 || echo "    (failed - see $LOG)"
    else
        echo "  would run: $*"
    fi
}
section() { echo; echo "== $*"; }
none() { echo "  nothing to remove"; }

# ---------------------------------------------------------------------------
section "1. Port-forwards, proxies, and load tests (all users)"
mapfile -t PIDS < <(pgrep -f 'kubectl (port-forward|proxy)|k6 run' || true)
if [ "${#PIDS[@]}" -gt 0 ]; then
    ps -o pid=,user=,args= -p "$(IFS=,; echo "${PIDS[*]}")" | sed 's/^/  /'
    run kill "${PIDS[@]}"
else
    none
fi

# ---------------------------------------------------------------------------
section "2. k3d clusters (deletes everything inside them)"
if command -v k3d >/dev/null 2>&1; then
    mapfile -t CLUSTERS < <(k3d cluster list --no-headers 2>/dev/null | awk '{print $1}')
    if [ "${#CLUSTERS[@]}" -gt 0 ]; then
        for c in "${CLUSTERS[@]}"; do
            echo "  cluster: $c"
            run k3d cluster delete "$c"
        done
    else
        none
    fi
else
    echo "  k3d not installed - skipping"
fi

# ---------------------------------------------------------------------------
section "3. Native k3s workloads (k3s itself stays installed)"
if systemctl is-active --quiet k3s 2>/dev/null && command -v k3s >/dev/null 2>&1; then
    mapfile -t NS < <(k3s kubectl get ns -o name 2>/dev/null \
        | grep -vE '^namespace/(default|kube-system|kube-public|kube-node-lease)$' || true)
    if [ "${#NS[@]}" -gt 0 ]; then
        printf '  %s\n' "${NS[@]}"
        run k3s kubectl delete "${NS[@]}" --wait=true --timeout=180s
    fi
    echo "  everything students created in the default namespace:"
    k3s kubectl get deploy,sts,ds,job,cronjob,svc,pvc,networkpolicy,hpa,pdb,ingress,role,rolebinding,serviceaccount,secret,configmap \
        -n default --no-headers 2>/dev/null | awk '{print "    " $1}'
    # The kubernetes Service, default ServiceAccount, and kube-root-ca.crt ConfigMap are recreated automatically.
    run k3s kubectl delete deploy,sts,ds,job,cronjob,svc,pvc,networkpolicy,hpa,pdb,ingress,role,rolebinding,serviceaccount,secret,configmap \
        -n default --all --wait=true --timeout=180s
    run k3s kubectl delete pv --all --wait=true --timeout=120s
    echo "  note: images imported with 'k3s ctr images import' are left in place"
else
    echo "  k3s not running on this VM - skipping"
fi

# ---------------------------------------------------------------------------
section "4. Docker containers (Compose stacks, k3d leftovers, anything else)"
mapfile -t CTRS < <(docker ps -aq)
if [ "${#CTRS[@]}" -gt 0 ]; then
    docker ps -a --format '  {{.Names}}  ({{.Image}}, {{.Status}})'
    [ "$YES" -eq 0 ] && echo "  (k3d node containers in this list are removed by step 2)"
    run docker rm -f "${CTRS[@]}"
else
    none
fi

# ---------------------------------------------------------------------------
section "5. Docker volumes (database data, MinIO data, k3d image volumes)"
mapfile -t VOLS < <(docker volume ls -q)
if [ "${#VOLS[@]}" -gt 0 ]; then
    printf '  %s\n' "${VOLS[@]}"
    run docker volume rm -f "${VOLS[@]}"
else
    none
fi

# ---------------------------------------------------------------------------
section "6. Docker custom networks"
mapfile -t NETS < <(docker network ls --filter type=custom --format '{{.Name}}')
if [ "${#NETS[@]}" -gt 0 ]; then
    printf '  %s\n' "${NETS[@]}"
    run docker network rm "${NETS[@]}"
else
    none
fi

# ---------------------------------------------------------------------------
section "7. Images built on this VM (pulled base images are kept)"
# A pulled image has a registry digest; an image built or tagged locally has none.
mapfile -t BUILT < <(docker image ls -q --no-trunc | sort -u | while read -r id; do
    [ "$(docker image inspect -f '{{len .RepoDigests}}' "$id" 2>/dev/null)" = "0" ] && echo "$id"
done)
if [ "${#BUILT[@]}" -gt 0 ]; then
    for id in "${BUILT[@]}"; do
        echo "  $(docker image inspect -f '{{join .RepoTags ", "}}' "$id" 2>/dev/null) ${id:7:12}"
    done
    run docker rmi -f "${BUILT[@]}"
else
    none
fi
echo "  dangling images and build cache:"
run docker image prune -f
run docker builder prune -af

# ---------------------------------------------------------------------------
section "8. Lab leftovers in /tmp"
shopt -s nullglob
TMP_FOUND=()
for g in "${TMP_GLOBS[@]}"; do
    for f in $g; do [ -e "$f" ] && TMP_FOUND+=("$f"); done
done
shopt -u nullglob
if [ "${#TMP_FOUND[@]}" -gt 0 ]; then
    printf '  %s\n' "${TMP_FOUND[@]}"
    run rm -rf "${TMP_FOUND[@]}"
else
    none
fi

# ---------------------------------------------------------------------------
section "9. Per-user tool state (repo clones are kept)"
while IFS=: read -r user _ uid _ _ home _; do
    [ "$uid" -ge 1000 ] 2>/dev/null && [ "$uid" -lt 65000 ] && [ -d "$home" ] || continue
    found=()
    for v in "${TRACK_VENVS[@]}"; do [ -e "$home/$v" ] && found+=("$home/$v"); done
    for i in "${HOME_ITEMS[@]}"; do [ -e "$home/$i" ] && found+=("$home/$i"); done
    if [ "${#found[@]}" -gt 0 ]; then
        echo "  $user:"
        printf '    %s\n' "${found[@]}"
        run rm -rf "${found[@]}"
    fi
    repos=$(ls -d "$home"/inet4031-* 2>/dev/null | tr '\n' ' ')
    [ -n "$repos" ] && echo "    kept (repo clones): $repos"
done < <(getent passwd)

# ---------------------------------------------------------------------------
section "10. Not removed - check these by hand"
found_cron=0
while IFS=: read -r user _ uid _; do
    [ "$uid" -ge 1000 ] 2>/dev/null && [ "$uid" -lt 65000 ] || continue
    if crontab -l -u "$user" 2>/dev/null | grep -qvE '^\s*(#|$)'; then
        echo "  $user has crontab entries (crontab -l -u $user)"
        found_cron=1
    fi
done < <(getent passwd)
[ "$found_cron" -eq 0 ] && echo "  no user crontab entries"

# ---------------------------------------------------------------------------
section "Result"
if [ "$YES" -eq 1 ]; then
    echo "  k3d clusters:  $(k3d cluster list --no-headers 2>/dev/null | wc -l)"
    echo "  containers:    $(docker ps -aq | wc -l)"
    echo "  volumes:       $(docker volume ls -q | wc -l)"
    echo "  lab ports still listening:"
    ss -ltnp 2>/dev/null | grep -E "$PORT_PATTERN" | sed 's/^/    /' || true
    ss -ltnp 2>/dev/null | grep -qE "$PORT_PATTERN" || echo "    none"
    echo
    docker system df
    echo
    free -h
    echo "Done. Full log: $LOG"
else
    echo "  Dry run finished. Review the list above, then rerun with: sudo $0 --yes"
fi
