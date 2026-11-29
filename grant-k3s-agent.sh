#!/usr/bin/env bash
#
# grant-k3s-agent.sh — temporary, scoped k3s API access for a local AI agent.
#
# Two independent layers:
#
#   1. Transport: an SSH tunnel you open yourself (this script does not open it).
#      Loopback 6443 is already reachable on the server; nftables needs no change.
#
#   2. Identity: a ServiceAccount in a dedicated namespace, bound to a Role
#      (read-only by default), plus a short-lived token. The agent gets a
#      kubeconfig containing only that token.
#
# A leaked kubeconfig is worth exactly the bound permissions and dies at the
# token's expiry (or when the ServiceAccount is deleted). It is *not* an
# isolation boundary if the agent runs as the same Unix user as you: that user
# can read ~/.kube/config and ~/.ssh regardless. Run the agent as a separate
# user or in a container if you need the boundary to be real.
#
# The tunnel carries no identity, so one tunnel on one local port serves any
# number of concurrent grants; only the tokens differ. The local port is 6443,
# the same as the Ansible-fetched ~/.kube/k3s-kubeconfig, so one tunnel also
# serves the admin kubeconfig: only the right-hand port is the API's real port.
#
# Usage:
#   ./grant-k3s-agent.sh <name> [options]
#   ./grant-k3s-agent.sh revoke <name> [options]
#   ./grant-k3s-agent.sh revoke --all [--purge] [--dry-run]
#
# Grant options:
#   -n, --namespace NS   namespace to grant access to (default: agent-<name>)
#   -d, --duration D     token lifetime (default: 2h, minimum: 10m)
#       --write          allow writes (default: read-only)
#       --readonly       explicit read-only (the default)
#       --port PORT      local end of the SSH tunnel (default: 6443)
#       --out DIR        where to write the kubeconfig
#                        (default: ~/.local/state/k3s-agent-grants/<name>-<ns>)
#       --kubeconfig F   admin kubeconfig to use (default: $KUBECONFIG / ~/.kube/config)
#       --ca-file F      cluster CA PEM, if it cannot be read from the kubeconfig
#       --ssh-target T   printed in the tunnel command (default: root@193.181.212.97)
#
# Revoke options:
#   -n, --namespace NS   namespace used for the grant
#       --out DIR        output directory used for the grant
#       --purge          also delete the namespace (only if this script created it)
#       --force          allow --purge on a namespace this script did not create
#       --all            revoke every labelled grant, in every namespace
#       --dry-run        with --all, print what would be deleted
#
# Examples:
#   ./grant-k3s-agent.sh claude
#   ./grant-k3s-agent.sh claude -n wallabag --duration 1h
#   ./grant-k3s-agent.sh builder --write
#   ./grant-k3s-agent.sh revoke claude --purge
#
set -euo pipefail

PROG=${0##*/}
SELF=$0
if [[ $SELF != */* ]]; then
	SELF=$(command -v -- "$SELF" 2>/dev/null || printf '%s' "$SELF")
fi
SELF_DIR=$(cd -- "$(dirname "$SELF")" 2>/dev/null && pwd) || SELF_DIR=.
SELF=$SELF_DIR/$(basename "$SELF")
DEFAULT_PORT=6443
DEFAULT_SSH_TARGET='root@193.181.212.97'
MANAGED_BY='k3s-agent-grant'

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$PROG" "$*" >&2; }

usage() {
	cat <<'EOF'
Temporary, scoped k3s API access for a local AI agent.

  grant-k3s-agent.sh <name> [options]
  grant-k3s-agent.sh revoke <name> [options]
  grant-k3s-agent.sh revoke --all [--purge] [--dry-run]

Grant options:
  -n, --namespace NS   namespace to grant access to (default: agent-<name>)
  -d, --duration D     token lifetime (default: 2h, minimum: 10m)
      --write          allow writes (default: read-only)
      --readonly       explicit read-only (the default)
      --port PORT      local end of the SSH tunnel (default: 6443)
      --out DIR        where to write the kubeconfig
      --kubeconfig F   admin kubeconfig to use
      --ca-file F      cluster CA PEM, if not readable from the kubeconfig
      --ssh-target T   host shown in the tunnel command

Revoke options:
  -n, --namespace NS   namespace used for the grant
      --out DIR        output directory used for the grant
      --purge          also delete the namespace (only if this script created it)
      --force          allow --purge on a namespace this script did not create
      --all            revoke every labelled grant, in every namespace
      --dry-run        with --all, print what would be deleted

The SSH tunnel is not opened by this script; run the command it prints.
EOF
}

valid_label() {
	local v=$1
	[[ $v =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] && ((${#v} <= 63))
}

# Seconds in a Go-style duration ("30m", "2h", "1h30m"); returns 1 if it does
# not parse. Fractional parts are truncated, which only makes the 10m floor
# check stricter, never looser.
duration_seconds() {
	local d=$1 total=0 num unit
	[[ -n $d ]] || return 1
	while [[ -n $d ]]; do
		if [[ $d =~ ^([0-9]+)(\.[0-9]+)?(ns|us|µs|ms|s|m|h)(.*)$ ]]; then
			num=$((10#${BASH_REMATCH[1]}))
			unit=${BASH_REMATCH[3]}
			d=${BASH_REMATCH[4]}
			case $unit in
			h) total=$((total + num * 3600)) ;;
			m) total=$((total + num * 60)) ;;
			s) total=$((total + num)) ;;
			*) : ;;
			esac
		else
			return 1
		fi
	done
	printf '%s' "$total"
}

require_kubectl() {
	command -v kubectl >/dev/null 2>&1 || die "kubectl not found in PATH"
}

ACTION=grant
NAME=
NS=
DURATION=2h
PORT=$DEFAULT_PORT
OUT=
ADMIN_KUBECONFIG=
CA_FILE=
MODE=read-only
PURGE=0
FORCE=0
ALL=0
DRY_RUN=0
SSH_TARGET=${K3S_AGENT_SSH_TARGET:-$DEFAULT_SSH_TARGET}

case ${1:-} in
	grant | revoke)
		ACTION=$1
		shift
		;;
	-h | --help | help | '')
		usage
		exit 0
		;;
esac

while (($# > 0)); do
	case $1 in
	-n | --namespace)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		NS=$2
		shift 2
		;;
	-d | --duration)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		DURATION=$2
		shift 2
		;;
	--port)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		PORT=$2
		shift 2
		;;
	--out)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		OUT=$2
		shift 2
		;;
	--kubeconfig)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		ADMIN_KUBECONFIG=$2
		shift 2
		;;
	--ca-file)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		CA_FILE=$2
		shift 2
		;;
	--ssh-target)
		[[ $# -ge 2 ]] || die "$1 needs a value"
		SSH_TARGET=$2
		shift 2
		;;
	--write)
		MODE=write
		shift
		;;
	--readonly)
		MODE=read-only
		shift
		;;
	--purge)
		PURGE=1
		shift
		;;
	--force)
		FORCE=1
		shift
		;;
	--all)
		ALL=1
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	--)
		shift
		break
		;;
	-*)
		die "unknown option: $1 (try --help)"
		;;
	*)
		[[ -z $NAME ]] || die "unexpected argument: $1"
		NAME=$1
		shift
		;;
	esac
done

if ((ALL)); then
	[[ $ACTION == revoke ]] || die "--all only applies to revoke"
	[[ -z $NAME ]] || die "--all does not take a <name>"
	[[ -z $NS ]] || die "--all cannot be combined with --namespace"
else
	[[ -n $NAME ]] || die "missing <name> (try --help)"
	valid_label "$NAME" || die "invalid name '$NAME': expected a lowercase DNS label (a-z, 0-9, '-')"
	: "${NS:=agent-$NAME}"
	valid_label "$NS" || die "invalid namespace '$NS': expected a lowercase DNS label"
fi

if [[ $ACTION == grant && $PURGE -eq 1 ]]; then
	die "--purge only applies to revoke"
fi

# Reject an unusable token lifetime before touching the cluster: the API server
# refuses expirations under 10 minutes, and otherwise leaves a half-made grant
# behind (namespace and ServiceAccount, no kubeconfig).
if [[ $ACTION == grant ]]; then
	if seconds=$(duration_seconds "$DURATION"); then
		((seconds >= 600)) ||
			die "duration '$DURATION' is below the Kubernetes minimum of 10m"
	else
		die "invalid duration '$DURATION' (examples: 30m, 2h, 1h30m)"
	fi
fi

if [[ -z $OUT ]]; then
	OUT="${K3S_AGENT_OUT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/k3s-agent-grants}"
	if ((!ALL)); then
		OUT="${OUT%/}/$NAME-$NS"
	fi
fi

if [[ -n $ADMIN_KUBECONFIG ]]; then
	[[ -r $ADMIN_KUBECONFIG ]] || die "kubeconfig not readable: $ADMIN_KUBECONFIG"
	export KUBECONFIG=$ADMIN_KUBECONFIG
fi

require_kubectl

can_i() {
	# $1 verb, $2 resource — asked as the agent's ServiceAccount.
	kubectl auth can-i "$1" "$2" -n "$NS" \
		--as="system:serviceaccount:$NS:$NAME" 2>/dev/null || true
}

read_cluster_ca() {
	local data file
	data=$(kubectl config view --raw --minify \
		-o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null || true)
	if [[ -n $data ]]; then
		printf '%s' "$data"
		return 0
	fi
	file=$(kubectl config view --raw --minify \
		-o jsonpath='{.clusters[0].cluster.certificate-authority}' 2>/dev/null || true)
	if [[ -n $file && -r $file ]]; then
		base64 <"$file" | tr -d '\n'
		return 0
	fi
	return 1
}

b64_decode() {
	local data=$1
	printf '%s' "$data" | base64 -d 2>/dev/null && return 0
	printf '%s' "$data" | base64 -D 2>/dev/null && return 0
	printf '%s' "$data" | base64 --decode 2>/dev/null && return 0
	return 1
}

# `kubectl create token` returns a JWT. Its `exp` claim is the authoritative
# expiry, so no duration parsing or date arithmetic is needed.
token_exp_epoch() {
	local payload pad json
	payload=$(printf '%s' "$1" | cut -d. -f2 | tr '_-' '/+')
	[[ -n $payload ]] || return 1
	pad=$(((4 - ${#payload} % 4) % 4))
	while ((pad > 0)); do
		payload+="="
		pad=$((pad - 1))
	done
	json=$(b64_decode "$payload") || return 1
	printf '%s' "$json" | sed -n 's/.*"exp":\([0-9]\{1,\}\).*/\1/p'
}

format_epoch() {
	local e=$1
	if date -u -d "@$e" '+%Y-%m-%d %H:%M UTC' >/dev/null 2>&1; then
		date -u -d "@$e" '+%Y-%m-%d %H:%M UTC'
	elif date -u -r "$e" '+%Y-%m-%d %H:%M UTC' >/dev/null 2>&1; then
		date -u -r "$e" '+%Y-%m-%d %H:%M UTC'
	else
		printf 'epoch %s' "$e"
	fi
}

# A grant may target an existing namespace (hermes, wallabag, ...). Only objects
# this script labelled are ever deleted; anything else is left alone.
#
# Read the label off the object itself. Do not combine a resource name with -l:
# kubectl routes a selector to a list request and rejects `get kind name -l ...`
# with "selectors and the all flag cannot be used when passing resource/name
# arguments", which a `2>/dev/null` silently turns into "unlabelled".
resource_is_managed() { # kind name, namespaced in $NS
	local v
	v=$(kubectl -n "$NS" get "$1" "$2" \
		-o go-template='{{index .metadata.labels "app.kubernetes.io/managed-by"}}' 2>/dev/null || true)
	[[ $v == "$MANAGED_BY" ]]
}

ns_is_managed() {
	local v
	v=$(kubectl get namespace "$NS" \
		-o go-template='{{index .metadata.labels "app.kubernetes.io/managed-by"}}' 2>/dev/null || true)
	[[ $v == "$MANAGED_BY" ]]
}

delete_if_managed() { # kind name
	local kind=$1 name=$2
	if ! kubectl -n "$NS" get "$kind" "$name" >/dev/null 2>&1; then
		return 0
	fi
	if resource_is_managed "$kind" "$name"; then
		kubectl -n "$NS" delete "$kind" "$name" >&2
	else
		log "leaving $kind/$name in $NS: not created by this script"
	fi
}

do_grant() {
	local token ca

	log "namespace=$NS serviceaccount=$NAME mode=$MODE duration=$DURATION"

	if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
		kubectl create namespace "$NS" >&2
		kubectl label namespace "$NS" "app.kubernetes.io/managed-by=$MANAGED_BY" >/dev/null
	fi

	if kubectl -n "$NS" get serviceaccount "$NAME" >/dev/null 2>&1; then
		resource_is_managed serviceaccount "$NAME" ||
			die "serviceaccount $NS/$NAME already exists and was not created by this script; choose a different <name>"
	else
		kubectl -n "$NS" create serviceaccount "$NAME" >&2
		kubectl -n "$NS" label serviceaccount "$NAME" "app.kubernetes.io/managed-by=$MANAGED_BY" >/dev/null
	fi

	# RoleBinding.roleRef is immutable: replace the binding rather than patch it
	# so a grant can switch between read-only and write.
	if kubectl -n "$NS" get rolebinding "$NAME-access" >/dev/null 2>&1; then
		resource_is_managed rolebinding "$NAME-access" ||
			die "rolebinding $NS/$NAME-access already exists and was not created by this script"
		kubectl -n "$NS" delete rolebinding "$NAME-access" >/dev/null
	fi

	if [[ $MODE == write ]]; then
		if [[ $NS != "agent-$NAME" ]]; then
			log "warning: --write into an existing namespace ($NS);"
			log "warning: any pod the agent creates can mount that namespace's other ServiceAccounts"
		fi

		kubectl -n "$NS" apply -f - >&2 <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $NAME-work
  namespace: $NS
  labels:
    app.kubernetes.io/managed-by: $MANAGED_BY
rules:
  - apiGroups: [""]
    resources:
      - pods
      - pods/log
      - pods/exec
      - pods/attach
      - pods/portforward
      - pods/status
      - services
      - endpoints
      - configmaps
      - events
      - persistentvolumeclaims
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["apps"]
    resources:
      - deployments
      - deployments/scale
      - replicasets
      - statefulsets
      - statefulsets/scale
      - daemonsets
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["batch"]
    resources: [jobs, cronjobs]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["networking.k8s.io"]
    resources: [ingresses, networkpolicies]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["autoscaling"]
    resources: [horizontalpodautoscalers]
    verbs: [get, list, watch, create, update, patch, delete]
EOF

		kubectl -n "$NS" apply -f - >&2 <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $NAME-access
  namespace: $NS
  labels:
    app.kubernetes.io/managed-by: $MANAGED_BY
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $NAME-work
subjects:
  - kind: ServiceAccount
    name: $NAME
    namespace: $NS
EOF

		# The namespace's default SA must not be mountable by pods the agent creates.
		kubectl -n "$NS" patch serviceaccount default \
			-p '{"automountServiceAccountToken": false}' >/dev/null 2>&1 || true
	else
		kubectl -n "$NS" delete role "$NAME-work" --ignore-not-found >/dev/null

		kubectl -n "$NS" apply -f - >&2 <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $NAME-access
  namespace: $NS
  labels:
    app.kubernetes.io/managed-by: $MANAGED_BY
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: view
subjects:
  - kind: ServiceAccount
    name: $NAME
    namespace: $NS
EOF
	fi

	if ! token=$(kubectl -n "$NS" create token "$NAME" --duration "$DURATION"); then
		die "could not mint a token; the grant objects are left in $NS (run: $SELF revoke $NAME --namespace $NS)"
	fi

	if [[ -n $CA_FILE ]]; then
		[[ -r $CA_FILE ]] || die "CA file not readable: $CA_FILE"
		ca=$(base64 <"$CA_FILE" | tr -d '\n')
	else
		ca=$(read_cluster_ca) || die "cannot read the cluster CA from the admin kubeconfig; pass --ca-file"
	fi

	umask 077
	mkdir -p "$OUT"
	chmod 700 "$OUT"
	cat >"$OUT/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: k3s-agent
    cluster:
      server: https://127.0.0.1:$PORT
      certificate-authority-data: "$ca"
users:
  - name: $NAME
    user:
      token: "$token"
contexts:
  - name: $NS
    context:
      cluster: k3s-agent
      user: $NAME
      namespace: $NS
current-context: $NS
preferences: {}
EOF
	chmod 600 "$OUT/kubeconfig"

	local pods secrets deployments nodes exp_epoch expires ns_note revoke_flags
	pods=$(can_i get pods)
	secrets=$(can_i get secrets)
	deployments=$(can_i create deployments)
	nodes=$(can_i list nodes)

	exp_epoch=$(token_exp_epoch "$token" || true)
	if [[ -n $exp_epoch ]] && expires=$(format_epoch "$exp_epoch"); then
		:
	else
		expires=unknown
	fi

	if ns_is_managed; then
		ns_note=""
		revoke_flags=" --purge"
	else
		ns_note=" (existing; revoke leaves it in place)"
		revoke_flags=""
	fi

	cat <<EOF

Granted ${MODE} access as ${NS}/${NAME}.

  kubeconfig:  $OUT/kubeconfig
  namespace:   $NS$ns_note
  mode:        $MODE
  valid for:   $DURATION
  expires at:  $expires

Keep this tunnel open in another terminal:

  ssh -N -o ExitOnForwardFailure=yes -L $PORT:127.0.0.1:6443 $SSH_TARGET

Give the agent only this:

  export KUBECONFIG=$OUT/kubeconfig
  kubectl -n $NS get pods

Scope check (get pods=$pods, get secrets=$secrets, create deployments=$deployments, list nodes=$nodes):

  kubectl auth can-i --list -n $NS --as=system:serviceaccount:$NS:$NAME

Revoke:

  $SELF revoke $NAME --namespace $NS$revoke_flags

EOF
}

count_lines() { printf '%s\n' "$1" | awk 'NF{n++} END{print n+0}'; }

delete_namespaced_all() { # kind, newline-separated ns/name
	local kind=$1 ns name
	while IFS=/ read -r ns name; do
		[[ -n $ns && -n $name ]] || continue
		if ((DRY_RUN)); then
			log "would delete $kind $ns/$name"
		else
			kubectl -n "$ns" delete "$kind" "$name" --ignore-not-found >&2
		fi
	done <<<"$2"
}

do_revoke_all() {
	local sel="app.kubernetes.io/managed-by=$MANAGED_BY"
	local rbs roles sas nss name d legacy

	rbs=$(kubectl get rolebindings -A -l "$sel" \
		-o go-template='{{range .items}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}')
	roles=$(kubectl get roles -A -l "$sel" \
		-o go-template='{{range .items}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}')
	sas=$(kubectl get serviceaccounts -A -l "$sel" \
		-o go-template='{{range .items}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}')

	log "labelled grants: $(count_lines "$rbs") rolebinding(s), $(count_lines "$roles") role(s), $(count_lines "$sas") serviceaccount(s)"

	delete_namespaced_all rolebinding "$rbs"
	delete_namespaced_all role "$roles"
	delete_namespaced_all serviceaccount "$sas"

	nss=$(kubectl get namespaces -l "$sel" \
		-o go-template='{{range .items}}{{.metadata.name}}{{"\n"}}{{end}}')

	if ((PURGE)); then
		log "labelled namespaces: $(count_lines "$nss")"
		while read -r name; do
			[[ -n $name ]] || continue
			if ((DRY_RUN)); then
				log "would delete namespace $name"
			else
				kubectl delete namespace "$name" --ignore-not-found >&2
			fi
		done <<<"$nss"
	elif (($(count_lines "$nss") > 0)); then
		log "note: $(count_lines "$nss") labelled namespace(s) left in place (use --purge)"
	fi

	if [[ -d $OUT ]]; then
		for d in "$OUT"/*/; do
			[[ -f $d/kubeconfig ]] || continue
			if ((DRY_RUN)); then
				log "would remove ${d%/}"
			else
				rm -rf "$d"
				log "removed ${d%/}"
			fi
		done
	fi

	# Report only, never delete: namespaces from script versions that predate
	# the management label cannot be told apart from user-created ones.
	legacy=$(kubectl get namespaces -l '!app.kubernetes.io/managed-by' -o name 2>/dev/null |
		sed 's|^namespace/||' | grep '^agent-' || true)
	if [[ -n $legacy ]]; then
		log "note: unlabelled agent-* namespaces (review, not deleted):"
		while read -r name; do
			[[ -n $name ]] && log "  $name"
		done <<<"$legacy"
	fi
}

do_revoke() {
	if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
		log "namespace $NS is already absent; nothing to revoke in-cluster"
	elif ((PURGE)); then
		if ns_is_managed || ((FORCE)); then
			log "deleting namespace $NS (all contents)"
			kubectl delete namespace "$NS" --ignore-not-found >&2
		else
			die "refusing to delete namespace $NS: this script did not create it (use --force to override)"
		fi
	else
		delete_if_managed rolebinding "$NAME-access"
		delete_if_managed role "$NAME-work"
		delete_if_managed serviceaccount "$NAME"
	fi

	# Only delete a directory we can positively identify as a grant: it must
	# contain the kubeconfig this script wrote, and never be a dangerous root.
	if [[ -n $OUT && $OUT != "/" && $OUT != "$HOME" && -f $OUT/kubeconfig ]]; then
		rm -rf "$OUT"
		log "removed $OUT"
	elif [[ -d $OUT ]]; then
		log "not removing '$OUT': no kubeconfig inside; remove it by hand if it is a grant directory"
	fi

	log "revoked $NAME in $NS; outstanding tokens are invalid once the ServiceAccount is gone"
}

if [[ $ACTION == revoke ]]; then
	if ((ALL)); then
		do_revoke_all
	else
		do_revoke
	fi
else
	do_grant
fi
