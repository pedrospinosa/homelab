        # The namespace's store user's policy, as kubeflow/pipelines 2.18.0's
        # profile controller sets it (sync.py, put_user_policy), which adds
        # s3:DeleteObject to the policy upstream ships here: without it nobody deletes even their
        # own objects. Put on every sync, not only when the user is made, so a
        # namespace made before also gets it (components/kfp-multi-user/render.sh
        # inserts this).
        def ensure_user_policy(self, namespace):
            # Per-user policy grants object access only. ListBucket scoping is
            # handled by the bucket policy (ensure_bucket_list_policy) because
            # the embedded user-policy engine is Allow-only and cannot Deny.
            iam.put_user_policy(
                UserName=namespace,
                PolicyName=f"KubeflowProject{namespace}",
                PolicyDocument=json.dumps({
                    "Version":
                        "2012-10-17",
                    "Statement": [{
                        "Effect":
                            "Allow",
                        "Action": [
                            "s3:Put*", "s3:Get*", "s3:List*",
                            "s3:DeleteObject"
                        ],
                        "Resource": [
                            f"arn:aws:s3:::{S3_BUCKET_NAME}/artifacts/*",
                            f"arn:aws:s3:::{S3_BUCKET_NAME}/private-artifacts/{namespace}/*",
                            f"arn:aws:s3:::{S3_BUCKET_NAME}/private/{namespace}/*",
                            f"arn:aws:s3:::{S3_BUCKET_NAME}/shared/*",
                        ]
                    }]
                }))

