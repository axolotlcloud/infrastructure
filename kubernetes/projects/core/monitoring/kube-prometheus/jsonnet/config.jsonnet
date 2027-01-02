local grafana = import 'kube-prometheus/components/grafana.libsonnet';

local grafanaNamespace = 'grafana';
local grafanaDashboardLabel = 'grafana';

// Talos control-plane nodes mint 10-minute admin certificates for their own
// API clients, so drop the (0, 1800] bucket from the quantile but keep expired
// certificates (le="0" / le="0.0"). A real certificate goes quiet in its last
// 30 minutes. Match both integer and float le values for Prometheus 2 and 3.
local clientCertExpirationExpr(threshold) = |||
  apiserver_client_certificate_expiration_seconds_count{job="apiserver"} > 0 and on (job) histogram_quantile(0.01, sum by (job, le) (rate(apiserver_client_certificate_expiration_seconds_bucket{job="apiserver",le=~"0(\\.0)?"}[5m]) or clamp_min(rate(apiserver_client_certificate_expiration_seconds_bucket{job="apiserver",le!~"0(\\.0)?|1800(\\.0)?"}[5m]) - on (job, instance) group_left () (rate(apiserver_client_certificate_expiration_seconds_bucket{job="apiserver",le=~"1800(\\.0)?"}[5m]) - on (job, instance) rate(apiserver_client_certificate_expiration_seconds_bucket{job="apiserver",le=~"0(\\.0)?"}[5m])), 0))) < %d
||| % threshold;

// No CPU limit, and the memory request equals the limit. Memory is sized from
// each container's 7-day peak working set, with headroom.
local resources(cpu, memory) = {
  requests: { cpu: cpu, memory: memory },
  limits: { memory: memory },
};

local kp = (import 'kube-prometheus/main.libsonnet') +
           (import 'kube-prometheus/addons/all-namespaces.libsonnet') + {
  values+:: {
    common+: {
      namespace: 'monitoring',
      // Talos labels its control-plane static pods like kubeadm does.
      platform: 'kubeadm',
      // Newer than the version kube-prometheus pins.
      versions+: {
        blackboxExporter: '0.30.0',
      },
    },
    prometheus+: {
      namespaces: [],
      // Peaks on 3.12: 5.5Gi working set, 2.4Gi RSS.
      resources: {
        requests: { memory: '8Gi' },
        limits: { memory: '8Gi' },
      },
    },
    alertmanager+: {
      resources: resources('4m', '100Mi'),
    },
    // Applies to all three containers: the exporter, its reloader, and its proxy.
    blackboxExporter+: {
      resources: resources('10m', '64Mi'),
    },
    kubeStateMetrics+: {
      resources: resources('10m', '192Mi'),
      kubeRbacProxyMain: { resources: resources('20m', '40Mi') },
      kubeRbacProxySelf: { resources: resources('10m', '40Mi') },
    },
    nodeExporter+: {
      resources: resources('102m', '64Mi'),
      kubeRbacProxy: { resources: resources('10m', '64Mi') },
    },
    prometheusAdapter+: {
      resources: resources('102m', '180Mi'),
    },
    prometheusOperator+: {
      resources: resources('100m', '200Mi'),
      kubeRbacProxy: { resources: resources('10m', '40Mi') },
      // The config-reloader sidecars of Prometheus and Alertmanager; a CPU
      // limit of 0 tells the operator to set none.
      configReloaderResources: {
        requests: { cpu: '10m', memory: '64Mi' },
        limits: { cpu: '0', memory: '64Mi' },
      },
    },
    grafana+:: {
      namespace:: grafanaNamespace,
    },
  },
  // Setup Prometheus PVC
  prometheus+:: {
    prometheus+: {
      spec+: {
        retention: '7d',
        storage: {
          volumeClaimTemplate: {
            apiVersion: 'v1',
            kind: 'PersistentVolumeClaim',
            spec: {
              accessModes: ['ReadWriteOnce'],
              resources: { requests: { storage: '200Gi' } },
            },
          },
        },
      },
    },
    networkPolicy+: {
      spec+: {
        ingress+: [
          {
            from: [{
              namespaceSelector: {
                matchLabels: {
                  "kubernetes.io/metadata.name": "grafana",
                },
              },
            }],
            ports: [{
              port: 15008,
              protocol: "TCP",
            }],
          },
          {
            from: [{
              namespaceSelector: {
                matchLabels: {
                  name: "kiali",
                },
              },
            }],
            ports: [{
              port: 15008,
              protocol: "TCP",
            }],
          },
        ],
      },
    },
  },
  kubernetesControlPlane+: {
    prometheusRule+: {
      spec+: {
        groups: std.map(function(group) group {
          rules: std.map(function(rule)
            if std.objectHas(rule, 'alert') && rule.alert == 'KubeClientCertificateExpiration' then
              rule { expr: clientCertExpirationExpr(if rule.labels.severity == 'critical' then 86400 else 604800) }
            else rule, group.rules),
        }, super.groups),
      },
    },
  },
  // KubeVirt's alerts read the kubevirt.io/schedulable node label.
  kubeStateMetrics+: {
    deployment+: {
      spec+: {
        template+: {
          spec+: {
            containers: std.map(function(c)
              if c.name == 'kube-state-metrics' then
                c { args+: ['--metric-labels-allowlist=nodes=[kubevirt.io/schedulable]'] }
              else c, super.containers),
          },
        },
      },
    },
  },
  // Disable all grafana-related objects apart from dashboards
  grafana+:: {
    deployment:: {},
    config:: {},
    dashboardDatasources:: {},
    dashboardSources:: {},
    prometheusRule:: {},
    serviceAccount:: {},
    serviceMonitor:: {},
    networkPolicy:: {},
    service:: {},
  },
};

local grafanaOperatorDashboard(item) = {
  apiVersion: 'grafana.integreatly.org/v1beta1',
  kind: 'GrafanaDashboard',
  metadata: {
    name: item.metadata.name,
    namespace: grafanaNamespace,
  },
  spec: {
    instanceSelector: {
      matchLabels: {
        dashboards: grafanaDashboardLabel,
      },
    },
    configMapRef: {
      name: item.metadata.name,
      key: std.objectFields(item.data)[0],
    },
  },
};

local withoutCrds(items) = std.filter(function(item) item.kind != 'CustomResourceDefinition', items);

{
  apiVersion: 'config.kubernetes.io/v1',
  kind: 'ResourceList',
  items: withoutCrds([kp.kubePrometheus.namespace] +
         [kp.prometheusOperator[name] for name in std.objectFields(kp.prometheusOperator)] +
         [kp.alertmanager[name] for name in std.objectFields(kp.alertmanager)] +
         [kp.blackboxExporter[name] for name in std.objectFields(kp.blackboxExporter)] +
         [kp.grafana[name] for name in std.objectFields(kp.grafana)] +
         [grafanaOperatorDashboard(item) for item in kp.grafana.dashboardDefinitions.items] +
         [kp.kubeStateMetrics[name] for name in std.objectFields(kp.kubeStateMetrics)] +
         [kp.kubernetesControlPlane[name] for name in std.objectFields(kp.kubernetesControlPlane)] +
         [kp.nodeExporter[name] for name in std.objectFields(kp.nodeExporter)] +
         [kp.prometheus[name] for name in std.objectFields(kp.prometheus)] +
         [kp.prometheusAdapter[name] for name in std.objectFields(kp.prometheusAdapter)]),
}
