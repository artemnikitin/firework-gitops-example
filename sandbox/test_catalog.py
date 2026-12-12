import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from build import definition, size
from publish import promote


class MemoryStore:
    def __init__(self):
        self.objects = {}

    def read(self, key, stream):
        if key in self.objects:
            stream.write(self.objects[key])
            return self.objects[key]

    def put(self, key, path, version):
        if self.objects.get(key) != version:
            raise RuntimeError("concurrent write")
        self.objects[key] = path.read_bytes()


class CatalogTest(unittest.TestCase):
    def test_quantity(self):
        for text in ["2Gi", "2048Mi", "2147483648", "2147483648e0"]:
            self.assertEqual(size(text), 2**31)
        self.assertEqual(size(".1m"), 1)
        for value in [False, 0, "4GB", "-2", "1e90"]:
            with self.assertRaises(ValueError):
                size(value)

    def test_invalid_recipe(self):
        recipe = Path("environments/dev.yaml").read_text()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "dev.yaml"
            for old, new in [("cpu: 1", "cpu: true"), ("cpu: 1", "cpu: 1.1"),
                             ("persist: true", 'persist: "true"'), ("256Mi", "oops"),
                             ("persist: true", "persist: false\nnetwork: {enabled: 1}")]:
                path.write_text(recipe.replace(old, new))
                with self.assertRaises(ValueError):
                    definition(path)

    def test_removed_id_cannot_be_restored_by_older_build(self):
        from subprocess import CalledProcessError
        store = MemoryStore()
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            catalog = out / "catalog.json"
            catalog.write_text(json.dumps(dict(revision="new", environments={})))
            promote(store, out)
            catalog.write_text(json.dumps(dict(revision="old", environments={"dev": {}})))
            with patch("publish.subprocess.run", side_effect=CalledProcessError(1, ["git"])):
                with self.assertRaises(CalledProcessError):
                    promote(store, out)
            self.assertEqual(json.loads(store.objects["sandbox/catalog.json"])["environments"], {})
