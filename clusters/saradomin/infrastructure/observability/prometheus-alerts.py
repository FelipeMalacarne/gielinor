#!/usr/bin/env python3
"""Gera prometheus-alerts.yaml: as regras de alerta do Prometheus do saradomin como
regras do Grafana Alerting, que avisam pela política de notificação do Grafana.

Lê as regras do kube-prometheus-stack renderizando o chart na versão e com os values
de helmchart.yaml, mais as de RULE_FILES (disk-pressure-rules.yaml, zfs-rules.yaml e disk-health-rules.yaml). Entram
as de severity critical ou warning. Rode `make prometheus-alerts` ao mudar o chart, os
values ou um dos RULE_FILES; `make prometheus-alerts-check` falha se o arquivo divergir.

Requer helm, yq (mikefarah) e acesso ao repositório do chart.
"""

import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUTPUT = HERE / "prometheus-alerts.yaml"
RULE_FILES = ["disk-pressure-rules.yaml", "zfs-rules.yaml", "disk-health-rules.yaml"]
SEVERITIES = {"critical", "warning"}
FOLDER = "Prometheus"
DATASOURCE_UID = "prometheus"
HEADER = (
    "# Gerado por prometheus-alerts.py a partir das regras do kube-prometheus-stack e de\n"
    "# disk-pressure-rules.yaml, zfs-rules.yaml e disk-health-rules.yaml. Não edite à mão: rode make prometheus-alerts.\n"
)

# Nas regras do Grafana, $value é o texto de toda a avaliação; o número da consulta,
# que é o que as anotações do Prometheus esperam, está em $values.query.Value.
VALUE = re.compile(r"\$value\b(?!s)")


def run(*args, stdin=None):
    return subprocess.run(args, input=stdin, capture_output=True, text=True, check=True).stdout


def to_yaml(value):
    return run("yq", "-P", "-o", "yaml", stdin=json.dumps(value))


def prometheus_rules(manifests):
    return json.loads(run("yq", "ea", "-o", "json", '[select(.kind == "PrometheusRule")]', "-", stdin=manifests))


def chart_manifests():
    chart = json.loads(run("yq", "-o", "json", HERE / "helmchart.yaml"))
    spec = chart["spec"]
    return run(
        "helm", "template", chart["metadata"]["name"], spec["chart"],
        "--repo", spec["repo"], "--version", spec["version"],
        "--namespace", spec["targetNamespace"], "--values", "-",
        stdin=spec["valuesContent"],
    )


def query(expr):
    return {
        "refId": "query",
        "relativeTimeRange": {"from": 600, "to": 0},
        "datasourceUid": DATASOURCE_UID,
        "model": {"refId": "query", "expr": expr, "instant": True, "range": False},
    }


def math(ref_id, expression):
    return {
        "refId": ref_id,
        "datasourceUid": "__expr__",
        "model": {"refId": ref_id, "type": "math", "expression": expression},
    }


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
        # Com o Prometheus fora (um restart, por exemplo), a regra fica no estado em que
        # estava; quem avisa da queda é a regra do grupo prometheus-datasource.
        "execErrState": "KeepLast",
        "labels": labels,
        "annotations": {k: VALUE.sub("$values.query.Value", v) for k, v in rule.get("annotations", {}).items()},
        "data": [
            query(rule["expr"].strip()),
            # Uma série na resposta é um alerta disparando, qualquer que seja o valor,
            # como no Prometheus. É a mesma conversão do importador do Grafana.
            math("firing", "is_number($query) || is_nan($query) || is_inf($query)"),
        ],
    }


DATASOURCE_DOWN = {
    "orgId": 1,
    "name": "prometheus-datasource",
    "folder": FOLDER,
    "interval": "1m",
    "rules": [
        {
            "uid": "prom-datasource-inacessivel",
            "title": "Prometheus inacessível",
            "condition": "down",
            "for": "5m",
            "noDataState": "OK",
            "execErrState": "Alerting",
            "labels": {"severity": "critical"},
            "annotations": {
                "summary": "O Grafana não consegue consultar o Prometheus do saradomin há 5 minutos",
                "description": "Enquanto a consulta falha, as outras regras da pasta Prometheus ficam no último estado e não avisam de nada novo.",
            },
            "data": [query("vector(1)"), math("down", "$query == 0")],
        }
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
    return groups + [DATASOURCE_DOWN]


def previous_uids():
    """Uids que o arquivo atual provisiona ou já manda apagar."""
    if not OUTPUT.exists():
        return set()
    files = json.loads(run("yq", "ea", "-o", "json", "[.data[] | from_yaml]", OUTPUT))
    return {
        entry["uid"]
        for file in files
        for entry in [rule for group in file.get("groups", []) for rule in group["rules"]] + file.get("deleteRules", [])
    }


def configmap(name, key, provisioning):
    return {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {"name": name, "namespace": "observability", "labels": {"grafana_alert": "1"}},
        "data": {key: to_yaml({"apiVersion": 1, **provisioning})},
    }


def render():
    groups = grafana_groups(prometheus_rules(chart_manifests()) + [rule for name in RULE_FILES for rule in prometheus_rules((HERE / name).read_text())])
    uids = [rule["uid"] for group in groups for rule in group["rules"]]
    names = [group["name"] for group in groups]
    if len(set(uids)) != len(uids) or len(set(names)) != len(names):
        raise SystemExit("uid ou grupo repetido")

    # O provisionamento por arquivo não apaga a regra que some do arquivo. Toda regra que
    # já saiu fica em deleteRules para sempre, para que o Grafana a apague mesmo que
    # o script rode de novo antes do deploy.
    deleted = sorted(previous_uids() - set(uids))

    # Um ConfigMap por grupo: o Argo aplica do lado do cliente, e um ConfigMap com
    # todas as regras passaria do limite de 256 KiB da anotação last-applied-configuration.
    configmaps = [configmap(f"prometheus-alerts-{g['name']}", f"prometheus-{g['name']}.yaml", {"groups": [g]}) for g in groups]
    if deleted:
        configmaps.append(configmap(
            "prometheus-alerts-deleted", "prometheus-deleted.yaml",
            {"deleteRules": [{"orgId": 1, "uid": uid} for uid in deleted]},
        ))
    summary = f"{len(uids)} regras em {len(groups)} grupos, {len(deleted)} apagadas"
    return HEADER + "---\n".join(to_yaml(c) for c in configmaps), summary


def main():
    text, summary = render()
    if sys.argv[1:] == ["--check"]:
        if OUTPUT.read_text() != text:
            raise SystemExit(f"{OUTPUT.name} diverge do chart: rode make prometheus-alerts")
        print(f"{OUTPUT.name} em dia: {summary}")
        return
    OUTPUT.write_text(text)
    print(f"{summary} -> {OUTPUT.name}")


if __name__ == "__main__":
    main()
