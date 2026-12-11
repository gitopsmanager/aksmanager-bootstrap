#!/usr/bin/env python3
# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
"""
Tests of scripts/environment.py, against the example files
(environments/example-dev.json, example-hosted-zones.json,
clusters/example-az-dev-aks1.json). Standard library only:

    python3 scripts/test_environment.py
    python3 -m unittest discover -s scripts -p 'test_*.py'

Nothing here touches Azure, GitHub or the repo's own files: everything is
written under a temporary directory.
"""
import contextlib
import copy
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import create_cluster  # noqa: E402
import environment  # noqa: E402

SUB = "00000000-0000-0000-0000-000000000000"
OTHER_SUB = "11111111-1111-1111-1111-111111111111"
VNET = f"/subscriptions/{SUB}/resourceGroups/rg-acme-dev-network/providers/Microsoft.Network/virtualNetworks/vnet-dev"
SUBNET = VNET + "/subnets/snet-aks"
PUBLIC_ZONE = f"/subscriptions/{SUB}/resourceGroups/rg-dns-dev/providers/Microsoft.Network/dnszones/dev.azure.acme.com"
PRIVATE_ZONE = (f"/subscriptions/{SUB}/resourceGroups/rg-dns-dev/providers/Microsoft.Network/"
                "privateDnsZones/dev.azure.acme.com")

NETWORK_OUTPUTS = {
    "network_created": {"value": True},
    "resource_group": {"value": "rg-acme-dev-network"},
    "vnet_id": {"value": VNET},
    "subnet_id": {"value": SUBNET},
    "subnet_cidr": {"value": "10.20.0.0/20"},
    "nat_created": {"value": True},
    "nat_gateway_id": {"value": VNET.replace("virtualNetworks/vnet-dev", "natGateways/natgw-dev")},
    "nat_public_ip": {"value": "203.0.113.10"},
}
DNS_OUTPUTS = {
    "zone": {"value": "dev.azure.acme.com"},
    "resource_group": {"value": "rg-dns-dev"},
    "public_zone_created": {"value": True},
    "public_zone_id": {"value": PUBLIC_ZONE},
    "public_zone_name_servers": {"value": ["ns1-01.azure-dns.com.", "ns2-01.azure-dns.net."]},
    "private_zone_created": {"value": True},
    "private_zone_id": {"value": PRIVATE_ZONE},
    "private_zone_vnet_link_id": {"value": PRIVATE_ZONE + "/virtualNetworkLinks/link-dev"},
}


def example():
    with open(os.path.join(ROOT, "environments", "example-dev.json"), encoding="utf-8") as f:
        return json.load(f)


def run(*argv):
    """environment.py's main with its output captured: (exit code, output)."""
    out = io.StringIO()
    code = 0
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            environment.main(list(argv))
        except SystemExit as e:
            code = e.code if isinstance(e.code, int) else 1
    return code, out.getvalue()


class Workspace(unittest.TestCase):
    """A copy of what the workflows see, in a temporary directory: the example
    environment as environments/dev.json, an empty clusters/, and
    hosted-zones.json from the example."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="environment-test-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.envs = os.path.join(self.tmp, "environments")
        self.clusters = os.path.join(self.tmp, "clusters")
        os.makedirs(self.envs)
        os.makedirs(self.clusters)
        self.write_env(example())
        self.hosted = os.path.join(self.tmp, "hosted-zones.json")
        shutil.copy(os.path.join(ROOT, "example-hosted-zones.json"), self.hosted)
        os.environ.pop("GITHUB_OUTPUT", None)

    def write_env(self, env, name="dev"):
        environment.write_json(os.path.join(self.envs, f"{name}.json"), env)

    def write(self, name, doc):
        path = os.path.join(self.tmp, name)
        environment.write_json(path, doc)
        return path

    def record(self, unit, outputs):
        path = self.write(f"{unit}.outputs.json", outputs)
        code, out = run("record", "--environment", "dev", "--environments-dir", self.envs,
                        "--unit", unit, "--terraform-outputs", path)
        self.assertEqual(code, 0, out)

    def outputs(self):
        with open(os.path.join(self.envs, "dev.outputs.json"), encoding="utf-8") as f:
            return json.load(f)

    def cluster_args(self, *extra):
        return ("cluster-file", "--environment", "dev", "--environments-dir", self.envs,
                "--clusters-dir", self.clusters, "--cluster", "az-dev-aks1", "--kubernetes-version", "1.33",
                "--resource-group", "rg-acme-dev-aks", "--system-vm-size", "Standard_D4s_v5",
                "--system-count", "3", "--general-vm-size", "Standard_D8s_v5", "--general-count", "3") + extra


class ValidateTest(unittest.TestCase):
    def test_the_example_is_valid(self):
        self.assertEqual(environment.validate(example(), "dev"), [])

    def test_the_example_file_loads_under_its_example_name(self):
        env = environment.load_environment(os.path.join(ROOT, "environments"), "example-dev")
        self.assertEqual(environment.zone_name(env), "dev.azure.acme.com")

    def test_name_must_match_the_file(self):
        self.assertTrue(any("environments/prod.json" in e for e in environment.validate(example(), "prod")))

    def test_name_is_a_lower_case_prefix(self):
        for bad in ("Dev", "we_prod", "-dev", "dev-", ""):
            env = example()
            env["name"] = bad
            self.assertTrue(any(e.startswith("name:") for e in environment.validate(env)), bad)

    def test_unknown_and_missing_keys(self):
        env = example()
        env["resolver"] = {"create": True}
        del env["nat"]
        errors = environment.validate(env)
        self.assertIn("unknown keys ['resolver']", errors)
        self.assertIn("missing nat", errors)

    def test_subscription_location_domain(self):
        env = example()
        env.update(subscription_id="not-a-guid", location="West Europe", domain="acme")
        errors = "\n".join(environment.validate(env))
        for word in ("subscription_id:", "location:", "domain:"):
            self.assertIn(word, errors)

    def test_created_network_needs_its_fields(self):
        env = example()
        env["network"] = {"create": True}
        errors = environment.validate(env)
        for k in ("resource_group", "cidr", "subnet_cidr"):
            self.assertIn(f"network.{k} is needed when network.create is true", errors)

    def test_subnet_must_be_inside_the_network(self):
        env = example()
        env["network"]["subnet_cidr"] = "10.30.0.0/20"
        self.assertTrue(any("is not inside network.cidr" in e for e in environment.validate(env)))

    def test_subnet_must_hold_traefiks_address(self):
        env = example()
        env["network"]["subnet_cidr"] = "10.20.0.0/26"   # .0 - .63: no .100
        self.assertTrue(any("Traefik" in e for e in environment.validate(env)))
        env["network"]["subnet_cidr"] = "10.20.0.0/25"   # .0 - .127
        self.assertEqual(environment.validate(env), [])

    def test_created_network_takes_no_existing_ids(self):
        env = example()
        env["network"]["vnet_id"] = VNET
        self.assertTrue(any("network.vnet_id names an existing network" in e for e in environment.validate(env)))

    def test_existing_network(self):
        env = example()
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET}
        self.assertEqual(environment.validate(env), [])
        env["network"] = {"create": False, "vnet_id": VNET}
        self.assertTrue(any("go together" in e for e in environment.validate(env)))
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET.replace("vnet-dev", "vnet-other")}
        self.assertTrue(any("not a subnet of" in e for e in environment.validate(env)))
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET, "cidr": "10.20.0.0/16"}
        self.assertTrue(any("network.cidr is for a network made here" in e for e in environment.validate(env)))

    def test_nat_needs_a_network(self):
        env = example()
        env["network"] = {"create": False}
        env["dns"]["private_zone"] = {"create": False}
        errors = environment.validate(env)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("nat.create needs a network", errors[0])

    def test_nat_beside_an_existing_network_stays_in_the_subscription(self):
        env = example()
        env["network"] = {"create": False, "vnet_id": VNET.replace(SUB, OTHER_SUB),
                          "subnet_id": SUBNET.replace(SUB, OTHER_SUB)}
        self.assertTrue(any("must be in this environment's subscription_id" in e for e in environment.validate(env)))
        env["nat"] = {"create": False}
        self.assertEqual(environment.validate(env), [])

    def test_private_zone_needs_a_network(self):
        env = example()
        env["network"] = {"create": False}
        env["nat"] = {"create": False}
        errors = environment.validate(env)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("dns.private_zone.create needs a network", errors[0])

    def test_everything_off_is_valid(self):
        env = example()
        env["network"] = {"create": False}
        env["nat"] = {"create": False}
        env["dns"] = {"public_zone": {"create": False}, "private_zone": {"create": False}}
        self.assertEqual(environment.validate(env), [])

    def test_existing_zones(self):
        env = example()
        env["dns"] = {"public_zone": {"create": False, "id": PUBLIC_ZONE},
                      "private_zone": {"create": False, "id": PRIVATE_ZONE}}
        self.assertEqual(environment.validate(env), [])
        env["dns"]["public_zone"]["id"] = PUBLIC_ZONE.replace("dev.azure", "prod.azure")
        self.assertTrue(any("this environment's zone is dev.azure.acme.com" in e for e in environment.validate(env)))
        env["dns"]["public_zone"]["id"] = PRIVATE_ZONE
        self.assertTrue(any("dns.public_zone.id: a zone's resource ID" in e for e in environment.validate(env)))

    def test_created_zone_needs_a_resource_group_and_no_id(self):
        env = example()
        del env["dns"]["resource_group"]
        env["dns"]["public_zone"]["id"] = PUBLIC_ZONE
        errors = environment.validate(env)
        self.assertIn("dns.resource_group is needed when a zone is created", errors)
        self.assertTrue(any("dns.public_zone.id names an existing zone" in e for e in errors))

    def test_the_schema_file_lists_the_same_keys(self):
        with open(os.path.join(ROOT, "environments", "environment.schema.json"), encoding="utf-8") as f:
            schema = json.load(f)
        self.assertEqual(set(schema["required"]), environment.ENV_KEYS)
        self.assertEqual(set(schema["properties"]), environment.ENV_KEYS)
        self.assertEqual(set(schema["properties"]["network"]["properties"]), environment.NETWORK_KEYS)
        self.assertEqual(set(schema["properties"]["nat"]["properties"]), environment.NAT_KEYS)
        self.assertEqual(set(schema["properties"]["dns"]["properties"]), environment.DNS_KEYS)
        self.assertEqual(set(schema["$defs"]["zone"]["properties"]), environment.ZONE_KEYS)


class CommandLineTest(Workspace):
    def test_validate_reports_every_problem_and_exits_1(self):
        env = example()
        env["network"] = {"create": False}
        self.write_env(env)
        code, out = run("validate", "--environment", "dev", "--environments-dir", self.envs)
        self.assertEqual(code, 1)
        self.assertIn("::error::", out)
        self.assertIn("nat.create needs a network", out)
        self.assertIn("dns.private_zone.create needs a network", out)

    def test_validate_missing_file(self):
        code, out = run("validate", "--environment", "prod", "--environments-dir", self.envs)
        self.assertEqual(code, 1)
        self.assertIn("Environment file not found", out)

    def test_validate_writes_step_outputs(self):
        gh = os.path.join(self.tmp, "gh-output")
        os.environ["GITHUB_OUTPUT"] = gh
        self.addCleanup(os.environ.pop, "GITHUB_OUTPUT", None)
        code, out = run("validate", "--environment", "dev", "--environments-dir", self.envs)
        self.assertEqual(code, 0, out)
        with open(gh, encoding="utf-8") as f:
            lines = dict(line.rstrip("\n").split("=", 1) for line in f)
        self.assertEqual(lines["subscription_id"], SUB)
        self.assertEqual(lines["network_resource_group"], "rg-acme-dev-network")
        self.assertEqual(lines["dns_resource_group"], "rg-dns-dev")
        self.assertEqual(lines["zone"], "dev.azure.acme.com")

    def test_runs_as_a_script(self):
        done = subprocess.run([sys.executable, os.path.join(HERE, "environment.py"), "validate",
                               "--environment", "example-dev",
                               "--environments-dir", os.path.join(ROOT, "environments")],
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("zone dev.azure.acme.com", done.stdout)


class TfvarsTest(Workspace):
    RUNTIME = json.dumps({"tenant_id": OTHER_SUB, "cost_tag_name": "CostCentre", "cost_tag_value": "platform"})

    def tfvars(self, unit):
        out = os.path.join(self.tmp, "build", f"{unit}.auto.tfvars.json")
        code, text = run("tfvars", "--environment", "dev", "--environments-dir", self.envs, "--unit", unit,
                         "--runtime", self.RUNTIME, "--out", out)
        if code:
            return code, text
        with open(out, encoding="utf-8") as f:
            return 0, json.load(f)

    def test_network(self):
        code, doc = self.tfvars("network")
        self.assertEqual(code, 0, doc)
        self.assertEqual(doc["runtime"], {"tenant_id": OTHER_SUB, "cost_tag_name": "CostCentre",
                                          "cost_tag_value": "platform"})
        self.assertEqual(doc["environment"], {
            "name": "dev", "subscription_id": SUB, "location": "westeurope",
            "network": {"create": True, "resource_group": "rg-acme-dev-network", "cidr": "10.20.0.0/16",
                        "subnet_cidr": "10.20.0.0/20", "vnet_id": "", "subnet_id": ""},
            "nat": {"create": True},
        })

    def test_network_existing_puts_the_nat_gateway_beside_the_vnet(self):
        env = example()
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET}
        self.write_env(env)
        code, doc = self.tfvars("network")
        self.assertEqual(code, 0, doc)
        self.assertEqual(doc["environment"]["network"], {
            "create": False, "resource_group": "rg-acme-dev-network", "cidr": "", "subnet_cidr": "",
            "vnet_id": VNET, "subnet_id": SUBNET})

    def test_dns_needs_the_recorded_network(self):
        code, text = self.tfvars("dns")
        self.assertEqual(code, 1)
        self.assertIn("run environment-network.yml", text)

    def test_dns_after_the_network(self):
        self.record("network", NETWORK_OUTPUTS)
        code, doc = self.tfvars("dns")
        self.assertEqual(code, 0, doc)
        self.assertEqual(doc["environment"], {
            "name": "dev", "subscription_id": SUB, "location": "westeurope",
            "zone": "dev.azure.acme.com", "vnet_id": VNET,
            "dns": {"resource_group": "rg-dns-dev", "public_zone": {"create": True, "id": ""},
                    "private_zone": {"create": True, "id": ""}},
        })

    def test_dns_with_an_existing_network_needs_no_record(self):
        env = example()
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET}
        self.write_env(env)
        code, doc = self.tfvars("dns")
        self.assertEqual(code, 0, doc)
        self.assertEqual(doc["environment"]["vnet_id"], VNET)

    def test_public_zone_only_needs_no_network(self):
        env = example()
        env["network"] = {"create": False}
        env["nat"] = {"create": False}
        env["dns"]["private_zone"] = {"create": False}
        self.write_env(env)
        code, doc = self.tfvars("dns")
        self.assertEqual(code, 0, doc)
        self.assertEqual(doc["environment"]["vnet_id"], "")


class RecordTest(Workspace):
    def test_network_then_dns_share_one_record(self):
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        doc = self.outputs()
        self.assertEqual(doc["cloud"], "azure")
        self.assertEqual(doc["name"], "dev")
        self.assertEqual(doc["dns_zone"], "dev.azure.acme.com")
        self.assertEqual(doc["network"]["subnet_id"], SUBNET)
        self.assertTrue(doc["network"]["created"])
        self.assertEqual(doc["network"]["nat_public_ip"], "203.0.113.10")
        self.assertEqual(doc["dns"]["public_zone"]["name_servers"], ["ns1-01.azure-dns.com.", "ns2-01.azure-dns.net."])
        self.assertEqual(doc["dns"]["private_zone"]["id"], PRIVATE_ZONE)

    def test_a_rerun_replaces_only_its_own_section(self):
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        changed = copy.deepcopy(NETWORK_OUTPUTS)
        changed["nat_public_ip"] = {"value": "203.0.113.20"}
        self.record("network", changed)
        doc = self.outputs()
        self.assertEqual(doc["network"]["nat_public_ip"], "203.0.113.20")
        self.assertEqual(doc["dns"]["public_zone"]["id"], PUBLIC_ZONE)

    def test_empty_outputs_record_nothing_made(self):
        self.record("dns", {})
        doc = self.outputs()
        self.assertFalse(doc["dns"]["public_zone"]["created"])
        self.assertEqual(doc["dns"]["public_zone"]["name_servers"], [])

    def test_destroyed_removes_the_section(self):
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        code, out = run("record", "--environment", "dev", "--environments-dir", self.envs, "--unit", "dns",
                        "--destroyed")
        self.assertEqual(code, 0, out)
        doc = self.outputs()
        self.assertNotIn("dns", doc)
        self.assertEqual(doc["network"]["vnet_id"], VNET)


class DestroyGuardTest(Workspace):
    def cluster(self, name="az-dev-aks1", subnet=SUBNET, zone="dev.azure.acme.com"):
        with open(os.path.join(ROOT, "clusters", "example-az-dev-aks1.json"), encoding="utf-8") as f:
            doc = json.load(f)
        doc["name"] = name
        doc["network"]["subnet_id"] = subnet
        doc["dns_zone"] = zone
        environment.write_json(os.path.join(self.clusters, f"{name}.json"), doc)

    def check(self, unit, *extra):
        return run("check-destroy", "--environment", "dev", "--environments-dir", self.envs,
                   "--clusters-dir", self.clusters, "--unit", unit, *extra)

    def test_nothing_depends(self):
        self.record("network", NETWORK_OUTPUTS)
        for unit in ("network", "dns"):
            code, out = self.check(unit)
            self.assertEqual(code, 0, out)

    def test_examples_records_and_the_schema_are_not_clusters(self):
        self.record("network", NETWORK_OUTPUTS)
        self.cluster("example-az-dev-aks1")
        environment.write_json(os.path.join(self.clusters, "az-dev-aks1.outputs.json"),
                               {"subnet_id": SUBNET, "dns_zone": "dev.azure.acme.com"})
        shutil.copy(os.path.join(ROOT, "clusters", "cluster.schema.json"), self.clusters)
        for unit in ("network", "dns"):
            code, out = self.check(unit)
            self.assertEqual(code, 0, out)

    def test_a_cluster_in_the_network_refuses(self):
        self.record("network", NETWORK_OUTPUTS)
        self.cluster(subnet=SUBNET.upper().replace("/SUBNETS/SNET-AKS", "/subnets/snet-aks"), zone="other.azure.acme.com")
        code, out = self.check("network")
        self.assertEqual(code, 1)
        self.assertIn("clusters/az-dev-aks1.json is in this network", out)
        code, out = self.check("dns")
        self.assertEqual(code, 0, out)

    def test_a_cluster_on_the_zone_refuses(self):
        self.cluster(subnet=SUBNET.replace("vnet-dev", "vnet-other"))
        code, out = self.check("dns")
        self.assertEqual(code, 1)
        self.assertIn("uses the zone dev.azure.acme.com", out)
        self.record("network", NETWORK_OUTPUTS)
        code, out = self.check("network")
        self.assertEqual(code, 0, out)

    def test_force_goes_ahead_and_says_so(self):
        self.record("network", NETWORK_OUTPUTS)
        self.cluster()
        code, out = self.check("network", "--force")
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::force", out)

    def test_dns_before_network(self):
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        code, out = self.check("network")
        self.assertEqual(code, 1)
        self.assertIn("destroy the DNS unit first", out)
        run("record", "--environment", "dev", "--environments-dir", self.envs, "--unit", "dns", "--destroyed")
        code, out = self.check("network")
        self.assertEqual(code, 0, out)

    def test_an_unreadable_cluster_file_refuses(self):
        self.record("network", NETWORK_OUTPUTS)
        with open(os.path.join(self.clusters, "broken.json"), "w", encoding="utf-8") as f:
            f.write("{ not json")
        code, out = self.check("network")
        self.assertEqual(code, 1)
        self.assertIn("clusters/broken.json could not be read", out)

    def records(self, *sets):
        return self.write("records.json", list(sets))

    def test_a_zone_with_only_its_own_records_may_go(self):
        apex = [{"name": "@", "type": "Microsoft.Network/dnszones/NS"},
                {"name": "@", "type": "Microsoft.Network/dnszones/SOA"}]
        private = [{"name": "@", "type": "Microsoft.Network/privateDnsZones/SOA"}]
        code, out = run("zone-records", "--environment", "dev", "--public-records", self.records(*apex),
                        "--private-records", self.write("private.json", private))
        self.assertEqual(code, 0, out)

    def test_a_zone_with_other_records_refuses(self):
        sets = [{"name": "@", "type": "Microsoft.Network/dnszones/NS"},
                {"name": "@", "type": "Microsoft.Network/dnszones/SOA"},
                {"name": "*", "type": "Microsoft.Network/dnszones/A"},
                {"name": "sub", "type": "Microsoft.Network/dnszones/NS"}]
        code, out = run("zone-records", "--environment", "dev", "--public-records", self.records(*sets))
        self.assertEqual(code, 1)
        self.assertIn("the public zone holds the record * A", out)
        self.assertIn("the public zone holds the record sub NS", out)
        code, out = run("zone-records", "--environment", "dev", "--public-records", self.records(*sets), "--force")
        self.assertEqual(code, 0, out)


class HostedZonesTest(Workspace):
    def hosted_zones(self, *extra):
        return run("hosted-zones", "--environment", "dev", "--environments-dir", self.envs,
                   "--file", self.hosted, *extra)

    def doc(self):
        with open(self.hosted, encoding="utf-8") as f:
            return json.load(f)

    def passes_the_repos_validator(self):
        """scripts/hosted_zones_tfvars.py: what the Let's Encrypt workflow and
        its job run on the file."""
        done = subprocess.run([sys.executable, os.path.join(HERE, "hosted_zones_tfvars.py"), self.hosted,
                               os.path.join(self.tmp, "hosted-zones.auto.tfvars.json")],
                              capture_output=True, text=True)
        return done.returncode == 0, done.stdout + done.stderr

    def one_valid_other_zone(self):
        """A file as a client has it: one zone of their own, with a prefix the
        validator accepts (the example's second prefix has an underscore)."""
        doc = self.doc()
        doc["hosted-zones"] = [dict(doc["hosted-zones"][1], **{"dns-zone-prefix": "we-prod"})]
        environment.write_json(self.hosted, doc)

    def test_the_example_entry_is_recognised_and_left_alone(self):
        # example-hosted-zones.json already lists dev.azure.acme.com as the
        # example environment produces it.
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        before = self.doc()
        code, out = self.hosted_zones()
        self.assertEqual(code, 0, out)
        self.assertIn("already listed", out)
        self.assertEqual(self.doc(), before)

    def test_added_in_the_shape_the_lets_encrypt_workflow_reads(self):
        self.one_valid_other_zone()
        self.record("dns", DNS_OUTPUTS)
        code, out = self.hosted_zones()
        self.assertEqual(code, 0, out)
        doc = self.doc()
        self.assertEqual(len(doc["hosted-zones"]), 2)
        self.assertEqual(doc["hosted-zones"][1], {
            "dns-zone-prefix": "dev",
            "public-dns-zone": "dev.azure.acme.com",
            "private-dns-zone": "dev.azure.acme.com",
            "subscription": SUB,
            "resource-group": "rg-dns-dev",
        })
        self.assertEqual(doc["acme-email"], "platform-team@acme.com")
        ok, text = self.passes_the_repos_validator()
        self.assertTrue(ok, text)

    def test_updated_when_the_zone_moves(self):
        self.one_valid_other_zone()
        self.record("dns", DNS_OUTPUTS)
        self.hosted_zones()
        moved = copy.deepcopy(DNS_OUTPUTS)
        moved["public_zone_id"] = {"value": PUBLIC_ZONE.replace("rg-dns-dev", "rg-dns-dev2")}
        self.record("dns", moved)
        code, out = self.hosted_zones()
        self.assertEqual(code, 0, out)
        self.assertIn("updated", out)
        doc = self.doc()
        self.assertEqual(len(doc["hosted-zones"]), 2)
        self.assertEqual(doc["hosted-zones"][1]["resource-group"], "rg-dns-dev2")

    def test_no_private_zone_no_private_key(self):
        self.one_valid_other_zone()
        only_public = copy.deepcopy(DNS_OUTPUTS)
        only_public.update(private_zone_created={"value": False}, private_zone_id={"value": ""},
                           private_zone_vnet_link_id={"value": ""})
        self.record("dns", only_public)
        self.hosted_zones()
        self.assertNotIn("private-dns-zone", self.doc()["hosted-zones"][1])

    def test_nothing_created_leaves_the_file_alone(self):
        nothing = copy.deepcopy(DNS_OUTPUTS)
        nothing.update(public_zone_created={"value": False}, private_zone_created={"value": False})
        self.record("dns", nothing)
        before = self.doc()
        code, out = self.hosted_zones()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.doc(), before)

    def test_a_prefix_used_by_another_zone_is_refused_before_anything_is_created(self):
        doc = self.doc()
        doc["hosted-zones"][0]["public-dns-zone"] = "dev.azure.client.example.com"
        environment.write_json(self.hosted, doc)
        code, out = self.hosted_zones("--check")
        self.assertEqual(code, 1)
        self.assertIn("already uses the prefix 'dev'", out)

    def test_the_first_zone_goes_into_an_empty_list(self):
        # From nothing: setup (ENVIRONMENTS=1) accepts a file with no zone yet.
        environment.write_json(self.hosted, {"acme-email": "platform-team@acme.com", "acme-staging": True,
                                             "hosted-zones": []})
        code, out = self.hosted_zones("--check")
        self.assertEqual(code, 0, out)
        self.record("dns", DNS_OUTPUTS)
        code, out = self.hosted_zones()
        self.assertEqual(code, 0, out)
        self.assertEqual([z["public-dns-zone"] for z in self.doc()["hosted-zones"]], ["dev.azure.acme.com"])
        ok, text = self.passes_the_repos_validator()
        self.assertTrue(ok, text)

    def test_check_passes_on_the_example(self):
        code, out = self.hosted_zones("--check")
        self.assertEqual(code, 0, out)

    def test_check_needs_the_file_only_when_a_zone_is_created(self):
        os.remove(self.hosted)
        code, out = self.hosted_zones("--check")
        self.assertEqual(code, 1)
        self.assertIn("not found", out)
        env = example()
        env["dns"] = {"public_zone": {"create": False}, "private_zone": {"create": False}}
        self.write_env(env)
        code, out = self.hosted_zones("--check")
        self.assertEqual(code, 0, out)


class ClusterFileTest(Workspace):
    def generated(self):
        with open(os.path.join(self.clusters, "az-dev-aks1.json"), encoding="utf-8") as f:
            return json.load(f)

    def test_needs_the_recorded_network(self):
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 1)
        self.assertIn("run environment-network.yml", out)

    def test_generated_file_passes_the_creates_validation(self):
        self.record("network", NETWORK_OUTPUTS)
        self.record("dns", DNS_OUTPUTS)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 0, out)
        self.assertNotIn("::warning::", out)
        spec = self.generated()
        self.assertEqual(spec["name"], "az-dev-aks1")
        self.assertEqual(spec["subscription_id"], SUB)
        self.assertEqual(spec["location"], "westeurope")
        self.assertEqual(spec["zone_prefix"], "dev")
        self.assertEqual(spec["dns_zone"], "dev.azure.acme.com")
        self.assertEqual(spec["network"]["subnet_id"], SUBNET)
        self.assertEqual(spec["network"]["dns_service_ip"], "10.0.0.10")
        self.assertEqual(spec["network"]["outbound_type"], "userAssignedNATGateway")
        self.assertEqual(spec["node_pools"]["general"],
                         {"vm_size": "Standard_D8s_v5", "count": 3, "disk_size": 128, "disk_type": "Managed"})
        # The create's own validation, and its prepare step end to end.
        self.assertEqual(create_cluster.validate(create_cluster.normalise(copy.deepcopy(spec))), [])
        build = os.path.join(self.tmp, "build")
        done = subprocess.run([sys.executable, os.path.join(HERE, "create_cluster.py"), "prepare",
                               "--cluster", "az-dev-aks1", "--clusters-dir", self.clusters,
                               "--runtime", "{}", "--subnet-prefix", "10.20.0.0/20", "--out", build],
                              capture_output=True, text=True, cwd=self.tmp)
        # Only the registry is missing: setup's pinned file gives it in a run.
        self.assertIn("container_registry", done.stdout)
        self.assertEqual(done.stdout.count("::error::"), 1, done.stdout)

    def test_generated_file_has_only_the_schemas_keys(self):
        self.record("network", NETWORK_OUTPUTS)
        run(*self.cluster_args())
        with open(os.path.join(ROOT, "clusters", "cluster.schema.json"), encoding="utf-8") as f:
            schema = json.load(f)
        spec = self.generated()
        self.assertLessEqual(set(schema["required"]), set(spec))
        self.assertLessEqual(set(spec), set(schema["properties"]))
        self.assertLessEqual(set(schema["properties"]["network"]["required"]), set(spec["network"]))
        self.assertLessEqual(set(spec["network"]), set(schema["properties"]["network"]["properties"]))

    def test_no_nat_gateway_no_outbound_type(self):
        env = example()
        env["nat"] = {"create": False}
        self.write_env(env)
        outputs = copy.deepcopy(NETWORK_OUTPUTS)
        outputs.update(nat_created={"value": False}, nat_gateway_id={"value": ""}, nat_public_ip={"value": ""})
        self.record("network", outputs)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 0, out)
        self.assertNotIn("outbound_type", self.generated()["network"])

    def test_nat_gateway_beside_an_existing_network_must_be_on_record(self):
        env = example()
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET}
        self.write_env(env)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 1)
        self.assertIn("records no NAT gateway yet", out)
        outputs = copy.deepcopy(NETWORK_OUTPUTS)
        outputs["network_created"] = {"value": False}
        self.record("network", outputs)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 0, out)
        self.assertEqual(self.generated()["network"]["outbound_type"], "userAssignedNATGateway")

    def test_warns_when_no_zone_is_recorded(self):
        self.record("network", NETWORK_OUTPUTS)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::No DNS zone is recorded", out)

    def test_existing_network_needs_no_record(self):
        env = example()
        env["nat"] = {"create": False}
        env["network"] = {"create": False, "vnet_id": VNET, "subnet_id": SUBNET}
        self.write_env(env)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 0, out)
        self.assertEqual(self.generated()["network"]["subnet_id"], SUBNET)

    def test_no_network_no_cluster(self):
        env = example()
        env["network"] = {"create": False}
        env["nat"] = {"create": False}
        env["dns"]["private_zone"] = {"create": False}
        self.write_env(env)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 1)
        self.assertIn("a cluster needs a node subnet", out)

    def test_never_overwrites_without_being_asked(self):
        self.record("network", NETWORK_OUTPUTS)
        self.assertEqual(run(*self.cluster_args())[0], 0)
        path = os.path.join(self.clusters, "az-dev-aks1.json")
        edited = self.generated()
        edited["tier"] = "standard"
        environment.write_json(path, edited)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 1)
        self.assertIn("already exists", out)
        self.assertEqual(self.generated()["tier"], "standard")
        code, out = run(*self.cluster_args("--overwrite"))
        self.assertEqual(code, 0, out)
        self.assertNotIn("tier", self.generated())

    def test_service_range_must_not_overlap_the_network(self):
        env = example()
        env["network"].update(cidr="10.0.0.0/16", subnet_cidr="10.0.0.0/20")
        self.write_env(env)
        outputs = copy.deepcopy(NETWORK_OUTPUTS)
        self.record("network", outputs)
        code, out = run(*self.cluster_args())
        self.assertEqual(code, 1)
        self.assertIn("service_cidr 10.0.0.0/16 overlaps", out)
        code, out = run(*self.cluster_args("--service-cidr", "172.16.0.0/16"))
        self.assertEqual(code, 0, out)
        self.assertEqual(self.generated()["network"]["dns_service_ip"], "172.16.0.10")

    def test_bad_inputs_are_the_creates_errors(self):
        self.record("network", NETWORK_OUTPUTS)
        args = list(self.cluster_args())
        args[args.index("--kubernetes-version") + 1] = "latest"
        args[args.index("--system-count") + 1] = "0"
        code, out = run(*args)
        self.assertEqual(code, 1)
        self.assertIn("kubernetes_version", out)
        self.assertIn("node_pools.system.count", out)
        self.assertFalse(os.path.exists(os.path.join(self.clusters, "az-dev-aks1.json")))

    def test_the_create_accepts_only_known_outbound_types(self):
        with open(os.path.join(ROOT, "clusters", "example-az-dev-aks1.json"), encoding="utf-8") as f:
            spec = json.load(f)
        # Left out, as every cluster file so far: valid, and not filled in.
        normal = create_cluster.normalise(copy.deepcopy(spec))
        self.assertEqual(create_cluster.validate(normal), [])
        self.assertNotIn("outbound_type", normal["network"])
        for value in create_cluster.OUTBOUND_TYPES:
            spec["network"]["outbound_type"] = value
            self.assertEqual(create_cluster.validate(create_cluster.normalise(copy.deepcopy(spec))), [], value)
        for value in ("natGateway", "", None, "loadbalancer"):
            spec["network"]["outbound_type"] = value
            errors = create_cluster.validate(create_cluster.normalise(copy.deepcopy(spec)))
            self.assertTrue(any(e.startswith("network.outbound_type") for e in errors), value)
        with open(os.path.join(ROOT, "clusters", "cluster.schema.json"), encoding="utf-8") as f:
            schema = json.load(f)
        self.assertEqual(tuple(schema["properties"]["network"]["properties"]["outbound_type"]["enum"]),
                         create_cluster.OUTBOUND_TYPES)
        self.assertNotIn("outbound_type", schema["properties"]["network"]["required"])

    def test_example_names_are_refused(self):
        self.record("network", NETWORK_OUTPUTS)
        args = list(self.cluster_args())
        args[args.index("--cluster") + 1] = "example-aks"
        code, out = run(*args)
        self.assertEqual(code, 1)
        self.assertIn("example-*", out)


if __name__ == "__main__":
    unittest.main()
