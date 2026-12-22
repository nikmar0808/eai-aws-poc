# The account's two OIDC identity providers. An OIDC provider is a standing trust: "tokens signed by this issuer,
# for this audience, are accepted by this account". Roles then decide WHICH tokens may assume them (roles.tf).
#
# Both providers already exist: the old repository enterprise-integration-aws created them in September 2026, and
# the learner's backtest project's role also trusts the GitHub one. An account can hold only one provider per issuer
# URL, so they are ADOPTED with import blocks, never created again. The Stage 1 pre-check (round 3) proved that this
# exact code plans "2 to import, 0 to add, 0 to change, 0 to destroy": adopting them changes nothing in AWS.
# After the first apply, the old repository's state forgets them (terraform state rm), so only this layer owns them.

import {
  to = aws_iam_openid_connect_provider.github
  id = "arn:aws:iam::591019227587:oidc-provider/token.actions.githubusercontent.com"
}

import {
  to = aws_iam_openid_connect_provider.tfc
  id = "arn:aws:iam::591019227587:oidc-provider/app.terraform.io"
}

# GitHub Actions' issuer. Only the three arguments a person sets: arn, id and tags_all are computed.
# AWS stores the URL without https://; the provider requires it in code and compares the two correctly.
resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]                        # the audience GitHub's tokens carry for AWS
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"] # as stored; AWS no longer relies on it for GitHub

  lifecycle {
    prevent_destroy = true # other projects depend on it: a destroy of this layer must fail rather than remove it
  }
}

# HCP Terraform's issuer: the tokens its runs present when dynamic credentials are switched on (hcp.tf).
resource "aws_iam_openid_connect_provider" "tfc" {
  url             = "https://app.terraform.io"
  client_id_list  = ["aws.workload.identity"] # the audience HCP Terraform's tokens carry
  thumbprint_list = ["9e99a48a9960b14926bb7f3b02e22da2b0ab7280"]

  lifecycle {
    prevent_destroy = true
  }
}
