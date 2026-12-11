#!/usr/bin/env bash
# =============================================================================
# Déverrouillage (Unseal) sécurisé & vérification du quorum HashiCorp Vault Raft HA
# Usage : bash scripts/vaultUnsealing.sh
# =============================================================================
set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

VAULT_NS="vault"
VAULT_PODS=("vault-0" "vault-1" "vault-2")
VAULT_INIT_FILE="${VAULT_INIT_FILE:-${HOME}/.ssh/vault-init.json}"

# -----------------------------------------------------------------------------
# 1. Vérifications préalables
# -----------------------------------------------------------------------------
for bin in kubectl jq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo -e "${RED}❌ Outil requis introuvable : ${bin}${NC}" >&2
    exit 1
  fi
done

if [[ ! -f "${VAULT_INIT_FILE}" ]]; then
  echo -e "${RED}❌ Fichier de clés introuvable : ${VAULT_INIT_FILE}${NC}" >&2
  exit 1
fi

# Vérification des permissions du fichier contenant les clés Shamir
file_perm=$(stat -c "%a" "${VAULT_INIT_FILE}" 2>/dev/null || echo "")
if [[ -n "$file_perm" && "$file_perm" != "600" && "$file_perm" != "400" ]]; then
  echo -e "${YELLOW}⚠️  Permissions trop larges (${file_perm}) sur ${VAULT_INIT_FILE} — durcissement en 600...${NC}"
  chmod 600 "${VAULT_INIT_FILE}"
fi

if ! kubectl get ns "${VAULT_NS}" >/dev/null 2>&1; then
  echo -e "${RED}❌ Impossible de joindre le cluster Kubernetes ou le namespace '${VAULT_NS}'.${NC}" >&2
  exit 1
fi

mapfile -t UNSEAL_KEYS < <(jq -r '.unseal_keys_b64[0:3][]' "${VAULT_INIT_FILE}")
ROOT_TOKEN=$(jq -r '.root_token // empty' "${VAULT_INIT_FILE}")

if [[ ${#UNSEAL_KEYS[@]} -lt 3 ]]; then
  echo -e "${RED}❌ Moins de 3 clés Shamir trouvées dans ${VAULT_INIT_FILE}.${NC}" >&2
  exit 1
fi

echo -e "${CYAN}${BOLD}🔐 Vérification et déverrouillage (Unseal) du cluster HashiCorp Vault Raft HA...${NC}"

# -----------------------------------------------------------------------------
# 2. Déverrouillage de chaque pod Vault scellé
# -----------------------------------------------------------------------------
UNSEALED_NOW=0
UNSEALED_POD=""
ERRORS=0

for pod in "${VAULT_PODS[@]}"; do
  phase=$(kubectl get pod -n "${VAULT_NS}" "${pod}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
  if [[ "$phase" != "Running" ]]; then
    echo -e "  ${YELLOW}⏳ ${pod} n'est pas Running (état: ${phase}) — ignoré pour l'instant.${NC}"
    ERRORS=$((ERRORS + 1))
    continue
  fi

  # vault status retourne exit code 2 quand scellé, d'où '|| true'
  status_err=""
  status_json=$(kubectl exec -n "${VAULT_NS}" "${pod}" -- vault status -format=json 2>/tmp/vault_err.txt || true)
  if [[ -z "$status_json" ]]; then
    status_err=$(tr '\n' ' ' < /tmp/vault_err.txt 2>/dev/null || true)
    echo -e "  ${RED}❌ ${pod} : impossible de lire 'vault status' (${status_err}).${NC}"
    ERRORS=$((ERRORS + 1))
    continue
  fi

  initialized=$(echo "$status_json" | jq -r '.initialized')
  sealed=$(echo "$status_json" | jq -r '.sealed')

  if [[ "$initialized" != "true" ]]; then
    echo -e "  ${YELLOW}⚠️  ${pod} n'est pas encore initialisé (exécutez la procédure Jour 0).${NC}"
    ERRORS=$((ERRORS + 1))
    continue
  fi

  if [[ "$sealed" == "false" ]]; then
    ha_mode=$(echo "$status_json" | jq -r '.ha_enabled // false')
    echo -e "  ${GREEN}✅ ${pod} est déjà déverrouillé (HA: ${ha_mode}).${NC}"
    [[ -z "$UNSEALED_POD" ]] && UNSEALED_POD="$pod"
    continue
  fi

  echo -e "  ${YELLOW}🔓 Déverrouillage de ${pod}...${NC}"
  for key in "${UNSEAL_KEYS[@]}"; do
    # Passage de la clé par stdin (évite d'exposer la clé Shamir dans les arguments de processus)
    printf '%s' "$key" | kubectl exec -i -n "${VAULT_NS}" "${pod}" -- sh -c 'vault operator unseal "$(cat)" >/dev/null'
  done

  # Vérification post-unseal
  new_status=$(kubectl exec -n "${VAULT_NS}" "${pod}" -- vault status -format=json 2>/dev/null || true)
  if echo "$new_status" | jq -e '.sealed == false' >/dev/null 2>&1; then
    echo -e "  ${GREEN}✅ ${pod} déverrouillé avec succès !${NC}"
    UNSEALED_NOW=$((UNSEALED_NOW + 1))
    [[ -z "$UNSEALED_POD" ]] && UNSEALED_POD="$pod"
  else
    echo -e "  ${RED}❌ ${pod} est toujours scellé après injection des 3 clés.${NC}"
    ERRORS=$((ERRORS + 1))
  fi
done

# -----------------------------------------------------------------------------
# 3. Vérification du Quorum Raft HA (1 leader + 2 followers)
# -----------------------------------------------------------------------------
echo ""
if [[ -n "$ROOT_TOKEN" && -n "$UNSEALED_POD" ]]; then
  echo -e "${CYAN}${BOLD}📊 État du Quorum Raft (via ${UNSEALED_POD}) :${NC}"
  kubectl exec -n "${VAULT_NS}" "${UNSEALED_POD}" -- env VAULT_TOKEN="${ROOT_TOKEN}" \
    vault operator raft list-peers 2>/dev/null || echo -e "${YELLOW}⚠️  Impossible d'interroger les pairs Raft (leader en cours d'élection ?).${NC}"
fi

# -----------------------------------------------------------------------------
# 4. Resynchronisation immédiate des ExternalSecrets en erreur (bypass backoff ESO)
# -----------------------------------------------------------------------------
if [[ $UNSEALED_NOW -gt 0 ]]; then
  es_failed=$(kubectl get externalsecret -A -o json 2>/dev/null | \
    jq -r '.items[] | select((.status.conditions // [] | map(select(.type=="Ready")) | .[0].status) != "True") | "\(.metadata.namespace) \(.metadata.name)"')

  if [[ -n "$es_failed" ]]; then
    echo ""
    echo -e "${CYAN}${BOLD}🔄 Resynchronisation immédiate des ExternalSecrets en erreur...${NC}"
    ts=$(date +%s)
    while read -r ns name; do
      [[ -z "$ns" ]] && continue
      kubectl annotate externalsecret "${name}" -n "${ns}" "force-sync=${ts}" --overwrite >/dev/null
      echo -e "  ${GREEN}↻${NC} ${ns}/${name}"
    done <<< "$es_failed"
  fi
fi

echo ""
if [[ $ERRORS -eq 0 ]]; then
  echo -e "${GREEN}${BOLD}✅ Cluster Vault HA 100 % opérationnel (3/3 Unsealed).${NC}"
  exit 0
else
  echo -e "${RED}${BOLD}⚠️  Terminé avec ${ERRORS} avertissement(s)/erreur(s).${NC}"
  exit 1
fi
