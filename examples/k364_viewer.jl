# ── K.364 Interactive Viewer Example ──────────────────────────────────
#
# Usage:
#   julia --project=path/to/MusicNotationViewer examples/k364_viewer.jl

using MusicNotationViewer
using MusicNotation

# Load the K.364 score (you need MusicNotation's examples/k364_score.jl)
include(joinpath(dirname(pathof(MusicNotation)), "..", "examples", "k364_score.jl"))
score = build_k364_score()

open_viewer(score; annotation_path="k364_annotations.json")
