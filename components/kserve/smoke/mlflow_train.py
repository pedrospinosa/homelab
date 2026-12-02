"""The heavy smoke's MLflow model: trained, logged and registered through
MLflow, as a step would. Run by smoke-heavy.sh in a pod of the MLflow image
in the namespace steps run in, with nothing set but the tracking URI.

    mlflow_train.py NAME SKLEARN_VERSION

KServe's MLflow runtime is MLServer, which carries an older MLflow and
scikit-learn SKLEARN_VERSION (versions.env). So the model is trained with
that scikit-learn, installed here first, and serialized with cloudpickle:
MLflow 3's default for scikit-learn is a format that MLflow cannot read
(components/kserve/README.md). y = 2x + 1; the experiment and the
registered model are both NAME. Prints HL-SMOKE SOURCE <artifact location>.
"""

import subprocess
import sys

name, sklearn_version = sys.argv[1:3]
subprocess.run(
    [sys.executable, "-m", "pip", "install", "-q", "--no-cache-dir", "--target", "/tmp/py", f"scikit-learn=={sklearn_version}"],
    check=True,
)
sys.path.insert(0, "/tmp/py")

import mlflow  # noqa: E402
import mlflow.sklearn  # noqa: E402
import sklearn  # noqa: E402
from sklearn.linear_model import LinearRegression  # noqa: E402

if sklearn.__version__ != sklearn_version:
    sys.exit(f"scikit-learn is {sklearn.__version__}, not {sklearn_version}")
mlflow.set_experiment(name)
model = LinearRegression().fit([[0.0], [1.0], [2.0]], [1.0, 3.0, 5.0])
with mlflow.start_run():
    info = mlflow.sklearn.log_model(model, name="model", serialization_format="cloudpickle", registered_model_name=name)
print("HL-SMOKE SOURCE " + mlflow.get_logged_model(info.model_id).artifact_location, flush=True)
