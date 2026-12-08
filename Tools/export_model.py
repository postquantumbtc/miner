"""Regenerate the bundled PoNW graph on a supported Apple silicon Mac."""
import importlib.util
import sys
from pathlib import Path

source, destination = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("qbit_reference", source)
reference = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reference)
reference.NeuralEngine().model.save(str(destination))
