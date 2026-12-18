locals {
  commands = {
    plan  = "plan -input=false -lock-timeout=5m -out=tfplan -var-file=\"$PWD/accounts/$TF_ENV.tfvars\""
    apply = "apply -input=false -lock-timeout=5m tfplan" # solo el plan ya aprobado
  }
}

# Es lo que se autoriza en el recurso privado (RDS, EKS) o en el firewall.
resource "aws_security_group" "runner" {
  name        = "terraform-runner"
  description = "Terraform runner, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_cloudwatch_log_group" "runner" {
  for_each          = local.commands
  name              = "/aws/codebuild/terraform-${each.key}"
  retention_in_days = 30
}

# Dos proyectos, terraform-plan y terraform-apply, cada uno con el rol del mismo nombre.
resource "aws_codebuild_project" "runner" {
  for_each      = local.commands
  name          = "terraform-${each.key}"
  service_role  = "arn:aws:iam::${var.account_id}:role/terraform-${each.key}"
  build_timeout = 60
  depends_on    = [aws_cloudwatch_log_group.runner]

  source {
    type = "NO_SOURCE" # el codigo lo aporta cada ejecucion
    buildspec = yamlencode({
      version = 0.2
      phases = { build = { commands = [
        "terraform -chdir=\"$STACK\" init -backend-config=\"$PWD/accounts/$TF_ENV.s3.tfbackend\"",
        "terraform -chdir=\"$STACK\" ${each.value}",
      ] } }
      artifacts = { files = ["**/*"], exclude-paths = ["**/.terraform/**/*"] }
    })
  }

  # plan guarda el codigo y el plan en runs/plan/<id del build>/plan.zip; apply no guarda nada.
  artifacts {
    type           = each.key == "plan" ? "S3" : "NO_ARTIFACTS"
    location       = each.key == "plan" ? "tfstate-${var.account_id}-${var.region}" : null
    path           = each.key == "plan" ? "runs/plan" : null
    namespace_type = each.key == "plan" ? "BUILD_ID" : null
    name           = each.key == "plan" ? "plan.zip" : null
    packaging      = each.key == "plan" ? "ZIP" : null
  }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "public.ecr.aws/hashicorp/terraform:1.17.3"
  }

  vpc_config {
    vpc_id             = var.vpc_id
    subnets            = var.private_subnet_ids
    security_group_ids = [aws_security_group.runner.id]
  }
}
