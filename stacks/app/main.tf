terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "app.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}

variable "account_id" { type = string }
variable "region" { type = string }
variable "private_subnet_ids" { type = list(string) }

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
}

data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

# Una EC2 pequeña, sin IP pública ni puertos abiertos. Cambia el tag Name para probar un plan con cambios.
resource "aws_instance" "test" {
  ami           = data.aws_ssm_parameter.ami.insecure_value
  instance_type = "t4g.micro"
  subnet_id     = var.private_subnet_ids[0]

  metadata_options { http_tokens = "required" }
  tags = { Name = "terraform-test" }
}

output "instance_id" { value = aws_instance.test.id }
