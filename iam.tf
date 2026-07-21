##
# (c) 2021-2026
#     Cloud Ops Works LLC - https://cloudops.works/
#     Find us on:
#       GitHub: https://github.com/cloudopsworks
#       WebSite: https://cloudops.works
#     Distributed Under Apache v2.0 License
#

data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "assume_role_policy" {
  statement {
    actions = [
      "sts:AssumeRole"
    ]
    principals {
      type = "Service"
      identifiers = [
        "states.amazonaws.com"
      ]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values = [
        "arn:aws:states:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:stateMachine:${local.sfn_name}*"
      ]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values = [
        data.aws_caller_identity.current.account_id
      ]
    }
  }
}

data "aws_iam_policy_document" "lambda_invoke_policy" {
  count = length(try(var.settings.lambdas, [])) > 0 ? 1 : 0
  statement {
    sid    = "LambdaInvokePermission"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction"
    ]
    resources = [
      for key, lambda_name in try(var.settings.lambdas, {}) : data.aws_lambda_function.lambda[key].arn
    ]
  }
}

data "aws_iam_policy_document" "sfn_policy" {
  count = length(try(var.settings.iam.policy_statements, [])) > 0 ? 1 : 0
  dynamic "statement" {
    for_each = var.settings.iam.policy_statements
    content {
      sid       = try(statement.value.sid, null)
      effect    = try(statement.value.effect, "Allow")
      actions   = try(statement.value.actions, [])
      resources = try(statement.value.resources, [])
      dynamic "condition" {
        for_each = try(statement.value.conditions, [])
        content {
          test     = try(condition.value.test, null)
          variable = try(condition.value.variable, null)
          values   = try(condition.value.values, [])
        }
      }
    }
  }
}

resource "aws_iam_role" "this" {
  name               = format("%s-role", local.sfn_name)
  assume_role_policy = data.aws_iam_policy_document.assume_role_policy.json
  tags               = local.all_tags
}

resource "aws_iam_role_policy" "this" {
  count  = length(try(var.settings.iam.policy_statements, [])) > 0 ? 1 : 0
  name   = "StepFunctionInlinePolicy"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.sfn_policy[0].json
}

resource "aws_iam_role_policy" "lambda_invoke" {
  count  = length(try(var.settings.lambdas, [])) > 0 ? 1 : 0
  name   = "StepFunctionLambdaInvokePolicy"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.lambda_invoke_policy[0].json
}

data "aws_iam_policy_document" "sfn_cloudwatch_policy" {
  count = try(var.settings.logging.enabled, false) ? 1 : 0

  # Log delivery control-plane actions require * resource per AWS documentation
  statement {
    sid    = "CloudWatchLogDelivery"
    effect = "Allow"
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }

  # Log write actions scoped to the module-managed log group
  statement {
    sid    = "CloudWatchLogWrite"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:PutLogEvents",
    ]
    resources = [
      aws_cloudwatch_log_group.this[0].arn,
      "${aws_cloudwatch_log_group.this[0].arn}:*",
    ]
  }
}

resource "aws_iam_role_policy" "cloudwatch" {
  count  = try(var.settings.logging.enabled, false) ? 1 : 0
  name   = "StepFunctionCloudWatchPolicy"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.sfn_cloudwatch_policy[0].json
}

locals {
  sfn_invoker_role_enabled        = try(var.settings.iam.invoker_role.enabled, false)
  sfn_invoker_role_name           = coalesce(try(var.settings.iam.invoker_role.name, null), format("%s-invoker-role", local.sfn_name))
  sfn_invoker_role_policy_name    = coalesce(try(var.settings.iam.invoker_role.policy_name, null), "StepFunctionStartExecutionPolicy")
  sfn_invoker_role_services       = try(length(var.settings.iam.invoker_role.services), 0) > 0 ? var.settings.iam.invoker_role.services : ["scheduler.amazonaws.com"]
  sfn_invoker_role_actions        = try(length(var.settings.iam.invoker_role.actions), 0) > 0 ? var.settings.iam.invoker_role.actions : ["states:StartExecution"]
  sfn_invoker_role_source_account = coalesce(try(var.settings.iam.invoker_role.source_account, null), data.aws_caller_identity.current.account_id)
  sfn_invoker_role_source_arns    = try(length(var.settings.iam.invoker_role.source_arns), 0) > 0 ? var.settings.iam.invoker_role.source_arns : []
}

data "aws_iam_policy_document" "sfn_invoker_assume_role_policy" {
  count = local.sfn_invoker_role_enabled ? 1 : 0

  statement {
    actions = [
      "sts:AssumeRole"
    ]
    principals {
      type        = "Service"
      identifiers = local.sfn_invoker_role_services
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values = [
        local.sfn_invoker_role_source_account
      ]
    }
    dynamic "condition" {
      for_each = length(local.sfn_invoker_role_source_arns) > 0 ? [1] : []
      content {
        test     = "ArnLike"
        variable = "aws:SourceArn"
        values   = local.sfn_invoker_role_source_arns
      }
    }
  }
}

data "aws_iam_policy_document" "sfn_invoker_policy" {
  count = local.sfn_invoker_role_enabled ? 1 : 0

  statement {
    sid     = "StepFunctionStartExecution"
    effect  = "Allow"
    actions = local.sfn_invoker_role_actions
    resources = [
      aws_sfn_state_machine.this.arn
    ]
  }
}

resource "aws_iam_role" "sfn_invoker" {
  count              = local.sfn_invoker_role_enabled ? 1 : 0
  name               = local.sfn_invoker_role_name
  assume_role_policy = data.aws_iam_policy_document.sfn_invoker_assume_role_policy[0].json
  tags               = local.all_tags
}

resource "aws_iam_role_policy" "sfn_invoker" {
  count  = local.sfn_invoker_role_enabled ? 1 : 0
  name   = local.sfn_invoker_role_policy_name
  role   = aws_iam_role.sfn_invoker[0].id
  policy = data.aws_iam_policy_document.sfn_invoker_policy[0].json
}
