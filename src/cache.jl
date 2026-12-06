# cache.jl — Content-addressed, self-validating notebook export cache.
#
# Computing a trustworthy cache key from Julia's own live package graph +
# Snapshot's complete source/asset tree + the notebook's source & options lets
# BOTH local builds and GitHub CI reuse unchanged notebook exports in milliseconds
# without ever risking a brittle, manually maintained file-glob list.
#
# Escape hatches:
#   - Pass `use_cache=false` or `cache_dir=nothing`
#   - Set `SNAPSHOT_CACHE=0` in the environment

import SHA
using SHA: sha256, bytes2hex
import Pkg

const _ENGINE_FINGERPRINT = Ref{Union{Nothing,String}}(nothing)

function _hash_tree_files!(ctx, root::AbstractString, rel_prefix::AbstractString)
    isdir(root) || return
    files = String[]
    for (dirpath, _, filenames) in walkdir(root)
        for fn in filenames
            startswith(fn, ".") && continue
            push!(files, joinpath(dirpath, fn))
        end
    end
    sort!(files)
    for f in files
        rel = relpath(f, root)
        SHA.update!(ctx, codeunits("$(rel_prefix)/$(replace(rel, '\\' => '/'))\0"))
        SHA.update!(ctx, read(f))
        SHA.update!(ctx, UInt8[0])
    end
end

"""
    snapshot_engine_fingerprint() -> String

Return a SHA-256 hex digest covering:
- Julia version
- Every file under Snapshot's `src/` and `assets/`
- `Project.toml` and the resolved versions / tree hashes of Snapshot's direct
  dependencies (`WasmTarget`, `Pluto`, `PlutoDependencyExplorer`, `NodeJS_24_jll`, ...)

Any change to the compiler, runtime shim, Pluto CSS, or dependency versions
automatically invalidates the fingerprint.
"""
function snapshot_engine_fingerprint(; refresh::Bool=false)::String
    if !refresh && _ENGINE_FINGERPRINT[] !== nothing
        return _ENGINE_FINGERPRINT[]::String
    end
    pkg_root = dirname(@__DIR__)
    ctx = SHA.SHA2_256_CTX()
    SHA.update!(ctx, codeunits("julia=$(VERSION)\0"))
    proj = joinpath(pkg_root, "Project.toml")
    isfile(proj) && SHA.update!(ctx, read(proj))
    SHA.update!(ctx, UInt8[0])
    _hash_tree_files!(ctx, joinpath(pkg_root, "src"), "src")
    _hash_tree_files!(ctx, joinpath(pkg_root, "assets"), "assets")

    dep_lines = String[]
    try
        for info in values(Pkg.dependencies())
            info.is_direct_dep || continue
            rev = something(info.tree_hash, info.git_revision, "")
            if isempty(rev) && info.source !== nothing && isdir(info.source)
                sub_ctx = SHA.SHA2_256_CTX()
                _hash_tree_files!(sub_ctx, joinpath(info.source, "src"), "$(info.name)/src")
                rev = "dev:" * bytes2hex(SHA.digest!(sub_ctx))[1:16]
            end
            push!(dep_lines, "$(info.name)=$(info.version):$(rev)")
        end
    catch
        push!(dep_lines, "WasmTarget=$(pkgversion(WasmTarget))")
        push!(dep_lines, "Pluto=$(pkgversion(Pluto))")
    end
    sort!(dep_lines)
    SHA.update!(ctx, codeunits(join(dep_lines, '\n')))
    fp = bytes2hex(SHA.digest!(ctx))
    _ENGINE_FINGERPRINT[] = fp
    return fp
end

"""
    notebook_export_cache_key(notebook_path; kwargs...) -> String

Compute a content-addressed SHA-256 key for exporting `notebook_path` with the
given export options (`therapy`, `single_file`, `fragment`, `optimize`,
`verify`, `oracle_samples`, `fallback_warnings`, `force_fallback_bonds`, etc.).
"""
function notebook_export_cache_key(
    notebook_path::AbstractString;
    islands::Bool=true,
    therapy::Bool=true,
    theme_picker::Bool=true,
    single_file::Bool=false,
    fragment::Bool=false,
    fragment_dependencies::Symbol=:inline,
    assets_base::AbstractString="",
    optimize=:size,
    verify::Bool=true,
    oracle_samples::Integer=5,
    oracle_rtol::Real=DEFAULT_ORACLE_RTOL,
    oracle_atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
    max_wasm_size_per_group::Integer=5_000_000,
    fallback_warnings::Bool=true,
    force_fallback_bonds=(),
    baked_state::Bool=true,
    baked_notebookfile::Bool=true,
    disable_ui::Bool=true,
    pluto_cdn_root::Union{Nothing,AbstractString}=nothing,
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
    extra_salt::AbstractString="",
)::String
    ctx = SHA.SHA2_256_CTX()
    SHA.update!(ctx, codeunits("v3\0"))
    SHA.update!(ctx, codeunits(snapshot_engine_fingerprint()))
    SHA.update!(ctx, UInt8[0])
    SHA.update!(ctx, read(notebook_path))
    SHA.update!(ctx, UInt8[0])
    tol = _resolve_oracle_tol(; oracle_rtol, oracle_atol, oracle_tol)
    fb = sort!(collect(String, (string(x) for x in _normalize_fallback_bonds(force_fallback_bonds))))
    opts = join([
        "islands=$(islands)",
        "therapy=$(therapy)",
        "theme_picker=$(theme_picker)",
        "single_file=$(single_file)",
        "fragment=$(fragment)",
        "fragment_dependencies=$(fragment_dependencies)",
        "assets_base=$(assets_base)",
        "optimize=$(repr(optimize))",
        "verify=$(verify)",
        "oracle_samples=$(Int(oracle_samples))",
        "oracle_rtol=$(tol.rtol)",
        "oracle_atol=$(tol.atol)",
        "max_wasm_size_per_group=$(Int(max_wasm_size_per_group))",
        "fallback_warnings=$(fallback_warnings)",
        "force_fallback_bonds=$(join(fb, ','))",
        "baked_state=$(baked_state)",
        "baked_notebookfile=$(baked_notebookfile)",
        "disable_ui=$(disable_ui)",
        "pluto_cdn_root=$(something(pluto_cdn_root, ""))",
        "shared_fonts_path=$(something(shared_fonts_path, ""))",
        "extra_salt=$(extra_salt)",
    ], '\n')
    SHA.update!(ctx, codeunits(opts))
    return bytes2hex(SHA.digest!(ctx))
end

"""
    restore_cached_export(cache_dir, key, output_dir, stem; shared_fonts_path=nothing) -> Union{Nothing,String}

If a verified cache entry for `key` exists in `cache_dir`, copy its exported
files (`<stem>.html`, optional `<stem>.fragment.html`, optional `<stem>.islands/`,
and any shared font atlas target) into `output_dir` and return the restored HTML
path; otherwise return `nothing`.
"""
function restore_cached_export(
    cache_dir::AbstractString,
    key::AbstractString,
    output_dir::AbstractString,
    stem::AbstractString;
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
)::Union{Nothing,String}
    get(ENV, "SNAPSHOT_CACHE", "1") == "0" && return nothing
    entry_dir = joinpath(cache_dir, key)
    marker = joinpath(entry_dir, ".snapshot-cache-ok")
    isfile(marker) || return nothing
    cached_html = joinpath(entry_dir, "$(stem).html")
    isfile(cached_html) || return nothing

    mkpath(output_dir)
    dest_html = joinpath(output_dir, "$(stem).html")
    cp(cached_html, dest_html; force=true)

    cached_frag = joinpath(entry_dir, "$(stem).fragment.html")
    if isfile(cached_frag)
        cp(cached_frag, joinpath(output_dir, "$(stem).fragment.html"); force=true)
    end

    cached_islands = joinpath(entry_dir, "$(stem).islands")
    if isdir(cached_islands)
        dest_islands = joinpath(output_dir, "$(stem).islands")
        isdir(dest_islands) && rm(dest_islands; recursive=true, force=true)
        cp(cached_islands, dest_islands; force=true)
    end

    cached_shared_fonts = joinpath(entry_dir, "shared-fonts.json")
    if isfile(cached_shared_fonts)
        target_fonts = shared_fonts_path !== nothing ? String(shared_fonts_path) : begin
            mpath = joinpath(output_dir, "$(stem).islands", "islands.json")
            furl = isfile(mpath) ? get(JSON.parsefile(mpath), "fonts_url", nothing) : nothing
            (furl isa AbstractString && !isempty(furl)) ?
                normpath(joinpath(output_dir, "$(stem).islands", furl)) : nothing
        end
        if target_fonts !== nothing
            mkpath(dirname(target_fonts))
            cp(cached_shared_fonts, target_fonts; force=true)
        end
    end
    return dest_html
end

"""
    store_cached_export(cache_dir, key, output_dir, stem; shared_fonts_path=nothing) -> String

Atomically store exported notebook artifacts (including any external
`shared_fonts_path` target referenced by `islands.json`) into `cache_dir/key`.
"""
function store_cached_export(
    cache_dir::AbstractString,
    key::AbstractString,
    output_dir::AbstractString,
    stem::AbstractString;
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
)::String
    get(ENV, "SNAPSHOT_CACHE", "1") == "0" && return ""
    mkpath(cache_dir)
    entry_dir = joinpath(cache_dir, key)
    tmp_dir = joinpath(cache_dir, ".tmp-$(key)-$(getpid())")
    isdir(tmp_dir) && rm(tmp_dir; recursive=true, force=true)
    mkpath(tmp_dir)

    src_html = joinpath(output_dir, "$(stem).html")
    isfile(src_html) && cp(src_html, joinpath(tmp_dir, "$(stem).html"); force=true)

    src_frag = joinpath(output_dir, "$(stem).fragment.html")
    isfile(src_frag) && cp(src_frag, joinpath(tmp_dir, "$(stem).fragment.html"); force=true)

    src_islands = joinpath(output_dir, "$(stem).islands")
    isdir(src_islands) && cp(src_islands, joinpath(tmp_dir, "$(stem).islands"); force=true)

    src_shared_fonts = if shared_fonts_path !== nothing
        String(shared_fonts_path)
    elseif isdir(src_islands)
        mpath = joinpath(src_islands, "islands.json")
        furl = isfile(mpath) ? get(JSON.parsefile(mpath), "fonts_url", nothing) : nothing
        (furl isa AbstractString && !isempty(furl)) ?
            normpath(joinpath(src_islands, furl)) : nothing
    else
        nothing
    end
    if src_shared_fonts !== nothing && isfile(src_shared_fonts)
        in_islands = isdir(src_islands) && startswith(abspath(src_shared_fonts), abspath(src_islands) * Base.Filesystem.path_separator)
        in_islands || cp(src_shared_fonts, joinpath(tmp_dir, "shared-fonts.json"); force=true)
    end

    write(joinpath(tmp_dir, ".snapshot-cache-ok"), key * "\n")
    isdir(entry_dir) && rm(entry_dir; recursive=true, force=true)
    mv(tmp_dir, entry_dir; force=true)
    return entry_dir
end
