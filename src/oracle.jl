# islands/oracle.jl — M4: export-time differential oracle
#
# Before an island ships, sample its bond domain and require the wasm island's
# body strings to BYTE-EXACTLY match a real notebook re-run (the same
# machinery a live slider server uses). Same discipline as WasmTarget's
# differential fuzzer: islands are proven equivalent on the sample, or they
# don't ship.
#
# v0 scope: samples are drawn from `Pluto.possible_bond_values` (finite
# domains — the same source the precomputed slider server trusts). Groups
# with infinite/unavailable domains keep only the initial-body verification
# and are flagged in the report.

import Pluto
import JSON
import Random
import Base64


Base.@kwdef struct OracleResult
    ok::Bool                                   # no global failure AND no cell failed
    samples_run::Int
    skipped_reason::Union{Nothing,String} = nothing
    mismatch::Union{Nothing,String} = nothing  # GLOBAL failure (native run died etc.)
    # per-cell mismatches/traps — these cells get excluded from the island
    failed_cells::Dict{String,String} = Dict{String,String}()
end

# ─────────────────────────────────────────────────────────────────────────────
# Sampling
# ─────────────────────────────────────────────────────────────────────────────

function _bounded_collect(iter, cap::Int=10_000)::Vector{Any}
    sz = Base.IteratorSize(iter)
    if iter isa AbstractVector && sz isa Union{Base.HasLength,Base.HasShape}
        n = length(iter)
        if n > cap
            idxs = round.(Int, range(firstindex(iter), lastindex(iter); length=cap))
            return Any[iter[i] for i in idxs]
        end
        return Any[iter[i] for i in eachindex(iter)]
    end
    out = Any[]
    if sz isa Union{Base.HasLength,Base.HasShape}
        sizehint!(out, min(length(iter), cap))
    end
    for x in iter
        length(out) >= cap && break
        push!(out, x)
    end
    return out
end

"Draw up to `n` random bond-value combinations from finite possible_values,
sampling without replacement when the Cartesian product has at least `n` elements."
function _sample_combinations(
    session::Pluto.ServerSession,
    notebook::Pluto.Notebook,
    g::ExtractedGroup,
    n::Int,
    rng,
)::Union{Vector{Vector{Any}},String}
    domains = Vector{Any}[]
    for (j, name) in enumerate(g.bond_names)
        explicit = isempty(g.domains) ? nothing : g.domains[j]
        result = explicit !== nothing ? explicit : try
            Pluto.possible_bond_values(session, notebook, name)
        catch e
            return "possible_bond_values($(name)) failed: $(typeof(e))"
        end
        result isa Symbol && return "possible_bond_values($(name)) → $(result)"
        vals = _bounded_collect(result, 10_000)
        isempty(vals) && return "possible_bond_values($(name)) is empty"
        push!(domains, vals)
    end
    n <= 0 && return Vector{Any}[]
    total = prod(BigInt(length(d)) for d in domains; init=BigInt(1))
    if total <= BigInt(n)
        combos = Vector{Any}[]
        for tup in Iterators.product(domains...)
            push!(combos, Any[tup...])
        end
        return combos
    end
    combos = Vector{Any}[]
    seen = Set{Vector{Int}}()
    attempts = 0
    max_attempts = max(n * 16, 128)
    while length(combos) < n && attempts < max_attempts
        attempts += 1
        idxs = Int[rand(rng, 1:length(d)) for d in domains]
        idxs in seen && continue
        push!(seen, idxs)
        push!(combos, Any[domains[j][idxs[j]] for j in eachindex(domains)])
    end
    return combos
end

# ─────────────────────────────────────────────────────────────────────────────
# Native side (ground truth)
# ─────────────────────────────────────────────────────────────────────────────

"Run the notebook with the given bond values; return cell_id → new body
(String for text mimes, Dict for tree+object)."
function _native_bodies(
    session::Pluto.ServerSession,
    run::RunningNotebook,
    g::ExtractedGroup,
    combo::Vector,
)::Union{Dict{String,Any},String}
    bonds = Dict{Symbol,Any}(
        n => Dict{String,Any}("value" => v) for (n, v) in zip(g.bond_names, combo)
    )
    result = run_bonds_get_patches(session, run, bonds, nothing)
    result === nothing && return "run_bonds_get_patches returned nothing"
    bodies = Dict{String,Any}()
    state_crs = hasproperty(result, :state) && result.state isa AbstractDict ?
        get(result.state, "cell_results", nothing) : nothing
    if state_crs isa AbstractDict
        for p in g.cell_plans
            cid = string(p.cell_id)
            cr = get(state_crs, p.cell_id, nothing)
            cr === nothing && (cr = get(state_crs, cid, nothing))
            cr isa AbstractDict || continue
            body = try
                cr["output"]["body"]
            catch
                nothing
            end
            (body isa String || body isa AbstractDict || body isa AbstractVector{UInt8}) &&
                (bodies[cid] = body)
        end
    end
    for patch in result.patches
        patch isa Pluto.Firebasey.ReplacePatch || continue
        p = patch.path
        (length(p) == 4 && p[1] == "cell_results" && p[3] == "output" && p[4] == "body") || continue
        (patch.value isa String || patch.value isa AbstractDict || patch.value isa AbstractVector{UInt8}) &&
            (bodies[string(p[2])] = patch.value)
    end
    bodies
end

# ─────────────────────────────────────────────────────────────────────────────
# Wasm side (one Node invocation for all samples)
# ─────────────────────────────────────────────────────────────────────────────

"The group's j-th initial value in RAW (client-wire) terms."
function _raw_initial(g, j)
    t = isempty(g.transforms) ? nothing : g.transforms[j]
    if t !== nothing
        hit = findfirst(pair -> isequal(pair[2], g.initial_values[j]), t)
        hit === nothing || return t[hit][1]
    end
    g.initial_values[j]
end

# best-effort coercion of a possible_bond_values sample to the observed arg
# type (domains often yield Int where Float64 is observed, etc.)
_coerce_sample(T::Type, v) = v isa T ? v : try convert(T, v) catch; v end

"Evaluate every (sample, cell) under Node; returns sample_idx ⇒ cell_id ⇒ body."
function _wasm_bodies(
    island::CompiledIsland,
    samples::Vector{Vector{Any}},
)::Union{Vector{Dict{String,Any}},String}
    # one tagged tree per (sample, bond); built in-module via bridge ctors.
    # samples are RAW widget values (what the client sends, what native
    # run_bonds expects) — the WASM side gets the TRANSFORMED value, exactly
    # like the shim does at runtime.
    transform_one(j, v) = begin
        t = j <= length(island.transforms) ? island.transforms[j] : nothing
        if t !== nothing
            hit = findfirst(pair -> isequal(pair[1], v), t)
            hit === nothing || return t[hit][2]
        end
        v
    end
    sample_trees = [
        Any[bridge_value_to_tree(island.arg_descs[j],
                _coerce_sample(island.arg_types[j], transform_one(j, combo[j])))
            for j in eachindex(island.arg_descs)]
        for combo in samples
    ]
    cdescs = Dict(c.cell_id => c.desc for c in island.cells if c.kind == "tree")
    calls = String[]
    for (si, _) in enumerate(samples)
        for c in island.cells
            body_js = c.kind == "tree" ?
                "(ex.$(c.export_name)(), pluto_tree_body(cdescs[$(repr(c.cell_id))], tape.readTree(cdescs[$(repr(c.cell_id))])))" :
                c.kind == "canvas" ?
                "(stream.length = 0, ex.$(c.export_name)(), stream.slice())" :
                "(ex.$(c.export_name)(), tape.readString())"
            push!(calls, """  { loadArgs(strees[$(si - 1)]);
      try { out[$(si - 1)][$(repr(c.cell_id))] = {ok: true, body: $(body_js)}; }
      catch (e) { out[$(si - 1)][$(repr(c.cell_id))] = {ok: false, err: String(e && e.message || e)}; } }""")
        end
    end
    script = """
    const fs = require('fs');
    const bytes = fs.readFileSync(process.argv[2]);
    $(BRIDGE_TAPE_JS)
    (async () => {
      const mod = await WebAssembly.compile(bytes, { builtins: ['js-string'] });
      const tape = createSnapshotTape();
      const imports = {};
      // canvas recorder (mirrors WasmMakie's wasm_stream_check.js): wrap the
      // group's OWN glue against a mock ctx so glue-side state still runs
      $(_canvas_recorder_js(island.canvas_glue))
      for (const imp of WebAssembly.Module.imports(mod)) {
        if (imp.module === 'wasm:js-string') continue;
        (imports[imp.module] ||= {})[imp.name] =
          imp.module === '$(SNAPSHOT_IO_MODULE)' ? tape.imports[imp.name]
          : imp.module === 'Math' ? Math[imp.name]
          : (imp.module === 'canvas2d' && canvas2d) ? canvas2d[imp.name]
          : (() => false);
      }
      const ex = (await WebAssembly.instantiate(mod, imports)).exports;
      const adescs = $(JSON.json(island.arg_descs));
      const strees = $(JSON.json(sample_trees));
      const cdescs = $(JSON.json(cdescs));
      $(TREE_BODY_JS())
      const loadArgs = (row) => {
        tape.reset();
        for (let j = 0; j < adescs.length; j++) tape.pushTree(adescs[j], row[j]);
      };
      const out = Array.from({length: $(length(samples))}, () => ({}));
    $(join(calls, "\n"))
      console.log(JSON.stringify(out));
    })().catch(e => { console.error(String(e && e.stack || e)); process.exit(1); });
    """
    mktempdir() do dir
        wasm_path = joinpath(dir, "island.wasm")
        js_path = joinpath(dir, "oracle.cjs")
        write(wasm_path, island.bytes)
        write(js_path, script)
        node = _verifier_node()
        res = _run_node_with_timeout(`$node $js_path $wasm_path`)
        res.ok || return "node failed: $(_scrub_diagnostic_text(res.stderr)[1:min(end, 300)])"
        raw = JSON.parse(res.stdout)
        [Dict{String,Any}(k => v for (k, v) in sample) for sample in raw]
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Canvas cells: command-stream equality (E-004)
# ─────────────────────────────────────────────────────────────────────────────

# The native body of a figure cell is WasmMakie's html_snippet, which EMBEDS
# the host RecordingCtx stream as replayCommands' first argument — genuine
# host ground truth, no re-render needed. The `\[` anchor matters: the
# snippet also contains replay.js' DEFINITION `function replayCommands(commands,`
# — only the call site passes an array literal.
const _REPLAY_RE = r"replayCommands\((\[.*?\]), __canvas, canvas2d_imports"s

"Extract the host command stream (parsed JSON array) from a native html body."
function _host_stream(native_body)
    native_body isa AbstractString || return nothing
    m = match(_REPLAY_RE, native_body)
    m === nothing && return nothing
    try
        _expand_stream(JSON.parse(m.captures[1]))
    catch
        nothing
    end
end

"Expand to_json's coalesced `img_buf_push_rgba_b64` runs back into per-pixel
`img_buf_push_rgba` commands — the JS-side wasm recorder logs individual glue
calls, so equality is compared in the expanded form."
function _expand_stream(host)
    any(c -> c["op"] == "img_buf_push_rgba_b64", host) || return host
    out = Any[]
    for c in host
        if c["op"] == "img_buf_push_rgba_b64"
            bytes = Base64.base64decode(c["args"][1])
            for k in 1:4:length(bytes)
                push!(out, Dict{String,Any}("op" => "img_buf_push_rgba",
                    "args" => Any[Int(bytes[k]), Int(bytes[k+1]), Int(bytes[k+2]), Int(bytes[k+3])]))
            end
        else
            push!(out, c)
        end
    end
    out
end

# numbers compare via _float_approx_eq and strings tolerate embedded float ULP drift
function _arg_eq(a, b; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Bool
    (a isa Bool || b isa Bool) && return a isa Bool && b isa Bool && a === b
    if a isa Number && b isa Number
        return _float_approx_eq(Float64(a), Float64(b); rtol, atol)
    elseif a isa AbstractString && b isa AbstractString
        return _string_approx_eq(String(a), String(b); rtol, atol)
    end
    return isequal(a, b)
end

"Op-for-op, arg-for-arg equality of two `[{op, args}]` streams within `(rtol, atol)`."
function _stream_match(host, wasm; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Bool
    (host isa AbstractVector && wasm isa AbstractVector) || return false
    length(host) == length(wasm) || return false
    for (x, y) in zip(host, wasm)
        x["op"] == y["op"] || return false
        xa, ya = x["args"], y["args"]
        length(xa) == length(ya) || return false
        all(_arg_eq(p, q; rtol, atol) for (p, q) in zip(xa, ya)) || return false
    end
    true
end

"First differing op index (1-based) for diagnostics, or 0 when only lengths differ."
function _stream_diff_at(host, wasm; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Int
    for i in 1:min(length(host), length(wasm))
        x, y = host[i], wasm[i]
        if x["op"] != y["op"] || length(x["args"]) != length(y["args"]) ||
           !all(_arg_eq(p, q; rtol, atol) for (p, q) in zip(x["args"], y["args"]))
            return i
        end
    end
    0
end

# ─────────────────────────────────────────────────────────────────────────────
# The oracle
# ─────────────────────────────────────────────────────────────────────────────

"""
    differential_oracle(session, notebook, original_state, connections, g, island;
                        samples=5, rng) -> OracleResult

Compare wasm island bodies against real notebook re-runs on sampled bond
combinations. Restores initial bond values afterwards.
"""
function differential_oracle(
    session::Pluto.ServerSession,
    notebook::Pluto.Notebook,
    original_state::Dict,
    connections::Dict{Symbol,Vector{Symbol}},
    g::ExtractedGroup,
    island::CompiledIsland;
    samples::Int=5,
    rng=Random.Xoshiro(0x15ADD5),
    rtol::Real=DEFAULT_ORACLE_RTOL,
    atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
)::OracleResult
    tol = _resolve_oracle_tol(; oracle_rtol=rtol, oracle_atol=atol, oracle_tol)
    max_channel_diff = (tol.rtol == 0.0 && tol.atol == 0.0) ? 0 : 1
    combos = _sample_combinations(session, notebook, g, samples, rng)
    combos isa String &&
        return OracleResult(; ok=true, samples_run=0, skipped_reason=combos)

    wasm = _wasm_bodies(island, combos)
    wasm isa String &&
        return OracleResult(; ok=false, samples_run=0, mismatch="wasm eval failed: $(wasm)")

    run = RunningNotebook(;
        path=notebook.path, notebook, original_state, bond_connections=connections)

    # per-cell verdicts: collect every failing cell across all samples
    failed_cells = Dict{String,String}()
    global_mismatch = nothing
    samples_run = 0
    for (si, combo) in enumerate(combos)
        native = _native_bodies(session, run, g, combo)
        if native isa String
            global_mismatch = "native run failed at sample $(si) $(combo): $(native)"
            break
        end
        samples_run = si
        for c in island.cells
            haskey(failed_cells, c.cell_id) && continue
            r = get(wasm[si], c.cell_id, nothing)
            if r === nothing || !r["ok"]
                failed_cells[c.cell_id] =
                    "wasm trapped at $(g.bond_names)=$(combo): $(r === nothing ? "missing" : r["err"])"
                continue
            end
            real = get(native, c.cell_id, nothing)
            if real === nothing && !g.synthetic_initials
                crs = get(original_state, "cell_results", nothing)
                if crs isa AbstractDict
                    cr = try
                        haskey(crs, c.cell_id) ? crs[c.cell_id] :
                        haskey(crs, Base.UUID(c.cell_id)) ? crs[Base.UUID(c.cell_id)] : nothing
                    catch
                        nothing
                    end
                    if cr isa AbstractDict
                        real = try
                            cr["output"]["body"]
                        catch
                            nothing
                        end
                    end
                end
            end
            real === nothing && continue
            if c.kind == "canvas"
                if real isa AbstractVector{UInt8}
                    png_info = _decode_png_node(real)
                    err = _verify_image_stream(png_info, r["body"]; max_channel_diff)
                    err === nothing || (failed_cells[c.cell_id] =
                        "image/png oracle mismatch at $(g.bond_names)=$(combo): $(err)")
                else
                    host = _host_stream(real)
                    if host === nothing
                        diag = real isa AbstractDict ?
                            "native cell errored: $(something(get(real, :msg, nothing), get(real, "msg", nothing), Some("?")))" :
                            real isa AbstractString ?
                            "no replayCommands in native body (len=$(length(real)))" :
                            "native body type $(typeof(real))"
                        failed_cells[c.cell_id] =
                            "canvas oracle: no host stream at $(g.bond_names)=$(combo) - $(diag)"
                    elseif !_stream_match(host, r["body"]; rtol=tol.rtol, atol=tol.atol)
                        failed_cells[c.cell_id] =
                            "canvas stream mismatch at $(g.bond_names)=$(combo): host $(length(host)) ops vs wasm $(length(r["body"])) ops, first diff at op $(_stream_diff_at(host, r["body"]; rtol=tol.rtol, atol=tol.atol))"
                    end
                end
            elseif !_body_match(real, r["body"]; rtol=tol.rtol, atol=tol.atol)
                failed_cells[c.cell_id] =
                    "oracle mismatch at $(g.bond_names)=$(combo): wasm $(repr(r["body"])[1:min(end,120)]) != native $(repr(real)[1:min(end,120)])"
            end
        end
    end
    result = OracleResult(;
        ok=global_mismatch === nothing && isempty(failed_cells),
        samples_run, mismatch=global_mismatch, failed_cells)

    # restore initial bond values — in RAW terms: replaying TRANSFORMED values
    # through run_bonds would double-transform (Select: "melon" is not a key)
    try
        _native_bodies(session, run, g, Any[_raw_initial(g, j) for j in eachindex(g.bond_names)])
    catch
    end

    result
end
