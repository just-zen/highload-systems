variable "settings" {
  type = object({
    primary_region = string
    environment    = string
    zones          = number
    nodes          = number
    type           = string
    cities         = set(string)
    db_class       = string
    version        = string
  })
}
variable "site" { type = string }
variable "global_ids" { type = map(string) }
variable "password" {
  type      = string
  sensitive = true
}

data "aws_availability_zones" "available" { state = "available" }

locals {
  prod         = var.settings.environment == "prod"
  enforce_rpo  = local.prod && var.site == "primary"
  name         = "car-${var.settings.environment}-${var.site}"
  azs          = slice(data.aws_availability_zones.available.names, 0, 3)
  zones        = { for i, z in local.azs : z => i }
  compute      = { for i, z in local.azs : z => i if i < var.settings.zones }
  db_instances = local.prod ? (var.site == "primary" ? 3 : 2) : 1
  db_zones     = toset(slice(local.azs, 0, local.db_instances))
  db_nodes = {
    for pair in setproduct(var.settings.cities, local.db_zones) :
    "${pair[0]}-${pair[1]}" => { city = pair[0], zone = pair[1] }
  }
}

resource "aws_vpc" "city" {
  cidr_block           = var.site == "primary" ? "10.40.0.0/16" : "10.41.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "entry" { vpc_id = aws_vpc.city.id }

resource "aws_subnet" "public" {
  for_each          = local.zones
  availability_zone = each.key
  vpc_id            = aws_vpc.city.id
  cidr_block        = cidrsubnet(aws_vpc.city.cidr_block, 8, each.value)
  tags              = { "kubernetes.io/role/elb" = "1" }
}

resource "aws_subnet" "private" {
  for_each          = local.zones
  availability_zone = each.key
  vpc_id            = aws_vpc.city.id
  cidr_block        = cidrsubnet(aws_vpc.city.cidr_block, 4, each.value + 1)
  tags              = { "kubernetes.io/role/internal-elb" = "1" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.city.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.entry.id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  for_each = local.compute
  domain   = "vpc"
}

resource "aws_nat_gateway" "nodes" {
  for_each      = local.compute
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.entry]
}

resource "aws_route_table" "private" {
  for_each = local.compute
  vpc_id   = aws_vpc.city.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nodes[each.key].id
  }
}

resource "aws_route_table_association" "private" {
  for_each       = local.compute
  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_iam_role" "eks" {
  for_each = { control = "eks.amazonaws.com", node = "ec2.amazonaws.com", ebs = "pods.eks.amazonaws.com" }
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = each.value }
      Action    = each.key == "ebs" ? ["sts:AssumeRole", "sts:TagSession"] : ["sts:AssumeRole"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks" {
  for_each = {
    AmazonEKSClusterPolicy                  = "control"
    AmazonEKSWorkerNodePolicy               = "node"
    AmazonEKS_CNI_Policy                    = "node"
    AmazonEC2ContainerRegistryReadOnly      = "node"
    "service-role/AmazonEBSCSIDriverPolicy" = "ebs"
  }
  role       = aws_iam_role.eks[each.value].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_eks_cluster" "city" {
  name     = local.name
  version  = "1.34"
  role_arn = aws_iam_role.eks["control"].arn
  vpc_config {
    subnet_ids              = values(aws_subnet.private)[*].id
    endpoint_private_access = true
    endpoint_public_access  = true
  }
  depends_on = [aws_iam_role_policy_attachment.eks]
}

resource "aws_eks_node_group" "zone" {
  for_each        = local.compute
  cluster_name    = aws_eks_cluster.city.name
  node_group_name = "apps-${each.key}"
  node_role_arn   = aws_iam_role.eks["node"].arn
  subnet_ids      = [aws_subnet.private[each.key].id]
  instance_types  = [var.settings.type]
  disk_size       = 40
  scaling_config {
    min_size     = var.settings.nodes
    desired_size = var.settings.nodes
    max_size     = var.settings.nodes
  }
  depends_on = [aws_route_table_association.private]
}

resource "aws_eks_addon" "identity" {
  cluster_name = aws_eks_cluster.city.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.zone]
}

resource "aws_eks_pod_identity_association" "ebs" {
  cluster_name    = aws_eks_cluster.city.name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.eks["ebs"].arn
}

resource "aws_eks_addon" "ebs" {
  cluster_name = aws_eks_cluster.city.name
  addon_name   = "aws-ebs-csi-driver"
  depends_on   = [aws_eks_addon.identity, aws_eks_pod_identity_association.ebs]
}

resource "aws_db_subnet_group" "city" {
  name       = local.name
  subnet_ids = values(aws_subnet.private)[*].id
}

resource "aws_security_group" "db" {
  name   = "${local.name}-postgres"
  vpc_id = aws_vpc.city.id
  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.city.vpc_config[0].cluster_security_group_id]
  }
}

resource "aws_kms_key" "database" {
  description         = "Aurora ${local.name}"
  enable_key_rotation = true
}

resource "aws_rds_cluster_parameter_group" "rpo" {
  count  = local.enforce_rpo ? 1 : 0
  name   = "${local.name}-rpo"
  family = "aurora-postgresql16"
  parameter {
    name         = "rds.global_db_rpo"
    value        = "50"
    apply_method = "immediate"
  }
}

resource "aws_rds_cluster" "city" {
  for_each                        = var.settings.cities
  cluster_identifier              = "${local.name}-${each.key}"
  engine                          = "aurora-postgresql"
  engine_version                  = var.settings.version
  global_cluster_identifier       = lookup(var.global_ids, each.key, null)
  master_username                 = var.site == "primary" ? "fleetadmin" : null
  master_password                 = var.site == "primary" ? var.password : null
  storage_encrypted               = true
  source_region                   = var.site == "standby" ? var.settings.primary_region : null
  kms_key_id                      = aws_kms_key.database.arn
  db_cluster_parameter_group_name = local.enforce_rpo ? aws_rds_cluster_parameter_group.rpo[0].name : null
  db_subnet_group_name            = aws_db_subnet_group.city.name
  vpc_security_group_ids          = [aws_security_group.db.id]
  backup_retention_period         = local.prod ? 7 : 1
}

resource "aws_rds_cluster_instance" "postgres" {
  for_each            = local.db_nodes
  identifier          = "${local.name}-${each.key}"
  cluster_identifier  = aws_rds_cluster.city[each.value.city].id
  instance_class      = var.settings.db_class
  engine              = "aurora-postgresql"
  engine_version      = var.settings.version
  availability_zone   = each.value.zone
  promotion_tier      = index(local.azs, each.value.zone)
  publicly_accessible = false
}

output "instance_hosts" {
  value = {
    for city in var.settings.cities : city => [
      for az in sort(tolist(local.db_zones)) : aws_rds_cluster_instance.postgres["${city}-${az}"].endpoint
    ]
  }
}

output "endpoints" { value = { for k, v in aws_rds_cluster.city : k => v.endpoint } }

# Только базы резервного региона ждут, пока появятся основные экземпляры.
output "ready_global_ids" {
  value      = var.global_ids
  depends_on = [aws_rds_cluster_instance.postgres]
}
