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
pair. `:debug` disables `wasm-opt` and preserves Wasm debug/name sections when
supported by WasmTarget.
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

# Detect whether the installed WasmTarget.compile / Config accepts `opt_level` and `strip_names`.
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

const _WT_HAS_STRIP_NAMES = Ref{Union{Nothing,Bool}}(nothing)
function _wt_supports_strip_names()::Bool
    cached = _WT_HAS_STRIP_NAMES[]
    cached === nothing || return cached
    supported = false
    if isdefined(_WT_MOD, :Config)
        for m in methods(_WT_MOD.Config)
            if :strip_names in Base.kwarg_decl(m)
                supported = true
                break
            end
        end
    end
    _WT_HAS_STRIP_NAMES[] = supported
    return supported
end

"""
    compile_wasm_entry(entry_fn, argtypes::Tuple;
                       optimize=:size,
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
    strip_names = optimize !== :debug
    hmods = String[String(m) for m in host_modules]
    return Base.invokelatest() do
        if isdefined(_WT_MOD, :Config) && isdefined(_WT_MOD, :Entry)
            entry = _WT_MOD.Entry(entry_fn, argtypes)
            cfg = if _wt_supports_strip_names()
                _WT_MOD.Config(;
                    host=:standalone,
                    optimize=opt_bool,
                    opt_level=opt_sym,
                    host_modules=hmods,
                    world=world,
                    exception_mode=exception_mode,
                    ir_cache=ir_cache,
                    strip_names=strip_names,
                )
            else
                _WT_MOD.Config(;
                    host=:standalone,
                    optimize=opt_bool,
                    opt_level=opt_sym,
                    host_modules=hmods,
                    world=world,
                    exception_mode=exception_mode,
                    ir_cache=ir_cache,
                )
            end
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

# Pluto embeds cell UUIDs in source paths (".../notebook.jl#==#<uuid>"), so stack
# frames from Julia's TrimVerifier or WasmTarget rejections can pinpoint the exact
# offending cell even when the issue lives in a helper defined elsewhere.
_loc_cell_uuid(loc) = begin
    m = loc isa AbstractString ? match(r"#==#([0-9a-fA-F-]{36})", loc) : nothing
    m === nothing ? nothing : lowercase(m.captures[1])
end

function _loc_line_number(loc)::Union{Int,Nothing}
    loc isa AbstractString || return nothing
    m = match(r":(\d+)\s*$", loc)
    m === nothing && return nothing
    n = tryparse(Int, m.captures[1])
    return (n !== nothing && n > 0) ? n : nothing
end

const _HOST_PATH_PREFIXES = r"(?:/Users|/home|/root|/private/var|/var/folders|/Volumes|/mnt|/workspace|/tmp)"

# Anonymous Julia closure / cell wrapper names (e.g. `#2`, `var"#2#3"`, `(::var"#2#3")`)
function _is_anonymous_func(fn::Union{Nothing,AbstractString})::Bool
    fn === nothing && return true
    s = strip(String(fn))
    isempty(s) && return true
    s in ("<cell>", "top-level scope", "macro expansion") && return true
    occursin(r"^(?:\(::)?(?:var\")?#\d+(?:#\d+)?(?:\")?\)?$", s) && return true
    occursin(r"^(?:var\")?_snap_(?:probe|cell|init)_\d*(?:\")?$", s) && return true
    return false
end

function _clean_func_name(raw::Union{Nothing,AbstractString})::Union{String,Nothing}
    raw === nothing && return nothing
    s = strip(_scrub_diagnostic_text(String(raw)))
    isempty(s) && return nothing
    # Extract base function name before signature `(arg::T)` unless it's `(::var"#2#3")(...)`
    if startswith(s, "(::")
        m = match(r"^\(::([^)]+)\)", s)
        s = m === nothing ? s : strip(m.captures[1])
    else
        idx = findfirst('(', s)
        if idx !== nothing && idx > 1
            s = strip(s[1:prevind(s, idx)])
        end
    end
    _is_anonymous_func(s) && return nothing
    return s
end

"""
    _scrub_diagnostic_text(s) -> String

Remove build-machine filesystem paths, internal Snapshot sandbox module gensyms,
and internal `_snap_probe_N` wrapper names before writing diagnostics into
published artifacts such as `report.json`.
"""
function _scrub_diagnostic_text(s::AbstractString)::String
    t = String(s)
    t = replace(t, r"(?:Main\.)?var\"##(?:Snapshot|PlutoIsland)Compile#\d+\"\." => "")
    t = replace(t, r"var\"#_snap_(?:probe|cell)_\d+\"" => "<cell>")
    t = replace(t, r"\b_snap_(?:probe|cell)_\d+\b" => "<cell>")
    # Preserve file basename (plus optional Pluto #==#uuid & :line) on stack frames
    # across Unix (~ and absolute CI/dev roots) and Windows paths, scrubbing host dirs/usernames.
    t = replace(t, r"(@\s*)(?:(?:/Users|/home|/root|/private/var|/var/folders|/Volumes|/mnt|/workspace|/tmp)|~)/(?:[^\r\n:\"'<>|/\\]+/)*([^\r\n:\"'<>|/\\]+)" => s"\1\2")
    t = replace(t, r"(@\s*)[A-Za-z]:\\(?:[^\r\n:\"'<>|\\]+\\)*([^\r\n:\"'<>|\\]+)" => s"\1\2")
    # General paths outside `@` frames: keep filename if it looks like a file or
    # carries a Pluto `#==#` cell marker; otherwise replace the entire path.
    t = replace(t, r"(?:(?:/Users|/home|/root|/private/var|/var/folders|/Volumes|/mnt|/workspace|/tmp)|~)(?:/[^\s\"'<>|)\r\n]+)+" => m -> begin
        b = last(split(m, '/'))
        (!isempty(b) && (occursin('.', b) || occursin("#==#", b))) ? b : "<host-path>"
    end)
    t = replace(t, r"[A-Za-z]:\\[^\s\"'<>|)\r\n]+" => m -> begin
        b = last(split(m, '\\'))
        (!isempty(b) && (occursin('.', b) || occursin("#==#", b))) ? b : "<host-path>"
    end)
    # Bare trailing host prefix (e.g. "/Users/alice/")
    t = replace(t, r"(?:/Users|/home|/root|/private/var|/var/folders)/[^\s\"'<>|:\r\n)]*" => "<host-path>")
    return t
end

function _scrub_report_value(v)
    if v isa AbstractString
        return _scrub_diagnostic_text(v)
    elseif v isa AbstractDict
        return Dict{String,Any}(
            string(k) => (string(k) in ("code", "offending_code", "offending_snippet", "text") ? val : _scrub_report_value(val))
            for (k, val) in v
        )
    elseif v isa AbstractVector
        return Any[_scrub_report_value(x) for x in v]
    end
    return v
end

_is_internal_frame_parts(fn::AbstractString, fs::AbstractString) = begin
    startswith(fn, "_snap_probe_") ||
        startswith(fn, "_snap_cell_") ||
        fn == "<cell>" ||
        occursin(r"(?:^|[/\\])src[/\\]compile\.jl$", fs) ||
        occursin(r"(?:^|[/\\])src[/\\]wasm_backend\.jl$", fs) ||
        fs in ("compile.jl", "wasm_backend.jl")
end

_is_internal_frame(fr) = _is_internal_frame_parts(string(fr.func), string(fr.file))

function _is_stdlib_loc(file::AbstractString, mod::Union{Nothing,AbstractString}=nothing)::Bool
    _loc_cell_uuid(file) !== nothing && return false
    if mod !== nothing
        m = String(mod)
        (m in ("Base", "Core") || startswith(m, "Base.") || startswith(m, "Core.")) && return true
    end
    f = lstrip(String(file), ['.', '/'])
    startswith(f, "compiler/") && return true
    startswith(f, "strings/") && return true
    f in (
        "array.jl", "abstractarray.jl", "namedtuple.jl", "tuple.jl", "essentials.jl",
        "boot.jl", "promotion.jl", "operators.jl", "reduce.jl", "broadcast.jl",
        "show.jl", "io.jl", "dict.jl", "set.jl", "iterators.jl", "range.jl",
        "int.jl", "float.jl", "number.jl", "refvalue.jl", "reflection.jl",
    ) && return true
    return false
end

function _make_frame_dict(raw_func::AbstractString, raw_sig::AbstractString, raw_file::AbstractString, line::Int; mod::Union{Nothing,AbstractString}=nothing)
    file_scrub = _scrub_diagnostic_text(raw_file)
    # Normalize leading "./" from Julia Base paths like "./array.jl"
    file_clean = startswith(file_scrub, "./") ? file_scrub[3:end] : file_scrub
    cell = _loc_cell_uuid(file_clean)
    func = _clean_func_name(raw_func)
    is_anon = (func === nothing) || _is_anonymous_func(raw_func)
    sig = _scrub_diagnostic_text(raw_sig)
    if is_anon
        sig = "<cell>"
    end
    loc = (isempty(file_clean) || file_clean == "none") ? nothing :
          (line > 0 ? "$(file_clean):$(line)" : file_clean)
    return Dict{String,Any}(
        "func" => func,
        "sig" => sig,
        "file" => file_clean,
        "line" => line > 0 ? line : nothing,
        "loc" => loc,
        "cell" => cell,
        "is_user_cell" => (cell !== nothing),
        "is_anon" => is_anon,
        "is_stdlib" => _is_stdlib_loc(file_clean, mod),
    )
end

function _frames_to_stack(frames)::Vector{Dict{String,Any}}
    out = Dict{String,Any}[]
    for fr in frames
        fn = string(fr.func)
        fs = string(fr.file)
        _is_internal_frame_parts(fn, fs) && continue
        push!(out, _make_frame_dict(fn, fn, fs, Int(fr.line)))
    end
    return out
end

function _frame_cell_uuid(frames)
    stack = _frames_to_stack(frames)
    return _stack_primary_location(stack)
end

function _stack_primary_location(stack::Vector{Dict{String,Any}})
    # Prefer the first user notebook cell frame (closest to the actual failure site).
    for fr in stack
        if fr["cell"] !== nothing
            return (fr["cell"], fr["loc"], fr["func"], fr["line"])
        end
    end
    for fr in stack
        fr["loc"] !== nothing && return (nothing, fr["loc"], fr["func"], fr["line"])
    end
    if !isempty(stack)
        fr = first(stack)
        return (nothing, fr["loc"], fr["func"], fr["line"])
    end
    return (nothing, nothing, nothing, nothing)
end

function _trim_kind_from_header(header::AbstractString)::String
    h = lowercase(strip(header))
    occursin("unresolved call argument", h) && return "unresolved_call_argument"
    occursin("unresolved builtin call", h) && return "unresolved_builtin_call"
    occursin("unresolved function call", h) && return "unresolved_function_call"
    occursin("unresolved invoke", h) && return "unresolved_invoke"
    occursin("unresolved call", h) && return "unresolved_call"
    occursin("runtime ccall", h) && return "runtime_ccall"
    occursin("ccall", h) && return "runtime_ccall"
    occursin("unsupported type", h) && return "unsupported_type"
    occursin("unsupported intrinsic", h) && return "unsupported_intrinsic"
    occursin("dynamic dispatch", h) && return "unresolved_call"
    return "outside_subset"
end

function _parse_stack_loc_line(raw_after_at::AbstractString)
    rest = strip(raw_after_at)
    line = 0
    m_line = match(r":(\d+)\s*$", rest)
    before = rest
    if m_line !== nothing
        line = something(tryparse(Int, m_line.captures[1]), 0)
        before = strip(rest[1:prevind(rest, m_line.offset)])
    end
    mod = nothing
    file = before
    # Julia stacktraces often prefix the file with the module: `@ Main file.jl:12` or `@ Base ./array.jl:1288`
    sp = findfirst(isspace, before)
    if sp !== nothing
        tok = before[1:prevind(before, sp)]
        rem = strip(before[nextind(before, sp):end])
        if !isempty(rem) && !occursin('/', tok) && !occursin('\\', tok) &&
           !occursin("#==#", tok) && !endswith(tok, ".jl")
            mod = tok
            file = rem
        end
    end
    return (mod, file, line)
end

"""
    _parse_trim_verifier_text(raw::AbstractString) -> Vector{Dict{String,Any}}

Parse Julia's `TrimVerifier.verify_print_error` output (as carried by
`WasmTarget.OutsideSubset(reason)` in WasmTarget v0.8+ and in `showerror` on
v0.7+) into structured diagnostic entries with `index`, `cascading`, `kind`,
`construct`, `provenance`, `stack`, `cell`, `line`, `loc`, and `func`.
"""
function _parse_trim_verifier_text(raw::AbstractString)::Vector{Dict{String,Any}}
    entries = Dict{String,Any}[]
    text = String(raw)
    lines = split(text, '\n')
    n = length(lines)
    i = 1
    while i <= n
        m_hdr = match(r"(?:^\s*|:\s+)Verifier error #(\d+)(\s*\(cascading[^)]*\))?:\s*(.+?)\s*$", lines[i])
        if m_hdr === nothing
            i += 1
            continue
        end
        idx = something(tryparse(Int, m_hdr.captures[1]), length(entries) + 1)
        cascading = m_hdr.captures[2] !== nothing
        body_hdr = String(m_hdr.captures[3])
        kind = _trim_kind_from_header(body_hdr)

        # Clean "unresolved call from statement foo(x::Any)::Any" -> "unresolved call: foo(x::Any)::Any"
        construct_raw = body_hdr
        m_stmt = match(r"^([^:]+?)\s+from statement\s+(.+)$", body_hdr)
        if m_stmt !== nothing
            construct_raw = "$(strip(m_stmt.captures[1])): $(strip(m_stmt.captures[2]))"
        end
        construct = _scrub_diagnostic_text(construct_raw)

        provenance = String[]
        stack = Dict{String,Any}[]
        section = :header
        pending_sig = nothing
        i += 1
        while i <= n
            ln = lines[i]
            if occursin(r"^\s*Verifier (?:error|warning) #\d+", ln)
                break
            end
            sl = strip(ln)
            if isempty(sl)
                i += 1
                continue
            elseif startswith(sl, "Provenance")
                section = :provenance
            elseif startswith(sl, "Stacktrace:")
                section = :stack
            elseif section === :provenance
                p = startswith(sl, "- ") ? strip(sl[3:end]) : sl
                push!(provenance, _scrub_diagnostic_text(p))
            elseif section === :stack
                m_fr = match(r"^\[\d+\]\s+(.+)$", sl)
                if m_fr !== nothing
                    pending_sig = strip(m_fr.captures[1])
                elseif startswith(sl, "@") && pending_sig !== nothing
                    after_at = strip(sl[2:end])
                    mod, file, line_no = _parse_stack_loc_line(after_at)
                    raw_fn = pending_sig
                    if !_is_internal_frame_parts(raw_fn, file) &&
                       !_is_internal_frame_parts(something(_clean_func_name(raw_fn), raw_fn), file)
                        push!(stack, _make_frame_dict(raw_fn, pending_sig, file, line_no; mod))
                    end
                    pending_sig = nothing
                end
            end
            i += 1
        end

        cell, loc, func, line_no = _stack_primary_location(stack)
        # If stacktrace had no user cell (e.g., cascading or @ none:0), check provenance text for a cell UUID.
        if cell === nothing
            for p in provenance
                u = _loc_cell_uuid(p)
                if u !== nothing
                    cell = u
                    m_ploc = match(r"([^\s()`]+#==#[0-9a-fA-F-]{36}:\d+)", p)
                    if m_ploc !== nothing
                        loc = _scrub_diagnostic_text(m_ploc.captures[1])
                        line_no = _loc_line_number(loc)
                    end
                    break
                end
            end
        end
        if cell === nothing
            cell = _loc_cell_uuid(construct)
        end

        push!(entries, Dict{String,Any}(
            "index" => idx,
            "cascading" => cascading,
            "kind" => kind,
            "func" => func,
            "construct" => construct[1:min(end, 600)],
            "loc" => loc,
            "line" => line_no,
            "cell" => cell,
            "provenance" => provenance,
            "stack" => stack,
        ))
    end
    return entries
end

# Rank diagnostic ledger entries so the true root cause in user code wins over
# downstream cascades (`#2`), anonymous cell wrappers, and Base stdlib internals.
function _diagnostic_rank(entry::AbstractDict, target_cell_id::Union{Nothing,AbstractString})
    cascading = get(entry, "cascading", false) === true
    stack = get(entry, "stack", Any[])
    func = get(entry, "func", nothing)
    cell = get(entry, "cell", nothing)
    prov = get(entry, "provenance", String[])

    top_frame = isempty(stack) ? nothing : first(stack)
    top_is_user = top_frame !== nothing && get(top_frame, "is_user_cell", false) === true
    top_is_named_user = top_is_user && func !== nothing && !_is_anonymous_func(func)
    has_user_cell = cell !== nothing
    is_helper_cell = has_user_cell && target_cell_id !== nothing && lowercase(String(cell)) != lowercase(String(target_cell_id))
    # Does provenance point out that a callee returned Any (meaning this entry is
    # a symptom of an instability inside that callee)?
    points_to_callee = any(p -> occursin("callee ", String(p)) && occursin("returns Any", String(p)), prov)

    tier = if !cascading && top_is_named_user
        1
    elseif !cascading && top_is_user && !points_to_callee
        2
    elseif !cascading && has_user_cell && !points_to_callee
        3
    elseif !cascading && top_is_user
        4
    elseif !cascading && has_user_cell
        5
    elseif !cascading && func !== nothing && !_is_anonymous_func(func)
        6
    elseif !cascading
        7
    else
        8
    end

    # Tie-breakers within the same tier:
    # 1. Helper cell (originating definition) ahead of target output cell
    # 2. Has concrete line number
    # 3. Non-stdlib top frame
    # 4. Earlier verifier error index
    top_stdlib = top_frame !== nothing && get(top_frame, "is_stdlib", false) === true
    has_line = get(entry, "line", nothing) !== nothing
    idx = get(entry, "index", 999)
    return (tier, is_helper_cell ? 0 : 1, has_line ? 0 : 1, top_stdlib ? 1 : 0, idx)
end

function _pick_primary_diagnostic(
    ledger::Vector{Dict{String,Any}},
    target_cell_id::Union{Nothing,AbstractString}=nothing,
)::Dict{String,Any}
    best_i = 1
    best_rank = _diagnostic_rank(ledger[1], target_cell_id)
    for i in 2:length(ledger)
        r = _diagnostic_rank(ledger[i], target_cell_id)
        if r < best_rank
            best_rank = r
            best_i = i
        end
    end
    primary = copy(ledger[best_i])
    primary["ledger"] = ledger
    return primary
end

"""
    _diagnostic_hint(diag, source_code=nothing) -> Union{String,Nothing}

Produce a concise, actionable plain-English fix hint based on the compiler
diagnostic kind, function name, and offending source snippet.
"""
function _diagnostic_hint(
    diag::AbstractDict,
    source_code::Union{Nothing,AbstractString}=nothing,
)::Union{String,Nothing}
    kind = lowercase(string(get(diag, "kind", "")))
    func = get(diag, "func", nothing)
    code = source_code === nothing ? "" : String(source_code)

    has_any_container = occursin(r"\bAny\s*\[", code) ||
                        occursin(r"\b(?:Vector|Array|Matrix)\s*\{\s*Any\s*\}", code) ||
                        occursin(r"\bDict\s*\{[^}]*\bAny\b", code)

    if kind in ("unresolved_call", "unresolved_invoke", "unresolved_builtin_call",
                "unresolved_function_call", "unresolved_call_argument", "outside_subset")
        if has_any_container
            return "Replace abstract containers like Any[...] with a concretely typed array (such as Float64[...]) or a Tuple so Julia can infer every operation statically."
        elseif func isa AbstractString && !isempty(func)
            return "Julia could not statically infer concrete types inside `$(func)`. Keep each variable at one concrete type across branches and loops, avoid Any containers, and consider adding a concrete return type annotation."
        else
            return "Julia could not statically infer a concrete method for this call. Keep each variable at one concrete type across branches and loops and avoid abstract containers like Any[]."
        end
    elseif kind == "runtime_ccall"
        return "This expression calls a native C library via ccall, which cannot run inside WebAssembly. Replace it with pure Julia code or move it to a static cell that does not depend on @bind."
    elseif kind == "unsupported_type"
        return "This value has a Julia type that WasmTarget cannot lower to WebAssembly yet. Convert the result to primitive scalars, concrete structs, Strings, or typed Arrays."
    elseif kind in ("unported", "unquarantined")
        return "This uses a Julia construct that WasmTarget.jl has not implemented yet. Simplify the expression to typed arithmetic, loops, Strings, or typed Arrays."
    end
    return nothing
end

function _trim_cause_summary(cause)::String
    raw = if hasproperty(cause, :record)
        rec = getproperty(cause, :record)
        if hasproperty(rec, :desc)
            desc = string(getproperty(rec, :desc))
            if hasproperty(rec, :codeinfo) && hasproperty(rec, :sptypes) && hasproperty(rec, :stmtidx) &&
               isdefined(_WT_MOD, :_trim_print_stmt)
                stmt = try
                    sprint(io -> _WT_MOD._trim_print_stmt(io, getproperty(rec, :codeinfo),
                        getproperty(rec, :sptypes), getproperty(rec, :stmtidx); max_depth=2))
                catch
                    ""
                end
                isempty(stmt) ? desc : "$(desc): $(first(stmt, 300))"
            else
                desc
            end
        else
            sprint(show, rec)
        end
    elseif hasproperty(cause, :text)
        string(getproperty(cause, :text))
    else
        sprint(show, cause)
    end
    return _scrub_diagnostic_text(raw)
end

_rejection_inner(e) = if hasproperty(e, :rejection)
    getproperty(e, :rejection)
elseif hasproperty(e, :reason)
    getproperty(e, :reason)
else
    e
end

"""
    classify_compiler_error(e; cell_id=nothing) -> Dict{String,Any}

Convert any `WasmTarget` compilation failure (`RejectionError`, `OutsideSubset`,
`Unported`, `Unquarantined`, `ProgramError`, `InvalidModule`, `Internal`, or
legacy/future exception types) into the sanitized diagnostic record consumed by
`report.json` and the browser diagnostic card.
"""
function classify_compiler_error(e; cell_id::Union{Nothing,AbstractString}=nothing)
    is_rej = isdefined(_WT_MOD, :RejectionError) && e isa _WT_MOD.RejectionError
    inner = is_rej ? _rejection_inner(e) : e
    raw_full = sprint(showerror, e)

    # Parse TrimVerifier's full textual diagnostics whenever present (WasmTarget v0.8+
    # stores them in `OutsideSubset.reason::String`, and v0.7 prints them in `showerror`).
    trim_text = if isdefined(_WT_MOD, :OutsideSubset) && inner isa _WT_MOD.OutsideSubset && hasproperty(inner, :reason)
        string(getproperty(inner, :reason))
    else
        raw_full
    end
    parsed_ledger = _parse_trim_verifier_text(trim_text)

    if isdefined(_WT_MOD, :OutsideSubset) && inner isa _WT_MOD.OutsideSubset && hasproperty(inner, :errors)
        errs = getproperty(inner, :errors)
        pe_by_idx = Dict{Int,Dict{String,Any}}(
            get(pe, "index", k) => pe for (k, pe) in enumerate(parsed_ledger)
        )
        ledger = Dict{String,Any}[]
        for (idx, te) in enumerate(errs)
            frames = hasproperty(te, :frames) ? getproperty(te, :frames) : Base.StackTraces.StackFrame[]
            stack = _frames_to_stack(frames)
            cell, loc, func, line_no = _stack_primary_location(stack)
            kind = hasproperty(te, :kind) ? string(getproperty(te, :kind)) : "outside_subset"
            desc = hasproperty(te, :cause) ? _trim_cause_summary(getproperty(te, :cause)) :
                   _scrub_diagnostic_text(sprint(showerror, te))
            if cell === nothing
                cell = _loc_cell_uuid(desc)
            end
            # Enrich with parsed TrimVerifier entry at matching error index (gives cascading
            # flag, provenance lines, full statement text, and typed stack signatures).
            pe = get(pe_by_idx, idx, nothing)
            cascading = pe !== nothing ? get(pe, "cascading", false) : false
            provenance = pe !== nothing ? get(pe, "provenance", String[]) : String[]
            if pe !== nothing
                pe_construct = get(pe, "construct", "")
                if !isempty(pe_construct) &&
                   (!occursin(": ", desc) || (occursin(r"%\d+::", desc) && !occursin(r"%\d+::", pe_construct)))
                    desc = pe_construct
                end
                pe_stack = get(pe, "stack", Any[])
                if isempty(stack) && !isempty(pe_stack)
                    stack = pe_stack
                    cell, loc, func, line_no = _stack_primary_location(stack)
                elseif length(stack) == length(pe_stack)
                    for (sfr, pfr) in zip(stack, pe_stack)
                        psig = get(pfr, "sig", "")
                        if !get(sfr, "is_anon", false) && !isempty(psig) && occursin('(', psig)
                            sfr["sig"] = psig
                        end
                    end
                end
                if cell === nothing && pe["cell"] !== nothing
                    cell = pe["cell"]
                    loc = something(loc, pe["loc"])
                    line_no = something(line_no, pe["line"])
                end
            end
            push!(ledger, Dict{String,Any}(
                "index" => idx,
                "cascading" => cascading,
                "kind" => kind,
                "func" => func,
                "construct" => desc[1:min(end, 600)],
                "loc" => loc,
                "line" => line_no,
                "cell" => cell,
                "provenance" => provenance,
                "stack" => stack,
            ))
        end
        if !isempty(ledger)
            return _pick_primary_diagnostic(ledger, cell_id)
        end
    end

    # WasmTarget v0.8+ OutsideSubset(reason::String) or any exception containing TrimVerifier output
    if !isempty(parsed_ledger)
        return _pick_primary_diagnostic(parsed_ledger, cell_id)
    end

    if isdefined(_WT_MOD, :OutsideSubset) && inner isa _WT_MOD.OutsideSubset
        msg = _scrub_diagnostic_text(trim_text)
        return Dict{String,Any}(
            "kind" => "outside_subset",
            "func" => nothing,
            "construct" => msg[1:min(end, 600)],
            "loc" => nothing,
            "line" => nothing,
            "cell" => _loc_cell_uuid(trim_text),
            "provenance" => String[],
            "stack" => Dict{String,Any}[],
        )
    end

    if is_rej
        kind = lowercase(string(nameof(typeof(inner))))
        at_raw = hasproperty(e, :at) ? string(getproperty(e, :at)) : nothing
        at = _clean_func_name(at_raw)
        construct = if isdefined(_WT_MOD, :Unported) && inner isa _WT_MOD.Unported && hasproperty(inner, :anchor)
            "Unported compiler definition: " * _scrub_diagnostic_text(string(getproperty(inner, :anchor)))
        elseif isdefined(_WT_MOD, :Unquarantined) && inner isa _WT_MOD.Unquarantined && hasproperty(inner, :row)
            "Unimplemented compiler definition: " * _scrub_diagnostic_text(string(getproperty(inner, :row)))
        elseif isdefined(_WT_MOD, :ProgramError) && inner isa _WT_MOD.ProgramError && hasproperty(inner, :text)
            _scrub_diagnostic_text(string(getproperty(inner, :text)))
        elseif isdefined(_WT_MOD, :InvalidModule) && inner isa _WT_MOD.InvalidModule && hasproperty(inner, :site)
            "Invalid emitted WebAssembly module at " * _scrub_diagnostic_text(string(getproperty(inner, :site)))
        elseif isdefined(_WT_MOD, :Internal) && inner isa _WT_MOD.Internal && hasproperty(inner, :site)
            "Internal compiler error at " * _scrub_diagnostic_text(string(getproperty(inner, :site)))
        else
            _scrub_diagnostic_text(raw_full)
        end
        return Dict{String,Any}(
            "kind" => kind,
            "func" => at,
            "construct" => construct[1:min(end, 600)],
            "loc" => nothing,
            "line" => nothing,
            "cell" => _loc_cell_uuid(raw_full),
            "provenance" => String[],
            "stack" => Dict{String,Any}[],
        )
    end

    # Graceful fallback for any other compiler exception type
    msg = _scrub_diagnostic_text(raw_full)
    return Dict{String,Any}(
        "kind" => lowercase(string(nameof(typeof(e)))),
        "func" => nothing,
        "construct" => msg[1:min(end, 600)],
        "loc" => nothing,
        "line" => nothing,
        "cell" => _loc_cell_uuid(raw_full),
        "provenance" => String[],
        "stack" => Dict{String,Any}[],
    )
end
