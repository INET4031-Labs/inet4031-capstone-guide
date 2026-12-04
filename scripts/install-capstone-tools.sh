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
