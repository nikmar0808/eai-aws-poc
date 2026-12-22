# The deploy command (Stage 5): a Systems Manager "Command" document of this account. CI's deploy job sends it to the
# machine with Run Command (no open port, no SSH, no Kubernetes API from outside). The CI role may send THIS document
# only, and only to the machine tagged eai-aws-poc-machine (infra/bootstrap/roles.tf): it cannot run any other command
# there, unlike AWS's general AWS-RunShellScript. Free. See ADR-026.
#
# The script is deploy/aws/deploy.sh (read from the repository at plan time: a VCS-driven run has the whole repository),
# after two lines that Systems Manager fills from the parameters. Each change to the script makes a new document
# version, which becomes the default.

resource "aws_ssm_document" "deploy" {
  name            = "eai-aws-poc-deploy"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Deploy one build of the eai chart onto the k3s machine; health check; rollback on failure"
    parameters = {
      Tag = {
        type           = "String"
        description    = "The build: 12 characters of the develop commit (chart 0.1.0-sha-<Tag> in ECR)"
        allowedPattern = "^[0-9a-f]{12}$" # refused by Systems Manager before anything runs
      }
      ImageTag = {
        type           = "String"
        description    = "The images' tag; empty = Tag. Another value only for the failed-release drill"
        default        = ""
        allowedPattern = "^([0-9a-f]{12})?$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "deploy"
      inputs = {
        timeoutSeconds = "1800" # upgrade 5 min + health 5 min + rollback 10 min + health 5 min, with room
        # Run Command starts its script with sh; deploy.sh needs bash. So the lines write a file (two lines filled by
        # Systems Manager, then the script) and run it with bash; its exit code is the command's.
        runCommand = concat(
          ["cat > /root/eai-deploy.sh <<'EAI_DEPLOY_END'", "TAG='{{ Tag }}'", "IMAGE_TAG='{{ ImageTag }}'"],
          split("\n", trimspace(file("${path.module}/../../deploy/aws/deploy.sh"))),
          ["EAI_DEPLOY_END", "bash /root/eai-deploy.sh"]
        )
      }
    }]
  })
  tags = local.tags
}
