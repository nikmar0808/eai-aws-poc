# Amazon ECR: the registry CI publishes to (Stage 1B) and the machine pulls from (Stage 2). One repository per image,
# and one for the Helm chart (ECR stores charts as OCI artefacts, beside the images). An empty repository costs
# nothing; storage is about USD 0.10 per GB-month.

locals {
  ecr_repositories = toset([
    "eai-aws-poc/eai-java-gateway",
    "eai-aws-poc/eai-python-validator",
    "eai-aws-poc/eai-usage-service",
    "eai-aws-poc/eai-notification-service",
    "eai-aws-poc/eai-kafka-connect",
    "eai-aws-poc/charts/eai", # `helm push` to oci://<registry>/eai-aws-poc/charts lands in this repository
  ])
}

resource "aws_ecr_repository" "this" {
  for_each = local.ecr_repositories
  name     = each.key

  # A tag, once pushed, can never point at another image: the commit-SHA tag of a release always means one build.
  image_tag_mutability = "IMMUTABLE"

  # ECR's basic scan on every push (free), in addition to CI's Trivy scans.
  image_scanning_configuration {
    scan_on_push = true
  }

  # Let `terraform destroy` remove a repository that still holds images. A POC choice, so the final teardown is one
  # command; a production registry is kept, and protected from deletion instead.
  force_delete = true

  tags = local.tags
}

# Keep storage (and cost) bounded: untagged images (left behind when a push is interrupted) go after one day, and
# only the newest 15 tagged images or chart versions are kept in each repository.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Untagged images: removed after 1 day"
        selection    = { tagStatus = "untagged", countType = "sinceImagePushed", countUnit = "days", countNumber = 1 }
        action       = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the newest 15 of everything else"
        selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 15 }
        action       = { type = "expire" }
      },
    ]
  })
}
