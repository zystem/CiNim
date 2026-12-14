"""The databases of a shard and of its storage service are two clusters that cannot reach each other (docs/database.md, section 10), read from what the two charts render.

usage: chartcheck.py SHARD_RENDER.yaml STORAGE_RENDER.yaml     (the output of `helm template` of cinim-shard and of cinim-storage, in one namespace)

It reads the Pods (their labels), the NetworkPolicies and the addresses of rqlite in the environment of the core and of the service, and works out who may reach port 4001 and 4002 of each rqlite.
Prints one line for each fault and exits 1; prints `ok` and exits 0 when there is none. Used by tests/unit/tcharts.nim, which also feeds it charts that break each rule on purpose.
"""
import re
import sys

import yaml


def load(path):
    with open(path, encoding="utf-8") as f:
        return [d for d in yaml.safe_load_all(f) if d]


def pods(docs):
    """name -> (kind, labels, containers) of every pod template"""
    out = {}
    for d in docs:
        if d["kind"] in ("StatefulSet", "Deployment"):
            t = d["spec"]["template"]
            out[d["metadata"]["name"]] = (d["kind"], t["metadata"].get("labels", {}), t["spec"].get("containers", []))
    return out


def policies(docs):
    return [d for d in docs if d["kind"] == "NetworkPolicy"]


def selects(selector, labels):
    return all(labels.get(k) == v for k, v in (selector or {}).get("matchLabels", {}).items())


def allowed(policy_docs, target_labels, source_labels, port):
    """whether the policies let a pod with `source_labels` (in the same namespace) reach `port` of a pod with `target_labels`; no policy that selects the pod is everything allowed"""
    chosen = [p for p in policy_docs if selects(p["spec"].get("podSelector"), target_labels) and "Ingress" in p["spec"].get("policyTypes", ["Ingress"])]
    if not chosen:
        return True
    for p in chosen:
        for rule in p["spec"].get("ingress", []) or []:
            ports = rule.get("ports")
            if ports is not None and port not in [x.get("port") for x in ports]:
                continue
            sources = rule.get("from")
            if sources is None or sources == []:
                return True                                    # no `from`: every pod
            for s in sources:
                if "podSelector" in s and "namespaceSelector" not in s and selects(s["podSelector"], source_labels):
                    return True
                if "namespaceSelector" in s or "ipBlock" in s:
                    return True                                # reaches beyond the namespace: counted as open, the charts have no such rule for these ports
    return False


def env_of(containers, name):
    for c in containers:
        for e in c.get("env", []) or []:
            if e["name"] == name and "value" in e:
                return e["value"]
    return None


def host(url):
    m = re.match(r"^https?://([^:/]+)", url or "")
    return m.group(1) if m else None


def check(shard_docs, storage_docs):
    faults = []
    sp, tp = pods(shard_docs), pods(storage_docs)
    pols = policies(shard_docs) + policies(storage_docs)
    shard_rq = next((v for k, v in sp.items() if v[0] == "StatefulSet" and any(c["name"] == "rqlite" for c in v[2])), None)
    store_rq = next((v for k, v in tp.items() if v[0] == "StatefulSet" and any(c["name"] == "rqlite" for c in v[2])), None)
    core = sp.get("cinim-core")
    blobgate = next((v for k, v in tp.items() if v[0] == "Deployment" and any(c["name"] == "blobgate" for c in v[2])), None)
    garage = next((v for k, v in tp.items() if v[0] == "StatefulSet" and any(c["name"] == "garage" for c in v[2])), None)
    if not (shard_rq and store_rq and core and blobgate):
        return ["the charts did not render the pods that this check needs (the rqlite of the shard and of the service, the core, blobgate)"]
    rq_h, rq_s, core_l, bg_l = shard_rq[1], store_rq[1], core[1], blobgate[1]

    # the two clusters are not mistaken for each other or for the service: no label set of a pod fits the selector of another's policy
    if all(rq_h.get(k) == v for k, v in rq_s.items()) or all(rq_s.get(k) == v for k, v in rq_h.items()):
        faults.append("the pods of the two rqlite clusters have labels that fit each other's selector")
    for p in policies(storage_docs):
        if p["metadata"]["name"] == "cinim-storage" and (selects(p["spec"]["podSelector"], rq_s) or selects(p["spec"]["podSelector"], rq_h)):
            faults.append("the policy of the storage service selects a pod of rqlite")

    # who may reach the API (4001) and the Raft port (4002) of each rqlite
    reach = [
        ("the service of storage", bg_l, rq_s, True, 4001), ("the service of storage", bg_l, rq_h, False, 4001),
        ("the core", core_l, rq_h, True, 4001), ("the core", core_l, rq_s, False, 4001),
        ("a node of the shard's rqlite", rq_h, rq_h, True, 4002), ("a node of the shard's rqlite", rq_h, rq_s, False, 4002),
        ("a node of the storage rqlite", rq_s, rq_s, True, 4002), ("a node of the storage rqlite", rq_s, rq_h, False, 4002),
        ("the core", core_l, rq_h, False, 4002), ("the service of storage", bg_l, rq_s, False, 4002),
    ]
    if garage:
        reach += [("garage", garage[1], rq_s, False, 4001), ("garage", garage[1], rq_h, False, 4001)]
    for who, src, dst, want, port in reach:
        got = allowed(pols, dst, src, port)
        if got != want:
            which = "the shard's rqlite" if dst is rq_h else "the storage rqlite"
            faults.append("%s %s reach port %d of %s" % (who, "cannot" if want else "can", port, which))

    # the addresses: each reaches its own
    core_url = host(env_of(core[2], "CINIM_RQLITE_URL"))
    bg_url = host(env_of(blobgate[2], "BLOBGATE_RQLITE_URL"))
    services = {d["metadata"]["name"] for d in storage_docs if d["kind"] == "Service"}
    if core_url is None or bg_url is None:
        faults.append("the address of rqlite is not in the environment of the core or of the service")
    elif core_url == bg_url:
        faults.append("the core and the storage service use the same rqlite address (%s)" % core_url)
    elif bg_url not in services:
        faults.append("the storage service's rqlite address %s is not a Service of the storage chart" % bg_url)

    # one version, by digest
    def image(pod):
        return next(c["image"] for c in pod[2] if c["name"] == "rqlite")
    if image(shard_rq) != image(store_rq):
        faults.append("the two rqlite clusters run different images: %s and %s" % (image(shard_rq), image(store_rq)))
    if "@sha256:" not in image(store_rq):
        faults.append("the storage rqlite image has no digest")
    return faults


def main(argv):
    if len(argv) != 3:
        print(__doc__)
        return 2
    faults = check(load(argv[1]), load(argv[2]))
    for f in faults:
        print(f)
    if not faults:
        print("ok")
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
