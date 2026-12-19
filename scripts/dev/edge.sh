#!/usr/bin/env bash
# =============================================================================
#  The edge - one Traefik shared by every stack on this Docker host.
# =============================================================================
#  edge.sh up       start the edge if it is not running; register this stack
#                   with it
#  edge.sh attach   join the edge to this stack's network, with this stack's
#                   hostnames as aliases
#  edge.sh detach   leave this stack's network (before `compose down`)
#  edge.sh logs     follow the edge's log
#
#  Two modes, chosen by APP_STAGE in .env:
#
#    local                 mkcert certificates, dashboard at traefik.${DOMAIN},
#                          state in ~/.local/share/enu-edge
#    staging | production  Let's Encrypt, security headers and a rate limit on
#                          every request, no dashboard, state in /opt/enu-edge.
#                          A staging stack also registers its IP allowlist -
#                          refusing to start without one, because it is the dev
#                          stack and must not be public.
#
#  Why the edge joins each stack's network instead of each stack joining one
#  shared network: containers must reach https://app.${DOMAIN} the way a
#  browser does - the e2e runner, and the API delivering a webhook to
#  webhook-echo. Network aliases are what resolve those names inside Docker,
#  and an alias belongs to one container on one network. So the edge carries a
#  stack's aliases on that stack's network, and nowhere else.
#
#  The alternative, extra_hosts pointing at the host gateway, sends that traffic
#  out of Docker and back in through the host, where a firewall can drop it.
#  The failure looks like a TLS or routing bug, which is the worst kind.
#
#  The local domain is ${SLUG}.localhost (RFC 6761): browsers, curl and the
#  macOS resolver send *.localhost to loopback with no hosts entry. Inside a
#  container that matters for curl only: curl, libcurl and so PHP's curl map
#  every *.localhost to their own loopback without asking DNS, so they never
#  see the aliases below. Go (net.Resolver) and Node (dns.lookup, fetch) do ask
#  Docker's DNS and reach the edge. A service that must call another one with
#  curl uses the service name (http://api:8080), not the public dev hostname.
#
#  See .ai/platform/docs/dev-stack.md and .ai/platform/docs/deployment.md.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"

EDGE=enu-edge
# The one container that holds the Docker socket; Traefik asks it over TCP.
PROXY=enu-edge-socket-proxy

[ -f "$ROOT/.env" ] || die ".env is missing" "run: make env"
env_value() { sed -n "s/^$1=//p" "$ROOT/.env" | head -1; }
DOMAIN="$(env_value DOMAIN)"
STACK="$(env_value STACK)"; STACK="${STACK:-$(env_value PROJECT_SLUG)}"
STAGE="$(env_value APP_STAGE)"; STAGE="${STAGE:-local}"
[ -n "$DOMAIN" ] && [ -n "$STACK" ] || die "DOMAIN and STACK must be set in .env"
NET="${STACK}-net"

case "$STAGE" in
  local) MODE=local;  DEFAULT_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/enu-edge" ;;
  *)     MODE=server; DEFAULT_HOME=/opt/enu-edge ;;
esac
export EDGE_HOME="${EDGE_HOME:-$DEFAULT_HOME}"

# True when Traefik has been unable to reach the Docker socket since the edge
# container last started. Bounded by StartedAt so that the restart this
# triggers also clears the evidence, instead of firing on every later run.
edge_lost_docker() {
  local since
  since="$(docker inspect -f '{{.State.StartedAt}}' "$EDGE" 2>/dev/null)" || return 1
  # Through the proxy the same loss reads as the proxy failing upstream.
  grep -qE 'Cannot connect to the Docker daemon|Error response from daemon: .*(502|503)|socket-proxy:2375: connect' \
    < <(docker logs --since "$since" --tail 20 "$EDGE" 2>&1)
}

# Quiet when it works, and Docker's own words when it does not. Discarding the
# output and asking for the command to be run again by hand loses the reason
# for good: on a first run, where the image is still to be pulled, the second
# attempt succeeds and the first failure's cause is gone.
edge_compose_up() {
  local out
  if out="$(docker compose -f "$ROOT/docker/edge/compose.yml" up -d 2>&1)"; then return 0; fi
  printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -15 | sed 's/^/    /' >&2
  return 1
}
edge_state() { docker inspect -f '{{.State.Status}}' "$EDGE" 2>/dev/null; }
proxy_state() { docker inspect -f '{{.State.Status}}' "$PROXY" 2>/dev/null; }
edge_health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$EDGE" 2>/dev/null; }
on_network() { grep -qxF "$NET" < <(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$EDGE" 2>/dev/null | tr ' ' '\n'); }

# write_atomically <path> - stdin to <path> via a temp file, so Traefik's
# watcher never reads half a file.
write_atomically() {
  local tmp; tmp="$(mktemp "$(dirname "$1")/.$(basename "$1").XXXXXX")" || return 1
  cat > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$1"
}

# ── what this stack tells the edge ──────────────────────────────────────────
register_local() {
  local cert="$ROOT/docker/certs/local-cert.pem" key="$ROOT/docker/certs/local-key.pem"
  [ -f "$cert" ] && [ -f "$key" ] || die "no certificate for $DOMAIN" "run: make certs"
  mkdir -p "$EDGE_HOME/certs/$STACK"
  install -m 644 "$cert" "$EDGE_HOME/certs/$STACK/local-cert.pem"
  install -m 600 "$key"  "$EDGE_HOME/certs/$STACK/local-key.pem"

  write_atomically "$EDGE_HOME/dynamic/$STACK.yml" <<EOF
# GENERATED by scripts/dev/edge.sh for '$STACK' from $ROOT - do not edit.
tls:
  certificates:
    - certFile: /certs/$STACK/local-cert.pem
      keyFile: /certs/$STACK/local-key.pem
http:
  routers:
    $STACK-dashboard:
      rule: Host(\`traefik.$DOMAIN\`)
      entryPoints: [websecure]
      tls: {}
      service: api@internal
EOF
  log_ok "registered *.$DOMAIN with the edge (mkcert)"
}

register_server() {
  write_atomically "$EDGE_HOME/dynamic/_shared.yml" < "$ROOT/docker/edge/middlewares.yml"

  if [ "$STAGE" = staging ]; then
    local allow; allow="$(env_value STAGING_ALLOW_FROM | tr -d ' ')"
    [ -n "$allow" ] || die "STAGING_ALLOW_FROM is empty in .env" \
      "staging runs the dev stack - the profiler shows environment variables and Vite serves source files" \
      "it will not be exposed to everyone; set your IP (or a CIDR) and re-run"
    {
      printf "# GENERATED by scripts/dev/edge.sh for '%s' from %s - do not edit.\n" "$STACK" "$ROOT"
      printf "# Edit STAGING_ALLOW_FROM in that .env and run: make edge\n"
      printf "http:\n  middlewares:\n    %s-allow:\n      ipAllowList:\n        sourceRange:\n" "$STACK"
      tr ',' '\n' <<<"$allow" | sed '/^$/d; s/^/          - "/; s/$/"/'
    } | write_atomically "$EDGE_HOME/dynamic/$STACK.yml"
    log_ok "staging is reachable only from: $allow"
  else
    rm -f "$EDGE_HOME/dynamic/$STACK.yml"
    log_ok "registered $DOMAIN with the edge (Let's Encrypt)"
  fi
}

# render_static <dest> - the static config this mode wants.
render_static() {
  if [ "$MODE" = local ]; then
    cat "$ROOT/docker/edge/traefik.yml"
    return
  fi
  local email ca
  email="$(env_value LETSENCRYPT_EMAIL)"
  ca="$(env_value LE_CA_SERVER)"; ca="${ca:-https://acme-v02.api.letsencrypt.org/directory}"
  [ -n "$email" ] || die "LETSENCRYPT_EMAIL is empty in .env" \
    "ACME registration fails without it, and nothing gets a certificate"
  sed -e "s|__LETSENCRYPT_EMAIL__|$email|" -e "s|__LE_CA_SERVER__|$ca|" "$ROOT/docker/edge/traefik.server.yml"
}

# The access log's rotation: the script beside the log, one line in the deploy
# user's crontab. Not a systemd timer, which would need sudo on the server; this
# way every release brings it, to servers provisioned before it existed as well.
install_log_rotation() {
  local script="$EDGE_HOME/rotate-logs.sh" line current
  write_atomically "$script" < "$ROOT/docker/edge/rotate-logs.sh"
  line="5 0 * * * bash $script >> $EDGE_HOME/rotate-logs.log 2>&1"
  if ! command -v crontab >/dev/null 2>&1; then
    log_warn "no crontab on this host - $EDGE_HOME/logs/access.log will grow without limit (apt install cron)"
    return 0
  fi
  # "no crontab for <user>" is an empty one. Any other failure leaves it alone:
  # writing back what could not be read would erase the user's other lines.
  if ! current="$(LC_ALL=C crontab -l 2>&1)"; then
    case "$current" in
      *"no crontab"*) current="" ;;
      *) log_warn "could not read the crontab, log rotation not installed: $current"; return 0 ;;
    esac
  fi
  grep -qxF "$line" <<<"$current" && return 0
  { grep -vF "$script" <<<"$current" | sed '/./,$!d'; echo "$line"; } | crontab - \
    && log_ok "access log rotation installed (cron, daily)" \
    || log_warn "could not install the access log rotation in the crontab"
  return 0
}

# ── up ──────────────────────────────────────────────────────────────────────
cmd_up() {
  log_step "Edge - $EDGE ($MODE, $EDGE_HOME)"
  mkdir -p "$EDGE_HOME/dynamic" "$EDGE_HOME/certs" "$EDGE_HOME/acme" "$EDGE_HOME/logs" 2>/dev/null \
    || die "cannot create $EDGE_HOME" "on a server: sudo mkdir -p $EDGE_HOME && sudo chown \$USER $EDGE_HOME"

  # Two modes on one Docker host would mean a server edge serving mkcert
  # certificates, or a laptop requesting Let's Encrypt ones for .localhost names.
  local marker="$EDGE_HOME/mode"
  if [ -f "$marker" ] && [ "$(cat "$marker")" != "$MODE" ]; then
    die "the edge at $EDGE_HOME runs in $(cat "$marker") mode, and this stack needs $MODE" \
      "a local and a server stack cannot share one Docker host"
  fi
  echo "$MODE" > "$marker"

  if [ "$MODE" = local ]; then register_local; else register_server; fi

  local static="$EDGE_HOME/traefik.yml" rendered static_changed=0
  rendered="$(render_static)" || exit 1
  if [ "$rendered" != "$(cat "$static" 2>/dev/null)" ]; then
    printf '%s\n' "$rendered" | write_atomically "$static"
    static_changed=1
  fi
  if [ "$MODE" = server ]; then
    touch "$EDGE_HOME/acme/acme.json" && chmod 600 "$EDGE_HOME/acme/acme.json"
    install_log_rotation
  fi

  # The edge's definition in the repo against the one the running edge was
  # made from - compose's own hash of the service, which it stamps on the
  # container. A running edge is recreated when the two differ; leaving it
  # alone means a Traefik bump never reaches a host that already has an edge (a
  # server included, where a patch release is usually a security fix), and an
  # edge from before the socket proxy would keep the raw Docker socket - or,
  # merely restarted, come back on a network without the proxy and see nothing.
  local want_image have_image want_hash have_hash
  # --images lists the service's dependencies too, in no fixed order.
  want_image="$(docker compose -f "$ROOT/docker/edge/compose.yml" config --images traefik 2>/dev/null | grep -m1 traefik)"
  have_image="$(docker inspect -f '{{.Config.Image}}' "$EDGE" 2>/dev/null)"
  want_hash="$(docker compose -f "$ROOT/docker/edge/compose.yml" config --hash traefik 2>/dev/null | awk '{print $2}')"
  have_hash="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$EDGE" 2>/dev/null)"

  case "$(edge_state)" in
    running)
      if { [ -n "$want_image" ] && [ "$want_image" != "$have_image" ]; } \
         || { [ -n "$want_hash" ] && [ "$want_hash" != "$have_hash" ]; } \
         || [ "$(proxy_state)" != running ]; then
        if [ "$want_image" != "$have_image" ]; then
          log_warn "the edge runs $have_image, the repo pins $want_image - recreating it (every stack on this host blinks)"
        else
          log_warn "the edge's definition changed (docker/edge/compose.yml) - recreating it (every stack on this host blinks)"
        fi
        # A new container keeps none of the old one's network attachments, and
        # each stack attached itself with its own aliases (cmd_attach). Without
        # this, every stack on the host answers 000 until its next `make up`.
        local saved
        saved="$(docker inspect -f '{{range $n, $v := .NetworkSettings.Networks}}{{$n}}{{range $v.Aliases}} {{.}}{{end}}{{println}}{{end}}' "$EDGE")"
        edge_compose_up || die "could not recreate $EDGE on $want_image" "run: EDGE_HOME=$EDGE_HOME docker compose -f docker/edge/compose.yml up -d"
        reattach "$saved"
      elif [ "$static_changed" -eq 1 ]; then
        log_warn "the edge's static config changed - restarting it (every stack on this host blinks)"
        docker restart "$EDGE" >/dev/null || die "could not restart $EDGE"
      elif edge_lost_docker; then
        # Restarting the Docker daemon (Docker Desktop, a host reboot) replaces
        # the socket the edge has mounted. The container comes back "healthy",
        # Traefik keeps its file routes, and every stack answers 404 because the
        # docker provider can no longer see a single container.
        log_warn "the edge lost its connection to Docker (the daemon was restarted) - restarting it"
        docker restart "$PROXY" "$EDGE" >/dev/null || die "could not restart $PROXY and $EDGE"
      else
        log_skip "$EDGE already running ($have_image)"
      fi
      ;;
    *)
      # Name who holds the ports: "port is already allocated" from Docker says
      # nothing about which of a dozen containers to stop.
      local holder
      holder="$(docker ps --filter publish=443 --format '{{.Names}}' | grep -vxF "$EDGE" | head -1)"
      if [ -n "$holder" ]; then
        die "port 443 is held by the container '$holder'" \
          "the edge needs 80 and 443 for itself; stop that container first: docker stop $holder" \
          "(usually another project's own Traefik - see troubleshooting.md)"
      fi
      edge_compose_up || die "the edge did not start" "run: EDGE_HOME=$EDGE_HOME docker compose -f docker/edge/compose.yml up -d"
      ;;
  esac

  local i=0 state
  while [ "$i" -lt 60 ]; do
    state="$(edge_health)"
    [ "$state" = healthy ] && { log_ok "$EDGE (healthy)"; return 0; }
    [ "$state" = exited ] && die "$EDGE exited" "inspect: docker logs $EDGE"
    sleep 1; i=$((i + 1))
  done
  die "$EDGE did not become healthy within 60s (last state: ${state:-unknown})" "inspect: docker logs $EDGE"
}

# reattach <saved> - reconnect the edge to every network in <saved>, one line
# per network: "<network> <alias> <alias>...", as read from the old container.
reattach() {
  local net rest a args attached
  attached="$(docker inspect -f '{{range $n, $v := .NetworkSettings.Networks}}{{$n}} {{end}}' "$EDGE")"
  while read -r net rest; do
    [ -n "$net" ] || continue
    case " $attached " in *" $net "*) continue ;; esac   # compose re-created its own
    docker network inspect "$net" >/dev/null 2>&1 || { log_warn "network $net is gone - not reattaching"; continue; }
    args=()
    for a in $rest; do args+=(--alias "$a"); done
    if docker network connect "${args[@]}" "$net" "$EDGE" >/dev/null 2>&1; then
      log_ok "reattached $EDGE to $net"
    else
      log_warn "could not reattach $EDGE to $net - run \`make up\` in that stack"
    fi
  done <<<"$1"
}

# ── attach ──────────────────────────────────────────────────────────────────
cmd_attach() {
  [ -n "$(edge_state)" ] || die "$EDGE does not exist" "run: make edge"
  docker network inspect "$NET" >/dev/null 2>&1 || die "network $NET does not exist" "run: make up"

  # Always reconnect: aliases are fixed at connect time, so an attachment made
  # before `make init` changed the domain would keep answering to the old one.
  on_network && docker network disconnect "$NET" "$EDGE" >/dev/null 2>&1

  local aliases=() h
  for h in "$DOMAIN" "www.$DOMAIN" app manager api mail webhook-echo traefik; do
    case "$h" in *.*) aliases+=(--alias "$h") ;; *) aliases+=(--alias "$h.$DOMAIN") ;; esac
  done
  docker network connect "${aliases[@]}" "$NET" "$EDGE" \
    || die "could not attach $EDGE to $NET"
  log_ok "$EDGE answers for *.$DOMAIN on $NET"
}

# ── detach ──────────────────────────────────────────────────────────────────
cmd_detach() {
  # Compose cannot remove a network that still has the edge on it, and reports
  # it as a warning that is easy to miss - then the next `up` reuses a network
  # nobody meant to keep.
  if on_network; then
    docker network disconnect "$NET" "$EDGE" >/dev/null 2>&1 && log_ok "$EDGE left $NET"
  fi
  return 0
}

case "${1:-}" in
  up)     cmd_up ;;
  attach) cmd_attach ;;
  detach) cmd_detach ;;
  logs)   exec docker logs -f --tail=100 "$EDGE" ;;
  *)      die "usage: edge.sh up|attach|detach|logs" ;;
esac
