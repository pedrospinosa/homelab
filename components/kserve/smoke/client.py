"""The smoke's client, run by verify.sh --smoke in a pod in the namespace
steps run in, with the model reader's key (the Secret kserve-models-s3) in
its environment.

    client.py predict URL BODY WANT   POST BODY to URL; the first number of
                                      the answer must be WANT. Prints
                                      HL-SMOKE PREDICTED.
    client.py reader BUCKET INSIDE_KEY OUTSIDE_KEY
                                      with the reader's key: INSIDE_KEY reads
                                      (the control), and every write, every
                                      delete, and reading OUTSIDE_KEY, which
                                      is outside its prefix, are each refused
                                      with AccessDenied. Prints HL-SMOKE
                                      READER.

Both in one call: client.py predict ... + reader ...
"""

import json
import os
import sys
import urllib.request


class SmokeFailed(Exception):
    pass


def check(ok, message):
    # Not assert: python -O would strip it and print a pass with nothing checked.
    if not ok:
        raise SmokeFailed(message)


def first_number(answer):
    """The one prediction, in either protocol: v1's predictions, v2's outputs."""
    if "predictions" in answer:
        value = answer["predictions"][0]
    else:
        value = answer["outputs"][0]["data"][0]
    while isinstance(value, list):
        value = value[0]
    return float(value)


def predict(url, body, want):
    request = urllib.request.Request(url, data=body.encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response:
        answer = json.load(response)
    got = first_number(answer)
    check(abs(got - float(want)) < 1e-4, f"{url} answered {answer}, wanted {want}")
    print(f"HL-SMOKE PREDICTED {got:.4f} by {url}", flush=True)


def reader(bucket, inside, outside):
    import boto3
    from botocore.config import Config
    from botocore.exceptions import ClientError

    s3 = boto3.client(
        "s3",
        endpoint_url=os.environ["S3_ENDPOINT"],
        region_name="us-east-1",
        config=Config(s3={"addressing_style": "path"}, retries={"max_attempts": 1}),
    )

    def refused(what, call):
        try:
            call()
        except ClientError as error:
            code = error.response["Error"]["Code"]
            check(code == "AccessDenied", f"{what}: failed with {code}, not AccessDenied")
            return
        raise SmokeFailed(f"{what}: allowed")

    # The control: without it every refusal below could be a store that is down.
    size = len(s3.get_object(Bucket=bucket, Key=inside)["Body"].read())
    check(size > 0, f"s3://{bucket}/{inside} is empty")
    prefix = inside.rsplit("/", 1)[0] + "/"
    listed = [o["Key"] for o in s3.list_objects_v2(Bucket=bucket, Prefix=prefix).get("Contents", [])]
    check(inside in listed, f"listing {prefix} gave {listed}")
    refused("write under its prefix", lambda: s3.put_object(Bucket=bucket, Key=prefix + "written-by-the-reader", Body=b"x"))
    refused("overwrite the model", lambda: s3.put_object(Bucket=bucket, Key=inside, Body=b"x"))
    refused("delete the model", lambda: s3.delete_object(Bucket=bucket, Key=inside))
    refused("read outside its prefix", lambda: s3.get_object(Bucket=bucket, Key=outside))
    refused("write outside its prefix", lambda: s3.put_object(Bucket=bucket, Key=outside, Body=b"x"))
    refused("delete outside its prefix", lambda: s3.delete_object(Bucket=bucket, Key=outside))
    refused("start a multipart upload", lambda: s3.create_multipart_upload(Bucket=bucket, Key=prefix + "upload"))
    check(len(s3.get_object(Bucket=bucket, Key=inside)["Body"].read()) == size, "the model changed")
    print(f"HL-SMOKE READER reads s3://{bucket}/{prefix} and is refused 7 other things", flush=True)


if __name__ == "__main__":
    args = sys.argv[1:]
    while args:
        cut = args.index("+") if "+" in args else len(args)
        verb, rest, args = args[0], args[1:cut], args[cut + 1 :]
        {"predict": predict, "reader": reader}[verb](*rest)
