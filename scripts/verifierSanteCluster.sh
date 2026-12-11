#!/usr/bin/env bash
# =============================================================================
# Script de diagnostic complet & tableau récapitulatif de santé du Homelab DevSecOps
# Usage : bash scripts/verifierSanteCluster.sh
# =============================================================================
set -u

# Couleurs ANSI
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

SSH_KEY="${HOME}/.ssh/id_ed25519_homelab"
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no"
VAULT_INIT_FILE="${HOME}/.ssh/vault-init.json"

HOSTS_PHYS=("172.16.17.240" "172.16.17.241" "172.16.17.242")
NODES_K3S=("172.16.17.221" "172.16.17.222" "172.16.17.223")
API_VIP="172.16.17.220"
TRAEFIK_VIP="172.16.17.20"
DNS_SERVERS=("172.16.16.5" "172.16.16.6")

# Stockage des résultats pour le tableau final
declare -a RES_LAYER=()
declare -a RES_COMP=()
declare -a RES_STATUS=()
declare -a RES_DETAIL=()
declare -a ACTIONS=()

OK_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

add_result() {
  local layer="$1"
  local comp="$2"
  local status="$3"
  local detail="$4"
  local hint="${5:-}"

  RES_LAYER+=("$layer")
  RES_COMP+=("$comp")
  RES_STATUS+=("$status")
  RES_DETAIL+=("$detail")

  case "$status" in
    OK)   OK_COUNT=$((OK_COUNT + 1)) ;;
    WARN) WARN_COUNT=$((WARN_COUNT + 1)) ;;
    FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
  esac

  if [[ -n "$hint" ]]; then
    ACTIONS+=("[$status] $comp -> $hint")
  fi
}

echo -e "${CYAN}${BOLD}🔎 Audit de santé complet du Homelab DevSecOps en cours...${NC}"

# -----------------------------------------------------------------------------
# 1. HÔTES PHYSIQUES BARE-METAL & API INCUS 7.5 (:8443)
# -----------------------------------------------------------------------------
phys_up=0
incus_up=0
phys_down_list=""
incus_down_list=""

for ip in "${HOSTS_PHYS[@]}"; do
  if nc -z -w 2 "$ip" 22 >/dev/null 2>&1; then
    phys_up=$((phys_up + 1))
  else
    phys_down_list+="${ip} "
  fi

  if nc -z -w 2 "$ip" 8443 >/dev/null 2>&1; then
    incus_up=$((incus_up + 1))
  else
    incus_down_list+="${ip} "
  fi
done

if [[ $phys_up -eq 3 ]]; then
  add_result "0. Bare-Metal" "3 Hôtes Physiques (SSH)" "OK" "3/3 joignables (.240, .241, .242)"
else
  add_result "0. Bare-Metal" "3 Hôtes Physiques (SSH)" "FAIL" "${phys_up}/3 UP (Hors ligne: ${phys_down_list})" \
    "Vérifiez l'alimentation/réseau des hôtes: ${phys_down_list}"
fi

if [[ $incus_up -eq 3 ]]; then
  add_result "0. Bare-Metal" "3 APIs Incus 7.5 (:8443)" "OK" "3/3 API mTLS actives"
else
  add_result "0. Bare-Metal" "3 APIs Incus 7.5 (:8443)" "FAIL" "${incus_up}/3 actives (HS: ${incus_down_list})" \
    "Vérifiez 'systemctl status incus' sur: ${incus_down_list}"
fi

# -----------------------------------------------------------------------------
# 2. CONTENEURS LXC K3s & VIP HA KEEPALIVED (.220:6443)
# -----------------------------------------------------------------------------
lxc_up=0
lxc_down_list=""
vip_owner="Inconnu"

for ip in "${NODES_K3S[@]}"; do
  if nc -z -w 2 "$ip" 22 >/dev/null 2>&1 && nc -z -w 2 "$ip" 6443 >/dev/null 2>&1; then
    lxc_up=$((lxc_up + 1))
    if [[ -f "$SSH_KEY" ]]; then
      if ssh -i "$SSH_KEY" $SSH_OPTS "ansible@${ip}" "ip -4 addr show eth0 | grep -q '${API_VIP}/'" 2>/dev/null; then
        vip_owner="$ip"
      fi
    fi
  else
    lxc_down_list+="${ip} "
  fi
done

if [[ $lxc_up -eq 3 ]]; then
  add_result "1. Incus LXC" "3 Nœuds LXC K3s (:22/:6443)" "OK" "3/3 joignables (.221, .222, .223)"
else
  add_result "1. Incus LXC" "3 Nœuds LXC K3s (:22/:6443)" "FAIL" "${lxc_up}/3 UP (HS: ${lxc_down_list})" \
    "Vérifiez 'incus list' sur l'hôte concerné ou 'systemctl status k3s' sur ${lxc_down_list}"
fi

if nc -z -w 2 "$API_VIP" 6443 >/dev/null 2>&1; then
  add_result "1. Incus LXC" "VIP HA Keepalived (:6443)" "OK" "${API_VIP}:6443 active (portée par ${vip_owner})"
else
  add_result "1. Incus LXC" "VIP HA Keepalived (:6443)" "FAIL" "${API_VIP}:6443 injoignable" \
    "Vérifiez 'sudo systemctl status keepalived' sur les 3 nœuds LXC"
fi

# -----------------------------------------------------------------------------
# 3. KUBERNETES K3s, PODS & RÉSEAU CILIUM (eBPF / WIREGUARD / L2)
# -----------------------------------------------------------------------------
if kubectl cluster-info >/dev/null 2>&1; then
  nodes_total=$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
  nodes_ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')
  if [[ "$nodes_ready" -eq 3 && "$nodes_total" -eq 3 ]]; then
    add_result "2. K3s & Réseau" "Nœuds Kubernetes" "OK" "3/3 Ready (k3s-srv-01/02/03)"
  else
    not_ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2!="Ready"{print $1"("$2")"}' | xargs)
    add_result "2. K3s & Réseau" "Nœuds Kubernetes" "FAIL" "${nodes_ready}/${nodes_total} Ready (Problème: ${not_ready})" \
      "Exécutez: kubectl describe node ${not_ready}"
  fi

  # Pods en anomalie (hors Running et Succeeded/Completed)
  bad_pods=$(kubectl get pods -A --no-headers 2>/dev/null | awk '$4!="Running" && $4!="Completed" {print $1"/"$2"("$4")"}')
  if [[ -z "$bad_pods" ]]; then
    total_pods=$(kubectl get pods -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
    add_result "2. K3s & Réseau" "Santé globale des Pods" "OK" "${total_pods} pods sains (0 erreur)"
  else
    bad_count=$(echo "$bad_pods" | wc -l | tr -d ' ')
    bad_sample=$(echo "$bad_pods" | head -n 3 | xargs)
    add_result "2. K3s & Réseau" "Santé globale des Pods" "WARN" "${bad_count} pod(s) en anomalie: ${bad_sample}" \
      "Vérifiez: kubectl get pods -A | grep -vE 'Running|Completed'"
  fi

  # Cilium & WireGuard
  wg_out=$(kubectl -n kube-system exec ds/cilium -- cilium-dbg encrypt status 2>/dev/null || true)
  if echo "$wg_out" | grep -qi "Wireguard"; then
    wg_peers=$(echo "$wg_out" | awk -F': ' '/Number of peers/{print $2}' | tr -d ' \r')
    if [[ "${wg_peers:-0}" -ge 2 ]]; then
      add_result "2. K3s & Réseau" "Cilium eBPF & WireGuard" "OK" "WireGuard actif (${wg_peers} peers chiffrés)"
    else
      add_result "2. K3s & Réseau" "Cilium eBPF & WireGuard" "WARN" "WireGuard actif mais seulement ${wg_peers:-0} peer(s)" \
        "Vérifiez: kubectl -n kube-system exec ds/cilium -- cilium-dbg encrypt status"
    fi
  else
    add_result "2. K3s & Réseau" "Cilium eBPF & WireGuard" "FAIL" "WireGuard inactif ou Cilium injoignable" \
      "Vérifiez: kubectl -n kube-system get pods -l k8s-app=cilium"
  fi

  # VIP Traefik L2
  if nc -z -w 2 "$TRAEFIK_VIP" 443 >/dev/null 2>&1; then
    add_result "2. K3s & Réseau" "Traefik VIP L2 (:443)" "OK" "${TRAEFIK_VIP}:443 active"
  else
    add_result "2. K3s & Réseau" "Traefik VIP L2 (:443)" "FAIL" "${TRAEFIK_VIP}:443 injoignable" \
      "Vérifiez: kubectl get svc,pods -n traefik && kubectl get ciliuml2announcementpolicies"
  fi

  # ---------------------------------------------------------------------------
  # 4. GITOPS FLUXCD (GPG + SOPS + HELMRELEASES)
  # ---------------------------------------------------------------------------
  ks_json=$(kubectl get kustomizations.kustomize.toolkit.fluxcd.io -A -o json 2>/dev/null || echo '{"items":[]}')
  ks_bad=$(echo "$ks_json" | jq -r '.items[] | select((.status.conditions // [] | map(select(.type=="Ready")) | .[0].status) != "True") | "\(.metadata.name)(\(.status.conditions // [] | map(select(.type=="Ready")) | .[0].reason // "Unknown"))"')
  if [[ -z "$ks_bad" ]]; then
    ks_rev=$(kubectl get gitrepository flux-system -n flux-system -o jsonpath='{.status.artifact.revision}' 2>/dev/null | cut -c1-18)
    add_result "3. GitOps Flux" "Kustomizations & GPG" "OK" "Toutes Ready (rev: ${ks_rev:-ok})"
  else
    add_result "3. GitOps Flux" "Kustomizations & GPG" "FAIL" "En échec: $(echo "$ks_bad" | xargs)" \
      "Exécutez: flux get ks -A && flux reconcile source git flux-system"
  fi

  hr_json=$(kubectl get helmreleases.helm.toolkit.fluxcd.io -A -o json 2>/dev/null || echo '{"items":[]}')
  hr_total=$(echo "$hr_json" | jq '.items | length')
  hr_bad=$(echo "$hr_json" | jq -r '.items[] | select((.status.conditions // [] | map(select(.type=="Ready")) | .[0].status) != "True") | "\(.metadata.name)(\(.status.conditions // [] | map(select(.type=="Ready")) | .[0].reason // "Unknown"))"')
  if [[ -z "$hr_bad" ]]; then
    add_result "3. GitOps Flux" "HelmReleases (${hr_total})" "OK" "${hr_total}/${hr_total} déployées et saines"
  else
    add_result "3. GitOps Flux" "HelmReleases (${hr_total})" "FAIL" "En échec: $(echo "$hr_bad" | xargs)" \
      "Exécutez: flux get hr -A"
  fi

  # ---------------------------------------------------------------------------
  # 5. STOCKAGE DISTRIBUÉ PIRAEUS / LINSTOR / DRBD 9
  # ---------------------------------------------------------------------------
  linstor_nodes=$(kubectl exec -n piraeus-datastore deploy/linstor-controller -- linstor -m node list 2>/dev/null || true)
  if [[ -n "$linstor_nodes" ]]; then
    sat_online=$(echo "$linstor_nodes" | jq '[.[0][] | select(.connection_status == "ONLINE")] | length' 2>/dev/null || echo 0)
    sat_offline=$(echo "$linstor_nodes" | jq -r '[.[0][] | select(.connection_status != "ONLINE") | .name] | join(", ")' 2>/dev/null || true)
    if [[ "$sat_online" -eq 3 ]]; then
      add_result "4. Stockage DRBD" "Satellites LINSTOR" "OK" "3/3 satellites ONLINE"
    else
      add_result "4. Stockage DRBD" "Satellites LINSTOR" "FAIL" "${sat_online}/3 ONLINE (OFFLINE: ${sat_offline})" \
        "Redémarrez le satellite: kubectl delete pod -n piraeus-datastore -l app.kubernetes.io/component=linstor-satellite --field-selector spec.nodeName=${sat_offline%%,*}"
    fi
  else
    add_result "4. Stockage DRBD" "Satellites LINSTOR" "FAIL" "Contrôleur LINSTOR injoignable" \
      "Vérifiez: kubectl get pods -n piraeus-datastore"
  fi

  pvc_pending=$(kubectl get pvc -A --no-headers 2>/dev/null | awk '$3!="Bound"{print $1"/"$2"("$3")"}')
  pvc_total=$(kubectl get pvc -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [[ -z "$pvc_pending" ]]; then
    add_result "4. Stockage DRBD" "Volumes Persistants (PVC)" "OK" "${pvc_total}/${pvc_total} Bound"
  else
    add_result "4. Stockage DRBD" "Volumes Persistants (PVC)" "FAIL" "Non Bound: $(echo "$pvc_pending" | xargs)" \
      "Vérifiez: kubectl describe pvc -A | grep -A5 Pending"
  fi

  # ---------------------------------------------------------------------------
  # 6. DNS SPLIT-HORIZON & PKI CERT-MANAGER
  # ---------------------------------------------------------------------------
  dns_ok=0
  dns_bad=""
  for dns in "${DNS_SERVERS[@]}"; do
    ans=$(dig +short +time=2 +tries=1 traefik.lab.sysdev.ca @"$dns" 2>/dev/null | tail -n 1)
    if [[ "$ans" == "$TRAEFIK_VIP" ]]; then
      dns_ok=$((dns_ok + 1))
    else
      dns_bad+="${dns}(->${ans:-timeout}) "
    fi
  done
  if [[ $dns_ok -eq 2 ]]; then
    add_result "5. DNS & PKI" "AdGuard Home HA" "OK" "2/2 résolvent *.lab.sysdev.ca -> ${TRAEFIK_VIP}"
  else
    add_result "5. DNS & PKI" "AdGuard Home HA" "FAIL" "${dns_ok}/2 OK (Problème: ${dns_bad})" \
      "Vérifiez AdGuard Home sur 172.16.16.5 / .6 ou relancez 'tofu apply'"
  fi

  cert_ready=$(kubectl get certificate wildcard-lab-sysdev-ca -n traefik -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "False")
  cert_exp=$(kubectl get certificate wildcard-lab-sysdev-ca -n traefik -o jsonpath='{.status.notAfter}' 2>/dev/null || true)
  if [[ "$cert_ready" == "True" && -n "$cert_exp" ]]; then
    exp_epoch=$(date -d "$cert_exp" +%s 2>/dev/null || echo 0)
    now_epoch=$(date +%s)
    days_left=$(( (exp_epoch - now_epoch) / 86400 ))
    if [[ $days_left -gt 15 ]]; then
      add_result "5. DNS & PKI" "Certificat Wildcard TLS" "OK" "Valide (${days_left} jours restants, fin ${cert_exp%T*})"
    else
      add_result "5. DNS & PKI" "Certificat Wildcard TLS" "WARN" "Expire bientôt (${days_left} jours restants)" \
        "Vérifiez: kubectl describe certificate wildcard-lab-sysdev-ca -n traefik"
    fi
  else
    add_result "5. DNS & PKI" "Certificat Wildcard TLS" "FAIL" "Certificat non Ready" \
      "Vérifiez: kubectl describe certificate,order,challenge -A"
  fi

  # ---------------------------------------------------------------------------
  # 7. VAULT RAFT HA, ESO, AUTHENTIK & KYVERNO
  # ---------------------------------------------------------------------------
  vault_unsealed=0
  vault_sealed_list=""
  for vpod in vault-0 vault-1 vault-2; do
    vstat=$(kubectl exec -n vault "$vpod" -- vault status -format=json 2>/dev/null || true)
    if echo "$vstat" | jq -e '.sealed == false' >/dev/null 2>&1; then
      vault_unsealed=$((vault_unsealed + 1))
    else
      vault_sealed_list+="${vpod} "
    fi
  done
  if [[ $vault_unsealed -eq 3 ]]; then
    raft_info="3/3 Unsealed"
    if [[ -f "$VAULT_INIT_FILE" ]]; then
      r_token=$(jq -r '.root_token' "$VAULT_INIT_FILE" 2>/dev/null || true)
      if [[ -n "$r_token" ]]; then
        leader_cnt=$(kubectl exec -n vault vault-0 -- env VAULT_TOKEN="$r_token" vault operator raft list-peers -format=json 2>/dev/null | jq '[.data.config.servers[] | select(.leader==true)] | length' 2>/dev/null || echo 0)
        raft_info="3/3 Unsealed (Quorum Raft: ${leader_cnt} leader)"
      fi
    fi
    add_result "6. Sécurité" "HashiCorp Vault Raft HA" "OK" "$raft_info"
  else
    add_result "6. Sécurité" "HashiCorp Vault Raft HA" "FAIL" "${vault_unsealed}/3 Unsealed (Scellés: ${vault_sealed_list})" \
      "Déscellez Vault avec la boucle unseal de ~/.ssh/vault-init.json (voir docs/guide-administration-quotidienne.md §6.3)"
  fi

  es_json=$(kubectl get externalsecret -A -o json 2>/dev/null || echo '{"items":[]}')
  es_total=$(echo "$es_json" | jq '.items | length')
  es_bad=$(echo "$es_json" | jq -r '.items[] | select((.status.conditions // [] | map(select(.type=="Ready")) | .[0].status) != "True") | "\(.metadata.namespace)/\(.metadata.name)(\(.status.conditions // [] | map(select(.type=="Ready")) | .[0].reason // "Unknown"))"')
  if [[ -z "$es_bad" && "$es_total" -gt 0 ]]; then
    add_result "6. Sécurité" "External Secrets (ESO)" "OK" "${es_total}/${es_total} SecretSynced"
  else
    add_result "6. Sécurité" "External Secrets (ESO)" "FAIL" "En erreur: $(echo "$es_bad" | xargs)" \
      "Vérifiez Vault puis forcez la synchro: kubectl describe externalsecret -A"
  fi

  auth_ready=$(kubectl get deploy authentik-server -n authentik -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)
  if [[ "${auth_ready:-0}" -ge 1 ]]; then
    add_result "6. Sécurité" "Authentik SSO" "OK" "Serveur prêt (https://auth.lab.sysdev.ca)"
  else
    add_result "6. Sécurité" "Authentik SSO" "FAIL" "Authentik non prêt" \
      "Vérifiez: kubectl get pods -n authentik"
  fi

  vp_cnt=$(kubectl get validatingpolicy --no-headers 2>/dev/null | wc -l | tr -d ' ')
  ivp_cnt=$(kubectl get imagevalidatingpolicy --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$vp_cnt" -ge 1 && "$ivp_cnt" -ge 1 ]]; then
    add_result "6. Sécurité" "Kyverno v1.20 (CEL)" "OK" "${vp_cnt} ValidatingPolicy + ${ivp_cnt} ImageValidatingPolicy"
  else
    add_result "6. Sécurité" "Kyverno v1.20 (CEL)" "FAIL" "Politiques manquantes (VP:${vp_cnt}, IVP:${ivp_cnt})" \
      "Vérifiez: kubectl get pods -n kyverno && kubectl get validatingpolicy,imagevalidatingpolicy"
  fi

  # ---------------------------------------------------------------------------
  # 8. OBSERVABILITÉ & SAUVEGARDES PRA (CLOUDFLARE R2 / VELERO)
  # ---------------------------------------------------------------------------
  am_ready=$(kubectl get pods -n monitoring -l app.kubernetes.io/name=alertmanager --no-headers 2>/dev/null | awk '$3=="Running"' | wc -l | tr -d ' ')
  prom_ready=$(kubectl get pods -n monitoring -l app.kubernetes.io/name=prometheus --no-headers 2>/dev/null | awk '$3=="Running"' | wc -l | tr -d ' ')
  if [[ "$prom_ready" -ge 1 && "$am_ready" -ge 1 ]]; then
    add_result "7. Obs & PRA" "Prometheus & Alertmanager" "OK" "Prometheus + Alertmanager SMTP actifs"
  else
    add_result "7. Obs & PRA" "Prometheus & Alertmanager" "FAIL" "Prometheus:${prom_ready} / Alertmanager:${am_ready}" \
      "Vérifiez: kubectl get pods,pvc -n monitoring"
  fi

  bsl_phase=$(kubectl get backupstoragelocation default -n velero -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
  last_bkp=$(kubectl get backups -n velero --sort-by=.metadata.creationTimestamp --no-headers 2>/dev/null | tail -n 1 | awk '{print $1"("$2")"}')
  if [[ "$bsl_phase" == "Available" ]]; then
    add_result "7. Obs & PRA" "Velero + Cloudflare R2" "OK" "BSL Available | Dernier: ${last_bkp:-en attente 04h00}"
  else
    add_result "7. Obs & PRA" "Velero + Cloudflare R2" "FAIL" "BackupStorageLocation: ${bsl_phase}" \
      "Vérifiez: kubectl describe backupstoragelocation default -n velero"
  fi

  # ---------------------------------------------------------------------------
  # 9. SONDAGE HTTP/HTTPS DES PORTAILS (*.lab.sysdev.ca)
  # ---------------------------------------------------------------------------
  PORTALS=(
    "auth.lab.sysdev.ca|200,302|Authentik SSO"
    "traefik.lab.sysdev.ca/dashboard/|302|Traefik (protégé SSO)"
    "hubble.lab.sysdev.ca|302|Hubble UI (protégé SSO)"
    "vault.lab.sysdev.ca|200,307|Vault UI"
    "grafana.lab.sysdev.ca|200,302|Grafana"
    "demo.lab.sysdev.ca|200|Demo App"
    "blog.lab.sysdev.ca|200,301,302|Blog Hugo"
    "repas.lab.sysdev.ca|200,301,302|Mealie + LLM"
  )

  for entry in "${PORTALS[@]}"; do
    IFS='|' read -r host expected label <<< "$entry"
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "https://${host}" 2>/dev/null || echo "000")
    if [[ ",${expected}," == *",${code},"* ]]; then
      add_result "8. Portails HTTPS" "$label" "OK" "https://${host} (HTTP ${code})"
    elif [[ "$code" == "000" ]]; then
      add_result "8. Portails HTTPS" "$label" "WARN" "https://${host} injoignable (DNS/Ingress)" \
        "Vérifiez: curl -Iv https://${host}"
    else
      add_result "8. Portails HTTPS" "$label" "WARN" "https://${host} -> HTTP ${code} (attendu: ${expected})" \
        "Vérifiez les pods et Ingress associés à ${host}"
    fi
  done

else
  add_result "2. K3s & Réseau" "API Kubernetes (kubectl)" "FAIL" "kubectl impossible vers ${API_VIP}:6443" \
    "Vérifiez ~/.kube/config et Keepalived sur 172.16.17.221-223"
fi

# =============================================================================
# AFFICHAGE DU TABLEAU RÉCAPITULATIF FINAL
# =============================================================================
echo ""
echo -e "${BOLD}==============================================================================================================${NC}"
echo -e "${BOLD}  🛡️  TABLEAU RÉCAPITULATIF DE SANTÉ — HOMELAB DEVSECOPS ($(date '+%Y-%m-%d %H:%M:%S'))${NC}"
echo -e "${BOLD}==============================================================================================================${NC}"
printf "${BOLD}%-18s | %-28s | %-8s | %s${NC}\n" "COUCHE" "COMPOSANT" "STATUT" "DÉTAILS"
echo "-------------------+------------------------------+----------+------------------------------------------------"

for i in "${!RES_LAYER[@]}"; do
  st="${RES_STATUS[$i]}"
  case "$st" in
    OK)   st_fmt="${GREEN}✅ OK  ${NC}" ;;
    WARN) st_fmt="${YELLOW}⚠️ WARN${NC}" ;;
    FAIL) st_fmt="${RED}❌ FAIL${NC}" ;;
  esac
  printf "%-18s | %-28s | %b | %s\n" "${RES_LAYER[$i]}" "${RES_COMP[$i]}" "$st_fmt" "${RES_DETAIL[$i]}"
done

echo -e "${BOLD}==============================================================================================================${NC}"
echo -e "  ${BOLD}BILAN :${NC} ${GREEN}${OK_COUNT} OK${NC}  |  ${YELLOW}${WARN_COUNT} WARN${NC}  |  ${RED}${FAIL_COUNT} FAIL${NC}"
echo -e "${BOLD}==============================================================================================================${NC}"

if [[ ${#ACTIONS[@]} -gt 0 ]]; then
  echo ""
  echo -e "${YELLOW}${BOLD}🔧 ACTIONS DE DIAGNOSTIC / CORRECTION SUGGÉRÉES :${NC}"
  for act in "${ACTIONS[@]}"; do
    echo -e "  • ${act}"
  done
  echo ""
fi

if [[ $FAIL_COUNT -gt 0 ]]; then
  exit 1
fi
exit 0
