# compile.jl — ExtractedGroup -> WasmGC island module + assets
#
# Uses the isolated WasmTarget v0.7+ compiler adapter (`wasm_backend.jl`) and
# cursor-tape value bridge (`bridge.jl`):
#
#   - Every dependent cell in the group is exported as a standard Julia
#     `Base.@ccallable "cellbody_<id>"` function with uniform signature `() -> Int64`.
#   - Bond inputs cross JS -> Wasm via `"snapshot_io"` host imports (`in_i64`,
#     `in_str`, `in_len`), decoded in pure Julia inside the island.
#   - Cell outputs cross Wasm -> JS natively via `"snapshot_io"` (`out_str` backed
#     by `WasmTarget.to_js_string`, or `out_i64`/`out_str`/`out_len` for Pluto
#     tree values) or `"canvas2d"` for WasmMakie figures and image matrices.
#   - Compilation is per-cell: each cell is probe-compiled individually and
#     verified under the bundled Node 24 runtime; surviving cells are assembled
#     in ONE canonical `compile_wasm_entry` call.

import JSON
import Dates

Base.@kwdef struct CompiledIsland
    bond_names::Vector{Symbol}
    arg_types::Vector{DataType}
    initial_values::Vector{Any}
    bytes::Vector{UInt8}
    cells::Vector{NamedTuple{(:cell_id, :export_name, :kind, :desc),Tuple{String,String,String,Any}}}
    ok::Bool
    reasons::Vector{String} = String[]
    # per-cell failures (PARTIAL islands): these dependent cells won't update
    # in the export — the shim decorates exactly these with warnings
    cell_failures::Vector{NamedTuple{(:cell_id, :reasons, :diag),Tuple{String,Vector{String},Any}}} =
        NamedTuple{(:cell_id, :reasons, :diag),Tuple{String,Vector{String},Any}}[]
    # Bridge arg descriptors, one per bond (manifest + verify/oracle)
    arg_descs::Vector{Any} = Any[]
    # per-bond raw=>transformed tables (see ExtractedGroup.transforms)
    transforms::Vector{Any} = Any[]
    # Canvas cells (WasmMakie figures or image matrices) — the provider glue +
    # font payload the shim embeds; sourced from the NOTEBOOK's own WasmMakie
    # (Snapshot has no WasmMakie dependency)
    canvas_glue::Union{String,Nothing} = nothing
    canvas_fonts::Union{String,Nothing} = nothing
    # Target platform & compiler metadata written into islands.json v2
    target_meta::WasmTargetMeta = WasmTargetMeta()
end

# ─────────────────────────────────────────────────────────────────────────────
# Wrapper codegen (cursor-tape ABI over "snapshot_io")
# ─────────────────────────────────────────────────────────────────────────────

function _cell_wrapper_body(
    f,
    arg_types::Vector{DataType},
    kind::Symbol,
    ret_type::Union{Nothing,DataType},
)
    bond_syms = [Symbol("_snap_b_", j) for j in eachindex(arg_types)]
    stmts = Any[]
    for (j, T) in enumerate(arg_types)
        push!(stmts, :(local $(bond_syms[j]) = $(emit_bridge_decode_expr(T))))
    end
    res_sym = gensym(:res)
    push!(stmts, :(local $res_sym = $(f)($(bond_syms...))))
    if kind === :string
        push!(stmts, :($(_snap_out_str)($(WasmTarget.to_js_string)(String($res_sym)))))
    elseif kind === :tree
        rt = ret_type::DataType
        push!(stmts, emit_bridge_encode_expr(rt, res_sym))
    elseif kind === :canvas
        # Canvas render function already drew through "canvas2d" host imports
        push!(stmts, :(Base.donotdelete($res_sym)))
    else
        error("unknown cell wrapper kind: $(kind)")
    end
    push!(stmts, :(return Int64(0)))
    return Expr(:block, stmts...)
end

function _define_probe_fn(
    sandbox::Module,
    idx::Int,
    f,
    arg_types::Vector{DataType},
    kind::Symbol,
    ret_type::Union{Nothing,DataType},
)
    fname = Symbol("_snap_probe_", idx)
    body = _cell_wrapper_body(f, arg_types, kind, ret_type)
    ex = :(function $fname()::Int64
        $body
    end)
    return Core.eval(sandbox, ex)
end

function _define_ccallable_cell(
    sandbox::Module,
    idx::Int,
    export_name::String,
    f,
    arg_types::Vector{DataType},
    kind::Symbol,
    ret_type::Union{Nothing,DataType},
)
    fname = Symbol("_snap_cell_", idx)
    body = _cell_wrapper_body(f, arg_types, kind, ret_type)
    ex = :(Base.@ccallable $export_name function $fname()::Int64
        @noinline
        $body
    end)
    Core.eval(sandbox, ex)
    return fname
end

# ─────────────────────────────────────────────────────────────────────────────
# Group -> wasm bytes
# ─────────────────────────────────────────────────────────────────────────────

"""
    compile_group(g; initial_bodies=nothing, verify_node=true, optimize=false)

Compile one extracted group to a wasm island, with PER-CELL granularity:
each dependent cell is probe-compiled and verified individually; cells that
fail any stage are recorded in `cell_failures` (with reasons) while the
surviving cells still ship. A partial island is honest: surviving cells
update live, failed cells keep their original content and get decorated by
the shim. Only group-level gates (bond types, preamble, module assembly)
degrade the whole group.
"""
const DEFAULT_ORACLE_RTOL = sqrt(eps(Float64))
const DEFAULT_ORACLE_ATOL = 1e-12

function _resolve_oracle_tol(;
    oracle_rtol::Real=DEFAULT_ORACLE_RTOL,
    oracle_atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
)
    rtol = oracle_tol === nothing ? Float64(oracle_rtol) : Float64(oracle_tol)
    atol = oracle_tol === nothing ? Float64(oracle_atol) : Float64(oracle_tol)
    (rtol < 0 || !isfinite(rtol)) && throw(ArgumentError("oracle_rtol must be finite and >= 0, got $(rtol)"))
    (atol < 0 || !isfinite(atol)) && throw(ArgumentError("oracle_atol must be finite and >= 0, got $(atol)"))
    return (rtol=rtol, atol=atol)
end

function compile_group(
    g::ExtractedGroup;
    initial_bodies::Union{Nothing,Dict{String,Any}}=nothing,
    verify_node::Bool=true,
    optimize=false,
    oracle_rtol::Real=DEFAULT_ORACLE_RTOL,
    oracle_atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
    # the notebook's package environment — activated during eval/compile so
    # notebook imports (e.g. `using Collatz`) resolve in the sandbox
    env_dir::Union{Nothing,String}=nothing,
)::CompiledIsland
    tol = _resolve_oracle_tol(; oracle_rtol, oracle_atol, oracle_tol)
    CF = NamedTuple{(:cell_id, :reasons, :diag),Tuple{String,Vector{String},Any}}
    failures = CF[]
    cellfail!(id, rs...; diag=nothing) =
        push!(failures, (cell_id=string(id), reasons=collect(String, rs), diag=diag))

    fail(reasons...) = CompiledIsland(;
        bond_names=g.bond_names, arg_types=g.arg_types, initial_values=g.initial_values,
        bytes=UInt8[], cells=[], ok=false, reasons=collect(String, reasons),
        cell_failures=failures)

    g.ok || return fail("extraction not ok", g.reasons...)

    # Validate optimize setting up front before doing compiler work.
    normalize_opt_level(optimize)

    # Let notebook imports resolve without replacing Snapshot's active project.
    # LOAD_PATH composes the two environments: notebook packages first,
    # Snapshot/compiler dependencies immediately after.
    prev_load_path = copy(LOAD_PATH)
    env_dir !== nothing && pushfirst!(LOAD_PATH, env_dir)
    try
        all(bridge_type_supported, g.arg_types) ||
            return fail("bond arg types $(g.arg_types) outside the bridge universe")

        arg_descs = Any[]
        for T in g.arg_types
            d = bridge_descriptor(T)
            d === nothing && return fail("bond arg type $(T) has no bridge descriptor")
            push!(arg_descs, d)
        end

        # Sandbox module: preamble (structs/imports) at top level — group-level gate
        sandbox = Module(gensym(:SnapshotCompile))
        try
            # Pluto injects these into every notebook module implicitly
            Core.eval(sandbox, :(using Markdown))
            Core.eval(sandbox, :(using InteractiveUtils))
            for pre in g.preamble
                Core.eval(sandbox, pre)
            end
        catch e
            return fail("preamble eval failed: $(_scrub_diagnostic_text(sprint(showerror, e))[1:min(end, 300)])")
        end

        # Per-cell: eval + probe-compile individually; survivors enter final assembly
        arg_tuple = Tuple(g.arg_types)
        survivors = Any[]
        for (idx, p) in enumerate(g.cell_plans)
            if !p.ok
                cellfail!(p.cell_id, p.reasons...)
                continue
            end
            f = try
                Core.eval(sandbox, p.fn_expr)
            catch e
                cellfail!(p.cell_id, "sandbox eval failed: $(_scrub_diagnostic_text(sprint(showerror, e))[1:min(end, 200)])")
                continue
            end

            # Canvas cells: WasmMakie.Figure or image/png matrix-of-color
            canvas_desc = nothing
            if p.body_kind === :string && p.mime == "text/html"
                cv = _canvas_probe_fn(sandbox, p, g.initial_values, arg_tuple)
                if cv isa String
                    cellfail!(p.cell_id, cv)
                    continue
                elseif cv !== nothing
                    f = cv.render_fn
                    canvas_desc = (w=cv.w, h=cv.h, wm=cv.wm)
                end
            elseif p.body_kind === :string && p.mime == "image/png"
                iv = _image_probe_fn(sandbox, p, g.initial_values, arg_tuple)
                if iv !== nothing
                    f = iv.render_fn
                    canvas_desc = (w=iv.w, h=iv.h, wm=:island_img)
                end
            end

            kind = canvas_desc !== nothing ? :canvas :
                   (p.body_kind === :tree ? :tree : :string)

            tree_desc = nothing
            tree_rt = nothing
            if kind === :tree
                rt = try
                    only(Base.invokelatest(Base.return_types, f, arg_tuple))
                catch
                    Any
                end
                tree_desc = _tree_descriptor(rt)
                if tree_desc isa String
                    cellfail!(p.cell_id, "tree body: $(tree_desc)")
                    continue
                end
                tree_rt = rt
            end

            probe_mods = kind === :canvas ? String[SNAPSHOT_IO_MODULE, "canvas2d"] :
                                            String[SNAPSHOT_IO_MODULE]
            try
                probe_fn = _define_probe_fn(sandbox, idx, f, g.arg_types, kind, tree_rt)
                compile_wasm_entry(
                    probe_fn,
                    ();
                    optimize=false,
                    host_modules=probe_mods,
                    world=Base.get_world_counter(),
                )
            catch e
                cellfail!(p.cell_id,
                    "$(kind === :canvas ? "canvas render" : "WasmTarget") compile failed: $(_scrub_diagnostic_text(sprint(showerror, e))[1:min(end, 1200)])";
                    diag=classify_compiler_error(e; cell_id=string(p.cell_id)))
                continue
            end
            push!(survivors, (f, p, kind, tree_desc, tree_rt, canvas_desc))
        end
        isempty(survivors) && return fail("no cells compiled")

        # Final single-module assembly via standard Base.@ccallable exports + one
        # canonical `compile_wasm_entry` call.
        canvas_wm = nothing
        for (_, _, _, _, _, cd) in survivors
            cd !== nothing && (canvas_wm = cd.wm; break)
        end
        host_mods = canvas_wm !== nothing ? String[SNAPSHOT_IO_MODULE, "canvas2d"] :
                                            String[SNAPSHOT_IO_MODULE]

        bytes = try
            cell_fnames = Symbol[]
            for (k, (f, p, kind, _, tree_rt, _)) in enumerate(survivors)
                fn_sym = _define_ccallable_cell(
                    sandbox, k, p.export_name, f, g.arg_types, kind, tree_rt,
                )
                push!(cell_fnames, fn_sym)
            end
            Core.eval(sandbox, :(const _SNAP_KEEP = Ref(false)))
            call_stmts = [:(local _r = $fn(); _acc += _r) for fn in cell_fnames]
            init_fn = Core.eval(sandbox, :(function _snap_init()::Int64
                if _SNAP_KEEP[]
                    local _acc = Int64(0)
                    $(call_stmts...)
                    return _acc
                end
                return Int64(0)
            end))
            compile_wasm_entry(
                init_fn,
                ();
                optimize=optimize,
                host_modules=host_mods,
                world=Base.get_world_counter(),
            )
        catch e
            return fail("module assembly failed: $(_scrub_diagnostic_text(sprint(showerror, e))[1:min(end, 400)])")
        end

        target_meta = WasmTargetMeta(; host_modules=host_mods)

        island = CompiledIsland(;
            bond_names=g.bond_names, arg_types=g.arg_types, initial_values=g.initial_values,
            bytes,
            cells=[(cell_id=string(p.cell_id), export_name=p.export_name,
                    kind=String(kind),
                    desc=cd !== nothing ? Dict("w" => cd.w, "h" => cd.h) :
                         (td === nothing ? nothing : td))
                   for (_, p, kind, td, _, cd) in survivors],
            ok=true, cell_failures=failures, arg_descs,
            transforms=isempty(g.transforms) ? Any[nothing for _ in g.bond_names] : g.transforms,
            canvas_glue=canvas_wm === nothing ? nothing :
                canvas_wm === :island_img ? IMG_GLUE_JS :
                String(Base.invokelatest(getfield(canvas_wm, :js_glue))),
            canvas_fonts=canvas_wm === nothing ? nothing :
                canvas_wm === :island_img ? nothing :
                String(Base.invokelatest(getfield(canvas_wm, :font_faces_json))),
            target_meta=target_meta)

        if verify_node && initial_bodies !== nothing
            result = _verify_initial_bodies(island, initial_bodies; rtol=tol.rtol, atol=tol.atol)
            result isa String && return fail("Node verification failed globally: $result")
            if !isempty(result)
                island = exclude_cells(island, result)
                if isempty(island.cells)
                    return CompiledIsland(;
                        bond_names=g.bond_names, arg_types=g.arg_types,
                        initial_values=g.initial_values, bytes=UInt8[], cells=[],
                        ok=false, reasons=["no cells survived initial-body verification"],
                        cell_failures=island.cell_failures)
                end
            end
        end

        island
    finally
        empty!(LOAD_PATH)
        append!(LOAD_PATH, prev_load_path)
    end
end

"Drop cells (id => reason) from an island, recording them as failures."
function exclude_cells(island::CompiledIsland, failed::Dict{String,String})::CompiledIsland
    CompiledIsland(;
        bond_names=island.bond_names, arg_types=island.arg_types,
        initial_values=island.initial_values, bytes=island.bytes,
        cells=[c for c in island.cells if !haskey(failed, c.cell_id)],
        ok=island.ok, reasons=island.reasons,
        cell_failures=vcat(island.cell_failures,
            [(cell_id=id, reasons=[r], diag=nothing) for (id, r) in failed]),
        arg_descs=island.arg_descs, transforms=island.transforms,
        canvas_glue=island.canvas_glue, canvas_fonts=island.canvas_fonts,
        target_meta=island.target_meta)
end

"Compile every group; returns (islands, degraded) — degraded carry reasons."
function compile_islands(groups::Vector{ExtractedGroup}; kwargs...)
    islands = [compile_group(g; kwargs...) for g in groups]
    (islands=[i for i in islands if i.ok], degraded=[i for i in islands if !i.ok])
end

# ─────────────────────────────────────────────────────────────────────────────
# Canvas (WasmMakie figure) bodies — E-004
# ─────────────────────────────────────────────────────────────────────────────

"""
Probe a text/html cell plan for a WasmMakie `Figure` or `FigureAxisPlot` value.
The plan's fn is `(bonds...) -> _html_body(val)`; rebuild it WITHOUT the wrapper,
check the raw return type by NAME (`Figure` or `FigureAxisPlot` from a module
named `WasmMakie` — duck-typed,
zero dependency), and on a hit build the render wrapper

    (bonds...) -> (WasmMakie.render!(fig, WasmCtx()); Int64(0))

whose canvas2d ccall imports the shim satisfies against a live canvas.
Returns `(; render_fn, wm, w, h)` or `nothing` (not a figure cell).
"""
function _canvas_probe_fn(sandbox::Module, p::CellPlan, initial_values, arg_tuple)
    _dbg = get(ENV, "PI_DBG_CANVAS", "") == "1"
    _say(s) = _dbg && println(stderr, "CANVASDBG[", first(string(p.cell_id), 8), "] ", s)
    fe = p.fn_expr
    (fe isa Expr && fe.head === :function && length(fe.args) == 2) || (_say("gate1 fn_expr shape"); return nothing)
    body = fe.args[2]
    (body isa Expr && body.head === :block && !isempty(body.args)) || (_say("gate2 body shape"); return nothing)
    ret = body.args[end]
    (ret isa Expr && ret.head === :return && length(ret.args) == 1) || (_say("gate3 return shape"); return nothing)
    call = ret.args[1]
    (call isa Expr && call.head === :call && length(call.args) == 2 &&
        call.args[1] === _html_body) || (_say("gate4 html_body call: " * first(string(ret), 80)); return nothing)
    val_sym = call.args[2]

    raw_expr = Expr(:function, fe.args[1],
                    Expr(:block, body.args[1:end-1]..., :(return $val_sym)))
    vf = try
        Core.eval(sandbox, raw_expr)
    catch e
        _say("gate5 raw eval: " * first(sprint(showerror, e), 120))
        return nothing
    end
    rt = try
        only(Base.invokelatest(Base.return_types, vf, arg_tuple))
    catch
        Any
    end
    fig0 = try
        Base.invokelatest(vf, initial_values...)
    catch e
        _say("probe invoke threw: " * first(sprint(showerror, e), 200))
        nothing
    end
    vt = fig0 === nothing ? rt : typeof(fig0)
    vt_base = Base.unwrap_unionall(vt)
    vname = vt_base isa DataType ? nameof(vt_base) : nothing
    (vt_base isa DataType && (vname === :Figure || vname === :FigureAxisPlot) &&
        string(nameof(parentmodule(vt_base))) == "WasmMakie") || (_say("gate6 value type: vt=" * string(vt) * " rt=" * string(rt)); return nothing)
    wm = parentmodule(vt_base)
    if !isdefined(wm, :WASMTARGET_V2)
        return "WasmMakie < 0.2 uses legacy no-op stubs without canvas2d ccall overlays; upgrade WasmMakie to >= 0.2.0 (latest 0.3.2) in the notebook manifest"
    end

    # native dims at initial bond values (the shim sizes the <canvas>)
    w, h = try
        fig_obj = vname === :FigureAxisPlot ? getfield(fig0, :figure) : fig0
        (Int64(round(Float64(getfield(fig_obj, :width)))),
         Int64(round(Float64(getfield(fig_obj, :height)))))
    catch
        (Int64(600), Int64(450))
    end

    render_fn_obj = getfield(wm, :render!)
    ctx_type = getfield(wm, :WasmCtx)
    rexpr = Expr(:function, fe.args[1],
                 Expr(:block, body.args[1:end-1]...,
                      :($(render_fn_obj)($val_sym, $(ctx_type)())),
                      :(return Int64(0))))
    rf = try
        Core.eval(sandbox, rexpr)
    catch
        return nothing
    end
    (; render_fn=rf, wm, w, h)
end

# ─────────────────────────────────────────────────────────────────────────────
# Tree (vector / tuple / namedtuple) bodies — bridge read-side
# ─────────────────────────────────────────────────────────────────────────────

# runtime read — a precompile-baked const would go stale when the asset changes
TREE_BODY_JS() = read(joinpath(@__DIR__, "..", "assets", "tree_body.js"), String)

"""
Read descriptor for a tree-rendered cell value, decorated with the prefix
metadata the body renderer needs. Returns a `Dict{String,Any}` descriptor or
a `String` reason.
"""
function _tree_descriptor(rt)
    rt isa DataType && isconcretetype(rt) &&
        (rt <: Vector || rt <: Tuple || rt <: NamedTuple) ||
        return "unsupported value type $(rt) (tree bodies: Vector/Tuple/NamedTuple)"
    desc = bridge_descriptor(rt)
    desc === nothing && return "type $(rt) outside the bridge universe"
    ok = _tree_meta!(desc, rt)
    ok === nothing || return ok
    return desc
end

function _tree_meta!(d, T)
    if d["k"] == "vec"
        d["prefix"] = string(eltype(T))
        d["prefix_short"] = T <: Vector ? "" : string(eltype(T))
        return _tree_meta!(d["el"], eltype(T))
    elseif d["k"] == "fields" && T === Dates.DateTime
        d["leaf"] = "datetime"   # renders as Julia's "yyyy-mm-ddTHH:MM:SS"
        return nothing
    elseif d["k"] == "fields" && (T <: Tuple || T <: NamedTuple)
        d["tt"] = T <: NamedTuple ? "NamedTuple" : "Tuple"
        for (i, fd) in enumerate(d["fs"])
            r = _tree_meta!(fd["d"], fieldtype(T, i))
            r === nothing || return r
        end
        return nothing
    elseif d["k"] in ("int", "char", "str")
        return nothing
    elseif d["k"] == "bits"
        # Float32 leaves print as "1.0f0" — renderer only does Float64
        return d["w"] == 64 ? nothing : "Float32 leaves unsupported in tree bodies"
    end
    return "tree leaf kind $(d["k"]) unsupported"
end

# Matches floating-point literals with an explicit decimal point or exponent
# (excludes plain integers, dotted version triples like 0.4.1, and identifiers).
const _FLOAT_TOKEN_RE = r"(?<![A-Za-z0-9_.])[-+]?(?:\d+\.\d+(?:[eEfF][-+]?\d+)?|\d+\.(?![A-Za-z0-9_.])(?:[eEfF][-+]?\d+)?|\.\d+(?:[eEfF][-+]?\d+)?|\d+[eEfF][-+]?\d+)(?![A-Za-z0-9_.])"

function _float_approx_eq(x::Float64, y::Float64; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Bool
    isnan(x) && isnan(y) && return true
    (isnan(x) || isnan(y)) && return false
    isinf(x) && isinf(y) && return signbit(x) == signbit(y)
    (isinf(x) || isinf(y)) && return false
    (rtol == 0.0 && atol == 0.0) && return x == y
    return isapprox(x, y; rtol, atol)
end

function _parse_float_token(s::AbstractString)::Union{Float64,Nothing}
    norm = occursin('f', s) || occursin('F', s) ? replace(s, 'f' => 'e', 'F' => 'e') : s
    return tryparse(Float64, norm)
end

function _string_approx_eq(sa::String, sb::String; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Bool
    sa == sb && return true
    (rtol == 0.0 && atol == 0.0) && return false
    ma = collect(eachmatch(_FLOAT_TOKEN_RE, sa))
    isempty(ma) && return false
    mb = collect(eachmatch(_FLOAT_TOKEN_RE, sb))
    length(ma) == length(mb) || return false
    pos_a = firstindex(sa)
    pos_b = firstindex(sb)
    for (xa, xb) in zip(ma, mb)
        SubString(sa, pos_a, prevind(sa, xa.offset)) == SubString(sb, pos_b, prevind(sb, xb.offset)) || return false
        ta, tb = xa.match, xb.match
        # Keep Float32 literals ("1.0f0") distinct from Float64 literals ("1.0")
        (occursin('f', ta) || occursin('F', ta)) == (occursin('f', tb) || occursin('F', tb)) || return false
        fa = _parse_float_token(ta)
        fb = _parse_float_token(tb)
        (fa !== nothing && fb !== nothing && _float_approx_eq(fa, fb; rtol, atol)) || return false
        pos_a = nextind(sa, xa.offset + ncodeunits(ta) - 1)
        pos_b = nextind(sb, xb.offset + ncodeunits(tb) - 1)
    end
    return SubString(sa, pos_a) == SubString(sb, pos_b)
end

"Body comparison that tolerates representation noise (Symbol vs String keys,
tuples vs arrays, Pluto's per-render `objectid`) and floating-point ULP drift
within `(rtol, atol)` while keeping integers, booleans, and non-float text exact."
function _body_match(a, b; rtol::Float64=DEFAULT_ORACLE_RTOL, atol::Float64=DEFAULT_ORACLE_ATOL)::Bool
    if a isa Bool || b isa Bool
        return a isa Bool && b isa Bool && a === b
    elseif a isa Integer && b isa Integer
        return a == b
    elseif a isa AbstractFloat && b isa AbstractFloat
        return _float_approx_eq(Float64(a), Float64(b); rtol, atol)
    elseif a isa AbstractString || a isa Number
        (b isa AbstractString || b isa Number) || return false
        return _string_approx_eq(string(a), string(b); rtol, atol)
    elseif a isa AbstractDict
        b isa AbstractDict || return false
        ka = Set(string(k) for k in keys(a) if string(k) != "objectid")
        kb = Set(string(k) for k in keys(b) if string(k) != "objectid")
        ka == kb || return false
        return all(_body_match(_dget(a, k), _dget(b, k); rtol, atol) for k in ka)
    elseif a isa Union{Tuple,AbstractVector}
        (b isa Union{Tuple,AbstractVector} && length(a) == length(b)) || return false
        return all(_body_match(x, y; rtol, atol) for (x, y) in zip(a, b))
    elseif a isa Symbol || a isa MIME
        return string(a) == string(b)
    end
    return isequal(a, b)
end
_dget(d::AbstractDict, k::String) = haskey(d, k) ? d[k] : d[Symbol(k)]

# ─────────────────────────────────────────────────────────────────────────────
# Shared canvas recorder & PNG verification helpers (compile.jl + oracle.jl)
# ─────────────────────────────────────────────────────────────────────────────

function _canvas_recorder_js(canvas_glue::Union{Nothing,AbstractString})
    glue_json = canvas_glue === nothing ? "null" : JSON.json(canvas_glue)
    return """
      const GLUE = $(glue_json);
      const stream = [];
      let canvas2d = null;
      if (GLUE) {
        globalThis.ImageData = class { constructor(d, w, h) { this.data = d; this.width = w; this.height = h; } };
        const absorber = new Proxy(function(){}, { get(t,p){ if (p===Symbol.toPrimitive) return ()=>0; return absorber; }, apply(){ return absorber; }, set(){ return true; } });
        const measureResult = new Proxy({}, { get: () => 0 });
        const mockCtx = new Proxy({}, {
          get(t, prop) {
            if (prop === 'getContext') return undefined;
            if (prop === 'measureText') return () => measureResult;
            if (prop === 'canvas') return { width: 640, height: 480 };
            return (...a) => absorber;
          },
          set() { return true; },
        });
        globalThis.OffscreenCanvas = class { constructor(){} getContext(){ return mockCtx; } };
        const base = new Function(GLUE + '\\nreturn canvas2d_imports;')()(mockCtx);
        canvas2d = {};
        for (const k of Object.keys(base)) {
          canvas2d[k] = (...args) => { stream.push({ op: k, args: args.map(a => typeof a === 'bigint' ? Number(a) : a) }); return base[k](...args); };
        }
      }
    """
end

const _PNG_DECODE_JS = raw"""
const _zlib = require('zlib');
const _paeth = (a, b, c) => {
  const p = a + b - c;
  const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
  return (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
};
const decodePngRgba = (buf) => {
  if (!buf || buf.length < 33 || buf.readUInt32BE(0) !== 0x89504e47 || buf.readUInt32BE(4) !== 0x0d0a1a0a) {
    return null;
  }
  let pos = 8, w = 0, h = 0, bitDepth = 0, colorType = 0, interlace = 0;
  let plte = null, trns = null;
  const idats = [];
  while (pos + 12 <= buf.length) {
    const len = buf.readUInt32BE(pos);
    const type = buf.toString('ascii', pos + 4, pos + 8);
    const data = buf.subarray(pos + 8, pos + 8 + len);
    pos += 12 + len;
    if (type === 'IHDR') {
      w = data.readUInt32BE(0);
      h = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
      interlace = data[12];
    } else if (type === 'PLTE') {
      plte = data;
    } else if (type === 'tRNS') {
      trns = data;
    } else if (type === 'IDAT') {
      idats.push(data);
    } else if (type === 'IEND') {
      break;
    }
  }
  if (!w || !h || interlace !== 0 || !idats.length) return null;
  if (bitDepth !== 8 && bitDepth !== 16) return null;
  const channels = colorType === 0 ? 1 : colorType === 2 ? 3 : colorType === 3 ? 1 : colorType === 4 ? 2 : colorType === 6 ? 4 : 0;
  if (!channels) return null;
  const bpp = (bitDepth / 8) * channels;
  const stride = w * bpp;
  const raw = _zlib.inflateSync(Buffer.concat(idats));
  if (raw.length < h * (stride + 1)) return null;
  const recon = Buffer.allocUnsafe(h * stride);
  for (let y = 0; y < h; y++) {
    const f = raw[y * (stride + 1)];
    const rowIn = y * (stride + 1) + 1;
    const rowOut = y * stride;
    for (let x = 0; x < stride; x++) {
      const src = raw[rowIn + x];
      const a = x >= bpp ? recon[rowOut + x - bpp] : 0;
      const b = y > 0 ? recon[rowOut - stride + x] : 0;
      const c = (x >= bpp && y > 0) ? recon[rowOut - stride + x - bpp] : 0;
      let val = src;
      if (f === 1) val = (src + a) & 0xff;
      else if (f === 2) val = (src + b) & 0xff;
      else if (f === 3) val = (src + ((a + b) >> 1)) & 0xff;
      else if (f === 4) val = (src + _paeth(a, b, c)) & 0xff;
      recon[rowOut + x] = val;
    }
  }
  const rgba = new Array(w * h * 4);
  const scale = (idx) => bitDepth === 16 ? Math.round(recon.readUInt16BE(idx * 2) / 257) : recon[idx];
  for (let i = 0; i < w * h; i++) {
    const base = i * channels;
    const o = i * 4;
    if (colorType === 0) {
      const g = scale(base);
      rgba[o] = g; rgba[o + 1] = g; rgba[o + 2] = g; rgba[o + 3] = 255;
    } else if (colorType === 2) {
      rgba[o] = scale(base); rgba[o + 1] = scale(base + 1); rgba[o + 2] = scale(base + 2); rgba[o + 3] = 255;
    } else if (colorType === 3) {
      const pi = recon[base];
      rgba[o] = plte ? plte[pi * 3] : 0;
      rgba[o + 1] = plte ? plte[pi * 3 + 1] : 0;
      rgba[o + 2] = plte ? plte[pi * 3 + 2] : 0;
      rgba[o + 3] = (trns && pi < trns.length) ? trns[pi] : 255;
    } else if (colorType === 4) {
      const g = scale(base);
      rgba[o] = g; rgba[o + 1] = g; rgba[o + 2] = g; rgba[o + 3] = scale(base + 1);
    } else {
      rgba[o] = scale(base); rgba[o + 1] = scale(base + 1); rgba[o + 2] = scale(base + 2); rgba[o + 3] = scale(base + 3);
    }
  }
  return { w, h, rgba };
};
"""

function _decode_png_node(png_bytes::AbstractVector{UInt8})
    mktempdir() do dir
        png_path = joinpath(dir, "img.png")
        js_path = joinpath(dir, "decode.cjs")
        write(png_path, png_bytes)
        write(js_path, """
        const fs = require('fs');
        $(_PNG_DECODE_JS)
        const parsed = decodePngRgba(fs.readFileSync(process.argv[2]));
        if (!parsed) process.exit(1);
        console.log(JSON.stringify({ w: parsed.w, h: parsed.h, rgba: parsed.rgba }));
        """)
        node = _verifier_node()
        res = _run_node_with_timeout(`$node $js_path $png_path`)
        res.ok || return nothing
        d = JSON.parse(res.stdout)
        return (w=Int(d["w"]), h=Int(d["h"]), rgba=UInt8[UInt8(x) for x in d["rgba"]])
    end
end

function _ipx_stream_rgba(stream)
    stream isa AbstractVector || return "wasm canvas stream is not a vector"
    w = nothing
    h = nothing
    rgba = UInt8[]
    blitted = false
    for cmd in stream
        op = string(get(cmd, "op", ""))
        args = get(cmd, "args", Any[])
        if op == "ipx_begin" && length(args) == 2
            w = Int(args[1])
            h = Int(args[2])
            empty!(rgba)
            sizehint!(rgba, max(0, w * h * 4))
        elseif op == "ipx_push" && length(args) == 4
            push!(rgba, UInt8(clamp(Int(args[1]), 0, 255)))
            push!(rgba, UInt8(clamp(Int(args[2]), 0, 255)))
            push!(rgba, UInt8(clamp(Int(args[3]), 0, 255)))
            push!(rgba, UInt8(clamp(Int(args[4]), 0, 255)))
        elseif op == "ipx_blit"
            blitted = true
        end
    end
    (w === nothing || h === nothing) && return "missing ipx_begin command"
    blitted || return "missing ipx_blit command"
    length(rgba) == 4 * w * h || return "pixel buffer length $(length(rgba)) != 4*$(w)*$(h)"
    return (w=w, h=h, rgba=rgba)
end

function _verify_image_stream(png_info, stream; max_channel_diff::Int=1)::Union{Nothing,String}
    png_info === nothing && return "could not decode native image/png bytes"
    parsed = _ipx_stream_rgba(stream)
    parsed isa String && return parsed
    if parsed.w != png_info.w || parsed.h != png_info.h
        return "image dimensions mismatch: wasm $(parsed.w)x$(parsed.h) != native $(png_info.w)x$(png_info.h)"
    end
    if parsed.rgba != png_info.rgba
        n = min(length(parsed.rgba), length(png_info.rgba))
        for p in 1:4:n
            diff = max(
                abs(Int(parsed.rgba[p]) - Int(png_info.rgba[p])),
                abs(Int(parsed.rgba[p + 1]) - Int(png_info.rgba[p + 1])),
                abs(Int(parsed.rgba[p + 2]) - Int(png_info.rgba[p + 2])),
                abs(Int(parsed.rgba[p + 3]) - Int(png_info.rgba[p + 3])),
            )
            if diff > max_channel_diff
                px = (p - 1) ÷ 4
                return "image pixel mismatch at ($(px % parsed.w),$(px ÷ parsed.w)): wasm $(parsed.rgba[p:(p + 3)]) != native $(png_info.rgba[p:(p + 3)])"
            end
        end
    end
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Node verification (mini-oracle at initial values; oracle.jl samples the domain)
# ─────────────────────────────────────────────────────────────────────────────

"""
Per-cell Node verification. Returns a `String` on GLOBAL failure (module
won't instantiate etc.), else `Dict{String,String}` of failing cell ids =>
reason (empty = all good). Each export call is individually try/caught so
one trapping cell doesn't poison the others.
"""
function _verify_initial_bodies(
    island::CompiledIsland,
    initial_bodies::Dict{String,Any};
    rtol::Float64=DEFAULT_ORACLE_RTOL,
    atol::Float64=DEFAULT_ORACLE_ATOL,
)
    max_channel_diff = (rtol == 0.0 && atol == 0.0) ? 0 : 1
    atrees = [bridge_value_to_tree(island.arg_descs[j], island.initial_values[j])
              for j in eachindex(island.arg_descs)]
    cdescs = Dict(c.cell_id => c.desc for c in island.cells if c.kind == "tree")
    verifiable = [c for c in island.cells if c.kind != "canvas" ||
                  get(initial_bodies, c.cell_id, nothing) isa AbstractVector{UInt8}]
    calls = join([c.kind == "tree" ?
        """  try {
    loadArgs();
    ex.$(c.export_name)();
    out[$(repr(c.cell_id))] = {ok: true, body: pluto_tree_body(cdescs[$(repr(c.cell_id))], tape.readTree(cdescs[$(repr(c.cell_id))]))};
  } catch (e) { out[$(repr(c.cell_id))] = {ok: false, err: String(e && e.message || e)}; }""" :
        c.kind == "canvas" ?
        """  try {
    loadArgs();
    stream.length = 0;
    ex.$(c.export_name)();
    out[$(repr(c.cell_id))] = {ok: true, body: stream.slice()};
  } catch (e) { out[$(repr(c.cell_id))] = {ok: false, err: String(e && e.message || e)}; }""" :
        """  try {
    loadArgs();
    ex.$(c.export_name)();
    out[$(repr(c.cell_id))] = {ok: true, body: tape.readString()};
  } catch (e) { out[$(repr(c.cell_id))] = {ok: false, err: String(e && e.message || e)}; }"""
                  for c in verifiable], "\n")
    recorder_js = any(c -> c.kind == "canvas", verifiable) ?
        _canvas_recorder_js(island.canvas_glue) :
        "const canvas2d = null; const stream = [];"
    script = """
    const fs = require('fs');
    const bytes = fs.readFileSync(process.argv[2]);
    $(BRIDGE_TAPE_JS)
    (async () => {
      const mod = await WebAssembly.compile(bytes, { builtins: ['js-string'] });
      const tape = createSnapshotTape();
      const imports = {};
      $(recorder_js)
      for (const imp of WebAssembly.Module.imports(mod)) {
        if (imp.module === 'wasm:js-string') continue;
        if (imp.module === '$(SNAPSHOT_IO_MODULE)') {
          (imports[imp.module] ||= {})[imp.name] = tape.imports[imp.name];
        } else if (imp.module === 'Math') {
          (imports[imp.module] ||= {})[imp.name] = Math[imp.name];
        } else if (imp.module === 'canvas2d' && canvas2d) {
          (imports[imp.module] ||= {})[imp.name] = canvas2d[imp.name];
        } else {
          (imports[imp.module] ||= {})[imp.name] = (() => false);
        }
      }
      const ex = (await WebAssembly.instantiate(mod, imports)).exports;
      const adescs = $(JSON.json(island.arg_descs));
      const atrees = $(JSON.json(atrees));
      const cdescs = $(JSON.json(cdescs));
      $(TREE_BODY_JS())
      const loadArgs = () => {
        tape.reset();
        for (let j = 0; j < adescs.length; j++) tape.pushTree(adescs[j], atrees[j]);
      };
      const out = {};
    $(calls)
      console.log(JSON.stringify(out));
    })().catch(e => { console.error(String(e && e.message || e)); process.exit(1); });
    """
    mktempdir() do dir
        wasm_path = joinpath(dir, "island.wasm")
        js_path = joinpath(dir, "check.cjs")
        write(wasm_path, island.bytes)
        write(js_path, script)
        node = _verifier_node()
        res = _run_node_with_timeout(`$node $js_path $wasm_path`)
        res.ok || return "node failed: $(_scrub_diagnostic_text(res.stderr)[1:min(end, 300)])"
        got = JSON.parse(res.stdout)
        failed = Dict{String,String}()
        for c in verifiable
            expected = get(initial_bodies, c.cell_id, nothing)
            r = get(got, c.cell_id, nothing)
            if expected === nothing
                failed[c.cell_id] = "no original body to verify against"
            elseif r === nothing || !r["ok"]
                failed[c.cell_id] = "wasm call failed: $(_scrub_diagnostic_text(string(r === nothing ? "missing" : r["err"])))"
            elseif c.kind == "canvas" && expected isa AbstractVector{UInt8}
                png_info = _decode_png_node(expected)
                err = _verify_image_stream(png_info, r["body"]; max_channel_diff)
                err === nothing || (failed[c.cell_id] = "initial image/png mismatch: $(err)")
            elseif !_body_match(expected, r["body"]; rtol, atol)
                failed[c.cell_id] = "initial body mismatch: wasm $(repr(r["body"])[1:min(end,150)]) != original $(repr(expected)[1:min(end,150)])"
            end
        end
        failed
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Asset writing (what the export step ships)
# ─────────────────────────────────────────────────────────────────────────────

# JSON-able raw form of an initial bond value — the shim feeds it through the
# same descriptor-driven coercion as runtime msgpack values.
_initial_json(v::Bool) = v
_initial_json(v::Integer) = -(2^53) <= v <= 2^53 ? Int64(v) : string(v)
_initial_json(v::AbstractFloat) = isfinite(Float64(v)) ? Float64(v) : string(Float64(v))
_initial_json(v::Char) = string(v)
_initial_json(v::String) = v
_initial_json(v::Union{Tuple,AbstractVector}) = Any[_initial_json(x) for x in v]
_initial_json(v::AbstractMatrix) = Dict{String,Any}(
    "r" => size(v, 1),
    "c" => size(v, 2),
    "a" => Any[_initial_json(v[i, j]) for i in 1:size(v, 1) for j in 1:size(v, 2)],
)
_initial_json(v) = isstructtype(typeof(v)) ?
    Dict(string(fieldname(typeof(v), i)) => _initial_json(getfield(v, i))
         for i in 1:fieldcount(typeof(v))) : string(v)

_nonempty_fonts(f) = f isa AbstractString && (s = strip(f); !isempty(s) && s != "[]" && s != "null")

"""
    write_island_assets(dir, islands; bond_graph=nothing, fallback_warnings=true,
                        fallback_groups=Any[], shared_fonts_path=nothing) -> manifest_path

Write `group_<k>.wasm` + `islands.json` (ABI v2) + `shim.js` into `dir` (the
`<notebook>.islands/` directory next to the exported HTML). Removes any stale
`group_*.wasm` or `fonts.json` artifacts before emitting current assets, deduplicates
shared fonts (into `shared_fonts_path` or a local `fonts.json` sidecar) and
repeated `canvas_glue` payloads across multi-canvas groups. `bond_graph` is the
FULL bondconnections graph (island + fallback groups) so fallback bonds still
reach precompute files or a live server.
"""
function write_island_assets(
    dir::AbstractString,
    islands::Vector{CompiledIsland};
    bond_graph::Union{Nothing,Dict{String,Vector{String}}}=nothing,
    fallback_warnings::Bool=true,
    fallback_groups::Vector=Any[],
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
)
    mkpath(dir)
    for entry in readdir(dir)
        if occursin(r"^group_\d+\.wasm$", entry) || entry == "fonts.json"
            rm(joinpath(dir, entry); force=true)
        end
    end
    manifest = Dict{String,Any}(
        "version" => 2,
        "abi" => "snapshot-tape-v2",
        "fallback_warnings" => fallback_warnings,
        "fallback_groups" => fallback_groups,
        "bond_graph" => something(bond_graph, Dict(
            string(n) => string.(island.bond_names)
            for island in islands for n in island.bond_names
        )),
        "groups" => [
            begin
                wasm_name = "group_$(k - 1).wasm"
                write(joinpath(dir, wasm_name), island.bytes)
                Dict{String,Any}(
                    "wasm" => wasm_name,
                    "target" => target_meta_dict(island.target_meta),
                    "bonds" => [Dict(
                        "name" => string(n),
                        "desc" => d,
                        "initial" => _initial_json(v),
                        "transform" => t === nothing ? nothing :
                            Any[Any[_initial_json(r), _initial_json(tv)] for (r, tv) in t],
                        ) for (n, d, v, t) in zip(island.bond_names, island.arg_descs,
                                                  island.initial_values, island.transforms)],
                    "cells" => [Dict("id" => c.cell_id, "fn" => c.export_name,
                                     "kind" => c.kind, "desc" => c.desc) for c in island.cells],
                    "canvas_glue" => island.canvas_glue,
                    "canvas_fonts" => _nonempty_fonts(island.canvas_fonts) ? island.canvas_fonts : nothing,
                )
            end for (k, island) in enumerate(islands)
        ],
    )

    # Deduplicate identical non-empty canvas_fonts (either into collection
    # shared_fonts_path, or into a single local fonts.json sidecar in dir).
    fonts = nothing
    for g in manifest["groups"]
        cf = get(g, "canvas_fonts", nothing)
        if _nonempty_fonts(cf)
            fonts = cf
            break
        end
    end
    if fonts !== nothing
        if shared_fonts_path !== nothing
            existing_ok = isfile(shared_fonts_path) && _nonempty_fonts(try read(shared_fonts_path, String) catch; "" end)
            if !existing_ok
                mkpath(dirname(shared_fonts_path))
                write(shared_fonts_path, fonts)
            end
            manifest["fonts_url"] = relpath(shared_fonts_path, dir)
        else
            write(joinpath(dir, "fonts.json"), fonts)
            manifest["fonts_url"] = "fonts.json"
        end
        for g in manifest["groups"]
            cf = get(g, "canvas_fonts", nothing)
            if cf === nothing || cf == fonts || !_nonempty_fonts(cf)
                g["canvas_fonts"] = nothing
            end
        end
    end

    # Hoist shared canvas_glue to manifest["canvas_glue"] when >= 2 groups share it.
    glue_counts = Dict{String,Int}()
    for g in manifest["groups"]
        cg = get(g, "canvas_glue", nothing)
        cg isa AbstractString && !isempty(cg) && (glue_counts[cg] = get(glue_counts, cg, 0) + 1)
    end
    best_glue = nothing
    best_count = 1
    for (cg, cnt) in glue_counts
        if cnt > best_count
            best_glue = cg
            best_count = cnt
        end
    end
    if best_glue !== nothing
        manifest["canvas_glue"] = best_glue
        for g in manifest["groups"]
            if get(g, "canvas_glue", nothing) == best_glue
                g["canvas_glue"] = nothing
            end
        end
    end

    manifest_path = joinpath(dir, "islands.json")
    write(manifest_path, JSON.json(manifest))
    shim = read(joinpath(@__DIR__, "..", "assets", "shim.js"), String)
    shim = replace(shim, "//__BRIDGE_TAPE_JS__" => BRIDGE_TAPE_JS)
    shim = replace(shim, "//__TREE_BODY_JS__" => TREE_BODY_JS())
    write(joinpath(dir, "shim.js"), shim)
    manifest_path
end
