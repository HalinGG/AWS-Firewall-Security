# Terraform Review Guide: misconfigured_network.tf vs properly_configured_network.tf

Open both files side by side. Same resource names, same IPs, in both files — so anywhere they differ *is* the fix. Below is the map of every resource: what it's named, what address it owns, and which route table governs it.

## The full resource map

| Resource (Terraform name) | AWS `Name` tag | CIDR / identity | Associated route table | What that route table contains |
|---|---|---|---|---|
| `aws_vpc.prod_vpc` | prod-vpc | 10.0.0.0/16 | — (the VPC itself) | — |
| `aws_subnet.public` | public-subnet-1a | 10.0.0.0/24 | public-rt | `10.0.0.0/16 → local`, `0.0.0.0/0 → prod-igw` |
| `aws_subnet.app` | app-subnet-1a | 10.0.1.0/24 | app-rt | `10.0.0.0/16 → local`, `0.0.0.0/0 → prod-nat`, **+ (good file only) `10.0.2.0/24 → firewall endpoint`** |
| `aws_subnet.fw` | firewall-subnet-1a | 10.0.9.0/28 | *(bad file: none, falls to default)* / firewall-rt (good file) | *(bad file: whatever the VPC default is)* / `10.0.0.0/16 → local`, `0.0.0.0/0 → prod-igw` |
| `aws_subnet.data` | data-subnet-1a | 10.0.2.0/24 | data-rt | `10.0.0.0/16 → local`, **+ (good file only) `10.0.1.0/24 → firewall endpoint`** |
| `aws_networkfirewall_firewall.prod_fw` | prod-network-firewall | deployed into firewall-subnet-1a | n/a (it's the *target*, not a subnet) | exposes an endpoint ID via `firewall_status[0].sync_states[...].attachment[0].endpoint_id` |
| `aws_nat_gateway.prod_nat` | prod-nat | lives in public-subnet-1a | n/a (it's a target other tables point at) | — |
| `aws_internet_gateway.prod_igw` | prod-igw | attached to the VPC | n/a (a target) | — |

**How to read the "target" column mentally:** every `route` block has two things — a destination CIDR and a target. The target is always *one of*: `local` (implicit, automatic), a gateway ID (`nat_gateway_id`, `gateway_id`), or a `vpc_endpoint_id`. A Network Firewall's endpoint is the last kind. Nothing else about the resource matters for routing purposes — you're purely tracing "this box's address range sends packets to that object."

## Which IP talks to which, end to end (good file)

1. A packet from an app server (somewhere in `10.0.1.0/24`) addressed to Elasticsearch (somewhere in `10.0.2.0/24`) hits **app-rt**.
2. app-rt has two matching rows: the implicit `10.0.0.0/16 → local`, and the added `10.0.2.0/24 → firewall endpoint`. The second is more specific, so it wins.
3. The packet lands at the firewall endpoint, physically sitting in **firewall-subnet-1a** (`10.0.9.0/28`), gets evaluated against Suricata rules.
4. If allowed, the firewall forwards it onward. It's now leaving firewall-subnet-1a headed to `10.0.2.0/24` — that lookup happens against **firewall-rt**, which only has `local` for `10.0.0.0/16`, so it goes straight to data-subnet-1a.
5. The reply, from data-subnet-1a back to app-subnet-1a, hits **data-rt** — same logic in reverse, using the *mirror* route `10.0.1.0/24 → firewall endpoint`. Without this row, the request gets inspected but the reply doesn't, which desyncs a stateful inspection engine.

## Code-review checklist: scanning a Terraform PR for this exact bug class

Read in this order — each step takes seconds and catches a different failure mode:

1. **Count `aws_networkfirewall_firewall` resources, then grep for their Terraform name elsewhere in the file.** `grep -n "prod_fw"` in the bad file returns one hit — its own declaration. In the good file it returns three — declaration plus two `aws_route` references. A firewall resource whose name appears exactly once is orphaned by definition; nothing routes to it.

2. **For every `aws_subnet`, find its `aws_route_table_association` and read the table it points to as a checklist, not a snippet.** Ask: does this table's destination list actually cover every other subnet this one needs to legitimately reach? A subnet with only `local` + one egress route can typically reach the whole VPC directly — ask whether that's intended or accidental.

3. **Check for route symmetry.** If you find a `aws_route` sending `subnet-A → subnet-B` through an inspection device, search for the mirror `subnet-B → subnet-A` through the same device. Finding one without the other is one of the highest-signal red flags in this entire category — it's asymmetric routing, and it's almost never intentional.

4. **Confirm the firewall's own subnet has an explicit route table.** If `aws_subnet.fw` has no matching `aws_route_table_association`, it's silently using the VPC's default table — worth flagging even if you can't immediately tell what that default contains, since it means nobody made a deliberate decision about where inspected traffic goes next.

5. **For WAF specifically, apply the identical test to `aws_wafv2_web_acl`:** grep its Terraform name and confirm an `aws_wafv2_web_acl_association` resource references it. A Web ACL declared but never associated is the exact same orphan pattern as an unrouted firewall — the resource exists and costs money, but inspects nothing.

6. **Run `terraform graph | dot -Tsvg > graph.svg`** and open it. This renders the actual dependency graph Terraform computed — if the firewall node has no edges connecting it to any route resource, that's the bug made visually undeniable, independent of how carefully you read the HCL.

7. **Let tfsec or Checkov run in CI before you read a single line yourself.** Both have rules that catch unrouted Network Firewalls and unassociated Web ACLs as static findings — treat a human read-through as the second pass that catches organization-specific intent, not the first line of defense for known patterns.
