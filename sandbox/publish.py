"""Verify immutable objects before conditionally replacing sandbox/catalog.json."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from build import digest


class S3:
    def __init__(self, bucket):
        import boto3
        self.client = boto3.client("s3")
        self.bucket = bucket

    def read(self, key, stream):
        from botocore.exceptions import ClientError
        try:
            response = self.client.get_object(Bucket=self.bucket, Key=key)
        except ClientError as error:
            if error.response["Error"]["Code"] in ("NoSuchKey", "404"):
                return None
            raise
        with response["Body"] as body:
            for chunk in body.iter_chunks(chunk_size=1024**2):
                stream.write(chunk)
        return response["ETag"]

    def put(self, key, path, version):
        condition = {"IfMatch": version} if version else {"IfNoneMatch": "*"}
        with path.open("rb") as body:
            self.client.put_object(Bucket=self.bucket, Key=key, Body=body, **condition)


class GCS:
    def __init__(self, bucket):
        from google.cloud import storage
        self.bucket = storage.Client().bucket(bucket)

    def read(self, key, stream):
        blob = self.bucket.get_blob(key)
        if blob is None:
            return None
        blob.download_to_file(stream, if_generation_match=blob.generation)
        return blob.generation

    def put(self, key, path, version):
        self.bucket.blob(key).upload_from_filename(str(path), if_generation_match=version or 0)


def verified(store, key, path):
    with tempfile.TemporaryDirectory() as tmp:
        local = Path(tmp) / "download"
        with local.open("wb") as stream:
            exists = store.read(key, stream)
        if exists is None:
            store.put(key, path, None)
            with local.open("wb") as stream:
                exists = store.read(key, stream)
        if exists is None or digest(local) != digest(path):
            raise ValueError(f"immutable object mismatch: {key}")


def promote(store, out):
    catalog = out / "catalog.json"
    data = json.loads(catalog.read_bytes())
    # Snapshot content and its precondition together. Concurrent promotion can
    # fail this run, but cannot overwrite the revision that won the race.
    with tempfile.TemporaryFile() as current:
        version = store.read("sandbox/catalog.json", current)
        if version is not None:
            current.seek(0)
            active = json.load(current)["revision"]
            if active == data["revision"]:
                return
            subprocess.run(["git", "merge-base", "--is-ancestor", active, data["revision"]], check=True)
    for sha in sorted({d["root_sha256"] for d in data["environments"].values()}):
        verified(store, "sandbox/objects/" + sha, out / sha)
    key = "sandbox/revisions/" + data["revision"] + "/" + digest(catalog) + ".json"
    verified(store, key, catalog)
    store.put("sandbox/catalog.json", catalog, version)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("backend", choices=["s3", "gcs"])
    parser.add_argument("bucket")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    promote((S3 if args.backend == "s3" else GCS)(args.bucket), args.output)
