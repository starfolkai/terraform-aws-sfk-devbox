# Starfolk BYOC — Terraform module

Provisions, **in your AWS account**, everything Starfolk needs to launch and
manage devboxes there — expressed against your **existing VPC**, not a
greenfield one.

This repository is a plain Terraform **module**: it declares **no backend and no
provider** of its own. You bring your own state storage and provider/auth
settings and call this module from your infrastructure repo — see
[`examples/wrapper/`](examples/wrapper/). Review the source, pin a release tag,
and apply it with your own credentials; Starfolk never receives a key.

## What it creates

- **Subnets** — *either* dedicated ones the module creates (one per `subnet_cidrs` entry) in your `vpc_id`, associated with a route table you already have (`route_table_id`); *or* your **existing** subnets when you set `subnet_ids` (nothing is created). Either way we never create or mutate your VPC/IGW/NAT/routing. See [Subnets: create or bring your own](#subnets-create-or-bring-your-own).
- **Data Plane Supervisor** — optional private ECS service, NLB and DNS, created only with `dps_enabled = true`. See [DPS rollout](#data-plane-supervisor-rollout).
- **Security group** with posture-appropriate ingress.
- **Instance profile** `sfk-devbox` (+ `AmazonSSMManagedInstanceCore`) so the box's SSM agent registers in your account. Optional — bring your own instead (see [Instance role: own it yourself](#instance-role-own-it-yourself)).
- **Control role** `sfk-devbox-control`, assumed by Starfolk (trust = SFK principal **+ external id**). Least-privilege: `iam:PassRole` pinned to the `sfk-devbox` role ARN, `ec2:RunInstances` pinned to the created subnet + SG ARNs, `ssm:SendCommand` tag-scoped to `sfk:<stage>:managed` instances, destructive EC2 actions tag-gated, and **no `sts:*` / no IAM or network mutation**.

Recovery grants `CreateVolume` from snapshots positively tagged as Starfolk
recovery archives. `AttachVolume` and `DetachVolume` require both the disk and
instance to carry the stage's managed tag, `sfk:purpose=box-restore`, and a
`sfk:box-restore` request tag. `DeleteVolume` additionally requires
`sfk:box-restore-role=temporary-root`, which only the disposable boot disk receives;
the saved root copy never receives this tag. Attach/detach ownership tags remain
after completion; only deletion is restricted to temporary disks. The coordinator
also verifies the exact request and recorded temporary disk ID before deleting. Snapshot deletion permissions are unchanged.

The control role also permits `s3:CreateBucket` for names beginning with
`starfolk` (lowercase, as S3 requires). This is a permission-only prerequisite
for future storage provisioning: upgrading the module creates no buckets and
does not move existing Starfolk drive data. The creation statement itself includes no configuration, deletion or object access;
the separate scoped Drive grants are documented below. Customers must upgrade their module
pin and apply it before that creation permission is available in their account.

Full-box restore swaps a prepared copy of the saved disk into the replacement's
boot slot. Crew-assisted data recovery instead keeps the fresh boot disk and
mounts saved disks read-only under `/recovered-workspace`. Customers must upgrade
and apply this module before enabling full-box restore. Older grants cannot
detach the disks for a root swap; upgrading the module alone enables neither
workflow.

Two additional control-role capabilities are independently configurable and
default on, so they work after upgrading while still allowing separate security
decisions:

- **`enable_cloudwatch_read_metrics`** grants read-only
  `cloudwatch:GetMetricData` on `*` for CPU and EBS I/O diagnostics. CloudWatch
  offers no resource-level scope for this action.
- **`enable_ec2_modify_tagged_volumes`** grants `ec2:ModifyVolume` on volumes
  tagged `sfk:<stage>:managed`, enabling root-volume growth and gp3
  IOPS/throughput adjustment. Only the mutation is gated: the read-only
  `ec2:DescribeVolumes` and `ec2:DescribeVolumesModifications` calls are always
  granted, because the dashboard shows every box's disk size whether or not you
  allow resizes.

They can be disabled separately:

```hcl
enable_cloudwatch_read_metrics      = false
enable_ec2_modify_tagged_volumes    = false
```

With either setting turned off, the coordinator reports that operation as
unavailable and continues normal box lifecycle management.

The control role also grants **box-recovery snapshot capture and cleanup**,
independently of these settings. Snapshot creation is limited to volumes tagged
`sfk:<stage>:managed=true`; new snapshots must carry
`sfk:purpose=box-recovery`, and snapshot deletion requires that same tag.
Read-only snapshot discovery and tagging at creation are also granted.

When Starfolk enables recovery capture, it keeps the box stopped until all disk
snapshots complete, then terminates the instance and its disks. Snapshots remain
**in your AWS account**, with EBS snapshot storage charged to you, for **14 days
after confirmed instance termination** before the coordinator deletes them.
Capture or cleanup failures are retried once, then alert Starfolk and require
manual unblocking; retained volumes or snapshots can continue incurring charges
beyond that period. Upgrading this module grants permissions only: it does not
enable capture or provide a user restore workflow.

**Image regeneration snapshots are opt-in** (`enable_ec2_image_snapshots`,
default `false`). Starfolk can regenerate an environment's devbox image from one
of its warm boxes. For a box in your account, that all happens **inside your
account**: Starfolk snapshots the box's root disk and registers a new image from
that snapshot, both owned by your account. Nothing is shared with or copied to
Starfolk's account. Turning this on grants the control role:

- `ec2:CreateSnapshot` on volumes tagged `sfk:<stage>:managed`, only into
  snapshots that carry the same tag;
- `ec2:RegisterImage` from those snapshots, only into images that carry the
  same tag;
- `ec2:DeregisterImage` and `ec2:DeleteSnapshot` on those images and snapshots,
  to clean up after a failed run.

Before the snapshot, Starfolk wipes the box's credentials and per-box identity,
and the box is terminated afterwards. The image stays encrypted under the same
EBS key as the box's disk, and its snapshot storage is charged to your account.
It is added to your environment's image catalog; switching the environment to it
stays your choice. With the setting off, a regeneration for your account fails
immediately with a message naming this variable. The box it claimed is retired
and replaced, and nothing else changes.

```hcl
enable_ec2_image_snapshots = true
```

**Cost reporting is opt-in** (`enable_cost_reporting`, default `false`). It lets
Starfolk read the AWS cost of the account Starfolk runs in. Starfolk stores
that cost today. Splitting it per environment and per user, and showing it on
your billing page, are coming later. It is information only: Starfolk does not
invoice this spend. When it's on, the module creates:

- a private S3 bucket (`cost_report_bucket_name`, default
  `<name_prefix>-cost-report-<account_id>`, in `region`). It is owner-only,
  blocks public access, is encrypted and versioned, denies non-HTTPS access,
  and expires deliveries after `cost_report_retention_days` (default 400).
  Starfolk keeps the cost it has already read, but this bucket is your own
  record, and turning cost reporting off deletes it. Don't shorten the
  retention below how long you want to check a past month;
- an AWS Data Export (CUR 2.0, hourly, Parquet) that writes into that bucket
  under `cost_report_prefix`, refreshed by AWS up to three times a day. It
  exports only the columns Starfolk reads;
- a bucket-policy grant letting the control role list and read **only** that
  prefix. The control role's own policy is unchanged.

`cost_reporting_scope` sets which cost lines the export holds:

There is no default: with cost reporting on, you must choose one.

- **`"account"`**: every cost line in this account. Use it only in an
  account dedicated to Starfolk. An export created in an account covers only
  that account's costs, even inside an AWS Organization, so nothing in your
  other accounts is included. No tag setup is needed.
- **`"tagged"`**: only lines for resources tagged `sfk:stage = <stage>`
  (everything Starfolk launches) or `sfk:byoc = true` (everything this module
  creates). Use it when the account also runs your own workloads. You must
  activate those two tags for billing first; see
  [Cost reporting in a shared account](#cost-reporting-in-a-shared-account).

Either way, tags aren't exported: the `"tagged"` filter reads them inside AWS,
but the export holds the same columns as `"account"`.

```hcl
enable_cost_reporting = true
# "account": this account runs only Starfolk; Starfolk sees all of its cost.
# "tagged":  this account also runs your own workloads; Starfolk sees only the
#            cost of resources tagged for Starfolk. Needs the tag setup below.
cost_reporting_scope = "account"
```

The `cost_report_url` output is part of the hand-back you already send to
Starfolk (see [`examples/wrapper/`](examples/wrapper/)), so there's nothing
extra to send. If your own wrapper builds the hand-back field by field, add it.
The
first data arrives within about 24 hours. If a service control policy blocks
member accounts from `bcm-data-exports:*`, the apply fails at the export: allow
it for this account. Setting `enable_cost_reporting = false` deletes the export
and Starfolk's access, and removes the bucket. If the bucket still holds
reports, that apply stops at the bucket: empty it first, or set
`cost_report_bucket_force_destroy = true`.

`terraform output -json` yields the values to send back to Starfolk.

## Data Plane Supervisor rollout

Requires Terraform AWS provider 5.13 or newer for NLB security groups.

`dps_enabled = false` by default. With it off, this module creates **no DPS ECS
cluster, service, task definition, load balancer, DNS, roles or logs**. Existing
customer deployments are unchanged.

This is a **temporary rollout switch**. Once DPS is stable, the switch will be
removed and DPS deployment will become mandatory. It is not a permanent opt-out.

When coordinating a rollout with Starfolk, set `dps_enabled = true` and supply
`dps_config`:

- `hostname`: your private endpoint, e.g. `dps.<customer>.org.starfolk.io`.
- `subnet_ids`: existing private subnets in `vpc_id`, with outbound HTTPS through
  NAT or your private egress path. The module rejects public-IP assignment and
  Internet Gateway routes, and any subnet overlapping `isolate_from_cidrs`
  because the devbox network ACL would block access to DPS. It never changes
  your routing.
- `image`: approved DPS image copied into your account/region's ECR repository,
  pinned as `repository@sha256:<digest>`. Keep your repository immutable and scanned.
- `tls_secret_arn`: existing Secrets Manager JSON secret in your account/region,
  containing `TLS_CERT_PEM` and `TLS_KEY_PEM`. The certificate SAN must match the
  hostname; distribute only its CA trust to boxes. Do not put secret values in
  Terraform. If encrypted with your KMS key, also supply `tls_kms_key_arn` and
  permit the created execution role in that key's policy.
- `ca_pem`: public PEM CA bundle that validates the listener certificate. Never
  include the listener private key.
- `coordinator_url`: HTTPS origin used to fetch Coordinator's public signing keys.
- `alarm_topic_arn`: your existing SNS operations topic in this account/region.

The service is one Fargate task behind an **internal TCP NLB**. Only this module's
box security group can reach the NLB; only the NLB can reach the task. No public
IP is assigned. TLS ends at DPS and Coordinator-issued tokens gate admission.
DPS validates box tokens against this deployment’s HTTPS origin (`DPS_AUDIENCE`),
derived from `dps_config.hostname`. Tokens for another deployment are refused.
Private DNS is associated only with your VPC; VPN clients need your DNS forwarding.

The task runs non-root with a read-only root filesystem and no AWS application
permissions. Its execution role can pull the chosen repository, read only the
listener secret and write its logs. Logs retain 365 days. New tasks start before
old tasks retire; existing streams may still be interrupted. Customer Terraform
owns upgrades through the image digest; no ECS deployment permissions are granted
to Starfolk's control role.

Once Starfolk enables `feature_dps_identity_tokens` for your workspace, importing
this module's enabled DPS hand-back turns on DPS routing for the account's boxes.
Coordinate registration and activation with Starfolk. Credential substitution
also requires the workspace flag `feature_dps_broker_credentials` and
`dps_broker_enabled = true` in this module, which sets
`DPS_BROKER_ENABLED=true` on the DPS task (default: false). Box setup additionally uses the
environment's **Enable Auth Broker** setting, introduced in
[starfolkai/sfk#7885](https://github.com/starfolkai/sfk/pull/7885). Coordinate these
controls with Starfolk; this module does not enable workspace flags or environment settings.
Clearing the rollout switch after installation **removes** DPS resources; it is
not a safe traffic fallback.

### DPS service registration

Include `dps_connection` in the setup hand-back sent to Starfolk. It supplies the
private endpoint, public listener CA bundle and ECS task-role ARN. The CA bundle
must validate the listener certificate stored separately in Secrets Manager;
never include its private key.

Coordinator verifies a signed AWS identity proof from that exact role before
DPS can request rules or credentials. The role ARN is registration metadata, not
a password. Hosted and customer deployments use the same proof. With
`feature_dps_identity_tokens` on for the workspace, importing this hand-back's
`enabled = true` activates DPS routing for the account's boxes; it is an activation
step, not just an inventory update. When DPS is disabled, `dps_connection` is null
and no DPS ECS resources are created.

## Cost reporting in a shared account

With `cost_reporting_scope = "tagged"`, the export keeps only cost lines whose
resource is tagged `sfk:stage = <stage>` or `sfk:byoc = true`. AWS only puts a
tag into billing data once that tag key is **activated as a cost-allocation
tag**. Until you activate both keys, the export arrives empty, and Starfolk
sees no cost.

**What's left out.** A cost line matches only if AWS bills it to a tagged
resource. What Starfolk sees is the cost of its boxes, their disks, snapshots
and images, and the resources this module creates. Left out:

- public IPv4 addresses (`assign_public_ip`): AWS bills them to the box's
  network interface, which isn't tagged;
- tax, support, and account-wide services such as GuardDuty, CloudTrail, KMS
  and VPC flow logs;
- your NAT gateway, if the subnets route through one.

Data transfer stays in: AWS bills it to the box's instance, which is tagged.

**1. Find the account that manages billing.** If this account belongs to an AWS
Organization, only the **management (payer) account** can activate tags, and
the activation applies to every account in the organization. If it is a
standalone account, use this account.

**2. Wait until AWS has seen each tag key.** A key can only be activated after
it is on at least one resource, and it can take up to 24 hours to appear in
the list:

- `sfk:byoc` appears once you've applied this module.
- `sfk:stage` appears once Starfolk has launched its first box in the
  account.

**3. Activate both keys** in the management account. Activating doesn't change
any resource or cost; it only adds the tags to billing data.

- **Console:** Billing and Cost Management → **Cost allocation tags** →
  **User-defined cost allocation tags**. Select `sfk:stage` and `sfk:byoc`,
  then **Activate**.
- **CLI:**

  ```sh
  aws ce update-cost-allocation-tags-status \
    --cost-allocation-tags-status TagKey=sfk:stage,Status=Active TagKey=sfk:byoc,Status=Active
  ```

- **Terraform**, in a configuration that runs as the management account:

  ```hcl
  resource "aws_ce_cost_allocation_tag" "starfolk" {
    for_each = toset(["sfk:stage", "sfk:byoc"])
    tag_key  = each.value
    status   = "Active"
  }
  ```

**4. Check that both keys are active.** Activation can take up to 24 hours to
take effect.

```sh
aws ce list-cost-allocation-tags --tag-keys sfk:stage sfk:byoc \
  --query 'CostAllocationTags[].[TagKey,Status]' --output text
```

Both lines should end in `Active`.

**5. Optional: backfill earlier months.** Activation applies only to cost from
then on. To also include earlier months, the management account can backfill
up to 12 months. The date must be the first day of a month:

```sh
aws ce start-cost-allocation-tag-backfill --backfill-from 2026-01-01T00:00:00Z
```

**Keep in mind:**

- The module always sets `sfk:byoc = true` on what it creates, even if `tags`
  sets `sfk:byoc` to something else, so the filter keeps matching.
- If the account moves to a different AWS Organization, its activation doesn't
  move with it. Activate both keys again in the new management account.
- Deactivating either key empties the export from then on. Tell Starfolk if you
  do.

## Subnets: create or bring your own

Set **exactly one** of:

- **`subnet_cidrs`** — the module **creates** dedicated subnets from free space in
  your VPC (one per entry, one per AZ) and associates them with `route_table_id`.
  Best when you have spare CIDR space and want isolated, module-owned subnets.
- **`subnet_ids`** — the module attaches to **existing** subnets you pass. It
  creates no subnets, associates no route table (yours already route), and doesn't
  touch `map_public_ip_on_launch` (your subnet's own setting governs). Use this
  when your VPC has no spare CIDR space, or you want boxes in your existing private
  subnets. Hand us the subnet IDs.

```hcl
# Bring your own existing private subnets:
subnet_ids     = ["subnet-0aaa", "subnet-0bbb", "subnet-0ccc"]
route_table_id = null   # not needed — your subnets already route
# (omit subnet_cidrs / assign_public_ip — the subnets' own config governs)
```

With `subnet_ids`, if those subnets don't auto-assign public IPs (i.e. private
subnets), the hand-back's `access_mode` is emitted as **`vpn_private`**
automatically, so the coordinator addresses boxes by their private IP over your
VPN (see [Reaching boxes without a public IP](#reaching-boxes-without-a-public-ip)).

`isolate_from_cidrs` **works with `subnet_ids`**, but only if the subnets you pass
are **dedicated to SFK boxes** — the module attaches its NACL to those subnets,
which *replaces* their current ACL (a subnet has exactly one). If those subnets
also host other workloads, the isolation would apply to them too, so use dedicated
subnets (or leave `isolate_from_cidrs` unset and isolate via your own SGs — the
boxes carry the `sfk-devbox-sg` security group you can reference).

## Bring your own state & settings

The repo root is intentionally just the module — no `backend {}`, no
`provider {}`. That's what lets you **wrap** it with your own Terraform state
storage (S3, GCS, Terraform Cloud, …) and provider/auth config without editing
anything Starfolk ships. [`examples/wrapper/`](examples/wrapper/) is a complete,
copy-paste starting point: your S3 backend, your `provider "aws"`, a pinned
`module "sfk_byoc"` call, and the `sfk_handback` output. Copy that directory into
your own repo, adjust it, and apply.

## Route table requirements

(Applies only when the module **creates** subnets via `subnet_cidrs`. With
`subnet_ids` you bring existing subnets that already route, so `route_table_id` is
not used.)

We associate the dedicated subnets with the `route_table_id` you pass — we don't
create or modify a route table. That table **must** provide:

1. **A default route** `0.0.0.0/0` → an **Internet Gateway** (public postures A / A-VPN)
   or a **NAT gateway** (private postures B / C). Devboxes need outbound HTTPS to
   reach AWS SSM, the Starfolk coordinator, the tunnel lighthouse, GitHub, and
   package mirrors — **without egress a box never finishes provisioning** (it hangs
   in `PRE_WARMING`).
2. **Routes to the resources the agent must reach.** The **intra-VPC (local) route
   is automatic**, so resources in the *same* VPC just work. Resources in **peered
   VPCs, via Transit Gateway, or on-prem (VPN / Direct Connect)** are *not*
   automatic — pass a route table that already carries those routes (this is why we
   associate with your existing table rather than a bare new one).

Point us at a route table that already has both — typically the one your other
private workloads use. [`examples/routing/sample_router.tf`](examples/routing/sample_router.tf)
shows the shape (public + private + peering examples). If you'd prefer we create and own a dedicated route table for these
subnets instead (isolation, explicit egress target), tell us — it's a supported
variation, but a fresh table only sees the routes we add, so cross-network
reachability would need to be listed explicitly.

## How permissions / access work

You never give Starfolk a key. This role **trusts Starfolk to assume it**, gated
by an external ID; Starfolk calls `sts:AssumeRole` for short-lived (1h)
credentials. Revoke any time by removing the role. Every AWS action lands in
your CloudTrail. Starfolk manages boxes through AWS APIs by default; setting
`enable_coordinator_access = true` additionally permits the coordinator to
connect directly to TCP 7681 from `coordinator_ingress_cidrs`.

The control role can read the public NitroTPM endorsement key for this deployment's
managed boxes through `ec2:GetInstanceTpmEkPub`. Reads are restricted to your AWS
account and `sfk:<stage>:managed=true` instances. This provides an independent
identity check; it exposes no private key and does not enable TPM enforcement.

The control role permits Starfolk to configure deletion on termination for
attached disks carrying this module's managed-stage tag. Both disk backup and
restore need this permission. It does not grant post-launch volume tagging or
broaden direct disk deletion. Customers must upgrade and apply the module before
enabling disk capture or restore; older roles cannot finish either operation
when this permission is missing and require staff repair.

## Instance role: own it yourself

By default the module creates the `sfk-devbox` IAM role + instance profile (with
just `AmazonSSMManagedInstanceCore`, so the SSM agent registers). You don't have
to let it — two knobs give you control:

- **Bring your own.** Set `create_instance_profile = false` and pass
  `instance_profile_name` + `instance_role_arn`. The module then creates neither
  the role nor the profile; the coordinator launches with your profile, and the
  control role's `iam:PassRole` is pinned to exactly your `instance_role_arn`
  (nothing else is passable). Your role must carry SSM permissions
  (`AmazonSSMManagedInstanceCore` or equivalent) or the box never registers. Use
  this to run a role you author end-to-end — e.g. one with your own
  `DenyAnyAssumeRole` guardrail.
- **Keep ours, add the guardrail.** If you'd rather the module keep owning the
  role, set `deny_instance_role_assume_role = true` to attach a
  `DenyAnyAssumeRole` guardrail (Deny `sts:AssumeRole` on `*`) to it. The devbox
  never needs to assume another role, so this caps blast radius if a box is
  compromised.

```hcl
# Bring your own devbox role/profile:
create_instance_profile = false
instance_profile_name   = "my-devbox-profile"
instance_role_arn       = "arn:aws:iam::505307261329:role/my-devbox-role"

# — or — keep the module-created role but harden it:
deny_instance_role_assume_role = true
```

## Isolating boxes from co-tenant workloads

The module deploys into your **existing** VPC, so the devbox subnets sit
alongside whatever else you already run there. To wall the boxes off from a
neighbor, know what each control can and can't do:

- **A dedicated route table does *not* isolate them.** Every subnet has an
  implicit `local` route to the whole VPC CIDR that can't be removed, so routing
  can't stop intra-VPC reachability — it only steers *non-local* (internet,
  peered, TGW) traffic.
- **Security groups protect *inbound to the boxes*.** Our SG is default-deny
  inbound and opens 22 (to `ssh_ingress_cidrs`), 443 to those same CIDRs only
  when `enable_web_sessions = true`, Nebula UDP, and 7681 only when
  `enable_coordinator_access = true` (to `coordinator_ingress_cidrs`), with
  no self-rule, so a neighbor can't open connections *to* the boxes. (Exception:
  posture A's `["0.0.0.0/0"]` on `ssh_ingress_cidrs` lets any in-VPC host reach
  22 and, when enabled, 443; scope it if that matters.) But the SG's egress is
  allow-all, so it does **not** stop the boxes from reaching *out* to a neighbor —
  that's the neighbor's own SG's job. If you want a *specific* workload of yours
  to reach the boxes, don't widen these CIDRs — see
  [Letting your own workloads reach the boxes](#letting-your-own-workloads-reach-the-boxes).

To fully wall the boxes off from specific neighbors in **both** directions, set
`isolate_from_cidrs` to those workloads' CIDRs:

```hcl
isolate_from_cidrs = ["10.0.20.0/24", "10.0.21.0/24"]  # co-tenant subnets
```

The module then attaches a **network ACL** to the devbox subnets that denies
those CIDRs inbound + outbound and allows everything else — the boxes keep full
internet/DNS/SSM but can't reach, or be reached by, the listed workloads. We use
a NACL (not an SG egress rule) because SGs are allow-only and can't express a
deny; NACLs are stateless, so the module's allow-all baseline carries return
traffic. **Don't** try to block the whole VPC CIDR this way — the boxes' in-VPC
dependencies (SSM interface endpoints, the VPC DNS resolver) live in the VPC
CIDR and would break; list only the specific neighbors.

### Dedicated vs shared subnets — which isolation tool

`isolate_from_cidrs` uses a **subnet-level** NACL, so it's only safe when the
boxes are on subnets **dedicated to SFK** (created via `subnet_cidrs`, or
bring-your-own subnets that host nothing else). On a subnet **shared** with other
workloads it would apply to those workloads too — so don't use it there.

**To isolate boxes on a shared subnet, use security groups (both directions) —
no NACL, no dedicated subnet:**

- **Inbound (neighbor → boxes):** already covered by `sfk-devbox-sg` (default-deny
  inbound). Scope `ssh_ingress_cidrs` to your VPN/admin CIDR only (not the VPC or
  the shared subnet), and set `enable_web_sessions=false` /
  `enable_coordinator_access=false` / `enable_nebula_ingress=false`
  for a private posture — then a co-tenant in the same subnet has no open port to
  the boxes.
- **Outbound (boxes → neighbor):** enforced on **your** side. Your neighbor
  workloads' SGs are default-deny inbound, so the boxes can't reach them unless
  you explicitly allow `sfk-devbox-sg`. Just don't add it to their allow-lists.
  The `security_group_id` is in the hand-back for exactly this SG-to-SG reference.

That SG-to-SG pattern is the standard way to isolate co-located workloads in a
shared subnet — so co-locating on your existing private subnets is fine and needs
no VPC change.

## Letting your own workloads reach the boxes

The section above is about keeping neighbors *out*. The mirror case is wanting
one **in**: an agent runs a dev server, a debugger, or an internal test harness
on a box, and something of yours — a CI runner, a load generator, a staging
service, a bastion — has to connect to it. Opening that with `ssh_ingress_cidrs`
would be wrong twice over: it would also open 22 (and 443), and it would open it
to a CIDR rather than to the specific workload.

`ingress_source_security_group_ids` is the narrow tool for it. Pass the **source
workload's** security group and the module adds one ingress rule per
(protocol, SG) to the devbox SG, over a port range that defaults to
**1024-65535** on **TCP and UDP**:

```hcl
ingress_source_security_group_ids = ["sg-0your_ci_runner_sg"]
# ingress_source_protocols = ["tcp", "udp"]  # default
# ingress_source_from_port = 1024            # default
# ingress_source_to_port   = 65535           # default (MAX)
```

Narrow the range, or the protocols, whenever you know them — nothing else about
this changes:

```hcl
ingress_source_security_group_ids = ["sg-0your_ci_runner_sg"]
ingress_source_protocols          = ["tcp"]
ingress_source_from_port          = 8080
ingress_source_to_port            = 8090
```

Why it's shaped this way:

- **Optional and off by default.** Empty (the default) adds no rule and no SG
  lookup — the plan is identical to not having the input at all.
- **SG-to-SG, not CIDR.** The rule tracks the source workload's instances as they
  scale in and out, so you never maintain a list of their IPs. It's the same
  reference the hand-back's `security_group_id` exists for, pointed the other way.
- **1024 floor by default.** The privileged ports stay out of the range, so this
  can't quietly widen 22, 443, or 7681 — each keeps its own flag and CIDRs. Set
  `ingress_source_from_port` below 1024 only if you mean to.
- **TCP and UDP, because the range is the control.** An agent's service is as
  likely to be UDP (a QUIC dev server, a metrics receiver, a game server) as TCP,
  and restricting to TCP would just be an arbitrary gap in the same port window.
  `ingress_source_protocols = ["tcp"]` (or `["udp"]`) narrows it. Only those two
  are accepted — a port *range* is meaningless for ICMP and illegal for the `-1`
  wildcard, so those are rejected rather than passed through. The Nebula rule
  (UDP 51820, `enable_nebula_ingress`) is untouched and stays independent.
- **Inbound only.** This does not let a box reach *your* workload — for that,
  allow the hand-back's `security_group_id` in **your** workload's SG.
- **Same VPC.** Each SG must be in `vpc_id`; AWS resolves SG references only
  within a VPC, so a wrong-VPC id fails at plan time with a clear message rather
  than at apply. Passing the module's own devbox SG is rejected too — that would
  be a box-to-box self-rule.
- **`isolate_from_cidrs` still wins.** The NACL is evaluated before the SG, so a
  source inside a denied CIDR stays denied. Don't set both against the same
  workload and expect this to open it.

## Instance launch configuration (IMDSv2 + EBS encryption)

This module creates no instances and no launch template — the Starfolk
coordinator issues `RunInstances` directly (into the subnets, SG, and instance
profile above) each time it launches a box. Two security-relevant properties are
set on **every** launch, so you can confirm them (and, if you want, enforce them
from your side — see below):

- **IMDSv2 is required.** Every launch sets `MetadataOptions = { HttpTokens =
  "required", HttpPutResponseHopLimit = 2 }`, so IMDSv1 is disabled on the box.
- **The root EBS volume is always encrypted.** The devbox AMI's snapshot is
  encrypted under a Starfolk-owned CMK (`alias/sfk-devbox-shared`), and a volume
  created from an encrypted snapshot is itself encrypted under that same key — so
  the root volume is encrypted by construction regardless of the launch params.
  The volume is `gp3` with `DeleteOnTermination = true`.

Because the coordinator already complies, you can safely make this
**self-enforcing** with an SCP or IAM condition on `ec2:RunInstances` (e.g.
require `ec2:MetadataHttpTokens = required` and `ec2:Encrypted = true`) — those
guardrails pass rather than blocking launches. Public IP is **not** set on
`RunInstances`; it's inherited from the subnet's auto-assign setting, which this
module controls via `assign_public_ip`.

## Tagging the boxes Starfolk creates

`tags` applies to what this module creates (role, subnets, security group) and
to what Starfolk creates here later: every devbox instance, its EBS volumes, and
the snapshots and images it takes in your account. Those carry Starfolk's own
`sfk:*` and `Name` tags too, so keys like those are left out of the
`dynamic_resource_tags` output that carries your tags to Starfolk. Starfolk
accepts at most 30.

```hcl
tags = { "cost-center" = "eng-tools", "owner" = "platform" }
```

**Provider `default_tags` are not included.** They reach this module's resources,
but Starfolk creates the boxes with its own credentials, not your provider, so
the boxes never get them. Repeat any you want on the boxes in `tags` (plan and apply
print a warning, `default_tags_not_sent_to_starfolk`, naming the missing keys):

```hcl
provider "aws" {
  default_tags { tags = { "cost-center" = "eng-tools" } }
}

module "sfk_byoc" {
  # ...
  tags = { "cost-center" = "eng-tools" } # repeated, so the boxes get it too
}
```

They travel in the hand-back, so re-send it (paste it again on the workspace
page) after changing them, then re-run the setup test. They apply to resources
created after that; running boxes keep the tags they launched with. Your tag
policies and SCPs are checked by the setup test's dry-run launch, which carries
these tags.

## Access postures → variables

Pick how users reach the boxes:

| Posture | `assign_public_ip` | `ssh_ingress_cidrs` | `enable_web_sessions` | `enable_coordinator_access` | `route_table_id` | Notes |
|---|---|---|---|---|---|---|
| **A** — public, open (easiest) | `true` | `["0.0.0.0/0"]` | `true` (optional) | `true` only when direct coordinator access is needed | public/IGW-routed | Today's direct-SSH flow; boxes internet-reachable. Set `enable_web_sessions = true` for the browser terminal. |
| **A-VPN** — public, behind your VPN | `true` | `["<vpn-egress-cidr>"]` | `true` (optional) | `true` only when direct coordinator access is needed | public/IGW-routed | Same client, **zero code change**, but reachable only from your VPN. (ENI still has a public IP — won't pass a strict "no public IPs" Config rule.) |
| **B** — private, VPN → private IP | `false` (or `subnet_ids` = your private subnets) | `["<vpc-or-vpn-cidr>"]` | `false` | `false` | NAT-routed (or omit with `subnet_ids`) | No public IP; the coordinator addresses the box by its **private VPC IP** over your VPN when the account is registered `access_mode = vpn_private`. **Supported** — see [Reaching boxes without a public IP](#reaching-boxes-without-a-public-ip). |
| **C** — private, Nebula overlay | `false` | `[]` | `false` | `false` | NAT-routed | No public IP; reach via `sfk setup tunnel`. Overlay rides `nebula0`, so no 22/443 ingress. Alternative to posture B if you'd rather not route to the private IP yourself. |

`enable_web_sessions` (default `false`) opens TCP 443 to the same
`ssh_ingress_cidrs` as SSH. `enable_coordinator_access` (also default `false`)
independently opens TCP 7681 to `coordinator_ingress_cidrs`. The coordinator
still manages boxes over SSM when 7681 is closed.

When upgrading from a release where `enable_web_sessions` opened TCP 7681, set
`enable_coordinator_access = true` explicitly if that direct coordinator path is
still required. Setting only `enable_web_sessions = true` now opens TCP 443, not
TCP 7681.

`enable_nebula_ingress` (default `true`) opens UDP 51820; harmless for postures that don't use the overlay.

None of the postures above open any port to a workload of *yours* inside the
VPC. That's a separate, optional input — `ingress_source_security_group_ids`
(default: none) — and it composes with every posture: see
[Letting your own workloads reach the boxes](#letting-your-own-workloads-reach-the-boxes).

## Reaching boxes without a public IP

Set `assign_public_ip = false` and the boxes get **no public IP** — the strict
`route_table_id` becomes NAT-routed and `enable_web_sessions` should stay `false`.
SSM control is unaffected (the coordinator drives boxes over the AWS SSM API, with
no inbound path to the box), so a private box still provisions and is managed
end-to-end. The question is how you *reach a shell* on it, and how it's addressed.

### How the coordinator addresses a box (and where DNS points)

The coordinator learns a box's IPs from EC2 `DescribeInstances` during its
warm-pool reconcile — it reads both `PublicIpAddress` and `PrivateIpAddress`. How
it *addresses* the box is set by the cloud account's `access_mode`:

- **`public`** (default) — the box's **public IP**: handed to `sfk devbox connect`,
  published as the friendly DNS record, and dialed for the browser terminal.
- **`vpn_private`** — the box's **private VPC IP**: the reconciler stores it as the
  box's reachable address, hands *it* to `sfk devbox connect`, and publishes it as
  the friendly DNS record. You reach the box by that private IP **over your VPN** —
  no Nebula, no public IP. (The browser web terminal doesn't apply here: the
  coordinator isn't on your VPN, so `enable_web_sessions` stays `false` and
  interactive access is SSH over the VPN. Control still runs over SSM, IP-independent.)

So there are **two** no-public-IP paths — pick one:

1. **VPN → private IP (posture B)** — recommended if you already reach private
   resources over a VPN. Give the boxes no public IP (either `assign_public_ip =
   false` on module-created subnets, or point `subnet_ids` at your existing private
   subnets), scope `ssh_ingress_cidrs` to your VPN CIDR, and register the account
   `access_mode = vpn_private`. The hand-back emits that `access_mode` automatically
   (from the subnet's auto-assign-public-IP setting), so you just paste it in. Your
   VPN must route to the subnets' CIDR.
2. **Nebula overlay (posture C)** — if you'd rather not route to the private IP
   yourself. Leave `enable_nebula_ingress = true` + `assign_public_ip = false`, run
   `sfk setup tunnel`; `<alias>.box.starfolk.ai` resolves to the box's overlay IP
   and traffic rides `nebula0` (no 22/443 ingress needed).

## Usage

```hcl
provider "aws" {
  region = "us-west-2"
  # your infra team's auth / assume-role config
}

module "sfk_byoc" {
  source = "github.com/starfolkai/terraform-aws-sfk-devbox?ref=1.1.1" # pin a reviewed tag

  region            = "us-west-2"                         # must match provider "aws" region
  vpc_id            = "vpc-0123456789abcdef0"          # your existing shared VPC
  subnet_cidrs      = ["10.4.16.0/20", "10.4.32.0/20"] # free space in your VPC, one per AZ
  route_table_id    = "rtb-0your_existing_igw_or_nat"  # the RT the subnets associate with

  # Posture A-VPN (public IP, reachable only from your VPN):
  assign_public_ip    = true
  ssh_ingress_cidrs   = ["203.0.113.0/24"]             # your VPN egress CIDR
  enable_web_sessions = true                            # opens 443 to the same CIDR

  # Optional legacy coordinator path:
  # enable_coordinator_access = true
  # coordinator_ingress_cidrs = ["<starfolk-coordinator-egress>/32"]

  # Independently configurable control-role capabilities (default true):
  # enable_cloudwatch_read_metrics   = false
  # enable_ec2_modify_tagged_volumes = false

  # Optional: let one of your workloads reach services agents run on the boxes.
  # Defaults to TCP+UDP 1024-65535 from the SG(s) you list; narrow it if you can.
  # ingress_source_security_group_ids = ["sg-0your_ci_runner_sg"]
  # ingress_source_protocols          = ["tcp"]
  # ingress_source_from_port          = 8080
  # ingress_source_to_port            = 8090

  sfk_principal_arn = "arn:aws:iam::450410490644:role/sfk-coordinator-remote-prod" # from Starfolk
  # external_id     = "..."   # omit to auto-generate; then send the output value back
}

output "sfk_handback" {
  value = {
    account_id            = module.sfk_byoc.account_id
    access_mode           = module.sfk_byoc.access_mode  # "public" | "vpn_private", from assign_public_ip
    region                = module.sfk_byoc.region
    role_arn              = module.sfk_byoc.role_arn
    external_id           = module.sfk_byoc.external_id
    subnet_ids            = module.sfk_byoc.subnet_ids
    security_group_id     = module.sfk_byoc.security_group_id
    instance_profile      = module.sfk_byoc.instance_profile
    dps_connection        = module.sfk_byoc.dps_connection
    # Your `tags`, for the boxes Starfolk creates.
    dynamic_resource_tags = module.sfk_byoc.dynamic_resource_tags
  }
}
```

`region` currently supports only `us-east-2` and `us-west-2` and must match the
AWS provider region. It defaults to `us-east-2` for compatibility with releases
before 1.1.1; west-region callers must set it explicitly. The module uses it to
grant the control role access to the exact Starfolk-owned regional KMS key that
encrypts the shared devbox AMI; KMS keys cannot decrypt EBS snapshots in another
region. The old `ami_kms_key_arns` input remains only as a validated compatibility
override; new callers should omit it and let `region` select the key.

The `access_mode` output is derived from `assign_public_ip` (`public` when boxes get public IPs, `vpn_private` when they don't) — it tells Starfolk how to register the account so the coordinator addresses boxes correctly (public IP vs. private-IP-over-VPN). Send it back with the rest.

`terraform init && terraform plan` → review with your security team → `terraform apply`, then send the `sfk_handback` output to Starfolk.

## Registering with Starfolk (the second half)

This module creates the AWS side. Registering these values with your Starfolk
environment is a separate step — send Starfolk the `sfk_handback` output via slack. There are no secrets here- only AWS ARNs

## Requirements

- Terraform >= 1.5, AWS provider >= 5.0, random provider >= 3.0.
- Credentials for your account able to create EC2 (subnets/SG) + IAM (roles/instance profile).

### Per-workspace Starfolk drive mounts

New boxes keep Drive data in this customer account, with a private, versioned source bucket
and a cross-region replica. The coordinator configures these after lazy creation; applying
this module alone creates no Drive buckets and moves no files. Upgrade/apply this module before
using the corresponding new-box runtime change. Old box mounts remain a manual migration.

The control role can configure `starfolk-drive-*` bucket controls, pass only its own replication
role to S3, and assume only its own storage role with workspace/user/bucket tags. Box credentials
are short-lived and limited to that exact bucket and owner's prefix. They cannot delete old
versions or administer a bucket. Instance profiles receive none of these new grants.
Storage grants accept `starfolk-drive-<stage>-workspace-<workspace-id>-<suffix>`
using this module's `stage`, while preserving already-reserved names without a stage.
Existing customer installations must upgrade and apply this policy before mounting
buckets with the stage-aware naming scheme.

The control role also has version-list and delete-only grants for workspace erasure on these
buckets; it gets no direct file-read grant. Customer account registration is unchanged: storage
role names use the first 16 hex characters of SHA256 of the registered control ARN. Both source
and replica stay in the registered account; the replica uses us-west-2, or us-east-2 when the
primary is us-west-2.


## Module version reporting

The module tags its dedicated security group with `sfk:byoc_module_version`.
Starfolk reads that tag during the AWS account setup test and displays the last
observed version and check time. After upgrading and applying the module, run
**Test** in Starfolk's AWS Account settings to refresh it. No new AWS permissions
or hand-back outputs are needed. Older releases without the tag show **Unknown**.
The tag identifies the declared module release; it does not prove that all
resources or permissions still match that release.

The module sets the security-group version tag after customer tags, so a value
in `tags` cannot override it. `MODULE_VERSION` records the last released version;
unreleased changes on `main` retain that version. Pin a release tag to identify
an exact release.

### Publishing a release (maintainers)

In GitHub Actions, select **Release → Run workflow**, keep the branch set to
**main**, and enter the new `vX.Y.Z` version (for example, `v1.2.3`). The workflow
updates `MODULE_VERSION`, runs formatting, validation and module tests, then
publishes the version commit and matching tag together and creates the GitHub
release. Do not hand-edit the file or create release tags separately.

Versions must increase and use `vX.Y.Z` without leading zeroes. Releases run one
at a time. If `main` changes during validation, the atomic push fails without
publishing either ref; rerun against current main. If release creation fails
after the push, rerunning with the same version finishes from the existing tag.
The tag-push CI check also catches mismatches on manually created tags.
