#!/usr/bin/env bash

set -euo pipefail

# Local Minikube Vault configuration
NAMESPACE="vault"
VAULT_POD="vault-0"
VAULT_ADDR="http://127.0.0.1:8200"
VAULT_TOKEN="root"

export VAULT_ADDR
export VAULT_TOKEN

echo "========================================"
echo " Configuring Vault for Kubernetes Apps"
echo "========================================"

# Confirm that the Vault pod is ready.
kubectl wait \
  --namespace "$NAMESPACE" \
  --for=condition=Ready \
  pod/"$VAULT_POD" \
  --timeout=120s

# Start port forwarding in the background.
kubectl port-forward \
  --namespace "$NAMESPACE" \
  pod/"$VAULT_POD" \
  8200:8200 \
  >/tmp/vault-port-forward.log 2>&1 &

PORT_FORWARD_PID=$!

cleanup() {
  kill "$PORT_FORWARD_PID" 2>/dev/null || true
}

trap cleanup EXIT

# Wait for Vault to become reachable.
echo "Waiting for Vault API..."

for attempt in $(seq 1 30); do
  if curl --silent --fail \
    "$VAULT_ADDR/v1/sys/health" >/dev/null; then
    break
  fi

  sleep 2
done

if ! curl --silent --fail \
  "$VAULT_ADDR/v1/sys/health" >/dev/null; then
  echo "ERROR: Vault API is not reachable."
  cat /tmp/vault-port-forward.log
  exit 1
fi

echo "Vault API is reachable."

# Verify KV v2 is already mounted at secret/.
if ! vault secrets list -format=json |
  jq -e '."secret/".options.version == "2"' >/dev/null; then
  echo "ERROR: secret/ is not mounted as KV v2."
  exit 1
fi

echo "KV v2 is ready at secret/."

# Store demonstration credentials.
# These are dummy credentials for this local lab only.
vault kv put secret/app/database \
  username="appuser" \
  password="SampleDatabasePassword123!"

echo "Sample database secret created."

# Create the least-privilege policy.
vault policy write app-read-policy - <<'POLICY'
path "secret/data/app/*" {
  capabilities = ["read"]
}
POLICY

echo "Application read policy created."

# Enable Kubernetes authentication if it is not already enabled.
if ! vault auth list -format=json |
  jq -e 'has("kubernetes/")' >/dev/null; then
  vault auth enable kubernetes
  echo "Kubernetes authentication enabled."
else
  echo "Kubernetes authentication is already enabled."
fi

# Configure Kubernetes authentication using the Vault pod's
# own ServiceAccount JWT and the Kubernetes API CA certificate.
kubectl exec \
  --namespace "$NAMESPACE" \
  "$VAULT_POD" \
  -- sh -ec '
    export VAULT_ADDR="http://127.0.0.1:8200"
    export VAULT_TOKEN="root"

    SA_DIR="/var/run/secrets/kubernetes.io/serviceaccount"

    vault write auth/kubernetes/config \
      kubernetes_host="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT_HTTPS}" \
      token_reviewer_jwt="$(cat "${SA_DIR}/token")" \
      kubernetes_ca_cert=@"${SA_DIR}/ca.crt"
  '

echo "Kubernetes authentication configured."

# Bind the app role to one ServiceAccount in one namespace.
vault write auth/kubernetes/role/app \
  bound_service_account_names="app-sa" \
  bound_service_account_namespaces="default" \
  policies="app-read-policy" \
  ttl="1h"

echo "Kubernetes authentication role created."

echo
echo "========================================"
echo " Vault configuration completed."
echo "========================================"

echo
echo "Configured secret:"
vault kv get -format=json secret/app/database |
  jq -r '.data.data | "Username: \(.username)\nPassword: [stored]"'

echo
echo "Configured policy:"
vault policy read app-read-policy

echo
echo "Configured Kubernetes role:"
vault read auth/kubernetes/role/app
