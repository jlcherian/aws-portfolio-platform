data "archive_file" "close_open_ssh" {
  type        = "zip"
  source_file = "${path.module}/lambda/close_open_ssh.py"
  output_path = "${path.module}/.terraform/close_open_ssh.zip"
}

resource "aws_iam_role" "close_open_ssh" {
  name = "close-open-ssh-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "close_open_ssh_logs" {
  role       = aws_iam_role.close_open_ssh.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "close_open_ssh" {
  name = "revoke-ssh-and-alert"
  role = aws_iam_role.close_open_ssh.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ec2:RevokeSecurityGroupIngress"
        Resource = "arn:aws:ec2:*:${data.aws_caller_identity.current.account_id}:security-group/*"
      },
      {
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.alerts.arn
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "close_open_ssh" {
  name              = "/aws/lambda/close-open-ssh"
  retention_in_days = 14
}

resource "aws_lambda_function" "close_open_ssh" {
  function_name    = "close-open-ssh"
  role             = aws_iam_role.close_open_ssh.arn
  runtime          = "python3.12"
  handler          = "close_open_ssh.handler"
  filename         = data.archive_file.close_open_ssh.output_path
  source_code_hash = data.archive_file.close_open_ssh.output_base64sha256
  timeout          = 30

  environment {
    variables = {
      TOPIC_ARN = aws_sns_topic.alerts.arn
    }
  }

  depends_on = [aws_cloudwatch_log_group.close_open_ssh]
}

resource "aws_cloudwatch_event_rule" "ssh_opened" {
  name        = "ssh-opened-to-world"
  description = "Catches any new inbound security group rule"

  event_pattern = jsonencode({
    source        = ["aws.ec2"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["ec2.amazonaws.com"]
      eventName   = ["AuthorizeSecurityGroupIngress"]
    }
  })
}

resource "aws_cloudwatch_event_target" "ssh_opened" {
  rule = aws_cloudwatch_event_rule.ssh_opened.name
  arn  = aws_lambda_function.close_open_ssh.arn
}

resource "aws_lambda_permission" "allow_eventbridge" {
  statement_id  = "AllowEventBridgeInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.close_open_ssh.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.ssh_opened.arn
}