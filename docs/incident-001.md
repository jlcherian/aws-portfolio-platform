# Incident 001: Server errors on the app (planned test)

**Date:** 10 December 2026
**Severity:** Low (dev environment, planned game day)
**Status:** Resolved

## Summary

As a planned test of the monitoring set up in Phase 5, the app's `/crash` endpoint was called repeatedly so that it returned HTTP 500 errors. The `portfolio-dev-alb-5xx` CloudWatch alarm detected the errors and emailed the on-call address through the `portfolio-alerts` SNS topic. Once the requests stopped, it returned to OK without anyone stepping in.

In the same session, port 22 was opened to `0.0.0.0/0` on a test security group. The auto-remediation Lambda removed the rule within a minute and emailed who made the change.

## Timeline (UTC)

| Time | Event |
| --- | --- |
| 18:16 | SSH (port 22) opened to `0.0.0.0/0` on test group `sg-072ba39d37fccce7c` |
| 18:16 | CloudTrail recorded `AuthorizeSecurityGroupIngress`. EventBridge triggered the `close-open-ssh` Lambda, which revoked the rule and emailed "Auto-fix: SSH closed" naming the IAM principal |
| 18:38 | Dev rebuilt by the Terraform Apply pipeline. All three alarms moved from `INSUFFICIENT_DATA` to `OK` and sent OK emails, proving the alert path end to end |
| 18:53 | `/crash` called 11 times, returning HTTP 500 each time |
| 19:00 | `portfolio-dev-alb-5xx` moved `OK -> ALARM` (11 errors in a 5-minute window, threshold 5) and emailed the alert |
| ~19:05 | Requests stopped. The alarm returned to `OK` and sent a recovery email |

## How it was detected

- **5xx errors:** CloudWatch alarm on `AWS/ApplicationELB HTTPCode_Target_5XX_Count`, summed over 5 minutes, threshold 5 or more, with `ok_actions` so recovery is reported too.
- **SSH opened to the world:** CloudTrail management events, then an EventBridge rule on `AuthorizeSecurityGroupIngress`, then a Lambda.

## How the cause would be found

1. Open the `portfolio-dev` CloudWatch dashboard and see when the 5xx graph spiked.
2. In CloudWatch Logs Insights on `/ecs/portfolio-dev-app`, search for errors around that time:

   ```
   fields @timestamp, @message
   | filter @message like /crash|500|ERROR/
   | sort @timestamp desc
   | limit 50
   ```

3. Match the failing path (`/crash`) to the deploy that introduced it (App deploy for the commit that added the route).

## Time to detect

- SSH auto-fix: under 1 minute from change to rule removed and email sent.
- 5xx alarm: about 7 minutes from the errors to the email. One 5-minute period has to finish, and then CloudWatch evaluates it.

## What went well

- Alerts reached email with no manual steps, and the OK emails confirmed recovery.
- The auto-fix Lambda has only `ec2:RevokeSecurityGroupIngress` and `sns:Publish`, so it can only close rules, never open them.
- Everything is in Terraform, so the monitoring is rebuilt along with the app.

## What I'd improve

- **Faster 5xx detection:** use a 1-minute period with "2 out of 3" datapoints to alarm, cutting detection to about 2 to 3 minutes without paging on a single blip.
- **IPv6:** the Lambda only checks `0.0.0.0/0`. It should also catch `::/0`.
- **All regions:** the EventBridge rule only runs in `us-east-1`. A rule in each region, or an org-wide rule, would close that gap.
- **Remove `/crash`** before any real production use, or hide it behind a feature flag.
- **Chat alerts:** add a Slack or Teams subscription next to email so alerts are seen faster.
