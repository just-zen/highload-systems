variable "environment" { type = string }
variable "monitoring" { type = string }

locals {
  istio_repo    = "https://blob.istio.io/istio-release/charts"
  istio_version = "1.31.2"
}

resource "helm_release" "base" {
  name             = "base"
  chart            = "base"
  repository       = local.istio_repo
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  chart            = "istiod"
  repository       = local.istio_repo
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${path.root}/istiod-values-${var.environment}.yaml")]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "gateway"
  chart            = "gateway"
  repository       = local.istio_repo
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  values           = [file("${path.root}/gateway-values-${var.environment}.yaml")]
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  chart            = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  version          = "79.1.1"
  namespace        = "monitoring"
  create_namespace = true
  values           = [var.monitoring]
}

resource "helm_release" "metrics" {
  name             = "metrics-server"
  chart            = "metrics-server"
  repository       = "https://kubernetes-sigs.github.io/metrics-server/"
  version          = "3.12.2"
  namespace        = "kube-system"
  create_namespace = true
  values           = [file("${path.root}/metrics-values.yaml")]
}
