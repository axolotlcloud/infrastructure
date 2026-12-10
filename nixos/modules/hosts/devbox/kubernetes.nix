# Read-only cluster access with the devbox ServiceAccount. Its token Secret is
# attached to the VM as a disk (serial "k8s"); the RBAC is in
# kubernetes/projects/apps/devbox/rbac.yaml.
let
  dir = "/var/lib/devbox-k8s";
in
{
  den.aspects.devbox.nixos =
    { pkgs, ... }:
    let
      promql = pkgs.writeShellApplication {
        name = "promql";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.jq
          pkgs.kubectl
        ];
        text = ''
          usage() {
            cat >&2 <<'EOF'
          Usage: promql <query> [--range <duration>] [--step <duration>] [--time <rfc3339|unix>]

          Run a read-only PromQL query against Prometheus through the Kubernetes API server proxy.
          Examples:
            promql 'up'
            promql 'rate(container_cpu_usage_seconds_total[5m])' --range 1h --step 1m
          EOF
          }

          duration_to_seconds() {
            local raw=$1 value unit
            if [[ $raw =~ ^([0-9]+)([smhdw])$ ]]; then
              value=''${BASH_REMATCH[1]}
              unit=''${BASH_REMATCH[2]}
            else
              echo "invalid duration: $raw (expected e.g. 30s, 15m, 1h, 2d, 1w)" >&2
              return 1
            fi
            case "$unit" in
              s) echo "$value" ;;
              m) echo $((value * 60)) ;;
              h) echo $((value * 3600)) ;;
              d) echo $((value * 86400)) ;;
              w) echo $((value * 604800)) ;;
            esac
          }

          urlencode() {
            printf '%s' "$1" | jq -sRr @uri
          }

          query=""
          range=""
          step=""
          at_time=""

          while [[ $# -gt 0 ]]; do
            case "$1" in
              -h|--help)
                usage
                exit 0
                ;;
              --range)
                [[ $# -ge 2 ]] || { echo "--range requires a value" >&2; exit 2; }
                range=$2
                shift 2
                ;;
              --step)
                [[ $# -ge 2 ]] || { echo "--step requires a value" >&2; exit 2; }
                step=$2
                shift 2
                ;;
              --time)
                [[ $# -ge 2 ]] || { echo "--time requires a value" >&2; exit 2; }
                at_time=$2
                shift 2
                ;;
              --)
                shift
                if [[ $# -gt 0 && -z $query ]]; then
                  query=$1
                  shift
                fi
                ;;
              -*)
                echo "unknown option: $1" >&2
                usage
                exit 2
                ;;
              *)
                if [[ -n $query ]]; then
                  echo "unexpected argument: $1" >&2
                  usage
                  exit 2
                fi
                query=$1
                shift
                ;;
            esac
          done

          if [[ -z $query ]]; then
            usage
            exit 2
          fi

          if [[ -n $range && -n $at_time ]]; then
            echo "--range and --time cannot be used together" >&2
            exit 2
          fi

          base="/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/api/v1"
          encoded_query=$(urlencode "$query")

          if [[ -n $range ]]; then
            secs=$(duration_to_seconds "$range")
            end=$(date +%s)
            start=$((end - secs))
            step=''${step:-1m}
            path="$base/query_range?query=$encoded_query&start=$start&end=$end&step=$(urlencode "$step")"
          else
            if [[ -n $step ]]; then
              echo "--step requires --range" >&2
              exit 2
            fi
            path="$base/query?query=$encoded_query"
            if [[ -n $at_time ]]; then
              path="$path&time=$(urlencode "$at_time")"
            fi
          fi

          response=$(kubectl get --raw "$path")
          printf '%s\n' "$response" | jq .
        '';
      };

      logql = pkgs.writeShellApplication {
        name = "logql";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.jq
          pkgs.kubectl
        ];
        text = ''
          usage() {
            cat >&2 <<'EOF'
          Usage: logql <query> [--since <duration>] [--limit <n>] [--direction forward|backward]

          Run a read-only LogQL query against Loki through the Kubernetes API server proxy.
          Examples:
            logql '{job="kube-apiserver-audit"}' --since 1h --limit 50
          EOF
          }

          duration_to_seconds() {
            local raw=$1 value unit
            if [[ $raw =~ ^([0-9]+)([smhdw])$ ]]; then
              value=''${BASH_REMATCH[1]}
              unit=''${BASH_REMATCH[2]}
            else
              echo "invalid duration: $raw (expected e.g. 30s, 15m, 1h, 2d, 1w)" >&2
              return 1
            fi
            case "$unit" in
              s) echo "$value" ;;
              m) echo $((value * 60)) ;;
              h) echo $((value * 3600)) ;;
              d) echo $((value * 86400)) ;;
              w) echo $((value * 604800)) ;;
            esac
          }

          urlencode() {
            printf '%s' "$1" | jq -sRr @uri
          }

          query=""
          since="1h"
          limit="100"
          direction="backward"

          while [[ $# -gt 0 ]]; do
            case "$1" in
              -h|--help)
                usage
                exit 0
                ;;
              --since)
                [[ $# -ge 2 ]] || { echo "--since requires a value" >&2; exit 2; }
                since=$2
                shift 2
                ;;
              --limit)
                [[ $# -ge 2 ]] || { echo "--limit requires a value" >&2; exit 2; }
                limit=$2
                shift 2
                ;;
              --direction)
                [[ $# -ge 2 ]] || { echo "--direction requires a value" >&2; exit 2; }
                direction=$2
                shift 2
                ;;
              --)
                shift
                if [[ $# -gt 0 && -z $query ]]; then
                  query=$1
                  shift
                fi
                ;;
              -*)
                echo "unknown option: $1" >&2
                usage
                exit 2
                ;;
              *)
                if [[ -n $query ]]; then
                  echo "unexpected argument: $1" >&2
                  usage
                  exit 2
                fi
                query=$1
                shift
                ;;
            esac
          done

          if [[ -z $query ]]; then
            usage
            exit 2
          fi

          if [[ ! $limit =~ ^[0-9]+$ || $limit -eq 0 ]]; then
            echo "invalid limit: $limit (expected positive integer)" >&2
            exit 2
          fi

          if [[ $direction != "forward" && $direction != "backward" ]]; then
            echo "invalid direction: $direction (expected forward or backward)" >&2
            exit 2
          fi

          secs=$(duration_to_seconds "$since")
          end_sec=$(date +%s)
          start_sec=$((end_sec - secs))
          start_ns="''${start_sec}000000000"
          end_ns="''${end_sec}000000000"

          base="/api/v1/namespaces/loki/services/http:loki-gateway:http-metrics/proxy/loki/api/v1"
          path="$base/query_range?query=$(urlencode "$query")&start=$start_ns&end=$end_ns&limit=$limit&direction=$direction"

          response=$(kubectl get --raw "$path")
          printf '%s\n' "$response" | jq .
        '';
      };
    in
    {
      fileSystems.${dir} = {
        device = "/dev/disk/by-id/virtio-k8s";
        fsType = "iso9660";
        options = [
          "ro"
          "nofail"
        ];
      };

      environment.etc."kubernetes/devbox.kubeconfig".text = ''
        apiVersion: v1
        kind: Config
        clusters:
        - name: axolotl
          cluster:
            server: https://kubernetes.default.svc.cluster.local
            certificate-authority: ${dir}/ca.crt
        users:
        - name: devbox
          user:
            tokenFile: ${dir}/token
        contexts:
        - name: axolotl
          context:
            cluster: axolotl
            user: devbox
        current-context: axolotl
      '';
      environment.variables.KUBECONFIG = "/etc/kubernetes/devbox.kubeconfig";

      environment.systemPackages = with pkgs; [
        k9s
        kubectl
        logql
        promql
        talosctl
      ];
    };
}
