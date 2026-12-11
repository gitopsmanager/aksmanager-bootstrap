# aksmanager-bootstrap

Terraform bootstrap for AKS Manager — provisions Azure infrastructure, managed identities and role assignments, and the Let's Encrypt certificate pipeline.

The Azure counterpart of `eksmanager-bootstrap`. The identity and permissions model it implements is described in `AKSManager-Identity-Model-2026-10-04.md` (GitOps Manager internal).

> **Status.**
> - **In use:** `setup-pipeline.ps1`, and the Let's Encrypt certificate pipeline it sets up: the `job-aksmanager-letsencrypt` Container Apps job (weekly, Mondays 03:17 UTC, and on demand from `.github/workflows/lets-encrypt.yml`), which issues and renews one wildcard per zone into Key Vault.
> - **Opt-in, not yet tested:** zone grants, agentless cluster create with its identities and handover, GitOps Manager's runners, the cluster monitor's secret, and environments (network and DNS from nothing). See [Opt-in features](#opt-in-features-not-yet-tested) and [Environments](#environments-network-and-dns-from-nothing).
> - **Not here yet:** the current agent's own identity and role assignments. They are granted by hand today.

---

## Certificates: `terraform/lets-encrypt`

Issues one Let's Encrypt wildcard certificate per DNS zone (`*.<zone>`) using DNS-01 against Azure DNS, and stores each in Key Vault as `<prefix>-dns-zone-certs`. Deploy in AKS Manager copies it into the namespaces that use it; a renewal reaches the clusters on the next Deploy (External Secrets, picking renewals up by itself, is on the roadmap).

Certificates are issued centrally rather than per cluster, which keeps well under Let's Encrypt's limit of 50 certificates per registered domain per week. Renewal is apply-driven: a run reissues only certificates with fewer than `min_days_remaining` (default 30) days left, so most runs change nothing.

### Secret format

Each secret is JSON whose keys match a Kubernetes TLS secret, the same shape as on AWS:

| Key | Content |
|---|---|
| `tls.crt` | Leaf certificate **plus** issuer chain |
| `tls.key` | Private key |
| `ca.crt` | Issuer (kept for parity; not needed for public trust) |
| `not_after` | Expiry, RFC 3339 |
| `zone`, `prefix` | Which zone and environment |

A prefix may contain only lower-case letters, digits and dashes, and names the secret as written: `we-prod` → `we-prod-dns-zone-certs`. Anything else is refused before the run starts.

### Zone list: `hosted-zones.json`

Copy `example-hosted-zones.json` to `hosted-zones.json` and fill it in. Each zone is addressed by subscription, resource group and name:

```json
{
  "acme-email": "platform-team@acme.com",
  "acme-staging": true,
  "hosted-zones": [
    {
      "dns-zone-prefix": "dev",
      "public-dns-zone": "dev.azure.acme.com",
      "private-dns-zone": "dev.azure.acme.com",
      "subscription": "00000000-0000-0000-0000-000000000000",
      "resource-group": "rg-dns-dev"
    }
  ]
}
```

Unlike AWS there is no per-zone `cert_manager` role to assume. Azure has no assume-role: the identity running the module holds a role assignment on each public zone directly.

### DNS is yours to provide

As with EKS Manager, AKS Manager deploys **into** your DNS; it does not create zones. For each environment you provide a public and a private zone of the same name, and delegate the public one from your parent domain. The certificate job's identity needs a role on each public zone: `setup-pipeline.ps1` creates the tightest one, `AKSManagerCertManager` (TXT records only, the definition in `example-cert-manager-role.json`), and assigns it. Set `CERT_DNS_ROLE` to use another role instead, such as the built-in **DNS Zone Contributor**.

`scripts/hosted_zones_tfvars.py` validates the file and writes `terraform/lets-encrypt/hosted-zones.auto.tfvars.json`, which Terraform loads automatically. It rejects missing fields, invalid subscription IDs and resource group names, duplicate zones, and two prefixes that would name the same secret.

---

## Running the module by hand

Normally the certificate job runs this module, set up by `setup-pipeline.ps1`. Applying it by hand with your own `az login` is for proving issuance, DNS and Key Vault end to end in a test subscription, or for troubleshooting. Use `"acme-staging": true` until it works, and never alongside the job on the same state.

### 1. Resources the module expects

The module writes secrets; it does not create the vault, the zone or the state storage. Create them once (names are examples):

```bash
SUB=<shared services subscription id>
LOC=westeurope

az group create -n rg-aksmanager-certs -l $LOC
az keyvault create -n <vault-name> -g rg-aksmanager-certs -l $LOC --enable-rbac-authorization true
az storage account create -n <stateaccount> -g rg-aksmanager-certs -l $LOC \
  --sku Standard_LRS --allow-shared-key-access false --min-tls-version TLS1_2
az storage container create -n tfstate --account-name <stateaccount> --auth-mode login

az group create -n rg-dns-dev -l $LOC
az network dns zone create -g rg-dns-dev -n dev.azure.<your-domain>
```

Then delegate the zone: add an `NS` record for `dev.azure.<your-domain>` in the parent zone, pointing at the four name servers `az network dns zone show` lists.

### 2. Your own permissions

Owner does **not** grant Key Vault data access when the vault uses RBAC. You need:

- **Key Vault Secrets Officer** on the vault
- **Storage Blob Data Contributor** on the state container
- **DNS Zone Contributor** (or the TXT-only role) on the public zone

### 3. Apply

```bash
python3 scripts/hosted_zones_tfvars.py

cd terraform/lets-encrypt
terraform init \
  -backend-config="storage_account_name=<stateaccount>" \
  -backend-config="container_name=tfstate" \
  -backend-config="key=lets-encrypt.tfstate"

terraform apply \
  -var="shared_services_subscription_id=$SUB" \
  -var="key_vault_id=$(az keyvault show -n <vault-name> --query id -o tsv)" \
  -var="azure_auth_method=cli"
```

### 4. Check

```bash
az keyvault secret show --vault-name <vault-name> -n dev-dns-zone-certs \
  --query "{expires:attributes.expires, type:contentType}"
```

The Terraform output `certificate_expiry` shows each certificate's expiry. The state holds the ACME account key and every certificate private key, which is why the backend uses Entra ID authentication and the storage account disallows shared keys.

---

## Opt-in features (not yet tested)

Everything above is the tested bootstrap. The features below are in this repo
but **off unless you switch them on** when running `setup-pipeline.ps1`. Off,
setup creates and grants exactly what it did before they existed. Switch them on
in a demo subscription first.

| Switch (environment variable) | What it turns on | What it creates or grants in Azure |
|---|---|---|
| `ZONE_GRANTS=1` | The Let's Encrypt workflow grants the certificate job its DNS-01 role on a zone added to `hosted-zones.json` later, without another setup run | Role Based Access Control Administrator for `id-aksmanager-github` in each zone subscription, held by an ABAC condition to that one role for that one identity |
| `CREATE_CLUSTER=1` (with `AKS_SUBSCRIPTIONS`) | Cluster identities and agentless create (`bootstrap-cluster-identities.yml`, `bootstrap-create-cluster.yml`, `terraform/cluster-identities`, `terraform/create-cluster/`) and the handover (`bootstrap-handover.yml`) | Identity `id-aksmanager-identities` with a federated credential, state container `tfstate-identities`, Managed Identity Contributor on the shared resource group, Reader on each AKS subscription, Role Based Access Control Administrator limited by ABAC to five roles, and three custom roles |
| `RUNNERS=1` (with `AKS_SUBSCRIPTIONS`, `RUNNERS_ENVIRONMENT_ID`) | GitOps Manager's runners, installed by the `job-aksmanager-runners` Container Apps job (`runners.yml`, `scripts/runners-job.sh`) | Resource group `rg-aksmanager-runners`, two identities, state container `tfstate-runners`. **Review before enabling:** every role both identities get, with its scope and why, is in [`runner-roles.json`](runner-roles.json), which setup reads: nothing else is granted. The runners' identity gets **Contributor and Azure Kubernetes Service RBAC Cluster Admin on every AKS subscription**, Key Vault Secrets Officer, and Role Based Access Control Administrator limited to assigning the eight roles listed there (never Owner or Contributor) |
| `CLUSTER_MONITOR=1` | The cluster monitor reads the M2M client secret from the vault | Secret `m2m-client-secret` in the vault |
| `ENVIRONMENTS=1` (with `AKS_SUBSCRIPTIONS`; needs the GitHub CLI, `gh`) | The environment workflows: a network, a NAT gateway and DNS zones per environment, from nothing (`environment-network.yml`, `environment-dns.yml`, `environment-cluster-file.yml`, `terraform/environment/`). Setup also runs with no zone in `hosted-zones.json` yet. See [Environments](#environments-network-and-dns-from-nothing) | Identities `id-aksmanager-env-network` and `id-aksmanager-env-dns`, each with one federated credential for its own GitHub environment (`environment-network`, `environment-dns`, created here and restricted to `main`), its own state container (`tfstate-environment-network`, `tfstate-environment-dns`) and its own custom role (`AKSManagerEnvironmentNetworkOperator`, `AKSManagerEnvironmentDnsOperator`) on each AKS subscription; `Microsoft.Network` registered there; `AKSManagerCertManager` assignable there, and with `ZONE_GRANTS=1` that switch's conditional grant there too. **Review before enabling:** the roles are subscription-wide, so a run from this repo's main branch can create, change and delete every virtual network, NAT gateway and public IP address (network role) or every public and private DNS zone (DNS role) in those subscriptions, and create resource groups. No role assignments, and no resource group deletion |

`PLAN_ONLY=true`, set as an environment override when starting the certificate
job (`az containerapp job start ... --env-vars PLAN_ONLY=true`), plans and
applies nothing.

Everything on Azure runs Terraform 1.17.1, pinned: the version that wrote the
certificate state. The certificate job and the
runners job install it themselves, and the new workflows install it on the runner
(`scripts/install_terraform.sh`).

None of them ever runs a Terraform older than the one that last wrote a state:
before each `terraform init` they read the state's recorded version
(`scripts/terraform_version_guard.sh`; the certificate job does the same itself)
and install that one instead when it is newer. The pin only moves up.

---

## Environments: network and DNS from nothing

**Opt-in (`ENVIRONMENTS=1`), not yet tested.** Without it everything is as
before: clusters are created into a VNet and DNS zones that already exist.

With it, three workflows make what a cluster create needs to exist first, per
**environment** (`dev`, `prod`, ...), not per cluster: several clusters share an
environment's network and zones.

### The files

| File | What it is |
|---|---|
| `environments/<env>.json` | Yours: one per environment. Copy `environments/example-dev.json` (made-up values). Rules in `environments/environment.schema.json` |
| `environments/<env>.outputs.json` | Written and committed by the workflows: the IDs of what was made (or of the existing things the file names). Not yours to edit |
| `terraform/environment/network/` | The VNet `vnet-<env>` with the node subnet `snet-aks`; the NAT gateway `natgw-<env>` with one static public IP (`pip-natgw-<env>`), associated with the node subnet |
| `terraform/environment/dns/` | The public zone and the private zone `<env>.azure.<domain>`, the private one linked to the environment's VNet |
| `scripts/environment.py` | Validation, the Terraform variables, the record, `hosted-zones.json`, the cluster file. Tests: `python3 scripts/test_environment.py` |

```json
{
  "name": "dev",
  "domain": "acme.com",
  "subscription_id": "00000000-0000-0000-0000-000000000000",
  "location": "westeurope",
  "network": { "create": true, "resource_group": "rg-acme-dev-network", "cidr": "10.20.0.0/16", "subnet_cidr": "10.20.0.0/20" },
  "nat": { "create": true },
  "dns": {
    "resource_group": "rg-dns-dev",
    "public_zone": { "create": true },
    "private_zone": { "create": true }
  }
}
```

`name` is also the zone prefix and the certificate secret's prefix
(`dev-dns-zone-certs`). The zones are always `<name>.azure.<domain>`, public and
private with the same name.

### The switches

Every piece has its own `create`. Off means bring your own, which is how it was
before, or none:

| Switch | On | Off |
|---|---|---|
| `network.create` | `resource_group`, `cidr` and `subnet_cidr` are needed. The subnet must hold its own address with the last octet 100, which the cluster create gives Traefik: a /25 or larger starting on a .0 | Name the existing network with `vnet_id` and `subnet_id` (both), or leave both out for none |
| `nat.create` | One NAT gateway on the node subnet. Needs a network, made here or named (a named one must be in `subscription_id`) | No NAT gateway is made |
| `dns.public_zone.create` | The public zone, in `dns.resource_group` | Optionally `id`, the existing zone's resource ID (its name must be `<name>.azure.<domain>`), or none |
| `dns.private_zone.create` | The private zone, linked to the network. Needs a network, made here or named | Optionally `id`; an existing private zone is never linked here, it is yours |

The file is validated as a whole, with every dependency between the pieces,
before anything is created; each problem is reported with what to change.

The resource groups are made by the workflows when missing, as the cluster
create makes its own, and are never in Terraform's state: no run deletes one.

### Who may do what

Each of the two workflows that touch Azure has an identity of its own, made by
setup, and nothing else signs in as it:

| Workflow | Identity | Custom role, on each AKS subscription | State container |
|---|---|---|---|
| `environment-network.yml` | `id-aksmanager-env-network` | `AKSManagerEnvironmentNetworkOperator`: virtual networks and subnets, NAT gateways, public IP addresses; creating resource groups | `tfstate-environment-network` |
| `environment-dns.yml` | `id-aksmanager-env-dns` | `AKSManagerEnvironmentDnsOperator`: public and private DNS zones, a private zone's link to a network, reading record sets; creating resource groups | `tfstate-environment-dns` |

The exact actions of each role are in `setup-pipeline.ps1`, step 12d. Neither
can assign a role, delete a resource group, or reach the other's resources or
state; the DNS role cannot write a record. `environment-cluster-file.yml` signs
in to nothing.

**Scope.** Both roles are assigned on the whole subscription, for each
subscription in `AKS_SUBSCRIPTIONS` and the shared services one. They cannot be
narrower from the start: the resource groups do not exist until a run makes
them. So a run from this repo's main branch can change **every** virtual
network, NAT gateway and public IP address (network), or every DNS zone (DNS),
in those subscriptions, not only the ones it made. Review that before
enabling.

**What may sign in.** Each identity trusts one GitHub environment, named after
its workflow (`environment-network`, `environment-dns`), which the workflow's
job declares. A sign-in through a GitHub environment is not tied to a branch,
so setup creates both environments and restricts each to the `main` branch (a
deployment branch policy with that one entry; any other entry is removed on
every setup run), and each workflow refuses to start from another branch.
Anyone who can change those environments' settings (a repo admin) can undo
that restriction. Setup makes the environments with the GitHub CLI: `gh` must be
installed and signed in as an admin of this repo.

### Order of runs

1. If you have no zone of your own yet, commit a `hosted-zones.json` with your
   `acme-email` and an empty list:
   `{ "acme-email": "platform-team@acme.com", "acme-staging": true, "hosted-zones": [] }`.
   With `ENVIRONMENTS=1`, setup accepts that (or no file at all); without it,
   setup still needs at least one zone that exists.
2. `setup-pipeline.ps1` with `ENVIRONMENTS=1`, and `AKS_SUBSCRIPTIONS` naming
   every subscription an environment file names other than the shared services
   one. Add `ZONE_GRANTS=1` so that a zone made later needs no further setup
   run (step 5). The workflows commit their records as the GitHub App the
   cluster create uses (`GOM_APP_CLIENT_ID`, `GOM_APP_PRIVATE_KEY`).
3. **`environment-network.yml`** (`environment`, `action: apply`). Try
   `dry_run` first: the plan and nothing else.
4. **`environment-dns.yml`** (`environment`, `action: apply`). It records the
   zones, adds the environment's entry to `hosted-zones.json`, and **prints the
   public zone's name servers. Add them yourself** as an NS record at your
   registrar or in the parent zone: that cannot be automated, and until it is
   done nothing in the zone resolves and no certificate can be issued.
5. **Run lets encrypt certificate job** (`lets-encrypt.yml`, unchanged) issues
   the wildcard certificate: `hosted-zones.json` already lists the zone. The
   certificate job needs its DNS-01 role on the new zone. With `ENVIRONMENTS=1`
   and `ZONE_GRANTS=1` that workflow grants it itself, in any AKS subscription.
   Without `ZONE_GRANTS=1`, run `setup-pipeline.ps1` once more first: it grants
   the role on every zone in the file.
6. **`environment-cluster-file.yml`** (`environment`, `cluster`, the Kubernetes
   version, the cluster's resource group, the pool sizes) writes
   `clusters/<cluster>.json` and commits it. It is checked with the create's own
   validation. **After that the file is yours to edit**; it is never replaced
   unless `overwrite` is set.
7. `bootstrap-create-cluster.yml`, as before.

Each of the first two has its own Terraform state per environment, in setup's
state storage account (`tfstate-environment-network` and
`tfstate-environment-dns`, key `environments/<env>/network.tfstate` or
`.../dns.tfstate`), so one can be changed or destroyed without touching the
other. There is no "run all" yet.

They run on GitHub's runners (`ubuntu-24.04`), never on GitOps Manager's own:
those may live inside the network being made.

An apply is safe to re-run, and never deletes: a plan that would delete or
replace anything (a changed address range, a piece switched off) is refused
unless `force` is set.

### The NAT gateway and the cluster's outbound type

`clusters/<cluster>.json` has an optional `network.outbound_type`, passed
through to AKS (`loadBalancer`, `userAssignedNATGateway`, `managedNATGateway`,
`userDefinedRouting`). Left out, the create sets none, exactly as before: AKS's
default, a load balancer with its own public IP.

When the NAT gateway was made by `environment-network.yml`,
`environment-cluster-file.yml` writes `userAssignedNATGateway`, so the nodes'
outbound traffic leaves from the gateway's address (`nat_public_ip` in the
record). For that outbound type AKS needs the gateway on the node subnet before
the cluster is created, which is the order above. With a NAT gateway of your
own on your own subnet, add `"outbound_type": "userAssignedNATGateway"` to the
cluster file yourself: nothing here can see it. The outbound type is fixed when
the cluster is created; changing it later is yours, in Azure.

The gateway made here has no availability zone, and one public IP.

### What is not made here

- **Identities and role assignments on the zones.** They are made where this
  repo already makes them: the certificate job's DNS-01 role by setup or the
  Let's Encrypt workflow, and external-dns's identity per cluster at the
  cluster create.
- **A private resolver (Azure DNS Private Resolver): not built.** Resolving the
  private zone from outside the VNet (on premises, another VNet) is yours.

### Teardown

In reverse, DNS before network: `environment-dns.yml` then
`environment-network.yml`, each with `action: destroy` and `confirm` set to the
environment's name. `dry_run` shows the destroy plan first.

A destroy is refused, unless `force` is set, while something still depends on
the unit:

- DNS: a `clusters/*.json` still names the zone, or a zone made here still holds
  records other than its own NS and SOA (deleting a zone deletes its records);
- network: a `clusters/*.json` still has its subnet in the network, or the
  private zone made here is still linked to it.

Only what a run made is destroyed: an existing network or zone the file names
is never touched. Left behind on purpose: the resource groups, the
environment file, and the zone's entry in `hosted-zones.json`. Remove that
entry by hand before the certificate job's next run, and the NS record at your
registrar.

### One subscription, or several

The example keeps everything in one subscription. Nothing assumes that: each
environment file names its own `subscription_id`, and its network, zones and
clusters go there. To put an environment in a second subscription:

1. add that subscription to `AKS_SUBSCRIPTIONS` and run `setup-pipeline.ps1`
   again with `ENVIRONMENTS=1` (it makes both roles assignable there, assigns
   them, registers `Microsoft.Network`, and with `ZONE_GRANTS=1` lets the Let's
   Encrypt workflow grant the certificate job its role there);
2. write `environments/<env>.json` with that `subscription_id`, and run the
   workflows as above.

The Terraform state of every environment stays in the shared services
subscription's state account.

### Status

> **Written 10 Dec 2026, reworked 11 Dec 2026; validated locally; never run in
> a cloud.**
> Checked: `terraform validate` on both units and on `1-cluster` (Terraform
> 1.15.7, azurerm 4.81.0); `scripts/test_environment.py` against the example
> files; the workflows' YAML and shell syntax; `setup-pipeline.ps1` parses, and
> with `az`, `gh` and GitHub's API replaced by local stand-ins it asks for
> exactly what the released script asks for when `ENVIRONMENTS` is off.
>
> Not tested, so the first run is a `dry_run` on a demo subscription:
> - the three workflows in GitHub Actions, and anything against Azure: no plan,
>   apply or destroy has run;
> - setup's step 12d against Azure and GitHub: whether each role holds every
>   action its run needs (a missing one shows as `AuthorizationFailed` naming
>   the action), and the `gh api` calls that make and restrict the two GitHub
>   environments;
> - the sign-in through a GitHub environment (the subject GitHub issues must
>   match the federated credential exactly), the state backend through `az`,
>   and a run longer than the sign-in's token;
> - a setup run with no zone listed: the certificate job is still made, and its
>   weekly run has nothing to issue until the first zone is listed;
> - the destroy through `scripts/run_terraform_stage.sh` (`PLAN_DESTROY=1`),
>   which, like the rest of that script, has not run;
> - the GitHub App committing `hosted-zones.json` where a push ruleset
>   restricts that file;
> - a cluster created from a generated cluster file, and
>   `userAssignedNATGateway` on a cluster.

---

## Licence

Apache License 2.0 -- see [LICENSE](LICENSE) and [NOTICE](NOTICE).
