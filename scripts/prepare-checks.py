import json
import sys
from pathlib import Path
from urllib.request import urlopen

import yaml

folder = Path(sys.argv[1])
version = sys.argv[2]

# В стандартном наборе kubeconform нет схемы самого CustomResourceDefinition.
url = (f"https://raw.githubusercontent.com/kubernetes/kubernetes/v{version}/"
       "api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json")
with urlopen(url, timeout=60) as response:
    schemas = json.load(response)["components"]["schemas"]
for schema in schemas.values():
    if "properties" in schema:
        schema.setdefault("additionalProperties", False)
root = next(value for name, value in schemas.items() if name.endswith(".CustomResourceDefinition"))
with (folder / "schemas/customresourcedefinition.json").open("w") as stream:
    json.dump(dict(root, components={"schemas": schemas}), stream)

groups = []
for path in sorted(Path("monitoring/rules").glob("*.yaml")):
    for resource in yaml.safe_load_all(path.read_text()):
        if resource:
            assert resource["kind"] == "PrometheusRule", path
            groups.extend(resource["spec"]["groups"])
assert groups, "No rule groups found"
with (folder / "rules.yaml").open("w") as stream:
    yaml.safe_dump({"groups": groups}, stream, allow_unicode=True)
