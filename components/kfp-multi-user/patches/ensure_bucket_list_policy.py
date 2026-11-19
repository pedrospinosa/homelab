        # The bucket policy this platform relies on, as KUBEFLOW_DIST_KFP_VERSION
        # ships it (sync.py). Not inserted: render.sh asserts upstream's method
        # is exactly this, so a release that widens the policy stops the render.
        def ensure_bucket_list_policy(self, bucket_name):
            """Bucket-wide ListBucket isolation, keyed on ${aws:username}.

            Top-level folder browsing is allowed for everyone; listing
            deeper inside another namespace's private prefix is denied.
            HeadBucket (KServe storage-initializer) is allowed. Set as a
            bucket policy because the embedded user-policy engine is
            Allow-only and cannot express Deny; SeaweedFS evaluates the
            bucket policy before it.
            """
            bucket_arn = f"arn:aws:s3:::{bucket_name}"
            desired = {
                "Version":
                    "2012-10-17",
                "Statement": [
                    {
                        "Sid": "AllowOwnDeepList",
                        "Effect": "Allow",
                        "Principal": "*",
                        "Action": "s3:ListBucket",
                        "Resource": bucket_arn,
                        "Condition": {
                            "StringLike": {
                                "s3:prefix": [
                                    "private-artifacts/${aws:username}/*",
                                    "private/${aws:username}/*",
                                    "artifacts/*",
                                    "shared/*",
                                ]
                            }
                        },
                    },
                    {
                        "Sid": "AllowHeadBucket",
                        "Effect": "Allow",
                        "Principal": "*",
                        "Action": "s3:ListBucket",
                        "Resource": bucket_arn,
                        "Condition": {
                            "StringEquals": {
                                "s3:RequestMethod": "HEAD"
                            }
                        },
                    },
                    {
                        "Sid": "AllowTopLevelDelimitedBrowse",
                        "Effect": "Allow",
                        "Principal": "*",
                        "Action": "s3:ListBucket",
                        "Resource": bucket_arn,
                        "Condition": {
                            "Null": {
                                "s3:prefix": "true"
                            },
                            "StringEquals": {
                                "s3:delimiter": "/"
                            },
                        },
                    },
                    {
                        "Sid": "DenyOtherDeepList",
                        "Effect": "Deny",
                        "Principal": "*",
                        "Action": "s3:ListBucket",
                        "Resource": bucket_arn,
                        "Condition": {
                            "StringLike": {
                                "s3:prefix": [
                                    "private-artifacts/*", "private/*"
                                ]
                            },
                            "StringNotLike": {
                                "s3:prefix": [
                                    "private-artifacts/${aws:username}/*",
                                    "private/${aws:username}/*",
                                ]
                            },
                        },
                    },
                ],
            }
            desired_json = json.dumps(desired, sort_keys=True)

            try:
                current = s3.get_bucket_policy(Bucket=bucket_name).get(
                    "Policy", "")
                if current and json.dumps(
                        json.loads(current), sort_keys=True) == desired_json:
                    return
            except Exception:
                pass

            try:
                s3.put_bucket_policy(
                    Bucket=bucket_name, Policy=json.dumps(desired))
                print(
                    f"Set ListBucket isolation bucket policy on {bucket_name}")
            except Exception as exception:
                if hasattr(exception,
                           'response') and 'Error' in exception.response:
                    print(
                        f"ERROR: Failed to set bucket policy: {exception.response['Error']['Code']} - {exception}"
                    )
                else:
                    print(f"ERROR: Failed to set bucket policy: {exception}")

