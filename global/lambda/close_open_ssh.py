import os

import boto3

ec2 = boto3.client("ec2")
sns = boto3.client("sns")
TOPIC_ARN = os.environ["TOPIC_ARN"]


def covers_ssh(perm):
    protocol = perm.get("ipProtocol")
    if protocol == "-1":
        return True
    if protocol not in ("tcp", "6"):
        return False
    return perm.get("fromPort", 0) <= 22 <= perm.get("toPort", 0)


def handler(event, context):
    detail = event["detail"]
    params = detail.get("requestParameters") or {}
    group_id = params.get("groupId")
    who = detail.get("userIdentity", {}).get("arn", "unknown")

    to_revoke = []
    for perm in params.get("ipPermissions", {}).get("items", []):
        if not covers_ssh(perm):
            continue
        for ip_range in perm.get("ipRanges", {}).get("items", []):
            if ip_range.get("cidrIp") == "0.0.0.0/0":
                rule = {"IpProtocol": perm["ipProtocol"], "IpRanges": [{"CidrIp": "0.0.0.0/0"}]}
                if perm["ipProtocol"] != "-1":
                    rule["FromPort"] = perm["fromPort"]
                    rule["ToPort"] = perm["toPort"]
                to_revoke.append(rule)

    if not to_revoke or not group_id:
        print("Nothing to fix")
        return {"revoked": 0}

    ec2.revoke_security_group_ingress(GroupId=group_id, IpPermissions=to_revoke)

    message = (
        f"SSH was opened to the whole internet on security group {group_id}.\n"
        f"Changed by: {who}\n"
        f"The rule has been removed automatically."
    )
    sns.publish(TopicArn=TOPIC_ARN, Subject="Auto-fix: SSH closed", Message=message)
    print(message)
    return {"revoked": len(to_revoke)}