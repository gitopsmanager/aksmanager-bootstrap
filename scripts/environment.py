#!/usr/bin/env python3
# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
"""
Steps of the environment workflows (environment-network.yml,
environment-dns.yml, environment-cluster-file.yml) that are not Terraform.

An environment is one file, environments/<env>.json: the network, the NAT
gateway and the DNS zones a set of AKS clusters share. Each piece has a
"create" switch; off, the file names the existing thing instead (or none).

    validate        check environments/<env>.json, every rule and every
                    dependency between the pieces, before anything is created
    tfvars          write the variables of one Terraform unit
                    (terraform/environment/network or .../dns)
    check-destroy   refuse a destroy (or an apply that deletes) while a
                    clusters/*.json still depends on the unit; --force allows
    zone-records    refuse a DNS destroy while a zone made here still holds
                    records other than its own NS and SOA; --force allows
    record          write the unit's outputs into environments/<env>.outputs.json
    hosted-zones    add or update the environment's entry in hosted-zones.json
                    (--check: only say whether that would work)
    cluster-file    write clusters/<cluster>.json from the environment and its
                    recorded outputs, checked with scripts/create_cluster.py's
                    own validation

Standard library only. Tests: scripts/test_environment.py.
"""
import argparse
import copy
import ipaddress
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import create_cluster  # noqa: E402  (the cluster file's own rules)

# The name is also the DNS zone prefix and the certificate secret's prefix
# (<name>-dns-zone-certs): lower-case letters, digits and '-', as
# scripts/hosted_zones_tfvars.py requires of a prefix.
NAME_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
DOMAIN_RE = re.compile(r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
GUID_RE = create_cluster.GUID_RE
RG_RE = re.compile(r"^[\w\-.()]{1,90}(?<!\.)$")
LOCATION_RE = create_cluster.LOCATION_RE
SUBNET_RE = create_cluster.SUBNET_RE
VNET_RE = re.compile(r"^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Network/"
                     r"virtualNetworks/[^/]+$", re.IGNORECASE)
PUBLIC_ZONE_RE = re.compile(r"^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Network/"
                            r"dnszones/[^/]+$", re.IGNORECASE)
PRIVATE_ZONE_RE = re.compile(r"^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Network/"
                             r"privateDnsZones/[^/]+$", re.IGNORECASE)

ENV_KEYS = {"name", "domain", "subscription_id", "location", "network", "nat", "dns"}
NETWORK_KEYS = {"create", "resource_group", "cidr", "subnet_cidr", "vnet_id", "subnet_id"}
NAT_KEYS = {"create"}
DNS_KEYS = {"resource_group", "public_zone", "private_zone"}
ZONE_KEYS = {"create", "id"}
UNITS = ("network", "dns")

# The generated cluster file's network settings when none are given: the ones
# in clusters/example-az-dev-aks1.json (Azure CNI overlay with Cilium).
DEFAULT_POD_CIDR = "192.168.0.0/16"
DEFAULT_SERVICE_CIDR = "10.0.0.0/16"


class Refused(Exception):
    """A problem to report as ::error:: lines; raised, so the tests can see it."""

    def __init__(self, problems):
        self.problems = [problems] if isinstance(problems, str) else list(problems)
        super().__init__("; ".join(self.problems))


def load_json(path, what):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        raise Refused(f"{what} not found: {path}")
    except json.JSONDecodeError as e:
        raise Refused(f"{what} is not valid JSON ({path}): {e}")


def write_json(path, doc):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")


def gh_output(**kv):
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            for k, v in kv.items():
                f.write(f"{k}={v}\n")


def zone_name(env):
    """<name>.azure.<domain>: the public and the private zone share it."""
    return f"{env['name']}.azure.{env['domain']}"


def id_part(resource_id, segment):
    """The value after /<segment>/ in a resource ID, case-insensitively."""
    parts = str(resource_id).split("/")
    for i, p in enumerate(parts[:-1]):
        if p.lower() == segment.lower():
            return parts[i + 1]
    return ""


def network_of(value):
    try:
        return ipaddress.ip_network(str(value), strict=True)
    except ValueError:
        return None


def has_network(env):
    """A network the other pieces can use: made here, or named."""
    net = env.get("network") or {}
    return bool(net.get("create") or net.get("vnet_id"))


# ------------------------------------------------------------------ validate
def validate(env, expected_name=None):
    """Every problem in an environment file, as a list of messages."""
    errors = []
    if not isinstance(env, dict):
        return ["the file must be a JSON object"]
    extra = set(env) - ENV_KEYS
    if extra:
        errors.append(f"unknown keys {sorted(extra)}")
    for k in sorted(ENV_KEYS - set(env)):
        errors.append(f"missing {k}")
    if errors:
        return errors

    if not NAME_RE.match(str(env["name"])):
        errors.append("name: lower-case letters, digits and '-' only, 1-63 characters, starting and ending with "
                      "a letter or digit (it is also the DNS zone prefix)")
    elif expected_name is not None and env["name"] != expected_name:
        errors.append(f"name is {env['name']!r}, but the file is environments/{expected_name}.json")
    if not DOMAIN_RE.match(str(env["domain"])):
        errors.append(f"domain: a DNS domain in lower case, e.g. acme.com, got {env['domain']!r}")
    if not GUID_RE.match(str(env["subscription_id"])):
        errors.append(f"subscription_id: not a subscription ID: {env['subscription_id']!r}")
    if not LOCATION_RE.match(str(env["location"])):
        errors.append(f"location: an Azure region name, e.g. westeurope, got {env['location']!r}")

    net, nat, dns = env["network"], env["nat"], env["dns"]

    # ---- network
    if not isinstance(net, dict) or not isinstance(net.get("create"), bool):
        errors.append("network: an object with create: true or false")
        net = None
    else:
        extra = set(net) - NETWORK_KEYS
        if extra:
            errors.append(f"network: unknown keys {sorted(extra)}")
        if net["create"]:
            for k in ("vnet_id", "subnet_id"):
                if net.get(k):
                    errors.append(f"network.{k} names an existing network: not with network.create true")
            for k in ("resource_group", "cidr", "subnet_cidr"):
                if not net.get(k):
                    errors.append(f"network.{k} is needed when network.create is true")
            if net.get("resource_group") and not RG_RE.match(str(net["resource_group"])):
                errors.append(f"network.resource_group: not a resource group name: {net['resource_group']!r}")
            vnet = network_of(net.get("cidr", "")) if net.get("cidr") else None
            subnet = network_of(net.get("subnet_cidr", "")) if net.get("subnet_cidr") else None
            if net.get("cidr") and (vnet is None or vnet.version != 4):
                errors.append("network.cidr: the VNet's IPv4 address space, e.g. 10.20.0.0/16")
            if net.get("subnet_cidr") and (subnet is None or subnet.version != 4):
                errors.append("network.subnet_cidr: the node subnet's IPv4 range, e.g. 10.20.0.0/20")
            if vnet is not None and subnet is not None and vnet.version == 4 and subnet.version == 4:
                if not subnet.subnet_of(vnet):
                    errors.append(f"network.subnet_cidr {subnet} is not inside network.cidr {vnet}")
                # The cluster create gives Traefik the subnet's address with the
                # last octet 100 (scripts/create_cluster.py traefik_ip_from).
                traefik = ipaddress.ip_address(create_cluster.traefik_ip_from(str(subnet)))
                if traefik not in subnet:
                    errors.append(f"network.subnet_cidr {subnet} does not hold {traefik}, the address the cluster "
                                  "create gives Traefik (the subnet's address with the last octet 100): use a /25 "
                                  "or larger that starts on a .0")
        else:
            for k in ("resource_group", "cidr", "subnet_cidr"):
                if net.get(k):
                    errors.append(f"network.{k} is for a network made here: not with network.create false "
                                  "(name the existing one with vnet_id and subnet_id, or neither for no network)")
            vnet_id, subnet_id = net.get("vnet_id", ""), net.get("subnet_id", "")
            if bool(vnet_id) != bool(subnet_id):
                errors.append("network: vnet_id and subnet_id go together (both for an existing network, neither "
                              "for none)")
            if vnet_id and not VNET_RE.match(str(vnet_id)):
                errors.append("network.vnet_id: a VNet's resource ID (/subscriptions/.../virtualNetworks/<vnet>)")
            if subnet_id and not SUBNET_RE.match(str(subnet_id)):
                errors.append("network.subnet_id: a subnet's resource ID "
                              "(/subscriptions/.../virtualNetworks/<vnet>/subnets/<subnet>)")
            if vnet_id and subnet_id and VNET_RE.match(str(vnet_id)) and SUBNET_RE.match(str(subnet_id)) \
                    and not str(subnet_id).lower().startswith(str(vnet_id).lower() + "/subnets/"):
                errors.append("network.subnet_id is not a subnet of network.vnet_id")

    # ---- nat
    if not isinstance(nat, dict) or not isinstance(nat.get("create"), bool) or set(nat) - NAT_KEYS:
        errors.append("nat: {create: true or false}")
    elif nat["create"] and net is not None:
        if not (net["create"] or net.get("vnet_id")):
            errors.append("nat.create needs a network: set network.create true, or name an existing network "
                          "(network.vnet_id and network.subnet_id)")
        elif not net["create"] and id_part(net.get("vnet_id", ""), "subscriptions").lower() \
                != str(env["subscription_id"]).lower():
            errors.append("nat.create with an existing network: the VNet must be in this environment's "
                          "subscription_id (the NAT gateway is made beside it)")

    # ---- dns
    if not isinstance(dns, dict):
        errors.append("dns: an object with public_zone and private_zone")
    else:
        extra = set(dns) - DNS_KEYS
        if extra:
            errors.append(f"dns: unknown keys {sorted(extra)}")
        zone = zone_name(env) if NAME_RE.match(str(env["name"])) and DOMAIN_RE.match(str(env["domain"])) else ""
        any_create = False
        for key, pattern, kind in (("public_zone", PUBLIC_ZONE_RE, "dnszones"),
                                   ("private_zone", PRIVATE_ZONE_RE, "privateDnsZones")):
            z = dns.get(key)
            if not isinstance(z, dict) or not isinstance(z.get("create"), bool) or set(z) - ZONE_KEYS:
                errors.append(f"dns.{key}: {{create: true or false}}, and with create false optionally "
                              "id: the existing zone's resource ID")
                continue
            if z["create"]:
                any_create = True
                if z.get("id"):
                    errors.append(f"dns.{key}.id names an existing zone: not with dns.{key}.create true")
            elif z.get("id"):
                if not pattern.match(str(z["id"])):
                    errors.append(f"dns.{key}.id: a zone's resource ID (/subscriptions/.../{kind}/<zone>)")
                elif zone and id_part(z["id"], kind).lower() != zone:
                    errors.append(f"dns.{key}.id is the zone {id_part(z['id'], kind)!r}, but this environment's "
                                  f"zone is {zone} (<name>.azure.<domain>)")
        if any_create:
            if not dns.get("resource_group"):
                errors.append("dns.resource_group is needed when a zone is created")
            elif not RG_RE.match(str(dns["resource_group"])):
                errors.append(f"dns.resource_group: not a resource group name: {dns['resource_group']!r}")
        elif dns.get("resource_group"):
            errors.append("dns.resource_group is for a zone made here: not when neither zone is created")
        priv = dns.get("private_zone")
        if isinstance(priv, dict) and priv.get("create") is True and net is not None \
                and not (net["create"] or net.get("vnet_id")):
            errors.append("dns.private_zone.create needs a network to link the zone to: set network.create true, "
                          "or name an existing network (network.vnet_id and network.subnet_id)")
    return errors


def environment_path(directory, name):
    return os.path.join(directory, f"{name}.json")


def outputs_path(directory, name):
    # An example's outputs would sit beside it under its file name.
    return os.path.join(directory, f"{name}.outputs.json")


def load_environment(directory, name):
    """The validated environments/<name>.json. example-<x>.json holds the
    environment <x>: an example, which the workflows never run."""
    path = environment_path(directory, name)
    env = load_json(path, "Environment file")
    expected = name[len("example-"):] if name.startswith("example-") else name
    errors = validate(env, expected)
    if errors:
        raise Refused([f"{path}: {e}" for e in errors])
    return env


def load_outputs(directory, name):
    path = outputs_path(directory, name)
    if not os.path.exists(path):
        return {}
    return load_json(path, "Environment outputs")


def cmd_validate(a):
    env = load_environment(a.environments_dir, a.environment)
    net, dns = env["network"], env["dns"]

    def piece(on, existing):
        return "create" if on else ("existing" if existing else "none")
    print(f"{env['name']}: {env['subscription_id']} {env['location']}, zone {zone_name(env)}; "
          f"network {piece(net['create'], net.get('vnet_id'))}, "
          f"nat {piece(env['nat']['create'], False)}, "
          f"public zone {piece(dns['public_zone']['create'], dns['public_zone'].get('id'))}, "
          f"private zone {piece(dns['private_zone']['create'], dns['private_zone'].get('id'))}")
    gh_output(subscription_id=env["subscription_id"], location=env["location"], zone=zone_name(env),
              network_create=str(net["create"]).lower(), nat_create=str(env["nat"]["create"]).lower(),
              network_resource_group=network_resource_group(env),
              needs_network_resource_group=str(bool(net["create"])).lower(),
              dns_resource_group=dns.get("resource_group", ""),
              needs_dns_resource_group=str(bool(dns.get("resource_group"))).lower())


# -------------------------------------------------------------------- tfvars
def network_resource_group(env):
    """Where the network unit's resources go: the file's group for a network
    made here; the existing VNet's own group for a NAT gateway beside it."""
    net = env["network"]
    if net["create"]:
        return net["resource_group"]
    return id_part(net.get("vnet_id", ""), "resourceGroups")


def vnet_id_for_dns(env, outputs):
    """The VNet the private zone is linked to: the one environment-network.yml
    recorded for a network made here, else the one the file names."""
    net = env["network"]
    if not net["create"]:
        return net.get("vnet_id", "")
    recorded = (outputs.get("network") or {}).get("vnet_id", "")
    if not recorded and env["dns"]["private_zone"]["create"]:
        raise Refused(f"environments/{env['name']}.outputs.json records no network yet, and the private zone is "
                      "linked to it: run environment-network.yml (apply) for this environment first")
    return recorded


def tfvars(env, unit, runtime, outputs=None):
    runtime = {"tenant_id": runtime.get("tenant_id", ""),
               "cost_tag_name": runtime.get("cost_tag_name", "") or "",
               "cost_tag_value": runtime.get("cost_tag_value", "") or ""}
    base = {"name": env["name"], "subscription_id": env["subscription_id"], "location": env["location"]}
    if unit == "network":
        net = env["network"]
        base["network"] = {
            "create": net["create"],
            "resource_group": network_resource_group(env),
            "cidr": net.get("cidr", ""),
            "subnet_cidr": net.get("subnet_cidr", ""),
            "vnet_id": net.get("vnet_id", ""),
            "subnet_id": net.get("subnet_id", ""),
        }
        base["nat"] = {"create": env["nat"]["create"]}
    elif unit == "dns":
        dns = env["dns"]
        base["zone"] = zone_name(env)
        base["vnet_id"] = vnet_id_for_dns(env, outputs or {})
        base["dns"] = {
            "resource_group": dns.get("resource_group", ""),
            "public_zone": {"create": dns["public_zone"]["create"], "id": dns["public_zone"].get("id", "")},
            "private_zone": {"create": dns["private_zone"]["create"], "id": dns["private_zone"].get("id", "")},
        }
    else:
        raise Refused(f"unit must be one of {', '.join(UNITS)}")
    return {"environment": base, "runtime": runtime}


def cmd_tfvars(a):
    env = load_environment(a.environments_dir, a.environment)
    doc = tfvars(env, a.unit, json.loads(a.runtime), load_outputs(a.environments_dir, a.environment))
    write_json(a.out, doc)
    print(f"Wrote {a.out}: {a.unit} of {env['name']}")


# ------------------------------------------------------------- check-destroy
def cluster_files(clusters_dir):
    """clusters/<name>.json, without the schema, the records and the examples."""
    found = []
    if not os.path.isdir(clusters_dir):
        return found
    for f in sorted(os.listdir(clusters_dir)):
        if not f.endswith(".json") or f.endswith(".outputs.json") or f == "cluster.schema.json" \
                or f.startswith("example-"):
            continue
        try:
            with open(os.path.join(clusters_dir, f), encoding="utf-8") as fh:
                doc = json.load(fh)
        except (OSError, json.JSONDecodeError):
            # Unreadable: counted as depending, so a destroy is never allowed
            # past a file nobody could check.
            doc = None
        found.append((f, doc))
    return found


def dependents(env, unit, outputs, clusters_dir):
    """What still depends on a unit of this environment, as messages."""
    blocking = []
    zone = zone_name(env).lower()
    if unit == "network":
        vnet = ((outputs.get("network") or {}).get("vnet_id") or env["network"].get("vnet_id") or "").lower()
        for f, doc in cluster_files(clusters_dir):
            if doc is None:
                blocking.append(f"clusters/{f} could not be read, so it may use this network")
                continue
            subnet = str(((doc.get("network") or {}) if isinstance(doc, dict) else {}).get("subnet_id", "")).lower()
            if vnet and subnet.startswith(vnet + "/subnets/"):
                blocking.append(f"clusters/{f} is in this network (its subnet_id)")
        priv = (outputs.get("dns") or {}).get("private_zone") or {}
        if priv.get("created") and priv.get("vnet_link_id"):
            blocking.append("the private zone made by environment-dns.yml is still linked to this network: "
                            "destroy the DNS unit first")
    elif unit == "dns":
        for f, doc in cluster_files(clusters_dir):
            if doc is None:
                blocking.append(f"clusters/{f} could not be read, so it may use this zone")
            elif isinstance(doc, dict) and str(doc.get("dns_zone", "")).lower() == zone:
                blocking.append(f"clusters/{f} uses the zone {zone} (its dns_zone)")
    else:
        raise Refused(f"unit must be one of {', '.join(UNITS)}")
    return blocking


def refuse_or_force(blocking, force, what):
    if not blocking:
        print(f"Nothing depends on {what}.")
        return
    if force:
        for b in blocking:
            print(f"::warning::force: going ahead although {b}")
        return
    raise Refused([f"{what} is still in use: {b}" for b in blocking]
                  + ["Remove what depends on it first, or run again with force to go ahead anyway."])


def cmd_check_destroy(a):
    env = load_environment(a.environments_dir, a.environment)
    outputs = load_outputs(a.environments_dir, a.environment)
    refuse_or_force(dependents(env, a.unit, outputs, a.clusters_dir), a.force,
                    f"the {a.unit} of environment {env['name']}")
    if a.unit == "dns":
        # For the workflow's look at the records of the zones made here (the
        # only ones a destroy deletes): where each is, or empty.
        dns = outputs.get("dns") or {}
        where = {}
        for key in ("public_zone", "private_zone"):
            z = dns.get(key) or {}
            made = bool(z.get("created") and z.get("id"))
            where[f"{key}_subscription"] = id_part(z["id"], "subscriptions") if made else ""
            where[f"{key}_resource_group"] = id_part(z["id"], "resourceGroups") if made else ""
        gh_output(zone=zone_name(env), **where)


# -------------------------------------------------------------- zone-records
def foreign_records(record_sets):
    """Record sets that are not the zone's own: everything but NS and SOA at
    the apex (az network [private-]dns record-set list -o json)."""
    out = []
    for r in record_sets or []:
        kind = str(r.get("type", "")).rsplit("/", 1)[-1].upper()
        name = str(r.get("name", ""))
        if name == "@" and kind in ("NS", "SOA"):
            continue
        out.append(f"{name} {kind}")
    return out


def cmd_zone_records(a):
    blocking = []
    for label, path in (("public", a.public_records), ("private", a.private_records)):
        if not path:
            continue
        for rec in foreign_records(load_json(path, f"The {label} zone's record sets")):
            blocking.append(f"the {label} zone holds the record {rec}")
    refuse_or_force(blocking, a.force, f"the DNS of environment {a.environment}")


# -------------------------------------------------------------------- record
def outputs_of(path):
    outputs = load_json(path, "Terraform outputs")

    def out(k, default=""):
        v = outputs.get(k, default)
        v = v.get("value") if isinstance(v, dict) and "value" in v else v
        return default if v is None else v
    return out


def record(env, unit, out, existing):
    """environments/<env>.outputs.json with one unit's outputs replaced."""
    doc = dict(existing or {})
    doc.update({"cloud": "azure", "name": env["name"], "subscription_id": env["subscription_id"],
                "location": env["location"], "dns_zone": zone_name(env)})
    if unit == "network":
        doc["network"] = {
            "created": bool(out("network_created", False)),
            "resource_group": out("resource_group"),
            "vnet_id": out("vnet_id"),
            "subnet_id": out("subnet_id"),
            "subnet_cidr": out("subnet_cidr"),
            "nat_created": bool(out("nat_created", False)),
            "nat_gateway_id": out("nat_gateway_id"),
            "nat_public_ip": out("nat_public_ip"),
        }
    elif unit == "dns":
        doc["dns"] = {
            "resource_group": out("resource_group"),
            "public_zone": {
                "created": bool(out("public_zone_created", False)),
                "id": out("public_zone_id"),
                "name_servers": list(out("public_zone_name_servers", []) or []),
            },
            "private_zone": {
                "created": bool(out("private_zone_created", False)),
                "id": out("private_zone_id"),
                "vnet_link_id": out("private_zone_vnet_link_id"),
            },
        }
    else:
        raise Refused(f"unit must be one of {', '.join(UNITS)}")
    return doc


def cmd_record(a):
    env = load_environment(a.environments_dir, a.environment)
    existing = load_outputs(a.environments_dir, a.environment)
    path = outputs_path(a.environments_dir, a.environment)
    if a.destroyed:
        # Destroyed: the unit's section goes, the rest of the record stays.
        doc = dict(existing)
        doc.pop(a.unit, None)
        doc.update({"cloud": "azure", "name": env["name"], "subscription_id": env["subscription_id"],
                    "location": env["location"], "dns_zone": zone_name(env)})
    else:
        doc = record(env, a.unit, outputs_of(a.terraform_outputs), existing)
    write_json(path, doc)
    print(f"Wrote {path} ({a.unit}{' removed' if a.destroyed else ''})")
    if a.unit == "dns" and not a.destroyed:
        servers = doc["dns"]["public_zone"]["name_servers"]
        gh_output(name_servers=" ".join(servers), public_zone_created=str(doc["dns"]["public_zone"]["created"]).lower(),
                  private_zone_created=str(doc["dns"]["private_zone"]["created"]).lower())


# -------------------------------------------------------------- hosted-zones
def hosted_zone_entry(env, outputs):
    """The environment's hosted-zones.json entry, in the shape
    scripts/hosted_zones_tfvars.py, setup and the Let's Encrypt job read
    (example-hosted-zones.json). None when there is no public zone to list:
    a certificate is validated through the public zone."""
    dns = outputs.get("dns") or {}
    public_id = (dns.get("public_zone") or {}).get("id") or ""
    if not public_id:
        return None
    entry = {
        "dns-zone-prefix": env["name"],
        "public-dns-zone": zone_name(env),
    }
    if (dns.get("private_zone") or {}).get("id"):
        entry["private-dns-zone"] = zone_name(env)
    entry["subscription"] = id_part(public_id, "subscriptions")
    entry["resource-group"] = id_part(public_id, "resourceGroups")
    return entry


def hosted_zones_conflicts(doc, env):
    """Why this environment's entry cannot go into hosted-zones.json."""
    problems = []
    if not isinstance(doc, dict) or not isinstance(doc.get("hosted-zones", []), list):
        return ["hosted-zones.json: not in the shape of example-hosted-zones.json"]
    if not doc.get("acme-email"):
        problems.append("hosted-zones.json has no acme-email: Let's Encrypt needs a contact, and it is yours to give")
    for z in doc.get("hosted-zones") or []:
        if z.get("dns-zone-prefix") == env["name"] and z.get("public-dns-zone") != zone_name(env):
            problems.append(f"hosted-zones.json already uses the prefix {env['name']!r} for "
                            f"{z.get('public-dns-zone')}: the certificate secret {env['name']}-dns-zone-certs "
                            "can belong to one zone only")
    return problems


def update_hosted_zones(doc, env, outputs):
    """hosted-zones.json with the environment's entry added or updated (found
    by its public zone's name). Returns (doc, what happened)."""
    entry = hosted_zone_entry(env, outputs)
    if entry is None:
        return doc, "no public zone recorded for this environment: hosted-zones.json left as it is"
    problems = hosted_zones_conflicts(doc, env)
    if problems:
        raise Refused(problems)
    doc = copy.deepcopy(doc)
    zones = doc.setdefault("hosted-zones", [])
    for i, z in enumerate(zones):
        if z.get("public-dns-zone") == entry["public-dns-zone"]:
            if z == entry:
                return doc, f"{entry['public-dns-zone']} is already listed"
            zones[i] = entry
            return doc, f"{entry['public-dns-zone']} updated"
    zones.append(entry)
    return doc, f"{entry['public-dns-zone']} added"


def cmd_hosted_zones(a):
    env = load_environment(a.environments_dir, a.environment)
    if a.check:
        # Before anything is created: only when this run would list a zone.
        dns = env["dns"]
        if not (dns["public_zone"]["create"] or dns["private_zone"]["create"]):
            print("No zone is created: hosted-zones.json is not touched.")
            return
        if not os.path.exists(a.file):
            raise Refused(f"{a.file} not found: the zone made here is listed in it for the Let's Encrypt "
                          "workflow. Commit one in the shape of example-hosted-zones.json with your acme-email; "
                          "with no zone of your own yet, an empty hosted-zones list.")
        problems = hosted_zones_conflicts(load_json(a.file, "hosted-zones.json"), env)
        if problems:
            raise Refused(problems)
        print(f"{a.file}: the entry for {zone_name(env)} can be added or updated.")
        return
    outputs = load_outputs(a.environments_dir, a.environment)
    dns = outputs.get("dns") or {}
    if not ((dns.get("public_zone") or {}).get("created") or (dns.get("private_zone") or {}).get("created")):
        print("No zone was created by this environment: hosted-zones.json left as it is.")
        return
    doc, what = update_hosted_zones(load_json(a.file, "hosted-zones.json"), env, outputs)
    write_json(a.file, doc)
    print(f"{a.file}: {what}")


# -------------------------------------------------------------- cluster-file
def cluster_file(env, outputs, a):
    """clusters/<cluster>.json for a cluster in this environment."""
    net = env["network"]
    if net["create"]:
        subnet_id = (outputs.get("network") or {}).get("subnet_id", "")
        if not subnet_id:
            raise Refused(f"environments/{env['name']}.outputs.json records no network yet: run "
                          "environment-network.yml (apply) for this environment first")
    else:
        subnet_id = net.get("subnet_id", "")
        if not subnet_id:
            raise Refused(f"environments/{env['name']}.json has no network (network.create false and no "
                          "subnet_id): a cluster needs a node subnet")
    # The NAT gateway made here is on the node subnet, so the cluster's outbound
    # traffic is told to use it (AKS's userAssignedNATGateway, which needs the
    # gateway on the subnet before the cluster is made). Only what is on
    # record counts: nothing here can see a gateway of your own.
    nat_recorded = bool((outputs.get("network") or {}).get("nat_created"))
    if env["nat"]["create"] and not nat_recorded:
        raise Refused(f"environments/{env['name']}.outputs.json records no NAT gateway yet, and nat.create is "
                      "true: run environment-network.yml (apply) for this environment first")

    service = network_of(a.service_cidr)
    pods = network_of(a.pod_cidr)
    problems = []
    if service is None or service.version != 4 or service.num_addresses < 16:
        problems.append(f"service_cidr: an IPv4 CIDR, e.g. {DEFAULT_SERVICE_CIDR}, got {a.service_cidr!r}")
    if pods is None or pods.version != 4:
        problems.append(f"pod_cidr: an IPv4 CIDR, e.g. {DEFAULT_POD_CIDR}, got {a.pod_cidr!r}")
    vnet = network_of(net["cidr"]) if net["create"] else None
    if vnet is not None:
        for label, n in (("service_cidr", service), ("pod_cidr", pods)):
            if n is not None and n.version == 4 and n.overlaps(vnet):
                problems.append(f"{label} {n} overlaps the environment's network {vnet}: give another {label}")
    if problems:
        raise Refused(problems)

    def pool(vm_size, count):
        return {"vm_size": vm_size, "count": count, "disk_size": a.disk_size, "disk_type": "Managed"}
    spec = {
        "name": a.cluster,
        "subscription_id": env["subscription_id"],
        "resource_group": a.resource_group,
        "location": env["location"],
        "zone_prefix": env["name"],
        "dns_zone": zone_name(env),
        "kubernetes_version": a.kubernetes_version,
        # Azure CNI overlay with Cilium, as clusters/example-az-dev-aks1.json.
        "network": {
            "subnet_id": subnet_id,
            "plugin": "azure",
            "plugin_mode": "overlay",
            "policy": "cilium",
            "dataplane": "cilium",
            "pod_cidr": str(pods),
            "service_cidr": str(service),
            # The tenth address, as the example's 10.0.0.10 in 10.0.0.0/16.
            "dns_service_ip": str(service.network_address + 10),
        },
        "node_pools": {
            "system": pool(a.system_vm_size, a.system_count),
            "general": pool(a.general_vm_size, a.general_count),
        },
    }
    if nat_recorded:
        spec["network"]["outbound_type"] = "userAssignedNATGateway"
    # The create's own rules, on a copy: normalise fills defaults in, and the
    # file keeps only what was asked for.
    errors = create_cluster.validate(create_cluster.normalise(copy.deepcopy(spec)))
    if errors:
        raise Refused([f"clusters/{a.cluster}.json would not pass the create's validation: {e}" for e in errors])
    return spec


def cmd_cluster_file(a):
    env = load_environment(a.environments_dir, a.environment)
    if a.cluster.startswith("example-"):
        raise Refused("example-* cluster files are examples: choose another cluster name")
    path = os.path.join(a.clusters_dir, f"{a.cluster}.json")
    if os.path.exists(path) and not a.overwrite:
        raise Refused(f"{path} already exists, and it is yours to edit: nothing written "
                      "(run again with overwrite to replace it)")
    spec = cluster_file(env, load_outputs(a.environments_dir, a.environment), a)
    write_json(path, spec)
    print(f"Wrote {path}: {a.cluster} in {env['name']} ({spec['dns_zone']}), subnet {spec['network']['subnet_id']}")
    dns = load_outputs(a.environments_dir, a.environment).get("dns") or {}
    if not ((dns.get("public_zone") or {}).get("id") or (dns.get("private_zone") or {}).get("id")):
        print(f"::warning::No DNS zone is recorded for {env['name']} yet: the cluster create needs the zone "
              f"{spec['dns_zone']} to exist (environment-dns.yml, or your own).")


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(s):
        s.add_argument("--environment", required=True, help="environments/<environment>.json")
        s.add_argument("--environments-dir", default="environments")

    s = sub.add_parser("validate")
    common(s)
    s.set_defaults(fn=cmd_validate)

    s = sub.add_parser("tfvars")
    common(s)
    s.add_argument("--unit", required=True, choices=UNITS)
    s.add_argument("--runtime", required=True, help="JSON object: tenant_id, cost_tag_name, cost_tag_value")
    s.add_argument("--out", required=True)
    s.set_defaults(fn=cmd_tfvars)

    s = sub.add_parser("check-destroy")
    common(s)
    s.add_argument("--unit", required=True, choices=UNITS)
    s.add_argument("--clusters-dir", default="clusters")
    s.add_argument("--force", action="store_true")
    s.set_defaults(fn=cmd_check_destroy)

    s = sub.add_parser("zone-records")
    s.add_argument("--environment", required=True)
    s.add_argument("--public-records", default="", help="az network dns record-set list -o json, in a file")
    s.add_argument("--private-records", default="", help="az network private-dns record-set list -o json, in a file")
    s.add_argument("--force", action="store_true")
    s.set_defaults(fn=cmd_zone_records)

    s = sub.add_parser("record")
    common(s)
    s.add_argument("--unit", required=True, choices=UNITS)
    s.add_argument("--terraform-outputs", default="", help="terraform output -json, in a file")
    s.add_argument("--destroyed", action="store_true", help="the unit was destroyed: remove its section")
    s.set_defaults(fn=cmd_record)

    s = sub.add_parser("hosted-zones")
    common(s)
    s.add_argument("--file", default="hosted-zones.json")
    s.add_argument("--check", action="store_true", help="change nothing: only say whether the entry can be written")
    s.set_defaults(fn=cmd_hosted_zones)

    s = sub.add_parser("cluster-file")
    common(s)
    s.add_argument("--cluster", required=True)
    s.add_argument("--clusters-dir", default="clusters")
    s.add_argument("--kubernetes-version", required=True)
    s.add_argument("--resource-group", required=True, help="the cluster's resource group (the create makes it if missing)")
    s.add_argument("--system-vm-size", required=True)
    s.add_argument("--system-count", required=True, type=int)
    s.add_argument("--general-vm-size", required=True)
    s.add_argument("--general-count", required=True, type=int)
    s.add_argument("--disk-size", type=int, default=128, help="OS disk of both pools, GB")
    s.add_argument("--pod-cidr", default=DEFAULT_POD_CIDR)
    s.add_argument("--service-cidr", default=DEFAULT_SERVICE_CIDR)
    s.add_argument("--overwrite", action="store_true")
    s.set_defaults(fn=cmd_cluster_file)

    a = p.parse_args(argv)
    if a.cmd == "record" and not a.destroyed and not a.terraform_outputs:
        p.error("record needs --terraform-outputs (or --destroyed)")
    try:
        a.fn(a)
    except Refused as e:
        for problem in e.problems:
            print(f"::error::{problem}")
        sys.exit(1)


if __name__ == "__main__":
    main()
