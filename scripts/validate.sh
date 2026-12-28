#!/usr/bin/env bash
# Lints the service chart and checks every manifest this repo installs against
# the Kubernetes and CRD schemas, with no cluster:
#   scripts/validate.sh
# CI runs it on every PR (.github/workflows/ci.yaml). Needs helm, kubeconform,
# kubectl (for kustomize), jq and the Helm repos cnpg, kedacore and traefik. The EKS-only charts are read
# with --repo, so they need no helm repo add.

source "$(dirname "$0")/lib.sh"

# The cluster's version, so a field removed or not yet added in it is refused.
K8S_VERSION=1.36.4
# The schemas, each from a fixed commit so they change only when these lines
# do. kubeconform's own default reads the Kubernetes ones from master.
K8S_SCHEMAS=https://raw.githubusercontent.com/yannh/kubernetes-json-schema/9367d1ce1c88b8bbf6ee06d0e80510f26394913f
# The CRDs: CloudNativePG, KEDA, the Gateway API, Argo CD, Karpenter,
# cert-manager and the Prometheus operator.
CRDS_CATALOG=https://raw.githubusercontent.com/datreeio/CRDs-catalog/49729e49e8f062933e3716a26540d41b0cd0856c

for t in helm kubeconform kubectl jq; do
  command -v "$t" >/dev/null || fail "$t is not installed"
done

# -strict refuses a field the schema does not know, which is what a typo is.
# CustomResourceDefinitions are skipped: they are upstream's files (the
# Gateway API install, the CRDs inside the operators' charts), and there is no
# schema for the CRD kind itself.
kc() {
  kubeconform -strict -summary -output text \
    -kubernetes-version "$K8S_VERSION" \
    -schema-location "$K8S_SCHEMAS/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json" \
    -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -skip CustomResourceDefinition "$@"
}

# Runs a check and carries on if it fails, so one run reports every problem.
failed=0
check() {
  printf '\n$ %s\n' "$*"
  eval "$*" || { failed=$((failed + 1)); printf 'FAIL: the check above\n'; }
}

date
echo "ticketdrop-gitops at $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . || echo ' (with uncommitted changes)')"
helm version --short
kubeconform -v

step "helm lint, each service's values"
for s in $SVCS; do
  check "helm lint --strict charts/service -f charts/service/values/values-$s.yaml"
done

step "kubeconform, each service as rendered"
for s in $SVCS; do
  check "helm template $s charts/service -n ticketdrop -f charts/service/values/values-$s.yaml | kc -"
done

step "kubeconform, each service as rendered for EKS"
# The EKS file on top of Docker Desktop's, as the services ApplicationSet layers
# them, and a dummy account where the ApplicationSet passes the real one.
for s in $SVCS; do
  eks="helm template $s charts/service -n ticketdrop -f charts/service/values/values-$s.yaml -f charts/service/values/eks/values-$s.yaml --set aws.accountID=111122223333"
  check "$eks | kc -"
  # No emulator address and no placeholder key: the SDK reads keys from the
  # environment before it tries Pod Identity. No <svc>-keda-aws Secret: on EKS
  # KEDA signs as its own role. grep -c, not -q (TROUBLESHOOTING 26).
  check "[ \"\$($eks | grep -cE 'name: (AWS_ACCESS_KEY_ID|AWS_ENDPOINT_URL|$s-keda-aws)\$')\" = 0 ]"
done

step "kubeconform, the platform manifests"
check "kc platform/namespaces.yaml platform/goaws platform/network-policies platform/postgres platform/routes"

step "kubeconform, what Argo CD's root app reads"
check "kc bootstrap"
check "kc platform/eks"
check "kc platform/karpenter/nodes"
check "kc platform/front-door"
# Not the folder: values.yaml beside it is the chart's, not a manifest.
check "kc platform/external-secrets/cluster-secret-store.yaml"
# The dashboards' ConfigMaps, as Argo CD builds them.
check "kubectl kustomize platform/dashboards | kc -"
# The alert rules, as Argo CD builds them.
check "kubectl kustomize platform/alerts | kc -"
# Each dashboard is JSON, and every query names the data source by the uid the
# stack gives it. One exported from a Grafana carries that Grafana's own uid,
# which a rebuilt cluster doesn't have, and its panels show no data.
for d in platform/dashboards/*.json; do
  check "jq -e '[.. | objects | .datasource? | objects | .uid] | length > 0 and all(. == \"prometheus\")' $d >/dev/null"
done
# Each chart version is written twice, here and in lib.sh for Docker Desktop; a
# mismatch would run two versions.
for app in cnpg:$CNPG_VERSION keda:$KEDA_VERSION traefik:$TRAEFIK_VERSION karpenter:$KARPENTER_VERSION \
  aws-load-balancer-controller:$AWS_LOAD_BALANCER_CONTROLLER_VERSION \
  cert-manager:$CERT_MANAGER_VERSION external-dns:$EXTERNAL_DNS_VERSION \
  aws-ebs-csi-driver:$AWS_EBS_CSI_DRIVER_VERSION external-secrets:$EXTERNAL_SECRETS_VERSION \
  kube-prometheus-stack:$KUBE_PROMETHEUS_STACK_VERSION yace:$YACE_VERSION \
  tempo:$TEMPO_VERSION otel-collector:$OTEL_COLLECTOR_VERSION; do
  check "[ \"\$(grep -cx '      targetRevision: ${app#*:}' bootstrap/${app%%:*}.yaml)\" = 1 ]"
done

step "kubeconform, the operators' charts with this repo's values"
check "helm template cnpg cnpg/cloudnative-pg --version $CNPG_VERSION -n cnpg-system -f platform/cnpg/values.yaml | kc -"
check "helm template keda kedacore/keda --version $KEDA_VERSION -n keda -f platform/keda/values.yaml | kc -"
check "helm template traefik traefik/traefik --version $TRAEFIK_VERSION -n traefik -f platform/traefik/values.yaml | kc -"
# From its OCI registry: no helm repo add.
check "helm template karpenter oci://public.ecr.aws/karpenter/karpenter --version $KARPENTER_VERSION -n kube-system -f platform/karpenter/values.yaml | kc -"
check "helm template traefik traefik/traefik --version $TRAEFIK_VERSION -n traefik -f platform/traefik/values.yaml -f platform/traefik/values-eks.yaml | kc -"
check "helm template aws-load-balancer-controller aws-load-balancer-controller --repo https://aws.github.io/eks-charts --version $AWS_LOAD_BALANCER_CONTROLLER_VERSION -n kube-system -f platform/aws-load-balancer-controller/values.yaml | kc -"
# The controller's webhook certificate must come from cert-manager, not from the
# render: a render with a Secret in it has a CA that changes on every render
# (TROUBLESHOOTING 28 in the app repo).
lbc="helm template aws-load-balancer-controller aws-load-balancer-controller --repo https://aws.github.io/eks-charts --version $AWS_LOAD_BALANCER_CONTROLLER_VERSION -n kube-system -f platform/aws-load-balancer-controller/values.yaml"
check "[ \"\$($lbc | grep -c '^kind: Secret')\" = 0 ]"
check "[ \"\$($lbc | grep -c 'cert-manager.io/inject-ca-from: kube-system/aws-load-balancer-serving-cert')\" = 2 ]"
check "helm template cert-manager cert-manager --repo https://charts.jetstack.io --version $CERT_MANAGER_VERSION -n cert-manager -f platform/cert-manager/values.yaml | kc -"
check "helm template external-dns external-dns --repo https://kubernetes-sigs.github.io/external-dns --version $EXTERNAL_DNS_VERSION -n external-dns -f platform/external-dns/values.yaml | kc -"
check "helm template aws-ebs-csi-driver aws-ebs-csi-driver --repo https://kubernetes-sigs.github.io/aws-ebs-csi-driver --version $AWS_EBS_CSI_DRIVER_VERSION -n kube-system -f platform/aws-ebs-csi-driver/values.yaml | kc -"
check "helm template external-secrets external-secrets --repo https://charts.external-secrets.io --version $EXTERNAL_SECRETS_VERSION -n external-secrets -f platform/external-secrets/values.yaml | kc -"
check "helm template kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version $KUBE_PROMETHEUS_STACK_VERSION -n monitoring -f platform/kube-prometheus-stack/values.yaml | kc -"
# --api-versions: the chart writes its ServiceMonitor only on a cluster that
# has the CRD, which a render has not.
check "helm template yace yet-another-cloudwatch-exporter --repo https://prometheus-community.github.io/helm-charts --version $YACE_VERSION -n monitoring -f platform/yace/values.yaml --api-versions monitoring.coreos.com/v1 | kc -"
check "helm template tempo tempo --repo https://grafana-community.github.io/helm-charts --version $TEMPO_VERSION -n monitoring -f platform/tempo/values.yaml | kc -"
check "helm template otel-collector opentelemetry-collector --repo https://open-telemetry.github.io/opentelemetry-helm-charts --version $OTEL_COLLECTOR_VERSION -n monitoring -f platform/otel-collector/values.yaml | kc -"
# On EKS a LoadBalancer Service with no class makes EKS's own controller create
# a Classic Load Balancer that nothing here knows about. Traefik's must be the
# one LoadBalancer, with the AWS Load Balancer Controller's class. grep -c reads
# to the end; -q would leave early and fail helm on a broken pipe
# (TROUBLESHOOTING 26).
traefik_eks="helm template traefik traefik/traefik --version $TRAEFIK_VERSION -n traefik -f platform/traefik/values.yaml -f platform/traefik/values-eks.yaml"
check "[ \"\$($traefik_eks | grep -c 'type: LoadBalancer')\" = 1 ]"
check "[ \"\$($traefik_eks | grep -c 'loadBalancerClass: service.k8s.aws/nlb')\" = 1 ]"

[ "$failed" -eq 0 ] || fail "$failed check(s) failed"
step "all valid"
