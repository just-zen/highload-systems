{{- define "carsharing.workload" -}}
{{- if ne .Release.Namespace "istio-ingress" }}
{{- $name := .Chart.Name }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
spec:
  {{- if not .Values.autoscale }}
  replicas: {{ .Values.replicas }}
  {{- end }}
  strategy:
    rollingUpdate:
      maxUnavailable: 1
      maxSurge: 0
  selector:
    matchLabels: {app: {{ $name }}}
  template:
    metadata:
      labels:
        app: {{ $name }}
        metrics: fleet
        sidecar.istio.io/inject: "true"
      annotations:
        prometheus.istio.io/merge-metrics: "false"
        sidecar.istio.io/nativeSidecar: "true"
        sidecar.istio.io/proxyCPU: 100m
        sidecar.istio.io/proxyMemory: 128Mi
        proxy.istio.io/config: '{"holdApplicationUntilProxyStarts":true,"terminationDrainDuration":"10s"}'
    spec:
      terminationGracePeriodSeconds: 45
      {{- if .Values.spread }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          nodeTaintsPolicy: Honor
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels: {app: {{ $name }}}
      {{- end }}
      containers:
        - name: {{ $name }}
          image: {{ .Values.image | quote }}
          ports:
            - {name: http, containerPort: 8080}
            - {name: admin, containerPort: 8081}
            - {name: metrics, containerPort: 9090}
          {{- if eq $name "payment-worker" }}
          env:
            - name: MAX_INFLIGHT_PAYMENTS
              value: {{ .Values.concurrency | quote }}
          {{- end }}
          envFrom:
            - secretRef: {name: {{ $name }}-config}
          readinessProbe:
            httpGet: {path: /ready, port: admin}
            periodSeconds: 2
          lifecycle:
            preStop:
              httpGet: {path: /drain, port: admin}
          resources: {{- toYaml .Values.resources | nindent 12 }}
{{- if eq $name "city-service" }}
---
apiVersion: v1
kind: Service
metadata:
  name: city-service
spec:
  selector: {app: city-service}
  ports:
    - {name: http, port: 8080, targetPort: http}
{{- end }}
{{- if .Values.autoscale }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: {{ $name }}}
  minReplicas: {{ .Values.minReplicas }}
  maxReplicas: {{ .Values.maxReplicas }}
  metrics:
    - type: ContainerResource
      containerResource:
        name: cpu
        container: {{ $name }}
        target: {type: Utilization, averageUtilization: {{ .Values.targetCPU }}}
{{- end }}
{{- if .Values.disruptionBudget }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
spec:
  maxUnavailable: 1
  selector:
    matchLabels: {app: {{ $name }}}
{{- end }}
{{- end }}
{{- end }}
