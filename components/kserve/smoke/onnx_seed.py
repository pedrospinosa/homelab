"""The heavy smoke's ONNX model, made and put in the store as a Triton model
repository. Run by smoke-heavy.sh in a pod of the scikit-learn runtime's
image (for its boto3), with the store's administrator key.

    onnx_seed.py BUCKET PREFIX NAME

Writes PREFIX/NAME/1/model.onnx: y = 2x + 1 on one float32, as two nodes
(Mul, Add) with fixed shapes [1, 1], so Triton needs no config.pbtxt. No
ONNX library is installed for it (C2: nothing unpinned at run time): the
file is a few protobuf fields, written out by hand below, with the field
numbers of onnx.proto. Prints HL-SMOKE SEEDED.
"""

import os
import struct
import sys

import boto3
from botocore.config import Config


def varint(n):
    out = b""
    while True:
        n, low = n >> 7, n & 0x7F
        out += bytes([low | (0x80 if n else 0)])
        if not n:
            return out


def number(field, value):
    return varint(field << 3) + varint(value)


def message(field, payload):
    return varint(field << 3 | 2) + varint(len(payload)) + payload


def text(field, value):
    return message(field, value.encode())


def tensor(name, values):
    # TensorProto: dims = 1, data_type = 2 (1 is FLOAT), name = 8, raw_data = 9
    return number(1, len(values)) + number(2, 1) + text(8, name) + message(9, struct.pack(f"<{len(values)}f", *values))


def value_info(name, dims):
    # ValueInfoProto: name = 1, type = 2. TypeProto: tensor_type = 1, whose
    # elem_type = 1 and shape = 2; a shape's dim = 1, a dim's dim_value = 1.
    shape = b"".join(message(1, number(1, d)) for d in dims)
    return text(1, name) + message(2, message(1, number(1, 1) + message(2, shape)))


def node(op, inputs, outputs):
    # NodeProto: input = 1, output = 2, op_type = 4
    return b"".join(text(1, i) for i in inputs) + b"".join(text(2, o) for o in outputs) + text(4, op)


def model():
    # GraphProto: node = 1, name = 2, initializer = 5, input = 11, output = 12
    graph = (
        message(1, node("Mul", ["x", "two"], ["doubled"]))
        + message(1, node("Add", ["doubled", "one"], ["y"]))
        + text(2, "hl-smoke-linear")
        + message(5, tensor("two", [2.0]))
        + message(5, tensor("one", [1.0]))
        + message(11, value_info("x", [1, 1]))
        + message(12, value_info("y", [1, 1]))
    )
    # ModelProto: ir_version = 1, producer_name = 2, graph = 7, opset_import = 8
    # (whose version = 2). IR 8 and opset 13: read by every ONNX Runtime
    # since 1.11, older than the one in the Triton this cluster runs.
    return number(1, 8) + text(2, "homelab") + message(7, graph) + message(8, number(2, 13))


if __name__ == "__main__":
    bucket, prefix, name = sys.argv[1:4]
    key = f"{prefix}/{name}/1/model.onnx"
    s3 = boto3.client(
        "s3",
        endpoint_url=os.environ["S3_ENDPOINT"],
        region_name="us-east-1",
        config=Config(s3={"addressing_style": "path"}),
    )
    s3.put_object(Bucket=bucket, Key=key, Body=model())
    print(f"HL-SMOKE SEEDED s3://{bucket}/{key}", flush=True)
