#!/usr/bin/env python3
"""Gera prometheus-alerts.yaml: as regras de alerta do Prometheus do saradomin como
regras do Grafana Alerting, que avisam pela política de notificação do Grafana.

Lê as regras do kube-prometheus-stack renderizando o chart na versão e com os values
de helmchart.yaml, mais as de disk-pressure-rules.yaml. Entram as de severity critical
ou warning. Rode de novo ao mudar o chart, os values ou disk-pressure-rules.yaml.

Requer helm, yq (mikefarah) e acesso ao repositório do chart.
"""

import hashlib
import json
import re
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUTPUT = HERE / "prometheus-alerts.yaml"
SEVERITIES = {"critical", "warning"}
FOLDER = "Prometheus"
DATASOURCE_UID = "prometheus"

# Nas regras do Grafana, $value é o texto de toda a avaliação; o número da consulta,
# que é o que as anotações do Prometheus esperam, está em $values.query.Value.
VALUE = re.compile(r"\$value\b(?!s)")


def run(*args, stdin=None):
    return subprocess.run(args, input=stdin, capture_output=True, text=True, check=True).stdout


def prometheus_rules(manifests):
    return json.loads(run("yq", "ea", "-o", "json", '[select(.kind == "PrometheusRule")]', "-", stdin=manifests))


def chart_manifests():
    chart = json.loads(run("yq", "-o", "json", HERE / "helmchart.yaml"))["spec"]
    return run(
        "helm", "template", "kube-prometheus-stack", chart["chart"],
        "--repo", chart["repo"], "--version", chart["version"],
        "--namespace", chart["targetNamespace"], "--values", "-",
        stdin=chart["valuesContent"],
    )


def grafana_rule(group, rule):
    if "keep_firing_for" in rule:
        raise SystemExit(f"{rule['alert']}: keep_firing_for não é convertido")
    labels = rule.get("labels", {})
    key = json.dumps([group, rule["alert"], labels], sort_keys=True)
    return {
        "uid": "prom-" + hashlib.sha1(key.encode()).hexdigest()[:16],
        "title": rule["alert"],
        "condition": "firing",
        "for": rule.get("for", "0s"),
        "noDataState": "OK",
        "execErrState": "Error",
        "labels": labels,
        "annotations": {k: VALUE.sub("$values.query.Value", v) for k, v in rule.get("annotations", {}).items()},
        "data": [
            {
                "refId": "query",
                "relativeTimeRange": {"from": 600, "to": 0},
                "datasourceUid": DATASOURCE_UID,
                "model": {"refId": "query", "expr": rule["expr"].strip(), "instant": True, "range": False},
            },
            # Uma série na resposta é um alerta disparando, qualquer que seja o valor,
            # como no Prometheus. É a mesma conversão do importador do Grafana.
            {
                "refId": "firing",
                "datasourceUid": "__expr__",
                "model": {
                    "refId": "firing",
                    "type": "math",
                    "expression": "is_number($query) || is_nan($query) || is_inf($query)",
                },
            },
        ],
    }


def grafana_groups(rule_objects):
    groups = []
    for obj in rule_objects:
        for group in obj["spec"]["groups"]:
            rules = [
                grafana_rule(group["name"], rule)
                for rule in group["rules"]
                if "alert" in rule and rule.get("labels", {}).get("severity") in SEVERITIES
            ]
            if rules:
                groups.append({"orgId": 1, "name": group["name"], "folder": FOLDER, "interval": "1m", "rules": rules})
    return groups


def main():
    groups = grafana_groups(prometheus_rules(chart_manifests()) + prometheus_rules((HERE / "disk-pressure-rules.yaml").read_text()))
    uids = [rule["uid"] for group in groups for rule in group["rules"]]
    names = [group["name"] for group in groups]
    assert len(set(uids)) == len(uids) and len(set(names)) == len(names), "uid ou grupo repetido"

    # Um ConfigMap por grupo: o Argo aplica do lado do cliente, e um ConfigMap com
    # todas as regras passaria do limite de 256 KiB da anotação last-applied-configuration.
    configmaps = [
        {
            "apiVersion": "v1",
            "kind": "ConfigMap",
            "metadata": {
                "name": f"prometheus-alerts-{group['name']}",
                "namespace": "observability",
                "labels": {"grafana_alert": "1"},
            },
            "data": {
                f"prometheus-{group['name']}.yaml": run(
                    "yq", "-P", "-o", "yaml", stdin=json.dumps({"apiVersion": 1, "groups": [group]})
                )
            },
        }
        for group in groups
    ]
    header = (
        "# Gerado por prometheus-alerts.py a partir das regras do kube-prometheus-stack e de\n"
        "# disk-pressure-rules.yaml. Não edite à mão: rode o script de novo.\n"
    )
    documents = [run("yq", "-P", "-o", "yaml", stdin=json.dumps(configmap)) for configmap in configmaps]
    OUTPUT.write_text(header + "---\n".join(documents))
    print(f"{len(uids)} regras em {len(groups)} grupos -> {OUTPUT.name}")


if __name__ == "__main__":
    main()
