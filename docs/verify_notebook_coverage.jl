#!/usr/bin/env julia
# Pure-Julia replacement for verify_notebook_coverage.py.
# Fails a docs build/deployment if featured-notebook interactivity regresses.
# Uses only Julia stdlibs (no external packages needed) so CI can run it fast.

const INDEX_PATH = length(ARGS) >= 1 ? ARGS[1] : joinpath(@__DIR__, "notebooks-static", "index.json")

function _parse_index_entries(text::AbstractString)
    # Minimal stdlib-only parser for our structured index.json objects so this
    # gate works even before Pkg.instantiate(). Falls back cleanly if JSON is
    # available, or parses slug / cells_interactive / cells_fallback / cells_total.
    entries = NamedTuple{(:slug, :ci, :cf, :ct),Tuple{String,Int,Int,Int}}[]
    for m in eachmatch(r"\{[^{}]*\"slug\"[^{}]*\}"s, text)
        blk = m.match
        ms = match(r"\"slug\"\s*:\s*\"([^\"]+)\"", blk)
        ms === nothing && continue
        slug = String(ms.captures[1])
        getint(k) = begin
            mm = match(Regex("\"" * k * "\"\\s*:\\s*(\\d+)"), blk)
            mm === nothing ? 0 : parse(Int, mm.captures[1])
        end
        push!(entries, (
            slug = slug,
            ci = getint("cells_interactive"),
            cf = getint("cells_fallback"),
            ct = getint("cells_total"),
        ))
    end
    return entries
end

isfile(INDEX_PATH) || error("featured-notebook index not found: $(INDEX_PATH)")
entries = _parse_index_entries(read(INDEX_PATH, String))
isempty(entries) && error("featured-notebook index is empty: $(INDEX_PATH)")

interactive = sum(e.ci for e in entries)
fallback = sum(e.cf for e in entries)
total = sum(e.ct for e in entries)

# The diagnostic showcase deliberately contains one unsupported cell.
# Every other bound cell in the featured corpus is a release gate.
const INTENTIONAL_FALLBACKS = Dict("wasm_diagnostics" => 1)

unexpected = Dict{String,Int}()
for e in entries
    expected_fb = get(INTENTIONAL_FALLBACKS, e.slug, 0)
    if e.cf != expected_fb
        unexpected[e.slug] = e.cf
    end
end

min_total = parse(Int, get(ENV, "SNAPSHOT_MIN_INTERACTIVE_CELLS", "106"))
if total < min_total || fallback != sum(values(INTENTIONAL_FALLBACKS)) ||
   interactive != total - fallback || !isempty(unexpected)
    error(
        "featured-notebook coverage regression: $(interactive)/$(total) interactive, " *
        "$(fallback) fallback, unexpected=$(unexpected); expected at least $(min_total - 1)/$(min_total) " *
        "with only wasm_diagnostics carrying one intentional fallback",
    )
end

println(
    "featured-notebook coverage certified: $(interactive)/$(total) interactive across " *
    "$(length(entries)) notebooks; only wasm_diagnostics has the intentional fallback",
)
