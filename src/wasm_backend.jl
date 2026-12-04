# wasm_backend.jl — Isolated, future-proof compiler adapter for WasmTarget.jl.
#
# All interaction with WasmTarget.jl lives in this file (plus the two string
# conversion helpers `to_js_string` / `from_js_string` used by bridge.jl).
# Everything else in Snapshot communicates through standard Julia (`Base.@ccallable`,
# `ccall((:sym, "host_mod"), ...)`) and the typed records below.
#
# Forward compatibility with JuliaLang/julia#64675 (Base.BinaryPlatforms wasm32/wasm64,
# wasi/emscripten/standalone, linear/gc call_abi) and upcoming WasmTarget JLL bridges:
# target platform metadata and linked sidecar module descriptors travel through
# `WasmCompileResult` into the `islands.json` v2 manifest without coupling extractor,
# exporter, or browser runtime code to WasmTarget internals.

import WasmTarget

const _WT_MOD = WasmTarget

"""
    WasmPlatformSpec(; arch="wasm32", os="standalone", os_version=nothing, call_abi="gc")

Target platform descriptor aligned with Julia's `Base.BinaryPlatforms` WebAssembly
convention (JuliaLang/julia#64675):
- `arch`: `"wasm32"` or `"wasm64"`
- `os`: `"standalone"`, `"wasi"`, or `"emscripten"`
- `os_version`: WASI preview version (e.g. `v"1"` for `wasip1`), or `nothing`
- `call_abi`: `"gc"` (WasmGC) or `"linear"` (linear-memory ABI)
"""
Base.@kwdef struct WasmPlatformSpec
    arch::String = "wasm32"
    os::String = "standalone"
    os_version::Union{Nothing,VersionNumber} = nothing
    call_abi::String = "gc"
end

function wasm_platform_triplet(p::WasmPlatformSpec)::String
    base = if p.os == "standalone"
        "$(p.arch)-unknown-unknown"
    elseif p.os == "wasi" && p.os_version !== nothing
        "$(p.arch)-unknown-wasip$(p.os_version.major)"
    else
        "$(p.arch)-unknown-$(p.os)"
    end
    return p.call_abi == "linear" ? base : "$(base)-$(p.call_abi)"
end

"""
    WasmLinkedModule

Descriptor for a sidecar WebAssembly module linked alongside an island module
(reserved for future `wasm32-unknown-wasi` / `standalone` JLL library bridges).
"""
Base.@kwdef struct WasmLinkedModule
    name::String
    filename::String
    platform::WasmPlatformSpec = WasmPlatformSpec(; call_abi="linear")
    exports::Vector{String} = String[]
end

"""
    WasmTargetMeta

Structured metadata recorded in `islands.json` v2 so hosts and loaders know the
exact compiler version, platform triplet, required browser features, host import
modules, and any linked sidecar modules.
"""
Base.@kwdef struct WasmTargetMeta
    platform::WasmPlatformSpec = WasmPlatformSpec()
    compiler::String = "WasmTarget.jl"
    compiler_version::String = string(pkgversion(_WT_MOD))
    features::Vector{String} = String["gc", "js-string-builtins"]
    host_modules::Vector{String} = String[]
    linked_modules::Vector{WasmLinkedModule} = WasmLinkedModule[]
end

function target_meta_dict(m::WasmTargetMeta)::Dict{String,Any}
    Dict{String,Any}(
        "triplet" => wasm_platform_triplet(m.platform),
        "arch" => m.platform.arch,
        "os" => m.platform.os,
        "call_abi" => m.platform.call_abi,
        "compiler" => m.compiler,
        "compiler_version" => m.compiler_version,
        "features" => m.features,
        "host_modules" => m.host_modules,
        "linked_modules" => [
            Dict{String,Any}(
                "name" => lm.name,
                "file" => lm.filename,
                "triplet" => wasm_platform_triplet(lm.platform),
                "exports" => lm.exports,
            ) for lm in m.linked_modules
        ],
    )
end

"""
    normalize_opt_level(optimize) -> (optimize::Bool, opt_level::Symbol)

Map Snapshot's user-facing `optimize` setting (`false`, `true`, `:size`, `:Os`,
`:Oz`, `:O2`, `:speed`, `:O3`, `:debug`) onto WasmTarget's `(optimize, opt_level)`
pair.
"""
function normalize_opt_level(optimize)::Tuple{Bool,Symbol}
    if optimize === false || optimize === :none || optimize === :off || optimize === :debug
        return (false, :Os)
    elseif optimize === true || optimize === :size || optimize === :Os || optimize == "size"
        return (true, :Os)
    elseif optimize === :Oz || optimize === :minsize || optimize == "Oz"
        return (true, :Oz)
    elseif optimize === :O2 || optimize == "O2"
        return (true, :O2)
    elseif optimize === :speed || optimize === :O3 || optimize == "speed" || optimize == "O3"
        return (true, :O3)
    else
        throw(ArgumentError(
            "invalid optimize setting $(repr(optimize)); expected false, true, :size/:Os, :Oz, :O2, :speed/:O3, or :debug"
        ))
    end
end

# Detect whether the installed WasmTarget.compile accepts `opt_level` (v0.7.0+).
const _WT_HAS_OPT_LEVEL = Ref{Union{Nothing,Bool}}(nothing)
function _wt_supports_opt_level()::Bool
    cached = _WT_HAS_OPT_LEVEL[]
    cached === nothing || return cached
    supported = false
    for m in methods(_WT_MOD.compile)
        kw = Base.kwarg_decl(m)
        if :opt_level in kw
            supported = true
            break
        end
    end
    _WT_HAS_OPT_LEVEL[] = supported
    return supported
end

"""
    compile_wasm_entry(entry_fn, argtypes::Tuple;
                       optimize=false,
                       host_modules=String[],
                       world=Base.get_world_counter(),
                       exception_mode=:values,
                       ir_cache=true) -> Vector{UInt8}

Single canonical entry point from Snapshot into `WasmTarget.compile`.
Always crosses Julia 1.12+'s world-age boundary cleanly via `Base.invokelatest`
and passes `world` explicitly so dynamically evaluated sandbox functions and
`@ccallable` exports are inferred in the exact world they were defined in.

On WasmTarget v0.8.0+ (`WasmTarget.Entry` + `WasmTarget.Config`), compiles via
`WasmTarget.compile(WasmTarget.Entry(...); config=WasmTarget.Config(...))` with
`ir_cache=true` and `exception_mode=:values` (full Julia exception semantics for
arbitrary notebook cells). Falls back cleanly on WasmTarget v0.7.1.
"""
function compile_wasm_entry(
    @nospecialize(entry_fn),
    argtypes::Tuple;
    optimize=false,
    host_modules::AbstractVector{<:AbstractString}=String[],
    world::UInt=Base.get_world_counter(),
    exception_mode::Symbol=:values,
    ir_cache::Bool=true,
)::Vector{UInt8}
    opt_bool, opt_sym = normalize_opt_level(optimize)
    hmods = String[String(m) for m in host_modules]
    return Base.invokelatest() do
        if isdefined(_WT_MOD, :Config) && isdefined(_WT_MOD, :Entry)
            entry = _WT_MOD.Entry(entry_fn, argtypes)
            cfg = _WT_MOD.Config(;
                host=:standalone,
                optimize=opt_bool,
                opt_level=opt_sym,
                host_modules=hmods,
                world=world,
                exception_mode=exception_mode,
                ir_cache=ir_cache,
            )
            _WT_MOD.compile(entry; config=cfg)
        elseif _wt_supports_opt_level()
            _WT_MOD.compile(
                entry_fn,
                argtypes;
                optimize=opt_bool,
                opt_level=opt_sym,
                world=world,
                host_modules=hmods,
            )
        else
            _WT_MOD.compile(
                entry_fn,
                argtypes;
                optimize=opt_bool,
                world=world,
                host_modules=hmods,
            )
        end
    end
end

# ── Structured compiler diagnostics ──────────────────────────────────────────

# Pluto embeds cell UUIDs in source paths ("…/notebook.jl#==#<uuid>"), so stack
# frames from Julia's TrimVerifier or WasmTarget rejections can pinpoint the exact
# offending cell even when the issue lives in a helper defined elsewhere.
_loc_cell_uuid(loc) = begin
    m = loc isa AbstractString ? match(r"#==#([0-9a-fA-F-]{36})", loc) : nothing
    m === nothing ? nothing : lowercase(m.captures[1])
end

function _frame_cell_uuid(frames)
    for fr in frames
        u = _loc_cell_uuid(string(fr.file))
        u !== nothing && return (u, "$(fr.file):$(fr.line)", string(fr.func))
    end
    if !isempty(frames)
        fr = first(frames)
        return (nothing, "$(fr.file):$(fr.line)", string(fr.func))
    end
    return (nothing, nothing, nothing)
end

function _trim_cause_summary(cause)::String
    if hasproperty(cause, :record)
        rec = getproperty(cause, :record)
        if hasproperty(rec, :desc)
            return string(getproperty(rec, :desc))
        end
        return sprint(show, rec)
    elseif hasproperty(cause, :text)
        return string(getproperty(cause, :text))
    end
    return sprint(show, cause)
end

"""
    classify_compiler_error(e) -> Union{Dict{String,Any},Nothing}

Convert any `WasmTarget` compilation failure (`OutsideSubset`, `RejectionError`,
`ProgramError`, or legacy/future exception types) into the structured diagnostic
record consumed by `report.json` and the browser diagnostic card.
"""
function classify_compiler_error(e)
    # WasmTarget v0.6/v0.7+: RejectionError wrapping OutsideSubset / Unported / Unsupported / ProgramError
    inner = if isdefined(_WT_MOD, :RejectionError) && e isa _WT_MOD.RejectionError && hasproperty(e, :reason)
        getproperty(e, :reason)
    else
        e
    end

    if isdefined(_WT_MOD, :OutsideSubset) && inner isa _WT_MOD.OutsideSubset && hasproperty(inner, :errors)
        errs = getproperty(inner, :errors)
        ledger = Dict{String,Any}[]
        for te in errs
            frames = hasproperty(te, :frames) ? getproperty(te, :frames) : Base.StackTraces.StackFrame[]
            cell, loc, func = _frame_cell_uuid(frames)
            kind = hasproperty(te, :kind) ? string(getproperty(te, :kind)) : "outside_subset"
            desc = hasproperty(te, :cause) ? _trim_cause_summary(getproperty(te, :cause)) : sprint(showerror, te)
            push!(ledger, Dict{String,Any}(
                "kind" => kind,
                "func" => func,
                "construct" => desc,
                "loc" => loc,
                "cell" => cell,
            ))
        end
        if !isempty(ledger)
            primary = copy(first(ledger))
            primary["ledger"] = ledger
            return primary
        end
    end

    if isdefined(_WT_MOD, :RejectionError) && e isa _WT_MOD.RejectionError
        kind = lowercase(string(nameof(typeof(inner))))
        at = hasproperty(e, :at) ? string(getproperty(e, :at)) : nothing
        msg = sprint(showerror, e)
        return Dict{String,Any}(
            "kind" => kind,
            "func" => at,
            "construct" => msg[1:min(end, 600)],
            "loc" => nothing,
            "cell" => _loc_cell_uuid(msg),
        )
    end

    # Graceful fallback for any other compiler exception type
    msg = sprint(showerror, e)
    return Dict{String,Any}(
        "kind" => lowercase(string(nameof(typeof(e)))),
        "func" => nothing,
        "construct" => msg[1:min(end, 600)],
        "loc" => nothing,
        "cell" => _loc_cell_uuid(msg),
    )
end
