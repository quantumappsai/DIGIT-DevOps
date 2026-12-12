# QuantumApps dev trial: SES SMTP sender for DIGIT mail (account sign-up codes, notifications).
# SES in us-west-2 is out of the sandbox and dev.notify.quantumapps.in is verified in this account.
# The access key is made outside Terraform (aws iam create-access-key) and goes straight into the
# egov-notification-mail Secret as SMTP user + SES SMTP password, so its secret never sits in state.
locals {
  ses_smtp_from = "digit@dev.notify.quantumapps.in"
}

resource "aws_iam_user" "ses_smtp" {
  name = "${var.cluster_name}-ses-smtp"
  tags = {
    Environment = "dev"
    AppName     = "digit"
  }
}

resource "aws_iam_user_policy" "ses_smtp_send" {
  name = "digit-dev-ses-send"
  user = aws_iam_user.ses_smtp.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DigitDevSendOnlyAsDigit"
      Effect    = "Allow"
      Action    = "ses:SendRawEmail"
      Resource  = "arn:aws:ses:us-west-2:${data.aws_caller_identity.current.account_id}:identity/dev.notify.quantumapps.in"
      Condition = { StringEquals = { "ses:FromAddress" = local.ses_smtp_from } }
    }]
  })
}
