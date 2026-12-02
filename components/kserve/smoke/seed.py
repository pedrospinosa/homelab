"""The smoke's model, made and put in the store. Run by verify.sh --smoke in
a pod of the scikit-learn runtime's own image, so the model is pickled by
the scikit-learn that will load it, with the store's administrator key:
the smoke stands in for MLflow, the only writer, and writes where MLflow
keeps artifacts.

    seed.py BUCKET INSIDE_KEY OUTSIDE_KEY

A linear model of y = 2x + 1, as model.joblib at INSIDE_KEY (under the
prefix the model reader may read), and one small object at OUTSIDE_KEY
(outside it), which the reader must be refused. Prints HL-SMOKE SEEDED.
"""

import os
import sys
import tempfile

import boto3
import joblib
from botocore.config import Config
from sklearn.linear_model import LinearRegression

bucket, inside, outside = sys.argv[1:4]
model = LinearRegression().fit([[0.0], [1.0], [2.0]], [1.0, 3.0, 5.0])
path = os.path.join(tempfile.mkdtemp(), "model.joblib")
joblib.dump(model, path)
s3 = boto3.client(
    "s3",
    endpoint_url=os.environ["S3_ENDPOINT"],
    region_name="us-east-1",
    config=Config(s3={"addressing_style": "path"}),
)
s3.upload_file(path, bucket, inside)
s3.put_object(Bucket=bucket, Key=outside, Body=b"outside the model reader's prefix\n")
print(f"HL-SMOKE SEEDED s3://{bucket}/{inside}", flush=True)
