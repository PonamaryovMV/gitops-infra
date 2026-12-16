{{- define "fp-parent.render" -}}
{{- $as := required "fpParent.as is required" (.Values.fpParent).as -}}
{{- $fp := required "fpParent.fp is required" (.Values.fpParent).fp -}}
{{- $env := required "fpParent.env is required" (.Values.fpParent).env -}}
{{- $defaultChartRepo := (.Values.fpParent).chartRepo | default "ghcr.io/ponamaryovmv/charts" -}}
{{- $defaultChartName := (.Values.fpParent).chartName | default "main" -}}
{{- $defaultChartVersion := (.Values.fpParent).chartVersion | default "0.0.3" -}}
{{- $project := (.Values.fpParent).project | default "workloads" -}}
{{- $ns := printf "%s-%s-%s" $as $fp $env -}}

{{/* 1. Собираем все сервисы ФП по наличию <svc>/values.yaml (исключая common и templates) */}}
{{- $services := dict -}}
{{- $svcCharts := dict -}}
{{- range $path, $_ := .Files.Glob "*/values.yaml" -}}
  {{- $parts := splitList "/" $path -}}
  {{- $svc := index $parts 0 -}}
  {{- if and (ne $svc "common") (ne $svc "templates") -}}
    {{- $valFile := printf "%s/values.yaml" $svc -}}
    {{- $relFile := printf "%s/release.yaml" $svc -}}
    {{- $chartFile := printf "%s/Chart.yaml" $svc -}}

    {{- $valDict := ($.Files.Get $valFile | fromYaml) | default dict -}}
    {{- $relDict := ($.Files.Get $relFile | fromYaml) | default dict -}}
    {{- $merged := mergeOverwrite (deepCopy $valDict) $relDict -}}
    {{- $childValues := deepCopy $merged -}}
    {{- if hasKey $merged "main" -}}
      {{- $childValues = mergeOverwrite (deepCopy ($merged.main | default dict)) (omit $merged "main") -}}
    {{- end -}}
    {{- $_ := set $services $svc $childValues -}}

    {{- $cRepo := $defaultChartRepo -}}
    {{- $cName := $defaultChartName -}}
    {{- $cVer := $defaultChartVersion -}}
    {{- $chartRaw := $.Files.Get $chartFile -}}
    {{- if $chartRaw -}}
      {{- $chartDict := ($chartRaw | fromYaml) | default dict -}}
      {{- $deps := $chartDict.dependencies | default list -}}
      {{- if gt (len $deps) 0 -}}
        {{- $dep0 := index $deps 0 -}}
        {{- if $dep0.repository -}}
          {{- $cRepo = trimPrefix "oci://" $dep0.repository -}}
        {{- end -}}
        {{- if $dep0.name -}}
          {{- $cName = $dep0.name -}}
        {{- end -}}
        {{- if $dep0.version -}}
          {{- $cVer = toString $dep0.version -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
    {{- $_ := set $svcCharts $svc (dict "repo" $cRepo "name" $cName "version" $cVer) -}}
  {{- end -}}
{{- end -}}

{{/* 2. Вычисляем sync-wave для каждого сервиса по deploy.dependsOn (Bellman-Ford, до 10 волн) */}}
{{- $waves := dict -}}
{{- range $svc, $_ := $services -}}
  {{- $_ := set $waves $svc 0 -}}
{{- end -}}
{{- range until 10 -}}
  {{- range $svc, $cfg := $services -}}
    {{- $deps := ($cfg.deploy).dependsOn | default list -}}
    {{- $cur := int (index $waves $svc) -}}
    {{- range $dep := $deps -}}
      {{- if not (hasKey $waves $dep) -}}
        {{- fail (printf "Service '%s' depends on unknown service '%s' in %s/%s/%s" $svc $dep $as $fp $env) -}}
      {{- end -}}
      {{- $candidate := add (int (index $waves $dep)) 1 | int -}}
      {{- if gt $candidate $cur -}}
        {{- $cur = $candidate -}}
      {{- end -}}
    {{- end -}}
    {{- $_ := set $waves $svc $cur -}}
  {{- end -}}
{{- end -}}
{{- range $svc, $w := $waves -}}
  {{- if ge (int $w) 10 -}}
    {{- fail (printf "Cyclic dependency or depth >= 10 detected at service '%s'" $svc) -}}
  {{- end -}}
{{- end -}}

{{/* 3. Если есть общие манифесты ФП (common/*.yaml), рендерим Namespace (-2) и сами манифесты (-1) внутри родителя */}}
{{- $commonFiles := .Files.Glob "common/*.yaml" -}}
{{- if gt (len $commonFiles) 0 }}
apiVersion: v1
kind: Namespace
metadata:
  name: {{ $ns }}
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
{{- range $cPath, $_ := $commonFiles }}
  {{- $raw := $.Files.Get $cPath | replace "\r\n" "\n" -}}
  {{- range $doc := splitList "\n---\n" $raw -}}
    {{- $obj := $doc | fromYaml -}}
    {{- if and $obj (hasKey $obj "kind") -}}
      {{- $meta := ($obj.metadata | default dict) -}}
      {{- $_ := set $meta "namespace" $ns -}}
      {{- $ann := ($meta.annotations | default dict) -}}
      {{- $_ := set $ann "argocd.argoproj.io/sync-wave" "-1" -}}
      {{- $_ := set $meta "annotations" $ann -}}
      {{- $_ := set $obj "metadata" $meta }}
---
{{ toYaml $obj }}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/* 4. Генерируем дочерние Application для каждого сервиса с sync-wave, версией чарта из Chart.yaml и valuesObject */}}
{{- range $svc := keys $services | sortAlpha -}}
  {{- $cfg := index $services $svc -}}
  {{- $sc := index $svcCharts $svc -}}
  {{- $wave := index $waves $svc -}}
  {{- $cfgHash := (printf "%s|%s" (toJson $cfg) $sc.version) | sha256sum }}
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: {{ printf "%s-%s-%s-%s" $as $fp $svc $env }}
  namespace: argocd
  labels:
    stand/layer: workloads
    stand/fp: {{ printf "%s-%s" $as $fp }}
    stand/service: {{ $svc }}
    stand/env: {{ $env }}
  annotations:
    argocd.argoproj.io/sync-wave: {{ $wave | quote }}
spec:
  project: {{ $project }}
  source:
    repoURL: {{ $sc.repo }}
    chart: {{ $sc.name }}
    targetRevision: {{ $sc.version | quote }}
    helm:
      releaseName: {{ printf "%s-%s-%s" $as $fp $svc }}
      parameters:
        - name: global._configHash
          value: {{ $cfgHash | quote }}
      valuesObject:
{{ toYaml $cfg | indent 8 }}
  destination:
    server: https://kubernetes.default.svc
    namespace: {{ $ns }}
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
    retry:
      limit: 5
      backoff:
        duration: 10s
        factor: 2
        maxDuration: 1m
{{- end -}}
{{- end -}}
