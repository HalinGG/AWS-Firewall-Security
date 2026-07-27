# =============================================================================
# MISCONFIGURED — this applies cleanly, no errors, no warnings.
# The bug is an absence, not a mistake: nothing in this file ever references
# the firewall's endpoint ID. Read it top to bottom like a PR you're reviewing.
# =============================================================================

provider "aws" {
  region = "us-east-1"
}

# -----------------------------------------------------------------------------
# VPC — the whole address space everything below lives inside
# -----------------------------------------------------------------------------
resource "aws_vpc" "prod_vpc" {
  cidr_block = "10.0.0.0/16"
  tags       = { Name = "prod-vpc" }
}

resource "aws_internet_gateway" "prod_igw" {
  vpc_id = aws_vpc.prod_vpc.id
  tags   = { Name = "prod-igw" }
}

# -----------------------------------------------------------------------------
# SUBNETS — four slices of 10.0.0.0/16, one per role
# -----------------------------------------------------------------------------
resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.0.0/24"          # 256 IPs — ALB + NAT gateway live here
  availability_zone = "us-east-1a"
  tags              = { Name = "public-subnet-1a" }
}

resource "aws_subnet" "app" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.1.0/24"          # 256 IPs — app servers, bastion
  availability_zone = "us-east-1a"
  tags              = { Name = "app-subnet-1a" }
}

resource "aws_subnet" "fw" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.9.0/28"          # 16 IPs — just enough for the firewall endpoint
  availability_zone = "us-east-1a"
  tags              = { Name = "firewall-subnet-1a" }
}

resource "aws_subnet" "data" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.2.0/24"          # 256 IPs — Elasticsearch, databases
  availability_zone = "us-east-1a"
  tags              = { Name = "data-subnet-1a" }
}

# -----------------------------------------------------------------------------
# NAT — so app-subnet-1a and firewall-subnet-1a can reach the internet outbound
# -----------------------------------------------------------------------------
resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "prod-nat-eip" }
}

resource "aws_nat_gateway" "prod_nat" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id       # NAT gateway must sit in the PUBLIC subnet
  tags          = { Name = "prod-nat" }
}

# -----------------------------------------------------------------------------
# NETWORK FIREWALL — fully deployed, policy attached, rules active
# -----------------------------------------------------------------------------
resource "aws_networkfirewall_firewall_policy" "prod_policy" {
  name = "prod-firewall-policy"
  firewall_policy {
    stateless_default_actions          = ["aws:forward_to_sfe"]
    stateless_fragment_default_actions = ["aws:forward_to_sfe"]
  }
}

resource "aws_networkfirewall_firewall" "prod_fw" {
  name                = "prod-network-firewall"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.prod_policy.arn
  vpc_id              = aws_vpc.prod_vpc.id

  subnet_mapping {
    subnet_id = aws_subnet.fw.id             # deployed into firewall-subnet-1a
  }
  tags = { Name = "prod-network-firewall" }
}
# ^ this resource is healthy and billing you. Notice: its name, "prod_fw",
#   never appears again anywhere below this line. That silence is the bug.

# -----------------------------------------------------------------------------
# ROUTE TABLE: public-rt — associated with public-subnet-1a
# -----------------------------------------------------------------------------
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.prod_igw.id
  }
  tags = { Name = "public-rt" }
  # contains: 10.0.0.0/16 -> local (implicit)
  #           0.0.0.0/0   -> prod-igw
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public_rt.id
}

# -----------------------------------------------------------------------------
# ROUTE TABLE: app-rt — associated with app-subnet-1a
# -----------------------------------------------------------------------------
resource "aws_route_table" "app_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.prod_nat.id
  }
  tags = { Name = "app-rt" }
  # contains: 10.0.0.0/16 -> local (implicit)  <-- this is what carries
  #           0.0.0.0/0   -> prod-nat              app-subnet traffic to
  #                                                 data-subnet-1a directly,
  #                                                 bypassing prod-network-firewall
}

resource "aws_route_table_association" "app" {
  subnet_id      = aws_subnet.app.id
  route_table_id = aws_route_table.app_rt.id
}

# -----------------------------------------------------------------------------
# firewall-subnet-1a has NO route table resource of its own here — it silently
# falls back to the VPC's default "main" route table. Its own outbound path
# post-inspection was never considered because inbound traffic never arrives
# in the first place.
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# ROUTE TABLE: data-rt — associated with data-subnet-1a
# -----------------------------------------------------------------------------
resource "aws_route_table" "data_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  tags   = { Name = "data-rt" }
  # contains: 10.0.0.0/16 -> local (implicit) only. No egress needed, no
  #           firewall reference — same silent gap as app-rt above.
}

resource "aws_route_table_association" "data" {
  subnet_id      = aws_subnet.data.id
  route_table_id = aws_route_table.data_rt.id
}

# =============================================================================
# WHAT TO NOTICE WHILE REVIEWING THIS:
#
# 1. grep for "aws_networkfirewall_firewall.prod_fw" — it shows up exactly
#    once, in its own resource block. A real attachment would show it being
#    REFERENCED elsewhere (inside an aws_route target), not just declared.
#
# 2. app-rt and data-rt each have exactly two destinations: the implicit
#    /16 local route, and one egress route (NAT or none). Neither table has
#    a THIRD, more specific route pointing at each other via the firewall.
#
# 3. firewall-subnet-1a has no aws_route_table_association resource at all.
#    A subnet doing real inspection work needs an explicit route table —
#    its absence here is itself a signal, not just the missing routes.
# =============================================================================
