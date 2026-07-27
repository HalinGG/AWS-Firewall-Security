# =============================================================================
# PROPERLY CONFIGURED — identical resource names and IPs to the misconfigured
# file, so you can diff them directly. Everything below is either UNCHANGED
# or clearly marked ADDED. Nothing was renamed or restructured.
# =============================================================================

provider "aws" {
  region = "us-east-1"
}

resource "aws_vpc" "prod_vpc" {
  cidr_block = "10.0.0.0/16"
  tags       = { Name = "prod-vpc" }
}

resource "aws_internet_gateway" "prod_igw" {
  vpc_id = aws_vpc.prod_vpc.id
  tags   = { Name = "prod-igw" }
}

resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.0.0/24"
  availability_zone = "us-east-1a"
  tags              = { Name = "public-subnet-1a" }
}

resource "aws_subnet" "app" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.1.0/24"
  availability_zone = "us-east-1a"
  tags              = { Name = "app-subnet-1a" }
}

resource "aws_subnet" "fw" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.9.0/28"
  availability_zone = "us-east-1a"
  tags              = { Name = "firewall-subnet-1a" }
}

resource "aws_subnet" "data" {
  vpc_id            = aws_vpc.prod_vpc.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"
  tags              = { Name = "data-subnet-1a" }
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "prod-nat-eip" }
}

resource "aws_nat_gateway" "prod_nat" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id
  tags          = { Name = "prod-nat" }
}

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
    subnet_id = aws_subnet.fw.id
  }
  tags = { Name = "prod-network-firewall" }
}
# ^ same resource as before. Watch what happens below — its NAME now appears
#   again, twice, as a reference inside aws_route blocks. That's the fix,
#   in its entirety.

# -----------------------------------------------------------------------------
# ROUTE TABLE: public-rt — unchanged
# -----------------------------------------------------------------------------
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.prod_igw.id
  }
  tags = { Name = "public-rt" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public_rt.id
}

# -----------------------------------------------------------------------------
# ROUTE TABLE: app-rt — same base routes, PLUS one new row added below
# -----------------------------------------------------------------------------
resource "aws_route_table" "app_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.prod_nat.id
  }
  tags = { Name = "app-rt" }
  # contains: 10.0.0.0/16 -> local  (implicit)
  #           0.0.0.0/0   -> prod-nat
  #           10.0.2.0/24 -> prod-network-firewall endpoint  <-- ADDED BELOW,
  #                          more specific than /16, wins the lookup
}

resource "aws_route_table_association" "app" {
  subnet_id      = aws_subnet.app.id
  route_table_id = aws_route_table.app_rt.id
}

# ============================== ADDED ========================================
resource "aws_route" "app_to_data_via_fw" {
  route_table_id         = aws_route_table.app_rt.id
  destination_cidr_block = "10.0.2.0/24"          # data-subnet-1a's block
  vpc_endpoint_id = tolist(
    tolist(aws_networkfirewall_firewall.prod_fw.firewall_status[0].sync_states)[0].attachment
  )[0].endpoint_id

  # depends_on protects against a real race: the firewall's endpoint doesn't
  # exist as an attribute until the firewall resource has fully synced.
  depends_on = [aws_networkfirewall_firewall.prod_fw]
}
# ==============================================================================

# -----------------------------------------------------------------------------
# ROUTE TABLE: firewall-rt — did not exist before. ADDED IN FULL.
# Associated with firewall-subnet-1a so inspected traffic has somewhere
# to go afterward instead of looping back into its own subnet.
# -----------------------------------------------------------------------------
# ============================== ADDED ========================================
resource "aws_route_table" "fw_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.prod_igw.id
  }
  tags = { Name = "firewall-rt" }
  # contains: 10.0.0.0/16 -> local  (implicit — reaches app-subnet-1a
  #                                  and data-subnet-1a directly, no loop)
  #           0.0.0.0/0   -> prod-igw
}

resource "aws_route_table_association" "fw" {
  subnet_id      = aws_subnet.fw.id
  route_table_id = aws_route_table.fw_rt.id
}
# ==============================================================================

# -----------------------------------------------------------------------------
# ROUTE TABLE: data-rt — same as before, PLUS the mirror row
# -----------------------------------------------------------------------------
resource "aws_route_table" "data_rt" {
  vpc_id = aws_vpc.prod_vpc.id
  tags   = { Name = "data-rt" }
  # contains: 10.0.0.0/16 -> local  (implicit)
  #           10.0.1.0/24 -> prod-network-firewall endpoint  <-- ADDED BELOW,
  #                          the REPLY path. Without this, requests get
  #                          inspected going in but responses skip the
  #                          firewall going back — asymmetric routing,
  #                          which breaks a stateful inspection engine.
}

resource "aws_route_table_association" "data" {
  subnet_id      = aws_subnet.data.id
  route_table_id = aws_route_table.data_rt.id
}

# ============================== ADDED ========================================
resource "aws_route" "data_to_app_via_fw" {
  route_table_id         = aws_route_table.data_rt.id
  destination_cidr_block = "10.0.1.0/24"          # app-subnet-1a's block
  vpc_endpoint_id = tolist(
    tolist(aws_networkfirewall_firewall.prod_fw.firewall_status[0].sync_states)[0].attachment
  )[0].endpoint_id
  depends_on = [aws_networkfirewall_firewall.prod_fw]
}
# ==============================================================================


# =============================================================================
# APPENDIX — multi-AZ version of the two aws_route blocks above.
# Network Firewall creates ONE ENDPOINT PER AZ, not one total. The [0] index
# used above only wires up a single AZ. This is the pattern you'd actually
# ship — for_each over every AZ's sync_state instead of hardcoding an index.
# =============================================================================
#
# resource "aws_route" "app_to_data_via_fw_multi_az" {
#   for_each = aws_networkfirewall_firewall.prod_fw.firewall_status[0].sync_states
#
#   route_table_id         = aws_route_table.app_rt.id   # per-AZ table in real setup
#   destination_cidr_block = "10.0.2.0/24"
#   vpc_endpoint_id        = tolist(each.value.attachment)[0].endpoint_id
# }
